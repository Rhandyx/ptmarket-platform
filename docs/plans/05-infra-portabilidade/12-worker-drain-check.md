# 12 — Worker: `drain-check`, a prova de que o Redis pode ficar para trás (épico: 05-infra-portabilidade)

**Agente:** go-integrations · **Modelo:** opus · **Depende de:** — · **Paralelo com:** todos (só `workers-go/`)

## Objetivo
Um comando diz, com números, se ainda há no Redis algo que não pode perder-se. Com tudo a zero, o VPS novo arranca com um Redis vazio e nada da caixa negra nem das filas fica pelo caminho.

## Pode alterar
- `workers-go/cmd/drain-check/{main.go,main_test.go}` (criar) · `workers-go/internal/audit/alert.go` (editar: só um método novo de fecho antecipado) + `alert_test.go`

## Não tocar
- `backend-rust/**` — só leitura, para copiar os nomes das chaves (`src/http/audit_layer.rs`).
- Contrato do stream `audit:stream`, WORM e canais de alerta — o worker em serviço não muda de comportamento.

## Contexto exato (inventário do arquiteto; não ler specs)
```
O que vive HOJE no Redis:
 Descartável (perder = repetir ou recomeçar a contar): travões e contadores de login/2FA, cache de Hosts, dedupe `audit:alert:sent:*` e `sess:idle:<id>` (as sessões estão no Postgres; sem a chave, uma sessão mais velha que o prazo de inatividade fica anónima: staff 30 min, plataforma 15 min; os clientes não são afetados).
 NÃO descartável enquanto não estiver a zero:
  1. `audit:stream` — leituras autenticadas à espera do worker (caixa negra, spec 13). Sem MAXLEN.
  2. Contagens de 429/recusas com resumo por publicar (chaves em backend-rust/src/http/audit_layer.rs).
  3. Filas Asynq `events` e a das raízes diárias — o outbox já marcou o evento como publicado.
  4. Agrupamento de alertas `audit:alert:{throttle}:*` — janelas abertas e zset `pending` (resumos por enviar).
drain-check (lê REDIS_URL e WORKER_DATABASE_URL do ambiente, como o worker; `context` com timeout de 5 s):
 - imprime UMA linha JSON só com contagens: audit_stream_len, audit_stream_pending, audit_dead_len, rate_summaries_pending, asynq_{pending,active,scheduled,retry,archived} por fila, alert_windows_open, alert_summaries_pending, outbox_unpublished (linhas de outbox_events por publicar, na BD).
 - sai com 0 se tudo for 0; com 3 se houver pendentes; com 1 em erro (Redis ou BD inacessíveis nunca dão 0).
 - `--flush-alerts`: fecha já as janelas de agrupamento abertas e envia os resumos (mesma regra de claim e de falha do Flush atual: falhou → fica pendente e sai com 3). É a única escrita permitida.
 - nunca imprime o URL do Redis/BD, ids de eventos, tenants nem conteúdo de alertas.
```

## Feito quando
- [ ] O binário compila em `./cmd/drain-check` e segue as regras acima.
- [ ] Teste novo (Redis e BD de dev, prefixos de teste): vazio → 0; 1 evento no stream → 3 com `audit_stream_len: 1`; tarefa Asynq agendada → 3; janela de alertas aberta → 3 e, com `--flush-alerts`, o resumo sai uma só vez e a corrida seguinte dá 0; canal de alerta a falhar → 3 e a janela continua pendente; Redis parado → 1; a saída não contém o URL nem ids.

## Prova (um comando)
`cd workers-go && WORKER_DATABASE_URL=postgres://ptmarket_worker:dev_worker@127.0.0.1:5432/ptmarket REDIS_URL=redis://127.0.0.1:6379 go test -race ./cmd/drain-check/... ./internal/audit/...` → esperado: verde.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Agrupamento de alertas (02/09b, 09c) — `go test -race ./internal/audit/ -run 'Throttle|Fanout'`; no fim, `go test -race ./...`.
