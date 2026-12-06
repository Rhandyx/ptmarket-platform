#!/usr/bin/env bash
# Prova da replicação física (épico 05/09) com o compose de produção (infra/compose/postgres.yml):
#   compose recusa PTM_PG_REPLICATION_CIDR largo (10.0.0.0/8) → primário (init/ + replication.sql, que recusa
#   password curta + prod-hardening.sql, que recusa LOGIN BYPASSRLS e membros herdados de papéis predefinidos +
#   todas as migrations como migrator + event-triggers.sql) → standby por pg-standby-init.sh (pg_basebackup -R,
#   slot próprio, TLS verify-full) → linha escrita no primário aparece no standby → pg_hba recusa replicação de
#   outro papel, sem TLS ou de fora do CIDR, e aplicações sem TLS → pg-promote.sh recusa sem vedação →
#   pg-fence.sh (o primário antigo recusa arrancar, exit 64) → pg-promote.sh → promovido sem primary_conninfo,
#   escrita passa, audit.audit_verify_chain sem quebras e event triggers presentes → o antigo primário volta como
#   standby do promovido (pg-standby-init.sh apaga o PGDATA vedado).
# Tudo descartável e com prefixo ptm-repl-test-: projetos compose, redes, volumes, imagem e cliente; removidos no
# fim (trap). Não toca no compose de dev. Passwords geradas no momento, nunca no argv (só no ambiente).
# Único desvio do compose de produção, só no primário e só para o sqlx do host: um override (temporário) que torna a
# rede `data` não interna, publica a 5432 em 127.0.0.1 numa porta aleatória e deixa só as redes data e replication.
# Saída esperada: OK: replica promote chain hba
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../.."   # infra/
INFRA=$PWD
ROOT=$(cd .. && pwd)
fail() { echo "ERRO: $*" >&2; exit 1; }
docker info >/dev/null 2>&1 || fail "Docker não está a correr"
SQLX="$(command -v sqlx || true)"
[ -n "$SQLX" ] || SQLX="$HOME/.cargo/bin/sqlx"
[ -x "$SQLX" ] || fail "sqlx-cli não encontrado (PATH ou ~/.cargo/bin/sqlx)"
unset PTM_PG_OLD_PRIMARY_FENCED PTM_PG_WIPE_FENCED PGPASSWORD

ID="ptm-repl-test-$$"
IMAGE="ptm-repl-test-postgres:$$"
SHIPPER_IMAGE="ptm-repl-test-shipper:$$"   # backup-shipper do compose (épico 05/11); o teste não o usa
TMP=$(mktemp -d)
chmod 700 "$TMP"
COMPOSE=(docker compose -f "$INFRA/compose/postgres.yml")
cleanup() {
  set +e
  "${COMPOSE[@]}" --env-file "$TMP/bad.env" -p "$ID-b" down -v --remove-orphans >/dev/null 2>&1
  "${COMPOSE[@]}" --env-file "$TMP/standby.env" -p "$ID-s" down -v --remove-orphans >/dev/null 2>&1
  "${COMPOSE[@]}" -f "$TMP/override.yml" --env-file "$TMP/primary.env" -p "$ID-p" down -v --remove-orphans \
    >/dev/null 2>&1
  docker rm -f "$ID-outsider" >/dev/null 2>&1
  docker volume rm "$ID-s-pgdata" "$ID-p-pgdata" "$ID-b-pgdata" >/dev/null 2>&1
  docker network rm "$ID-repl" >/dev/null 2>&1
  docker image rm "$IMAGE" "$SHIPPER_IMAGE" >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

# Sub-redes /24 livres em 10.2xx.y.0 (nenhuma rede docker existente as usa).
USED=$(docker network inspect $(docker network ls -q) -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null || true)
pick_subnet() {
  local s
  for _ in $(seq 1 200); do
    s="10.$((200 + RANDOM % 50)).$((RANDOM % 256))"
    case " $USED " in *" $s.0/24 "*) continue ;; esac
    USED="$USED $s.0/24"
    echo "$s"
    return 0
  done
  return 1
}
R=$(pick_subnet) || fail "sem sub-rede livre"
PD=$(pick_subnet) || fail "sem sub-rede livre"
SD=$(pick_subnet) || fail "sem sub-rede livre"
BD=$(pick_subnet) || fail "sem sub-rede livre"
# CIDR da replicação: $R.0/27 (.0–.31) cobre os dois nós; o "intruso" (.40) fica de fora.
P_REPL_IP=$R.10
S_REPL_IP=$R.20
OUT_IP=$R.40
P_DATA_IP=$PD.10
S_DATA_IP=$SD.10

