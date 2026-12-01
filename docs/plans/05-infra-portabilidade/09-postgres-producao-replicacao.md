# 09 — PostgreSQL de produção: WAL, replicação e donos (épico: 05-infra-portabilidade)

**Agente:** db-architect · **Modelo:** opus · **Depende de:** — · **Paralelo com:** 01, 02, 04, 12 (não toca no compose de dev nem em `migrations/`)

## Objetivo
A configuração de produção do Postgres fica versionada e permite levantar um standby noutro VPS e promovê-lo. Fecha a dívida "BD com dono `postgres` e migrator sem CREATEDB".

## Pode alterar
- `infra/postgres/conf/{prod.conf,pg_hba.prod.conf}`, `infra/compose/postgres.yml`, `infra/postgres/bootstrap/{replication,prod-hardening}.sql`, `infra/scripts/{pg-standby-init.sh,pg-promote.sh}`, `infra/scripts/tests/pg-replication-test.sh` (criar) · `infra/README.md`

## Não tocar
- `infra/postgres/init/**` — só corre com volume novo; mudá-lo obriga a apagar a BD de dev.
- `migrations/**` e `infra/docker-compose.dev.yml` — fila do épico 04 e dos cartões 02/08/10.

## Contexto exato (documento do owner §3 + spec 08 §3.3; não ler specs)
```
prod.conf (além do que o compose de dev já passa: shared_preload_libraries=pgaudit, pgaudit.log=ddl,role, log_parameter=off, log_catalog=off, log_relation=on, jsonlog, log_connections/disconnections):
 wal_level=replica  max_wal_senders=5  max_replication_slots=5  wal_keep_size=1GB  hot_standby=on  archive_mode=on
 archive_command='/bin/true' (o cartão 11 troca-o; archive_mode exige reinício, por isso nasce ligado)
 password_encryption=scram-sha-256  listen_addresses só na rede interna. A porta 5432 nunca é publicada.
pg_hba.prod.conf: aplicações só pela rede `data` do compose, scram; replicação só `hostssl replication ptmarket_replicator <CIDR do túnel WireGuard, por variável>`; nenhuma linha `trust` nem 0.0.0.0/0.
replication.sql (superuser, idempotente, como event-triggers.sql): papel ptmarket_replicator LOGIN REPLICATION, sem mais nada; password por variável do psql vinda do ambiente (nunca no ficheiro nem no histórico).
prod-hardening.sql (superuser, idempotente): ALTER DATABASE ptmarket OWNER TO postgres; ALTER ROLE ptmarket_migrator NOCREATEDB; no fim falha se algum papel com LOGIN, além de postgres e do replicator, tiver SUPERUSER, BYPASSRLS, CREATEROLE, CREATEDB ou REPLICATION.
Imagem: a mesma `infra/postgres/Dockerfile` (postgres:18.1 + pgaudit). Standby: pg_basebackup -R com slot próprio. Promoção: pg_promote().
Em replicação física vêm papéis, selagem da caixa negra, event triggers e histórico Omnibus: nada se reaplica à mão.
As migrations ligam direto ao Postgres como migrator (nunca pelo PgBouncer).
```

## Feito quando
- [ ] Num cluster descartável com `prod-hardening.sql` aplicado, **todas** as migrations + `event-triggers.sql` correm como migrator (se alguma exigir ser dono da BD ou CREATEDB: parar e reportar qual, sem a editar).
- [ ] Teste novo: `pg-replication-test.sh` (dois contentores descartáveis, removidos no fim): uma linha escrita no primário aparece no standby; promoção; escrita no promovido passa; `audit.audit_verify_chain` sem quebras no promovido; replicação com outro papel ou de fora do CIDR é recusada.

## Prova (um comando)
`infra/scripts/tests/pg-replication-test.sh` → esperado: `OK: replica promote chain hba`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Caixa negra e RLS — `migrations/tests/run.sh` (com L2) continua verde (o papel novo não parte a `audit_seal`).
