package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/hibiken/asynq"
	"github.com/jackc/pgx/v5"
	goredis "github.com/redis/go-redis/v9"

	"github.com/segjar/ptmarket/workers-go/internal/audit"
)

// Cartão 05/12: Redis e BD de dev reais, chaves com prefixo próprio por teste (limpas no fim), fila Asynq
// própria e outbox filtrado por um tenant novo (as linhas dos outros não contam).

func TestMain(m *testing.M) {
	if os.Getenv("PTM_DRAIN_MAIN") == "1" {
		os.Exit(cli(strings.Fields(os.Getenv("PTM_DRAIN_ARGS")), os.Stdout, os.Stderr))
	}
	os.Exit(m.Run())
}

func uuidV4() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}

type recAlerter struct {
	mu  sync.Mutex
	got []audit.Alert
	err error
}

func (r *recAlerter) Notify(_ context.Context, a audit.Alert) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err != nil {
		return r.err
	}
	r.got = append(r.got, a)
	return nil
}

func (r *recAlerter) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.got)
}

type env struct {
	rdb    *goredis.Client
	db     *pgx.Conn
	k      keys
	tenant string
}

func newEnv(t *testing.T) *env {
	t.Helper()
	redisURL, dbURL := os.Getenv("REDIS_URL"), os.Getenv("WORKER_DATABASE_URL")
	if redisURL == "" || dbURL == "" {
		t.Skip("REDIS_URL e WORKER_DATABASE_URL não definidas (teste com Redis e BD reais)")
	}
	opts, err := goredis.ParseURL(redisURL)
	if err != nil {
		t.Fatal(err)
	}
	rdb := goredis.NewClient(opts)
	db, err := pgx.Connect(context.Background(), dbURL)
	if err != nil {
		t.Fatal(err)
	}
	id := uuidV4()
	prefix := "test:drain:{" + id + "}:"
	e := &env{rdb: rdb, db: db, tenant: uuidV4(), k: keys{
		Stream: prefix + "stream", Dead: prefix + "dead", Group: audit.GroupName,
		RatePending: prefix + "rl:pending", ThrottlePrefix: prefix + "throttle:",
		Queues: []string{"drtest-" + id},
	}}
	e.k.OutboxTenant = e.tenant
	t.Cleanup(func() {
		ctx := context.Background()
		_ = asynq.NewInspectorFromRedisClient(rdb).DeleteQueue(e.k.Queues[0], true)
		if ks, _ := rdb.Keys(ctx, prefix+"*").Result(); len(ks) > 0 {
			_ = rdb.Del(ctx, ks...).Err()
		}
		_ = db.Close(ctx)
		_ = rdb.Close()
	})
	return e
}

// run: uma corrida do drain-check; devolve a saída, as contagens e o texto todo (stdout + stderr).
func (e *env) run(t *testing.T, a audit.Alerter, flush bool) (int, Counts, string) {
	t.Helper()
	var out, errb bytes.Buffer
	c := &checker{rdb: e.rdb, db: e.db, k: e.k, alert: a, stdout: &out, stderr: &errb}
	code := c.exec(flush)
	var counts Counts
	if code != exitError {
		if strings.Count(out.String(), "\n") != 1 {
			t.Fatalf("esperada UMA linha JSON: %q", out.String())
		}
		if err := json.Unmarshal(out.Bytes(), &counts); err != nil {
			t.Fatal(err)
		}
	}
	return code, counts, out.String() + errb.String()
}

func TestDrainCheckEmpty(t *testing.T) {
	e := newEnv(t)
	code, c, out := e.run(t, nil, false)
	if code != exitOK || !c.Zero() {
		t.Fatalf("vazio: saída %d, %s", code, out)
	}
	for _, f := range []string{"audit_stream_len", "audit_stream_pending", "audit_dead_len", "rate_summaries_pending",
		"asynq_pending", "asynq_active", "asynq_scheduled", "asynq_retry", "asynq_archived", "alert_windows_open",
		"alert_summaries_pending", "outbox_unpublished", `"` + e.k.Queues[0] + `":0`} {
		if !strings.Contains(out, f) {
			t.Fatalf("falta %s: %s", f, out)
		}
	}
}