echo "== imagem (infra/postgres/Dockerfile)"
docker build -q -t "$IMAGE" "$INFRA/postgres" >/dev/null
docker build -q -t "$SHIPPER_IMAGE" "$INFRA/backup/shipper" >/dev/null
# Interna: assim a `data` (não interna no override) é a única rede com gateway e a porta publicada vai sempre para o
# IP da `data` (com duas redes com gateway o Docker Desktop escolhe uma ao acaso).
docker network create --internal --subnet "$R.0/24" "$ID-repl" >/dev/null

# TLS descartável: uma CA e um certificado de servidor com os IPs dos dois nós (replicação e `data`; verify-full).
mkdir -p "$TMP/tls"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$ID-ca" \
  -keyout "$TMP/tls/ca.key" -out "$TMP/tls/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$ID-pg" \
  -keyout "$TMP/tls/server.key" -out "$TMP/tls/server.csr" 2>/dev/null
printf 'subjectAltName=IP:%s,IP:%s,IP:%s,IP:%s\n' "$P_REPL_IP" "$S_REPL_IP" "$P_DATA_IP" "$S_DATA_IP" \
  > "$TMP/tls/ext.cnf"
openssl x509 -req -in "$TMP/tls/server.csr" -CA "$TMP/tls/ca.crt" -CAkey "$TMP/tls/ca.key" -CAcreateserial \
  -days 1 -extfile "$TMP/tls/ext.cnf" -out "$TMP/tls/server.crt" 2>/dev/null
rm -f "$TMP/tls/ca.key" "$TMP/tls/server.csr" "$TMP/tls/ext.cnf" "$TMP/tls/ca.srl"
# Pasta 0700 (mktemp); a chave fica legível dentro dela para o root do contentor a copiar no Docker Desktop.
chmod 644 "$TMP/tls/"*

pw() { openssl rand -hex 24; }
MIG_PASS=$(pw)
REPL_PASS=$(pw)
common_env() {
  cat <<EOF
PTM_PG_IMAGE=$IMAGE
PTM_BACKUP_SHIPPER_IMAGE=$SHIPPER_IMAGE
PTM_PG_REPLICATION_NETWORK=$ID-repl
PTM_PG_REPLICATION_CIDR=$R.0/27
PTM_PG_TLS_DIR=$TMP/tls
EOF
}
# Só o primário leva as passwords do init; o standby não (M3).
{ common_env; cat <<EOF
POSTGRES_PASSWORD=$(pw)
PTM_MIGRATOR_PASSWORD=$MIG_PASS
PTM_APP_PASSWORD=$(pw)
PTM_WORKER_PASSWORD=$(pw)
PTM_PG_DATA_NETWORK=$ID-p-data
PTM_PG_DATA_SUBNET=$PD.0/24
PTM_PG_DATA_IP=$P_DATA_IP
PTM_PG_REPLICATION_IP=$P_REPL_IP
PTM_PG_VOLUME=$ID-p-pgdata
EOF
} > "$TMP/primary.env"
{ common_env; cat <<EOF
PTM_PG_DATA_NETWORK=$ID-s-data
PTM_PG_DATA_SUBNET=$SD.0/24
PTM_PG_DATA_IP=$S_DATA_IP
PTM_PG_REPLICATION_IP=$S_REPL_IP
PTM_PG_VOLUME=$ID-s-pgdata
EOF
} > "$TMP/standby.env"
{ common_env | sed -e 's|^PTM_PG_REPLICATION_CIDR=.*|PTM_PG_REPLICATION_CIDR=10.0.0.0/8|'; cat <<EOF
PTM_PG_DATA_NETWORK=$ID-b-data
PTM_PG_DATA_SUBNET=$BD.0/24
PTM_PG_DATA_IP=$BD.10
PTM_PG_REPLICATION_IP=$R.50
PTM_PG_VOLUME=$ID-b-pgdata
POSTGRES_PASSWORD=$(pw)
EOF
} > "$TMP/bad.env"
cat > "$TMP/override.yml" <<'EOF'
services:
  postgres:
    ports:
      - "127.0.0.1::5432"
    # Só data + replication (o Postgres já não está na storagebox, que é só do backup-shipper): com uma 3.ª rede o
    # Docker Desktop podia encaminhar a porta publicada para um IP onde o Postgres não escuta.
    networks: !override
      data:
        ipv4_address: ${PTM_PG_DATA_IP}
        gw_priority: 100
      replication:
        ipv4_address: ${PTM_PG_REPLICATION_IP}
