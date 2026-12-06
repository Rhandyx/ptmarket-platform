// Comando drain-check (cartão 05/12): diz, com números, se ainda há no Redis algo que não pode perder-se
// antes de mudar de VPS (caixa negra, resumos de 429, filas Asynq, agrupamento de alertas) e quantos
// eventos do outbox estão por publicar. Imprime UMA linha JSON só com contagens (nunca URLs, ids, tenants
// nem conteúdo de alertas). Saída: 0 = tudo a zero (o Redis pode ficar para trás); 3 = há pendentes;
// 1 = erro (Redis ou BD inacessíveis nunca dão 0).
//
// --flush-alerts: fecha já as janelas de agrupamento de alertas e envia os resumos (a única escrita).
// --ping: healthcheck do contentor do worker (cartão 05/14): só PING ao Redis + SELECT 1 na BD, com as
// credenciais do worker; nada no stdout; 0 = ambos respondem, 1 = não (sem contagens nem escritas).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"slices"
	"time"

	"github.com/hibiken/asynq"
	"github.com/jackc/pgx/v5"
	goredis "github.com/redis/go-redis/v9"

	"github.com/segjar/ptmarket/workers-go/internal/audit"
	"github.com/segjar/ptmarket/workers-go/internal/config"
	"github.com/segjar/ptmarket/workers-go/internal/logx"
)

const (
	exitOK      = 0
	exitError   = 1
	exitPending = 3

	checkTimeout = 5 * time.Second
	// Os resumos passam pelos canais (até 5 s por canal): prazo próprio, igual ao último Flush do worker.
	flushTimeout = 30 * time.Second
	redisTimeout = 2 * time.Second
)

func main() { os.Exit(cli(os.Args[1:], os.Stdout, os.Stderr)) }

// keys: nomes no Redis e filas. Em produção, os de defaultKeys; os testes usam prefixos próprios.
type keys struct {
	Stream         string   // audit:stream (backend-rust audit_layer.rs STREAM_KEY)
	Dead           string   // audit:stream:dead
	Group          string   // audit-writers
	RatePending    string   // audit:rl:pending (backend-rust audit_layer.rs PENDING_KEY)
	ThrottlePrefix string   // audit:alert:{throttle}:
	Queues         []string // filas Asynq do worker
	OutboxTenant   string   // só testes: conta só o outbox deste tenant (vazio = tudo)
}

func defaultKeys() keys {
	return keys{
		Stream:         audit.StreamKey,
		Dead:           audit.DeadKey,
		Group:          audit.GroupName,
		RatePending:    "audit:rl:pending",
		ThrottlePrefix: "audit:alert:{throttle}:",
		Queues:         []string{"events", audit.RootQueue},
	}
}

// Counts: a linha JSON. Contagens por fila nos campos asynq_*.
type Counts struct {
	AuditStreamLen        int64            `json:"audit_stream_len"`
	AuditStreamPending    int64            `json:"audit_stream_pending"`
	AuditDeadLen          int64            `json:"audit_dead_len"`
	RateSummariesPending  int64            `json:"rate_summaries_pending"`
	AsynqPending          map[string]int64 `json:"asynq_pending"`
	AsynqActive           map[string]int64 `json:"asynq_active"`
	AsynqScheduled        map[string]int64 `json:"asynq_scheduled"`
	AsynqRetry            map[string]int64 `json:"asynq_retry"`
	AsynqArchived         map[string]int64 `json:"asynq_archived"`
	AlertWindowsOpen      int64            `json:"alert_windows_open"`
	AlertSummariesPending int64            `json:"alert_summaries_pending"`
	OutboxUnpublished     int64            `json:"outbox_unpublished"`
}

// Zero: nada por perder.
func (c Counts) Zero() bool {
	total := c.AuditStreamLen + c.AuditStreamPending + c.AuditDeadLen + c.RateSummariesPending +
		c.AlertWindowsOpen + c.AlertSummariesPending + c.OutboxUnpublished
	for _, m := range []map[string]int64{c.AsynqPending, c.AsynqActive, c.AsynqScheduled, c.AsynqRetry, c.AsynqArchived} {
		for _, n := range m {
			total += n
		}
	}
	return total == 0
}

// checker: dependências já ligadas (os testes constroem-no com o Redis e a BD de dev).
type checker struct {
	rdb    goredis.UniversalClient
	db     *pgx.Conn
	k      keys
	alert  audit.Alerter // destino dos resumos com --flush-alerts
	log    *slog.Logger
	stdout io.Writer
	stderr io.Writer
}