func TestDrainCheckStreamPending(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	evID := uuidV4()
	ev := `{"id":"` + evID + `","tenant_id":"` + e.tenant + `","action":"test.drain"}`
	if err := e.rdb.XAdd(ctx, &goredis.XAddArgs{Stream: e.k.Stream, Values: map[string]any{audit.EventField: ev}}).Err(); err != nil {
		t.Fatal(err)
	}
	code, c, out := e.run(t, nil, false)
	if code != exitPending || c.AuditStreamLen != 1 || c.AuditStreamPending != 0 {
		t.Fatalf("1 evento no stream: saída %d, %s", code, out)
	}
	// Entregue ao grupo e sem XACK → também conta como pendente.
	if err := e.rdb.XGroupCreate(ctx, e.k.Stream, e.k.Group, "0").Err(); err != nil {
		t.Fatal(err)
	}
	if err := e.rdb.XReadGroup(ctx, &goredis.XReadGroupArgs{Group: e.k.Group, Consumer: "t", Streams: []string{e.k.Stream, ">"}, Count: 1}).Err(); err != nil {
		t.Fatal(err)
	}
	code, c, out = e.run(t, nil, false)
	if code != exitPending || c.AuditStreamLen != 1 || c.AuditStreamPending != 1 {
		t.Fatalf("entregue sem XACK: saída %d, %s", code, out)
	}
	if strings.Contains(out, evID) || strings.Contains(out, e.tenant) || strings.Contains(out, "test.drain") {
		t.Fatalf("a saída cita o evento: %s", out)
	}
}

func TestDrainCheckOtherKeys(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	if err := e.rdb.XAdd(ctx, &goredis.XAddArgs{Stream: e.k.Dead, Values: map[string]any{"x": "1"}}).Err(); err != nil {
		t.Fatal(err)
	}
	if code, c, out := e.run(t, nil, false); code != exitPending || c.AuditDeadLen != 1 {
		t.Fatalf("fila morta: saída %d, %s", code, out)
	}
	if err := e.rdb.Del(ctx, e.k.Dead).Err(); err != nil {
		t.Fatal(err)
	}
	if err := e.rdb.ZAdd(ctx, e.k.RatePending, goredis.Z{Score: 1, Member: "audit:rl:c:x"}).Err(); err != nil {
		t.Fatal(err)
	}
	if code, c, out := e.run(t, nil, false); code != exitPending || c.RateSummariesPending != 1 {
		t.Fatalf("resumo de 429: saída %d, %s", code, out)
	}
}

func TestDrainCheckAsynqScheduled(t *testing.T) {
	e := newEnv(t)
	q := e.k.Queues[0]
	client := asynq.NewClientFromRedisClient(e.rdb)
	if _, err := client.Enqueue(asynq.NewTask("drtest", nil), asynq.Queue(q), asynq.ProcessIn(time.Hour)); err != nil {
		t.Fatal(err)
	}
	code, c, out := e.run(t, nil, false)
	if code != exitPending || c.AsynqScheduled[q] != 1 || c.AsynqPending[q] != 0 {
		t.Fatalf("tarefa agendada: saída %d, %s", code, out)
	}
}

// Janela de alertas aberta → 3; canal a falhar → 3 e a janela continua pendente; com --flush-alerts o
// resumo sai uma só vez e a corrida seguinte dá 0. A saída nunca cita tenant, ids nem conteúdo.
func TestDrainCheckFlushAlerts(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	producer := &audit.Throttle{Next: &recAlerter{}, Redis: e.rdb, Prefix: e.k.ThrottlePrefix, Limit: 1, Window: time.Minute}
	ids := []string{uuidV4(), uuidV4(), uuidV4()}
	for _, id := range ids {
		if err := producer.Notify(ctx, audit.Alert{Kind: "iban_change", TenantID: e.tenant, EventID: id}); err != nil {
			t.Fatal(err)
		}
	}
	noLeak := func(out string) {
		t.Helper()
		for _, s := range append([]string{e.tenant, "iban_change", "mais 2 alerta"}, ids...) {
			if strings.Contains(out, s) {
				t.Fatalf("a saída cita %q: %s", s, out)
			}
		}
	}
	code, c, out := e.run(t, nil, false)
	if code != exitPending || c.AlertWindowsOpen != 1 || c.AlertSummariesPending != 0 {
		t.Fatalf("janela aberta: saída %d, %s", code, out)
	}
	noLeak(out)

	down := &recAlerter{err: errors.New("canal em baixo")}
	code, c, out = e.run(t, down, true)
	if code != exitPending || c.AlertWindowsOpen+c.AlertSummariesPending != 1 {
		t.Fatalf("canal a falhar: saída %d, %s", code, out)
	}
	noLeak(out)

	sink := &recAlerter{}
	code, c, out = e.run(t, sink, true)
	if code != exitOK || !c.Zero() || sink.count() != 1 {
		t.Fatalf("--flush-alerts: saída %d, %d resumos, %s", code, sink.count(), out)
	}
	noLeak(out)
	if code, _, out = e.run(t, sink, true); code != exitOK || sink.count() != 1 {
		t.Fatalf("corrida seguinte: saída %d, %d resumos, %s", code, sink.count(), out)
	}
	if code, _, _ = e.run(t, nil, false); code != exitOK {
		t.Fatalf("corrida seguinte sem flush: saída %d", code)
	}
}