networks:
  data:
    internal: false
EOF
PRIMARY=("${COMPOSE[@]}" -f "$TMP/override.yml" --env-file "$TMP/primary.env" -p "$ID-p")
STANDBY=("${COMPOSE[@]}" --env-file "$TMP/standby.env" -p "$ID-s")

# Espera pelo servidor final (o do init só escuta no socket): TCP no IP da rede `data`.
wait_pg() { # contentor ip
  for _ in $(seq 1 90); do
    if docker exec "$1" pg_isready -q -h "$2" -d ptmarket 2>/dev/null; then return 0; fi
    sleep 1
  done
  docker logs "$1" >&2 || true
  fail "Postgres em $1 não ficou pronto"
}
su_sql() { docker exec -u postgres "$1" psql -X -q -At -v ON_ERROR_STOP=1 -d ptmarket -c "$2"; }
mig_sql() { # contentor ip sql — TLS verify-full contra o ca.crt (pg_hba: hostssl na rede `data`)
  PGPASSWORD="$MIG_PASS" docker exec -e PGPASSWORD "$1" psql -X -q -At -v ON_ERROR_STOP=1 \
    "host=$2 dbname=ptmarket user=ptmarket_migrator sslmode=verify-full sslrootcert=/run/ptm-pg/ca.crt" -c "$3"
}
expect_hba_reject() { # descrição saída
  grep -q 'no pg_hba.conf entry' <<<"$2" || fail "$1: devia ser recusado por pg_hba (saída: $2)"
}

echo "== compose recusa 1.º arranque do primário sem passwords e PTM_PG_REPLICATION_CIDR=10.0.0.0/8"
expect_compose_64() { # mensagem
  local rc=0 out
  out=$("${COMPOSE[@]}" --env-file "$TMP/bad.env" -p "$ID-b" run --rm --no-deps postgres 2>&1) || rc=$?
  [ "$rc" = 64 ] && grep -q "$1" <<<"$out" || fail "o compose devia sair com 64 e '$1' (rc=$rc: $out)"
}
expect_compose_64 'PTM_MIGRATOR_PASSWORD vazia'   # bad.env sem passwords (só POSTGRES_PASSWORD) e volume vazio
{ printf 'PTM_MIGRATOR_PASSWORD=%s\nPTM_APP_PASSWORD=%s\nPTM_WORKER_PASSWORD=%s\n' "$(pw)" "$(pw)" "$(pw)"; } \
  >> "$TMP/bad.env"
expect_compose_64 'PTM_PG_REPLICATION_CIDR inválido'
"${COMPOSE[@]}" --env-file "$TMP/bad.env" -p "$ID-b" down -v >/dev/null 2>&1

echo "== primário (compose de produção, sem privilégios extra)"
"${PRIMARY[@]}" up -d --no-build >/dev/null 2>&1 || { "${PRIMARY[@]}" logs >&2; fail "primário não subiu"; }
P=$("${PRIMARY[@]}" ps -q postgres)
wait_pg "$P" "$P_DATA_IP"
[ "$(docker container inspect -f '{{json .HostConfig.CapDrop}} {{json .HostConfig.SecurityOpt}}' "$P")" \
  = '["ALL"] ["no-new-privileges:true"]' ] || fail "cap_drop/no-new-privileges em falta"