// cli: flags e ambiente (REDIS_URL e WORKER_DATABASE_URL, como o worker). As mensagens de erro nunca
// citam o texto dos erros de ligação (podem conter o anfitrião ou o utilizador).
func cli(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("drain-check", flag.ContinueOnError)
	fs.SetOutput(stderr)
	flush := fs.Bool("flush-alerts", false, "fecha já as janelas de agrupamento de alertas e envia os resumos")
	ping := fs.Bool("ping", false, "healthcheck: só PING ao Redis e SELECT 1 na BD (sem saída; 0/1)")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		return exitError
	}
	if *ping && *flush {
		_, _ = fmt.Fprintln(stderr, "drain-check: --ping e --flush-alerts são exclusivos")
		return exitError
	}
	fail := func(msg string) int {
		_, _ = fmt.Fprintln(stderr, "drain-check: "+msg)
		return exitError
	}
	redisURL, dbURL := os.Getenv("REDIS_URL"), os.Getenv("WORKER_DATABASE_URL")
	if redisURL == "" || dbURL == "" {
		return fail("REDIS_URL e WORKER_DATABASE_URL são obrigatórias")
	}
	log := logx.NewTo(stderr)
	var alerter audit.Alerter
	if *flush {
		a, err := flushAlerter(log)
		if err != nil {
			return fail(err.Error())
		}
		alerter = a
	}
	ropts, err := goredis.ParseURL(redisURL)
	if err != nil {
		return fail("REDIS_URL inválido")
	}
	ropts.DialTimeout, ropts.ReadTimeout, ropts.WriteTimeout = redisTimeout, redisTimeout, redisTimeout
	rdb := goredis.NewClient(ropts)
	defer rdb.Close()
	ctx, cancel := context.WithTimeout(context.Background(), checkTimeout)
	defer cancel()
	db, err := pgx.Connect(ctx, dbURL)
	if err != nil {
		return fail("BD inacessível")
	}
	defer func() {
		cctx, c := context.WithTimeout(context.Background(), redisTimeout)
		defer c()
		_ = db.Close(cctx)
	}()
	c := &checker{rdb: rdb, db: db, k: defaultKeys(), alert: alerter, log: log, stdout: stdout, stderr: stderr}
	if *ping {
		return c.ping(ctx)
	}
	return c.exec(*flush)
}

// ping: o healthcheck. Erros sem o texto original (podem citar anfitrião ou utilizador).
func (c *checker) ping(ctx context.Context) int {
	if err := c.rdb.Ping(ctx).Err(); err != nil {
		_, _ = fmt.Fprintln(c.stderr, "drain-check: "+errRedis.Error())
		return exitError
	}
	var one int
	if err := c.db.QueryRow(ctx, `SELECT 1`).Scan(&one); err != nil || one != 1 {
		_, _ = fmt.Fprintln(c.stderr, "drain-check: "+errDB.Error())
		return exitError
	}
	return exitOK
}

// flushAlerter: os canais do worker (ALERT_*), sem o log:// (imprimiria o conteúdo dos resumos). Sem
// Telegram nem Discord não há onde enviar → erro.
func flushAlerter(log *slog.Logger) (*audit.Fanout, error) {
	env, err := config.LoadEnv()
	if err != nil {
		return nil, err
	}
	a := config.LoadAlerts()
	if env.Strict() && a.DevLogOnly {
		return nil, errors.New("ALERT_DEV_LOG_ONLY não é permitido com APP_ENV=" + string(env))
	}
	all, err := audit.NewChannels(audit.AlertSettings{
		TelegramBotToken: a.TelegramBotToken, TelegramChatID: a.TelegramChatID,
		DiscordWebhookURL: a.DiscordWebhookURL, Sink: a.Sink, DevLogOnly: a.DevLogOnly,
	}, nil)
	if err != nil {
		return nil, err
	}
	var out []audit.Channel
	for _, ch := range all {
		if ch.Name() != "log" {
			out = append(out, ch)
		}
	}
	if len(out) == 0 {
		return nil, errors.New("--flush-alerts precisa de Telegram e/ou Discord (o log:// imprimiria os resumos)")
	}
	return &audit.Fanout{Channels: out, Log: log}, nil
}

// exec: (--flush-alerts) fecha e envia os resumos; depois conta tudo e imprime a linha JSON.
func (c *checker) exec(flush bool) int {
	if flush {
		fctx, cancel := context.WithTimeout(context.Background(), flushTimeout)
		th := &audit.Throttle{Next: c.alert, Redis: c.rdb, Prefix: c.k.ThrottlePrefix, Log: c.log}
		if err := th.FlushOpen(fctx); err != nil {
			// Sem o texto do erro: os pendentes aparecem nas contagens (e o worker repete no Flush).
			_, _ = fmt.Fprintln(c.stderr, "drain-check: há resumos de alertas por enviar (ficam pendentes)")
		}
		cancel()
	}
	ctx, cancel := context.WithTimeout(context.Background(), checkTimeout)
	defer cancel()
	counts, err := c.count(ctx)
	if err != nil {
		_, _ = fmt.Fprintln(c.stderr, "drain-check: "+err.Error())
		return exitError
	}
	b, err := json.Marshal(counts)
	if err != nil {
		_, _ = fmt.Fprintln(c.stderr, "drain-check: contagens ilegíveis")
		return exitError
	}
	_, _ = fmt.Fprintln(c.stdout, string(b))
	if counts.Zero() {
		return exitOK
	}
	return exitPending
}

