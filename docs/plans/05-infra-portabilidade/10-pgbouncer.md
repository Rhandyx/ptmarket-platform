# 10 — PgBouncer com PAUSE/RESUME sem furar a RLS (épico: 05-infra-portabilidade)

**Agente:** db-architect · **Modelo:** opus · **Depende de:** 09, 02 (vez no compose de dev) · **Paralelo com:** Rust, 11, 12

## Objetivo
API e worker ligam à BD por um PgBouncer que permite suspender as ligações no cutover (`PAUSE` → trocar o primário → `RESUME`) sem erros para o cliente e sem misturar o contexto de tenant entre pedidos.

## Pode alterar
- `infra/pgbouncer/pgbouncer.ini`, `infra/compose/pgbouncer.yml`, `infra/scripts/{pgbouncer-pause.sh,pgbouncer-resume.sh}`, `infra/scripts/tests/pgbouncer-test.sh` (criar) · `infra/README.md` · `infra/docker-compose.dev.yml` (editar: só o serviço `pgbouncer`, `profiles: ["bouncer"]`, 127.0.0.1:6432)

## Não tocar
- `backend-rust/**`, `workers-go/**` — só leitura. Se o inventário encontrar estado de sessão, **parar e reportar** (cartão novo).
- `migrations/**`, `infra/postgres/init/**`.

## Contexto exato (documento do owner §3; não ler specs)
```
pool_mode=transaction (em modo session o PAUSE espera que os clientes desliguem: não serve um pool persistente).
max_prepared_statements > 0 (sqlx e pgx usam prepared statements com nome; confirmar versão mínima e sintaxe na documentação atual, Context7). server_reset_query vazio. Imagem com tag exata + digest.
Autenticação scram por papel: cada cliente entra com o SEU papel (ptmarket_app, ptmarket_worker) e a ligação ao servidor usa o mesmo papel (nunca um utilizador único): a caixa negra grava `session_user` em audit_events.db_user e o verify assinala outro login.
Lista de utilizadores gerada no deploy a partir do ambiente; nunca no git. Consola de admin só local.
NÃO passam pelo PgBouncer: migrator (migrations, sqlx::test, CLI ptmarket-admin), replicação e backups.
Risco n.º 1 (RLS): em modo transaction, qualquer estado de SESSÃO passa para o cliente seguinte. O contexto (app.current_tenant_id, app.actor_*, app.store_id, …) tem de ser sempre local à transação.
Conhecido e correto: backend-rust/src/tenancy/db.rs (set_config(…, true)); `SET LOCAL statement_timeout` em tenancy/portal*.rs; workers-go/internal/audit/{store,actor}.go (set_config(…, true)).
Inventário (só leitura) em backend-rust/src e workers-go: SET sem LOCAL, set_config(…, false), advisory locks de sessão, LISTEN/NOTIFY, tabelas temporárias, cursores WITH HOLD, queries fora de transação que dependam de um SET.
PAUSE retém os pedidos (não os recusa); o limite é o timeout do cliente. Pausa até 30 s no cutover: aceite pelo owner (01/12).
```

## Feito quando
- [ ] Inventário no relatório (ficheiro:linha e veredicto de cada ocorrência); zero estado de sessão, ou o cartão pára.
- [ ] Teste novo `pgbouncer-test.sh`: (a) 200 ciclos de dois clientes — A define `app.current_tenant_id` numa transação; B, a seguir, lê `current_setting(…, true)` vazio e não vê linhas do tenant de A; (b) evento gravado pela app através do PgBouncer fica com `db_user = ptmarket_app`; (c) com escritas em ciclo, `PAUSE` 5 s + `RESUME` → 0 erros; (d) `PAUSE`, trocar o host do primário, `RELOAD`, `RESUME` → as escritas chegam ao novo; (e) login como `postgres` ou `ptmarket_migrator` é recusado.

## Prova (um comando)
`infra/scripts/tests/pgbouncer-test.sh` → esperado: `OK: isolamento db_user pause troca login`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- RLS e anti-IDOR pelo PgBouncer — `cargo test -p ptmarket-api rbac` e `catalog_http` com as URLs da API de teste em 6432 (os `sqlx::test` continuam diretos); worker — `go test -race ./...` com `WORKER_DATABASE_URL` por 6432.