hba=$(docker exec "$P" cat /run/ptm-pg/pg_hba.conf | sed -e 's/#.*//')
if grep -Eiq '(^|[[:space:]])trust([[:space:]]|$)|0\.0\.0\.0/0|::/0' <<<"$hba"; then fail "pg_hba com trust ou 0.0.0.0/0"; fi
grep -Eq '^host[[:space:]]' <<<"$hba" && fail "pg_hba com linhas host sem TLS"
[ "$(su_sql "$P" 'SHOW wal_level')" = replica ] || fail "wal_level"
[ "$(su_sql "$P" 'SHOW archive_mode')" = on ] || fail "archive_mode"
[ "$(su_sql "$P" 'SHOW max_slot_wal_keep_size')" = 8GB ] || fail "max_slot_wal_keep_size"
[ "$(su_sql "$P" 'SHOW log_filename')" = 'postgresql-%Y%m%d-%H%M%S.log' ] || fail "log_filename"
[ "$(su_sql "$P" 'SHOW ssl')" = on ] || fail "ssl"

echo "== replication.sql: recusa password curta; depois 2x (idempotente)"
repl_sql() {
  docker exec -i -u postgres -e PTM_PG_REPLICATOR_PASSWORD "$P" \
    psql -X -q -v ON_ERROR_STOP=1 -d postgres -f - < "$INFRA/postgres/bootstrap/replication.sql" 2>&1
}
if out=$(PTM_PG_REPLICATOR_PASSWORD=curta repl_sql); then fail "replication.sql devia recusar password curta"; fi
grep -q 'menos de 32' <<<"$out" || fail "replication.sql: recusa da password curta sem a mensagem certa: $out"
[ "$(su_sql "$P" "SELECT to_regrole('ptmarket_replicator') IS NULL")" = t ] \
  || fail "replication.sql criou o papel com password curta"
for _ in 1 2; do
  out=$(PTM_PG_REPLICATOR_PASSWORD="$REPL_PASS" repl_sql) || fail "replication.sql falhou: $out"
done
if REPL_PASS="$REPL_PASS" docker exec -e REPL_PASS "$P" sh -c 'grep -rlF -- "$REPL_PASS" "$PGDATA/log"' \
     >/dev/null 2>&1; then
  fail "a password do replicator aparece nos logs do servidor"
fi

echo "== prod-hardening.sql: recusa LOGIN BYPASSRLS e membro herdado de pg_execute_server_program; depois passa (2x)"
harden() {
  docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
    < "$INFRA/postgres/bootstrap/prod-hardening.sql" 2>&1
}
state() {
  su_sql "$P" "SELECT pg_get_userbyid(d.datdba) || ',' || r.rolcreatedb || ',' || r.rolcreaterole
               FROM pg_database d, pg_roles r WHERE d.datname = 'ptmarket' AND r.rolname = 'ptmarket_migrator'"
}
[ "$(state)" = "ptmarket_migrator,true,true" ] || fail "estado inicial inesperado do init: $(state)"
su_sql "$P" "CREATE ROLE ptm_repl_test_bad LOGIN BYPASSRLS PASSWORD NULL;
             CREATE ROLE ptm_repl_test_mid NOLOGIN; GRANT pg_execute_server_program TO ptm_repl_test_mid;
             CREATE ROLE ptm_repl_test_bad2 LOGIN PASSWORD NULL; GRANT ptm_repl_test_mid TO ptm_repl_test_bad2" \
  >/dev/null
if out=$(harden); then fail "prod-hardening.sql devia falhar (LOGIN BYPASSRLS; membro de pg_execute_server_program)"; fi
grep -q 'ptm_repl_test_bad(BYPASSRLS)' <<<"$out" || fail "prod-hardening.sql não nomeou o papel BYPASSRLS: $out"
grep -q 'ptm_repl_test_bad2(pg_execute_server_program)' <<<"$out" \
  || fail "prod-hardening.sql não apanhou o membro herdado de pg_execute_server_program: $out"
[ "$(state)" = "ptmarket_migrator,true,true" ] || fail "prod-hardening.sql falhado deixou alterações: $(state)"
su_sql "$P" "DROP ROLE ptm_repl_test_bad; DROP ROLE ptm_repl_test_bad2; DROP ROLE ptm_repl_test_mid" >/dev/null
for _ in 1 2; do
  out=$(harden) || fail "prod-hardening.sql falhou: $out"