var (
	errRedis = errors.New("sem resposta do Redis")
	errDB    = errors.New("sem resposta da BD")
)

func (c *checker) count(ctx context.Context) (Counts, error) {
	var out Counts
	var err error
	if out.AuditStreamLen, err = c.rdb.XLen(ctx, c.k.Stream).Result(); err != nil {
		return out, errRedis
	}
	if out.AuditStreamPending, err = c.groupPending(ctx); err != nil {
		return out, errRedis
	}
	if out.AuditDeadLen, err = c.rdb.XLen(ctx, c.k.Dead).Result(); err != nil {
		return out, errRedis
	}
	if out.RateSummariesPending, err = c.rdb.ZCard(ctx, c.k.RatePending).Result(); err != nil {
		return out, errRedis
	}
	if err = c.asynqCounts(ctx, &out); err != nil {
		return out, errRedis
	}
	// Janelas abertas = fim depois da hora do Redis (relógio único do agrupamento); as já fechadas
	// esperam o Flush do worker.
	now, err := c.rdb.Time(ctx).Result()
	if err != nil {
		return out, errRedis
	}
	pending, nowMs := c.k.ThrottlePrefix+"pending", fmt.Sprint(now.UnixMilli())
	if out.AlertWindowsOpen, err = c.rdb.ZCount(ctx, pending, "("+nowMs, "+inf").Result(); err != nil {
		return out, errRedis
	}
	if out.AlertSummariesPending, err = c.rdb.ZCount(ctx, pending, "-inf", nowMs).Result(); err != nil {
		return out, errRedis
	}
	if out.OutboxUnpublished, err = c.outbox(ctx); err != nil {
		return out, errDB
	}
	return out, nil
}

// groupPending: entregues ao grupo e ainda sem XACK (0 sem stream ou sem grupo).
func (c *checker) groupPending(ctx context.Context) (int64, error) {
	n, err := c.rdb.Exists(ctx, c.k.Stream).Result()
	if err != nil || n == 0 {
		return 0, err
	}
	groups, err := c.rdb.XInfoGroups(ctx, c.k.Stream).Result()
	if err != nil {
		return 0, err
	}
	for _, g := range groups {
		if g.Name == c.k.Group {
			return g.Pending, nil
		}
	}
	return 0, nil
}

// asynqCounts: estado das filas pelo Inspector (sem context: corre numa goroutine limitada pelo ctx e
// pelos timeouts do cliente Redis). Fila que nunca existiu = zeros.
func (c *checker) asynqCounts(ctx context.Context, out *Counts) error {
	out.AsynqPending, out.AsynqActive, out.AsynqScheduled = map[string]int64{}, map[string]int64{}, map[string]int64{}
	out.AsynqRetry, out.AsynqArchived = map[string]int64{}, map[string]int64{}
	type result struct {
		infos map[string]*asynq.QueueInfo
		err   error
	}
	done := make(chan result, 1)
	go func() {
		ins := asynq.NewInspectorFromRedisClient(c.rdb)
		known, err := ins.Queues()
		if err != nil {
			done <- result{err: err}
			return
		}
		infos := map[string]*asynq.QueueInfo{}
		for _, q := range c.k.Queues {
			if !slices.Contains(known, q) {
				continue
			}
			info, err := ins.GetQueueInfo(q)
			if err != nil {
				done <- result{err: err}
				return
			}
			infos[q] = info
		}
		done <- result{infos: infos}
	}()
	var r result
	select {
	case <-ctx.Done():
		return ctx.Err()
	case r = <-done:
	}
	if r.err != nil {
		return r.err
	}
	for _, q := range c.k.Queues {
		var i asynq.QueueInfo
		if info := r.infos[q]; info != nil {
			i = *info
		}
		out.AsynqPending[q], out.AsynqActive[q], out.AsynqScheduled[q] = int64(i.Pending), int64(i.Active), int64(i.Scheduled)
		out.AsynqRetry[q], out.AsynqArchived[q] = int64(i.Retry), int64(i.Archived)
	}
	return nil
}

// outbox: linhas de outbox_events por publicar (o worker vê todas: política worker_select).
func (c *checker) outbox(ctx context.Context) (int64, error) {
	var n int64
	if c.k.OutboxTenant == "" {
		err := c.db.QueryRow(ctx, `SELECT count(*) FROM outbox_events WHERE published_at IS NULL`).Scan(&n)
		return n, err
	}
	err := c.db.QueryRow(ctx, `SELECT count(*) FROM outbox_events WHERE published_at IS NULL AND tenant_id = $1::uuid`,
		c.k.OutboxTenant).Scan(&n)
	return n, err
}