func freePort(t *testing.T) string {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := l.Addr().(*net.TCPAddr).AddrPort().Port()
	_ = l.Close()
	return strconv.Itoa(int(port))
}

// O próprio binário de teste faz de drain-check (PTM_DRAIN_MAIN=1). Redis ou BD inacessíveis → 1; o
// --flush-alerts só com log:// → 1; nenhuma saída cita os URLs nem as passwords.
func TestDrainCheckCLI(t *testing.T) {
	redisURL, dbURL := os.Getenv("REDIS_URL"), os.Getenv("WORKER_DATABASE_URL")
	if redisURL == "" || dbURL == "" {
		t.Skip("REDIS_URL e WORKER_DATABASE_URL não definidas (teste com Redis e BD reais)")
	}
	port := freePort(t)
	deadRedis := "redis://:redissecret-xyz@127.0.0.1:" + port
	deadDB := "postgres://u:dbsecret-xyz@127.0.0.1:" + port + "/x"
	cases := []struct {
		name string
		env  []string
		want int
		why  string
	}{
		{"Redis parado", []string{"REDIS_URL=" + deadRedis, "WORKER_DATABASE_URL=" + dbURL}, exitError, "sem resposta do Redis"},
		{"BD parada", []string{"REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + deadDB}, exitError, "BD inacessível"},
		{"sem variáveis", nil, exitError, "são obrigatórias"},
		{"flush só com log://", []string{"REDIS_URL=" + deadRedis, "WORKER_DATABASE_URL=" + deadDB, "APP_ENV=test",
			"ALERT_SINK=log://", "ALERT_DEV_LOG_ONLY=1", "PTM_DRAIN_ARGS=--flush-alerts"}, exitError, "Telegram e/ou Discord"},
		{"argumento desconhecido", []string{"REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + dbURL, "PTM_DRAIN_ARGS=--xpto"}, exitError, "xpto"},
		{"ping com Redis parado", []string{"REDIS_URL=" + deadRedis, "WORKER_DATABASE_URL=" + dbURL, "PTM_DRAIN_ARGS=--ping"}, exitError, "sem resposta do Redis"},
		{"ping com BD parada", []string{"REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + deadDB, "PTM_DRAIN_ARGS=--ping"}, exitError, "BD inacessível"},
		{"ping e flush juntos", []string{"REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + dbURL, "PTM_DRAIN_ARGS=--ping --flush-alerts"}, exitError, "exclusivos"},
	}
	secrets := []string{"redissecret-xyz", "dbsecret-xyz", "127.0.0.1", ":" + port, redisURL, dbURL}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cmd := exec.Command(os.Args[0], "-test.run=^$")
			cmd.Env = append([]string{"PTM_DRAIN_MAIN=1"}, c.env...)
			var out bytes.Buffer
			cmd.Stdout, cmd.Stderr = &out, &out
			start := time.Now()
			err := cmd.Run()
			var ee *exec.ExitError
			if !errors.As(err, &ee) || ee.ExitCode() != c.want || !strings.Contains(out.String(), c.why) {
				t.Fatalf("esperada saída %d: %v · %s", c.want, err, out.String())
			}
			if time.Since(start) > 10*time.Second {
				t.Fatal("demorou mais do que o prazo de 5 s")
			}
			for _, s := range secrets {
				if strings.Contains(out.String(), s) {
					t.Fatalf("a saída cita %q: %s", s, out.String())
				}
			}
		})
	}
	// --ping com Redis e BD de dev: 0 e NADA na saída (nem contagens).
	t.Run("ping real", func(t *testing.T) {
		cmd := exec.Command(os.Args[0], "-test.run=^$")
		cmd.Env = []string{"PTM_DRAIN_MAIN=1", "REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + dbURL, "PTM_DRAIN_ARGS=--ping"}
		var out bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &out
		if err := cmd.Run(); err != nil || out.Len() != 0 {
			t.Fatalf("esperada saída 0 e vazia: %v · %q", err, out.String())
		}
	})
	// Chaves reais de dev (só leituras): nunca 1, e a linha não cita os URLs.
	t.Run("chaves reais", func(t *testing.T) {
		cmd := exec.Command(os.Args[0], "-test.run=^$")
		cmd.Env = []string{"PTM_DRAIN_MAIN=1", "REDIS_URL=" + redisURL, "WORKER_DATABASE_URL=" + dbURL}
		var out bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &out
		err := cmd.Run()
		code := 0
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			code = ee.ExitCode()
		} else if err != nil {
			t.Fatal(err)
		}
		if code != exitOK && code != exitPending {
			t.Fatalf("saída %d: %s", code, out.String())
		}
		if strings.Contains(out.String(), redisURL) || strings.Contains(out.String(), dbURL) || !strings.Contains(out.String(), `"outbox_unpublished":`) {
			t.Fatalf("saída: %s", out.String())
		}
	})
}