done
[ "$(state)" = "postgres,false,true" ] || fail "depois do prod-hardening.sql: $(state) (esperado postgres,false,true)"
[ "$(su_sql "$P" "SELECT string_agg(e.extname || '@' || n.nspname, ',' ORDER BY e.extname) FROM pg_extension e
                  JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname IN ('btree_gist', 'unaccent')")" \
  = "btree_gist@public,unaccent@public" ] || fail "extensões btree_gist/unaccent em falta em public"

echo "== migrations (migrator, ligação direta com TLS, com o hardening) + event-triggers.sql (superuser)"
PORT=$(docker port "$P" 5432/tcp | head -n1 | sed 's/.*://')
PGPASSWORD="$MIG_PASS" "$SQLX" migrate run --source "$ROOT/migrations" \
  --database-url "postgres://ptmarket_migrator@127.0.0.1:${PORT}/ptmarket?sslmode=require" >/dev/null
n_files=$(find "$ROOT/migrations" -maxdepth 1 -name '[0-9]*_*.sql' | wc -l | tr -d ' ')
[ "$(su_sql "$P" 'SELECT count(*) FROM _sqlx_migrations WHERE success')" = "$n_files" ] \
  || fail "nem todas as $n_files migrations ficaram aplicadas"
[ "$(state)" = "postgres,false,true" ] || fail "as migrations mudaram o dono da BD ou o CREATEDB: $(state)"
docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
  < "$INFRA/postgres/bootstrap/event-triggers.sql" >/dev/null
mig_sql "$P" "$P_DATA_IP" "INSERT INTO tenants (slug, custom_domain, name) VALUES ('repl-a', 'repl-a.test', 'Repl A')" \
  >/dev/null

echo "== standby (pg-standby-init.sh + o mesmo compose, sem passwords do init)"
standby_init() { # volume ip_origem host_primário slot
  PTM_PG_IMAGE="$IMAGE" PTM_PG_VOLUME="$1" PTM_PG_REPLICATION_IP="$2" PTM_PG_PRIMARY_HOST="$3" PTM_PG_SLOT="$4" \
    PTM_PG_REPLICATOR_PASSWORD="$REPL_PASS" PTM_PG_REPLICATION_NETWORK="$ID-repl" PTM_PG_TLS_DIR="$TMP/tls" \
    "$INFRA/scripts/pg-standby-init.sh"
}
standby_init "$ID-s-pgdata" "$S_REPL_IP" "$P_REPL_IP" standby_test >/dev/null
"${STANDBY[@]}" up -d --no-build >/dev/null 2>&1 || { "${STANDBY[@]}" logs >&2; fail "standby não subiu"; }
S=$("${STANDBY[@]}" ps -q postgres)
wait_pg "$S" "$S_DATA_IP"
[ "$(su_sql "$S" 'SELECT pg_is_in_recovery()')" = t ] || fail "o standby não está em recuperação"

mig_sql "$P" "$P_DATA_IP" "INSERT INTO tenants (slug, custom_domain, name) VALUES ('repl-b', 'repl-b.test', 'Repl B')" \
  >/dev/null
seen=0
for _ in $(seq 1 30); do
  if [ "$(su_sql "$S" "SELECT count(*) FROM tenants WHERE slug IN ('repl-a', 'repl-b')")" = 2 ]; then seen=1; break; fi
  sleep 1
done
[ "$seen" -eq 1 ] || fail "a linha escrita no primário não apareceu no standby"
[ "$(su_sql "$P" "SELECT count(*) FROM pg_stat_replication r JOIN pg_replication_slots s ON s.active_pid = r.pid
      WHERE s.slot_name = 'standby_test'")" = 1 ] || fail "standby sem slot ativo"
[ "$(su_sql "$P" "SELECT bool_and(ssl) FROM pg_stat_ssl x JOIN pg_stat_replication r ON r.pid = x.pid")" = t ] \
  || fail "replicação sem TLS"

echo "== pg_hba: recusas (replicação: outro papel, sem TLS, fora do CIDR; aplicação sem TLS)"
out=$(PGPASSWORD="$MIG_PASS" docker exec -e PGPASSWORD "$S" psql -X -At \
  "host=$P_REPL_IP user=ptmarket_migrator replication=true sslmode=require" -c 'IDENTIFY_SYSTEM' 2>&1 || true)
expect_hba_reject "migrator em replicação a partir do CIDR" "$out"
out=$(PGPASSWORD="$REPL_PASS" docker exec -e PGPASSWORD "$S" psql -X -At \
  "host=$P_REPL_IP user=ptmarket_replicator replication=true sslmode=disable" -c 'IDENTIFY_SYSTEM' 2>&1 || true)
expect_hba_reject "replicator sem TLS" "$out"
out=$(PGPASSWORD="$REPL_PASS" docker exec -e PGPASSWORD "$S" psql -X -At \
  "host=$P_REPL_IP dbname=ptmarket user=ptmarket_replicator sslmode=require" -c 'SELECT 1' 2>&1 || true)
expect_hba_reject "replicator numa ligação normal" "$out"
out=$(PGPASSWORD="$REPL_PASS" docker run --rm --name "$ID-outsider" --network "$ID-repl" --ip "$OUT_IP" \
  -e PGPASSWORD --entrypoint psql "$IMAGE" -X -At \
  "host=$P_REPL_IP user=ptmarket_replicator replication=true sslmode=require" -c 'IDENTIFY_SYSTEM' 2>&1 || true)
expect_hba_reject "replicator de fora do CIDR" "$out"
out=$(PGPASSWORD="$MIG_PASS" docker exec -e PGPASSWORD "$P" psql -X -At \
  "host=$P_DATA_IP dbname=ptmarket user=ptmarket_migrator sslmode=disable" -c 'SELECT 1' 2>&1 || true)
expect_hba_reject "aplicação sem TLS na rede data" "$out"
# Controlo positivo: o mesmo pedido a partir do CIDR, com TLS, passa.
PGPASSWORD="$REPL_PASS" docker exec -e PGPASSWORD "$S" psql -X -At \
  "host=$P_REPL_IP user=ptmarket_replicator replication=true sslmode=verify-full sslrootcert=/run/ptm-pg/ca.crt" \
  -c 'IDENTIFY_SYSTEM' >/dev/null || fail "o replicator a partir do CIDR com TLS devia passar"
HBA_OK=1

echo "== pg-promote.sh recusa sem vedação; pg-fence.sh; o primário antigo recusa arrancar (exit 64)"
if out=$(PTM_PG_CONTAINER="$S" "$INFRA/scripts/pg-promote.sh" 2>&1); then
  fail "pg-promote.sh devia recusar sem PTM_PG_OLD_PRIMARY_FENCED=yes"
fi
grep -q 'pg-fence.sh' <<<"$out" || fail "pg-promote.sh recusou sem apontar o pg-fence.sh: $out"
[ "$(su_sql "$S" 'SELECT pg_is_in_recovery()')" = t ] || fail "o standby foi promovido sem vedação"
PTM_PG_CONTAINER="$P" "$INFRA/scripts/pg-fence.sh" | grep -q '"event":"pg_fence"' || fail "pg-fence.sh falhou"
"${PRIMARY[@]}" up -d --no-build >/dev/null 2>&1 || true
P=$("${PRIMARY[@]}" ps -aq postgres)
fenced=0
for _ in $(seq 1 20); do
  if [ "$(docker container inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$P")" = "false 64" ] \
     && docker logs "$P" 2>&1 | grep -q 'PGDATA vedado (PTM_FENCED)'; then
    fenced=1; break
  fi
  sleep 1
done
[ "$fenced" -eq 1 ] || fail "o primário vedado arrancou ou não saiu com 64 ($(docker container inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$P"))"

echo "== pg-promote.sh (vedado) + promovido sem primary_conninfo"
out=$(PTM_PG_OLD_PRIMARY_FENCED=yes PTM_PG_CONTAINER="$S" "$INFRA/scripts/pg-promote.sh")
grep -Eq '^\{"ts":"[0-9T:-]+Z","event":"pg_promote","container":"[0-9a-f]+","lsn":"[0-9A-F]+/[0-9A-F]+","timeline":"[0-9A-F]{8}"\}$' \
  <<<"$out" || fail "pg-promote.sh sem a linha de log estruturada: $out"
[ "$(su_sql "$S" "SELECT current_setting('primary_conninfo') || '|' || current_setting('primary_slot_name')")" = "|" ] \
  || fail "o promovido ainda tem primary_conninfo/primary_slot_name"
[ "$(docker exec "$S" sh -c 'grep -c "^primary_" "$PGDATA/postgresql.auto.conf" || true')" = 0 ] \
  || fail "postgresql.auto.conf do promovido ainda tem primary_*"
mig_sql "$S" "$S_DATA_IP" "INSERT INTO tenants (slug, custom_domain, name) VALUES ('repl-c', 'repl-c.test', 'Repl C')" \
  >/dev/null || fail "escrita no promovido falhou"
[ "$(su_sql "$S" "SELECT count(*) FROM tenants WHERE slug IN ('repl-a', 'repl-b', 'repl-c')")" = 3 ] \
  || fail "o promovido não tem as 3 linhas"

echo "== caixa negra no promovido"
[ "$(su_sql "$S" "SELECT count(*) FROM audit.audit_events WHERE created_at > now() - interval '1 hour'")" -ge 3 ] \
  || fail "sem eventos de auditoria no promovido"
breaks=$(su_sql "$S" "SELECT count(*) FROM (SELECT DISTINCT chain_key, retention_class::text AS c
                                            FROM audit.audit_events) k,
                      LATERAL audit.audit_verify_chain(k.chain_key, k.c, now() - interval '1 day',
                                                       now() + interval '1 day')")
[ "$breaks" = 0 ] || fail "audit_verify_chain: $breaks quebras no promovido"
[ "$(su_sql "$S" "SELECT count(*) FROM pg_event_trigger WHERE evtname IN ('audit_ddl_end', 'audit_ddl_drop')
                  AND evtenabled = 'A'")" = 2 ] || fail "event triggers da L2 em falta no promovido"

echo "== o primário antigo volta como standby do promovido (pg-standby-init.sh apaga o PGDATA vedado)"
if out=$(PTM_PG_WIPE_FENCED=yes standby_init "$ID-p-pgdata" "$P_REPL_IP" "$S_REPL_IP" old_primary 2>&1); then
  fail "pg-standby-init.sh devia recusar com o contentor antigo (parado) ainda associado ao volume"
fi
grep -q 'docker rm' <<<"$out" || fail "pg-standby-init.sh recusou sem mandar fazer docker rm: $out"
docker rm -f "$P" >/dev/null
if out=$(standby_init "$ID-p-pgdata" "$P_REPL_IP" "$S_REPL_IP" old_primary 2>&1); then
  fail "pg-standby-init.sh devia recusar apagar o PGDATA vedado sem PTM_PG_WIPE_FENCED=yes"
fi
grep -q 'PTM_PG_WIPE_FENCED=yes' <<<"$out" || fail "pg-standby-init.sh recusou sem pedir PTM_PG_WIPE_FENCED: $out"
PTM_PG_WIPE_FENCED=yes standby_init "$ID-p-pgdata" "$P_REPL_IP" "$S_REPL_IP" old_primary >/dev/null 2>&1 \
  || fail "pg-standby-init.sh não reinicializou o primário antigo vedado"
"${PRIMARY[@]}" up -d --no-build >/dev/null 2>&1 || { "${PRIMARY[@]}" logs >&2; fail "o antigo primário não subiu"; }
P=$("${PRIMARY[@]}" ps -q postgres)
wait_pg "$P" "$P_DATA_IP"
[ "$(su_sql "$P" 'SELECT pg_is_in_recovery()')" = t ] || fail "o antigo primário não voltou como standby"
seen=0
for _ in $(seq 1 30); do
  if [ "$(su_sql "$P" "SELECT count(*) FROM tenants WHERE slug = 'repl-c'")" = 1 ]; then seen=1; break; fi
  sleep 1
done
[ "$seen" -eq 1 ] || fail "o antigo primário (agora standby) não recebeu a escrita do promovido"

[ "${HBA_OK:-0}" = 1 ] || fail "hba"
echo "OK: replica promote chain hba"
