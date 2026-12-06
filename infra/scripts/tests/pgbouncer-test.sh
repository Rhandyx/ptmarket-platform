#!/usr/bin/env bash
# Prova do PgBouncer (épico 05/10) com os composes de produção (infra/compose/postgres.yml + pgbouncer.yml):
#   primário (init/ + prod-hardening + migrations + event triggers) e standby (pg-standby-init.sh), tabela de
#   prova com RLS por app.current_tenant_id (a L2 põe-lhe o trigger da caixa negra sozinha); PgBouncer com TLS
#   verify-full para o Postgres e TLS obrigatório dos clientes (cliente com verify-full).
#   compose recusa PTM_PGB_PRIMARY_HOST com espaço (injeção na linha da base)
#   (a) isolamento: rede de segurança (server_reset_query_always): o estado de SESSÃO de A (SET sem LOCAL,
#       SET ROLE, statement_timeout, advisory lock, LISTEN; tabelas temporárias nem se criam: o hardening tira o TEMP) já NÃO passa ao cliente seguinte na
#       mesma ligação de servidor, e um statement nomeado continua válido entre transações (sem repreparação);
#       depois 200 ciclos A/B na MESMA ligação de servidor (mesmo pid, tempo medido): A define o tenant numa
#       transação e vê as suas linhas; B a seguir lê o GUC vazio e 0 linhas
#   (b) db_user: evento gravado pela app através do PgBouncer tem db_user = ptmarket_app (e o worker o seu);
#       ligações PgBouncer → Postgres com TLS
#   (c) pause (+ watchdog: um PAUSE sem RESUME retoma sozinho no prazo PTM_PGB_PAUSE_MAX): escritas em ciclo (ligação nova por escrita + ligação persistente), PAUSE 5 s + RESUME → 0 erros,
#       pedidos retidos (não recusados) e todas as linhas gravadas
#   (d) troca: PAUSE → pg-fence.sh → pg-promote.sh → pgbouncer-resume.sh com o host novo (RELOAD) → as escritas
#       seguem para o novo primário, 0 erros, nenhuma perdida
#   (e) login: postgres, ptmarket_migrator, cliente sem TLS e login TCP na consola de admin recusados
# Tudo descartável com prefixo ptm-pgb-test-: projetos compose, redes, volumes, imagem e cliente; removidos no fim
# (trap). Não toca no compose de dev. Passwords geradas no momento, só no ambiente (nunca no argv).
# Único desvio do compose de produção: o override do primário do pg-replication-test.sh (rede `data` não interna e
# 5432 em 127.0.0.1, só para o sqlx do host).
# Saída esperada: OK: isolamento db_user pause troca login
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
unset PTM_PG_OLD_PRIMARY_FENCED PTM_PG_WIPE_FENCED PGPASSWORD PTM_PGB_PRIMARY_HOST

ID="ptm-pgb-test-$$"
IMAGE="ptm-pgb-test-postgres:$$"
PGB_IMAGE=$(sed -n 's/^ *image: *\(ghcr.io\/cloudnative-pg\/pgbouncer[^ ]*\).*/\1/p' "$INFRA/compose/pgbouncer.yml")
[ -n "$PGB_IMAGE" ] || fail "imagem do PgBouncer não encontrada em compose/pgbouncer.yml"
TMP=$(mktemp -d)
chmod 700 "$TMP"
PGC=(docker compose -f "$INFRA/compose/postgres.yml")
BC=(docker compose -f "$INFRA/compose/pgbouncer.yml")
cleanup() {
  set +e
  docker rm -f "$ID-client" >/dev/null 2>&1
  "${BC[@]}" --env-file "$TMP/bad-pgb.env" -p "$ID-g" down --remove-orphans >/dev/null 2>&1
  "${BC[@]}" --env-file "$TMP/pgb.env" -p "$ID-b" down --remove-orphans >/dev/null 2>&1
  "${PGC[@]}" --env-file "$TMP/standby.env" -p "$ID-s" down -v --remove-orphans >/dev/null 2>&1
  "${PGC[@]}" -f "$TMP/override.yml" --env-file "$TMP/primary.env" -p "$ID-p" down -v --remove-orphans \
    >/dev/null 2>&1
  docker volume rm "$ID-s-pgdata" "$ID-p-pgdata" >/dev/null 2>&1
  docker network rm "$ID-repl" "$ID-s-data" "$ID-p-data" >/dev/null 2>&1
  docker image rm "$IMAGE" >/dev/null 2>&1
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
P_REPL_IP=$R.10
S_REPL_IP=$R.20
P_DATA_IP=$PD.10
S_DATA_IP=$SD.10
PGB_IP=$PD.20
PGB_S_IP=$SD.20

echo "== imagens"
docker build -q -t "$IMAGE" "$INFRA/postgres" >/dev/null
docker pull -q "$PGB_IMAGE" >/dev/null
# --internal: senão o Postgres recusa arrancar (guarda de saída do entrypoint, épico 05/14).
docker network create --internal --subnet "$R.0/24" "$ID-repl" >/dev/null

# TLS descartável: uma CA; Postgres com os IPs dos dois nós (verify-full); PgBouncer com o seu IP na rede `data`.
mkdir -p "$TMP/tls" "$TMP/pgb-tls"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$ID-ca" \
  -keyout "$TMP/ca.key" -out "$TMP/tls/ca.crt" 2>/dev/null
cert() { # dir nome cn sans
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$3" -keyout "$1/$2.key" -out "$TMP/$2.csr" 2>/dev/null
  printf 'subjectAltName=%s\n' "$4" > "$TMP/$2.cnf"
  openssl x509 -req -in "$TMP/$2.csr" -CA "$TMP/tls/ca.crt" -CAkey "$TMP/ca.key" -CAcreateserial \
    -days 1 -extfile "$TMP/$2.cnf" -out "$1/$2.crt" 2>/dev/null
}
cert "$TMP/tls" server "$ID-pg" "IP:$P_REPL_IP,IP:$S_REPL_IP,IP:$P_DATA_IP,IP:$S_DATA_IP"
cert "$TMP/pgb-tls" pgbouncer "$ID-pgb" "IP:$PGB_IP"
cp "$TMP/tls/ca.crt" "$TMP/pgb-tls/ca.crt"
rm -f "$TMP/ca.key" "$TMP"/*.csr "$TMP"/*.cnf "$TMP"/tls/*.srl "$TMP"/*.srl
# Pastas 0700 (mktemp); ficheiros legíveis lá dentro para o root/uid 998 dos contentores no Docker Desktop.
chmod 644 "$TMP"/tls/* "$TMP"/pgb-tls/*

pw() { openssl rand -hex 24; }
SU_PASS=$(pw)
MIG_PASS=$(pw)
APP_PASS=$(pw)
WRK_PASS=$(pw)
REPL_PASS=$(pw)
common_env() {
  cat <<EOF
PTM_PG_IMAGE=$IMAGE
PTM_PG_REPLICATION_NETWORK=$ID-repl
PTM_PG_REPLICATION_CIDR=$R.0/27
PTM_PG_TLS_DIR=$TMP/tls
EOF
}
{ common_env; cat <<EOF
POSTGRES_PASSWORD=$SU_PASS
PTM_MIGRATOR_PASSWORD=$MIG_PASS
PTM_APP_PASSWORD=$APP_PASS
PTM_WORKER_PASSWORD=$WRK_PASS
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
cat > "$TMP/pgb.env" <<EOF
PTM_APP_PASSWORD=$APP_PASS
PTM_WORKER_PASSWORD=$WRK_PASS
PTM_PGB_PRIMARY_HOST=$P_DATA_IP
PTM_PG_DATA_NETWORK=$ID-p-data
PTM_PGB_IP=$PGB_IP
PTM_PGB_TLS_DIR=$TMP/pgb-tls
EOF
sed -e "s|^PTM_PGB_PRIMARY_HOST=.*|PTM_PGB_PRIMARY_HOST=$P_DATA_IP port=1|" -e "s|^PTM_PGB_IP=.*|PTM_PGB_IP=$PD.21|" \
  "$TMP/pgb.env" > "$TMP/bad-pgb.env"
cat > "$TMP/override.yml" <<'EOF'
services:
  postgres:
    ports:
      - "127.0.0.1::5432"
    networks:
      data:
        gw_priority: 100
networks:
  data:
    internal: false
EOF
PRIMARY=("${PGC[@]}" -f "$TMP/override.yml" --env-file "$TMP/primary.env" -p "$ID-p")
STANDBY=("${PGC[@]}" --env-file "$TMP/standby.env" -p "$ID-s")
BOUNCER=("${BC[@]}" --env-file "$TMP/pgb.env" -p "$ID-b")

wait_pg() { # contentor ip
  for _ in $(seq 1 90); do
    if docker exec "$1" pg_isready -q -h "$2" -d ptmarket 2>/dev/null; then return 0; fi
    sleep 1
  done
  docker logs "$1" >&2 || true
  fail "Postgres em $1 não ficou pronto"
}
su_sql() { docker exec -u postgres "$1" psql -X -q -At -v ON_ERROR_STOP=1 -d ptmarket -c "$2"; }

echo "== primário + hardening + migrations + event triggers + replicator"
"${PRIMARY[@]}" up -d --no-build >/dev/null 2>&1 || { "${PRIMARY[@]}" logs >&2; fail "primário não subiu"; }
P=$("${PRIMARY[@]}" ps -q postgres)
wait_pg "$P" "$P_DATA_IP"
docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
  < "$INFRA/postgres/bootstrap/prod-hardening.sql" >/dev/null
PORT=$(docker port "$P" 5432/tcp | head -n1 | sed 's/.*://')
PGPASSWORD="$MIG_PASS" "$SQLX" migrate run --source "$ROOT/migrations" \
  --database-url "postgres://ptmarket_migrator@127.0.0.1:${PORT}/ptmarket?sslmode=require" >/dev/null
docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
  < "$INFRA/postgres/bootstrap/event-triggers.sql" >/dev/null
docker exec -i -u postgres -e PTM_PG_REPLICATOR_PASSWORD="$REPL_PASS" "$P" \
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -f - < "$INFRA/postgres/bootstrap/replication.sql" >/dev/null

# Tenants e tabela de prova (migrator, ligação direta com TLS). RLS só pelo GUC da transação.
TA=00000000-0000-7000-8000-0000000b000a
TB=00000000-0000-7000-8000-0000000b000b
PGPASSWORD="$MIG_PASS" docker exec -i -e PGPASSWORD "$P" psql -X -q -v ON_ERROR_STOP=1 \
  "host=$P_DATA_IP dbname=ptmarket user=ptmarket_migrator sslmode=verify-full sslrootcert=/run/ptm-pg/ca.crt" \
  >/dev/null <<SQL
INSERT INTO tenants (id, slug, custom_domain, name) VALUES
  ('$TA', 'pgb-a', 'pgb-a.test', 'PgB A'), ('$TB', 'pgb-b', 'pgb-b.test', 'PgB B');
CREATE TABLE public.ptm_pgb_probe (
  id        UUID PRIMARY KEY DEFAULT uuidv7(),
  tenant_id UUID NOT NULL REFERENCES tenants (id) ON DELETE RESTRICT,
  note      TEXT NOT NULL
);
CREATE INDEX ptm_pgb_probe_tenant_idx ON public.ptm_pgb_probe (tenant_id);
ALTER TABLE public.ptm_pgb_probe ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_rw ON public.ptm_pgb_probe
  USING (tenant_id = nullif(current_setting('app.current_tenant_id', true), '')::uuid)
  WITH CHECK (tenant_id = nullif(current_setting('app.current_tenant_id', true), '')::uuid);
GRANT SELECT, INSERT ON public.ptm_pgb_probe TO ptmarket_app, ptmarket_worker;
CREATE ROLE ptm_pgb_probe_role NOLOGIN;
GRANT ptm_pgb_probe_role TO ptmarket_app;
INSERT INTO public.ptm_pgb_probe (tenant_id, note) VALUES
  ('$TA', 'a1'), ('$TA', 'a2'), ('$TA', 'a3'), ('$TB', 'b1'), ('$TB', 'b2');
SQL
[ "$(su_sql "$P" "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.ptm_pgb_probe'::regclass
                  AND tgname = 'zz_audit_row'")" = 1 ] || fail "a tabela de prova ficou sem o trigger da caixa negra"
N_A=3

echo "== standby (para a troca do primário)"
PTM_PG_IMAGE="$IMAGE" PTM_PG_VOLUME="$ID-s-pgdata" PTM_PG_REPLICATION_IP="$S_REPL_IP" \
  PTM_PG_PRIMARY_HOST="$P_REPL_IP" PTM_PG_SLOT=pgb_test PTM_PG_REPLICATOR_PASSWORD="$REPL_PASS" \
  PTM_PG_REPLICATION_NETWORK="$ID-repl" PTM_PG_TLS_DIR="$TMP/tls" "$INFRA/scripts/pg-standby-init.sh" >/dev/null
"${STANDBY[@]}" up -d --no-build >/dev/null 2>&1 || { "${STANDBY[@]}" logs >&2; fail "standby não subiu"; }
S=$("${STANDBY[@]}" ps -q postgres)
wait_pg "$S" "$S_DATA_IP"
[ "$(su_sql "$S" 'SELECT pg_is_in_recovery()')" = t ] || fail "o standby não está em recuperação"

echo "== PgBouncer (compose de produção) + cliente"
rc=0
out=$("${BC[@]}" --env-file "$TMP/bad-pgb.env" -p "$ID-g" run --rm --no-deps pgbouncer 2>&1) || rc=$?
[ "$rc" = 64 ] && grep -q 'PTM_PGB_PRIMARY_HOST inválido' <<<"$out" \
  || fail "o compose devia recusar PTM_PGB_PRIMARY_HOST com espaço (rc=$rc: $out)"
"${BOUNCER[@]}" up -d --wait >/dev/null 2>&1 || { "${BOUNCER[@]}" logs >&2; fail "PgBouncer não subiu"; }
B=$("${BOUNCER[@]}" ps -q pgbouncer)
[ "$(docker container inspect -f '{{json .HostConfig.CapDrop}} {{json .HostConfig.SecurityOpt}} {{.HostConfig.ReadonlyRootfs}} {{len .HostConfig.PortBindings}} {{.HostConfig.PidsLimit}} {{.HostConfig.Memory}}' "$B")" \
  = '["ALL"] ["no-new-privileges:true"] true 0 128 134217728' ] \
  || fail "PgBouncer sem cap_drop/no-new-privileges/read_only/pids_limit/mem_limit ou com porta publicada"
[ "$(docker exec "$B" sh -c 'tr "\0" "\n" < /proc/1/environ | grep -c "^PTM_.*_PASSWORD="' || true)" = 0 ] \
  || fail "o processo do PgBouncer ainda tem as passwords no ambiente (falta o unset)"
[ "$(docker exec "$B" stat -c '%a %U' /run/pgbouncer/userlist.txt)" = "600 pgbouncer" ] || fail "userlist.txt sem 0600"
[ "$(docker exec "$B" sed -e 's/ .*//' /run/pgbouncer/userlist.txt | tr '\n' ' ')" = '"ptmarket_app" "ptmarket_worker" ' ] \
  || fail "userlist.txt com papéis além de app e worker"
docker network connect --ip "$PGB_S_IP" "$ID-s-data" "$B"   # rota para o futuro primário (a troca)
APP_PW=$APP_PASS WRK_PW=$WRK_PASS SU_PW=$SU_PASS MG_PW=$MIG_PASS \
  docker run -d --name "$ID-client" --network "$ID-p-data" -e APP_PW -e WRK_PW -e SU_PW -e MG_PW -e PGB="$PGB_IP" -e TA="$TA" \
  -v "$TMP/pgb-tls/ca.crt:/tls/ca.crt:ro" --entrypoint sleep "$PGB_IMAGE" infinity >/dev/null
CL="$ID-client"
url() { echo "host=$PGB_IP port=6432 dbname=${2:-ptmarket} user=$1 sslmode=${3:-verify-full} sslrootcert=/tls/ca.crt"; }
as_app() { docker exec "$CL" bash -c 'PGPASSWORD=$APP_PW exec psql -X -q -At -v ON_ERROR_STOP=1 "$@"' _ "$(url ptmarket_app)" "$@"; }
as_wrk() { docker exec "$CL" bash -c 'PGPASSWORD=$WRK_PW exec psql -X -q -At -v ON_ERROR_STOP=1 "$@"' _ "$(url ptmarket_worker)" "$@"; }
admin() { docker exec "$B" psql -X -q -At -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c "$1"; }
[ "$(as_app -c 'SELECT session_user')" = ptmarket_app ] || fail "a app não entra pelo PgBouncer"
[ "$(admin 'SHOW CONFIG' | awk -F'|' '$1 == "server_tls_sslmode" { print $2 }')" = verify-full ] || fail "server_tls_sslmode não é verify-full"

echo "== (a) isolamento: estado de sessão de A já não passa ao cliente seguinte (server_reset_query)"
B_SQL="SELECT coalesce(current_setting('app.current_tenant_id', true), '') || ':' || (SELECT count(*) FROM ptm_pgb_probe) || ':' || pg_backend_pid()"
# A: tudo o que é proibido, numa só transação implícita (persiste depois do COMMIT sem a rede de segurança).
a=$(as_app -c "SET app.current_tenant_id = '$TA'; SET statement_timeout = '7s';
               SELECT pg_advisory_lock(4242); LISTEN ptm_pgb_x; SET ROLE ptm_pgb_probe_role;
               SELECT pg_backend_pid()" | tail -n1)
b=$(as_app -c "SELECT current_user || '|' || current_setting('statement_timeout') || '|'
                      || (SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()) || '|'
                      || (SELECT count(*) FROM pg_listening_channels()) || '|'
                      || ($B_SQL)")
[ "$b" = "ptmarket_app|0|0|0|:0:$a" ] \
  || fail "estado de sessão de A passou ao cliente seguinte (pid de A $a; B viu '$b'; esperado 'ptmarket_app|0|0|0|:0:$a')"
# Statement nomeado (protocolo) entre transações: o reset não o apaga nem obriga a repreparar.
srv_parses() { admin 'SHOW STATS' | awk -F'|' '$1 == "ptmarket" { print $11 }'; }
hdr=$(docker exec "$B" psql -X -q -A -F'|' -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c 'SHOW STATS' | head -n1)
[ "$(awk -F'|' '{ print $11 }' <<<"$hdr")" = total_server_parse_count ] || fail "SHOW STATS mudou de colunas: $hdr"
p0=$(srv_parses)
got=$(printf 'SELECT $1::int + 1 \\parse ptm_s1\n\\bind_named ptm_s1 1 \\g\n\\bind_named ptm_s1 2 \\g\n\\bind_named ptm_s1 3 \\g\n' \
  | docker exec -i "$CL" bash -c 'PGPASSWORD=$APP_PW exec psql -X -q -At -v ON_ERROR_STOP=1 "$1"' _ "$(url ptmarket_app)" \
  | tr '\n' ' ')
[ "$got" = "2 3 4 " ] || fail "statement nomeado entre transações falhou com o reset ($got)"
[ "$(( $(srv_parses) - p0 ))" = 1 ] || fail "o reset obrigou a repreparar o statement ($(( $(srv_parses) - p0 )) parses no servidor)"

echo "== (a) isolamento: 200 ciclos A/B na mesma ligação de servidor"
t0=$(date +%s)
res=$(docker exec -i -e B_SQL="$B_SQL" -e N_A="$N_A" "$CL" bash -s <<'EOF'
set -euo pipefail
U="host=$PGB port=6432 dbname=ptmarket user=ptmarket_app sslmode=verify-full sslrootcert=/tls/ca.crt"
export PGPASSWORD=$APP_PW
for i in $(seq 1 200); do
  a=$(psql -X -q -At -v ON_ERROR_STOP=1 "$U" -c BEGIN \
        -c "SELECT set_config('app.current_tenant_id', '$TA', true) IS NOT NULL" \
        -c "SELECT count(*) || ':' || pg_backend_pid() FROM ptm_pgb_probe" -c COMMIT | tail -n1)
  b=$(psql -X -q -At -v ON_ERROR_STOP=1 "$U" -c "$B_SQL")
  [ "${a%%:*}" = "$N_A" ] || { echo "ciclo $i: A viu ${a%%:*} linhas (esperado $N_A)"; exit 1; }
  [ "$b" = ":0:${a##*:}" ] || { echo "ciclo $i: B depois de A (pid ${a##*:}) viu '$b' (esperado ':0:${a##*:}')"; exit 1; }
done
echo OK200
EOF
) || fail "isolamento: $res"
[ "$res" = OK200 ] || fail "isolamento: $res"
echo "   200 ciclos (400 ligações TLS + SCRAM): $(( $(date +%s) - t0 )) s"

echo "== (b) db_user: eventos gravados através do PgBouncer"
ID_APP=00000000-0000-7000-8000-0000000b0a01
ID_WRK=00000000-0000-7000-8000-0000000b0a02
ins() { # id
  echo "SELECT set_config('app.current_tenant_id', '$TA', true), set_config('app.actor_type', 'system', true),
               set_config('app.actor_label', 'pgbouncer-test', true);
        INSERT INTO ptm_pgb_probe (id, tenant_id, note) VALUES ('$1', '$TA', 'db_user')"
}
as_app -c "$(ins "$ID_APP")" >/dev/null || fail "INSERT da app pelo PgBouncer falhou"
as_wrk -c "$(ins "$ID_WRK")" >/dev/null || fail "INSERT do worker pelo PgBouncer falhou"
got=$(su_sql "$P" "SELECT string_agg(target_id || '=' || db_user || '/' || actor_type, ',' ORDER BY target_id)
                   FROM audit.audit_events WHERE target_type = 'ptm_pgb_probe' AND target_id IN ('$ID_APP', '$ID_WRK')")
[ "$got" = "$ID_APP=ptmarket_app/system,$ID_WRK=ptmarket_worker/system" ] \
  || fail "db_user dos eventos: '$got' (esperado app=ptmarket_app, worker=ptmarket_worker)"
[ "$(su_sql "$P" "SELECT count(*) || ',' || coalesce(bool_and(s.ssl), false) FROM pg_stat_ssl s
                  JOIN pg_stat_activity a USING (pid) WHERE a.usename IN ('ptmarket_app', 'ptmarket_worker')")" \
  = "2,true" ] || fail "ligações PgBouncer → Postgres sem TLS (ou sem uma por papel)"

# Escritores: (1) uma ligação nova por escrita; (2) uma ligação persistente (como o pool do sqlx/pgx), com
# transações explícitas. Contam ok/erros e a maior latência; param com /tmp/<tag>.stop.
start_writers() { # tag
  docker exec -e TAG="$1" "$CL" bash -c '
    U="host=$PGB port=6432 dbname=ptmarket user=ptmarket_app sslmode=verify-full sslrootcert=/tls/ca.crt"
    export PGPASSWORD=$APP_PW
    ctx="SELECT set_config('"'"'app.current_tenant_id'"'"', '"'"'$TA'"'"', true), set_config('"'"'app.actor_type'"'"', '"'"'system'"'"', true), set_config('"'"'app.actor_label'"'"', '"'"'pgbouncer-test'"'"', true)"
    ( ok=0; err=0; max=0; i=0
      while [ ! -e /tmp/$TAG.stop ]; do
        i=$((i + 1)); s=$(date +%s%3N)
        if psql -X -q -At -v ON_ERROR_STOP=1 "$U" \
             -c "$ctx; INSERT INTO ptm_pgb_probe (tenant_id, note) VALUES ('"'"'$TA'"'"', '"'"'$TAG-n-$i'"'"')" \
             >/dev/null 2>>/tmp/$TAG.err; then ok=$((ok + 1)); else err=$((err + 1)); fi
        d=$(( $(date +%s%3N) - s )); [ "$d" -gt "$max" ] && max=$d
        echo "$ok $err $max" > /tmp/$TAG.progress
        sleep 0.05
      done
      echo "$ok $err $max" > /tmp/$TAG.result ) &
    ( i=0
      while [ ! -e /tmp/$TAG.stop ]; do
        i=$((i + 1))
        echo "BEGIN; $ctx; INSERT INTO ptm_pgb_probe (tenant_id, note) VALUES ('"'"'$TA'"'"', '"'"'$TAG-p-$i'"'"'); COMMIT;"
        echo "$i" > /tmp/$TAG.sent
        sleep 0.05
      done | psql -X -q -At -v ON_ERROR_STOP=1 "$U" >/dev/null 2>>/tmp/$TAG.err
      echo "$?" > /tmp/$TAG.presult ) &
    wait' &
  WRITERS=$!
}
stop_writers() { # tag (no shell principal: o wait só vê os filhos deste shell)
  docker exec "$CL" touch "/tmp/$1.stop"
  wait "$WRITERS" || true
}
writer_results() { # tag → "ok err max_ms sent_persistent rc_persistent"
  docker exec "$CL" sh -c "cat /tmp/$1.result /tmp/$1.sent /tmp/$1.presult" | tr '\n' ' '
}
writer_errors() { docker exec "$CL" sh -c "cat /tmp/$1.err 2>/dev/null | head -n 5"; }
count_rows() { su_sql "$1" "SELECT count(*) FROM ptm_pgb_probe WHERE note LIKE '$2-%'"; }
progress_ok() { docker exec "$CL" sh -c "cut -d' ' -f1 /tmp/$1.progress"; }

echo "== (c) pause: escritas em ciclo, PAUSE 5 s + RESUME"
start_writers c
sleep 2
PTM_PGB_CONTAINER="$B" "$INFRA/scripts/pgbouncer-pause.sh" | grep -q '"event":"pgbouncer_pause"' \
  || fail "pgbouncer-pause.sh falhou"
ok_at_pause=$(progress_ok c)
sleep 5
[ "$(progress_ok c)" = "$ok_at_pause" ] || fail "houve escritas concluídas durante o PAUSE (devia reter)"
PTM_PGB_CONTAINER="$B" "$INFRA/scripts/pgbouncer-resume.sh" | grep -q '"event":"pgbouncer_resume"' \
  || fail "pgbouncer-resume.sh falhou"
sleep 2
stop_writers c
read -r ok err max sent prc <<<"$(writer_results c)"
[ "$err" = 0 ] && [ "$prc" = 0 ] || fail "(c) erros durante o PAUSE: $err (persistente rc=$prc): $(writer_errors c)"
[ "$max" -ge 4000 ] || fail "(c) nenhum pedido ficou retido pelo PAUSE (maior latência ${max} ms)"
[ "$ok" -gt "$ok_at_pause" ] || fail "(c) sem escritas depois do RESUME"
[ "$(count_rows "$P" c-n)" = "$ok" ] || fail "(c) linhas c-n: $(count_rows "$P" c-n) ≠ $ok escritas"
[ "$(count_rows "$P" c-p)" = "$sent" ] || fail "(c) linhas c-p: $(count_rows "$P" c-p) ≠ $sent enviadas"
docker exec "$B" test ! -e /run/pgbouncer/pause-watchdog.pid || fail "(c) o resume.sh não cancelou o watchdog"

echo "== (c) watchdog: PAUSE sem RESUME retoma sozinho no prazo (PTM_PGB_PAUSE_MAX=3)"
db_paused() {
  docker exec "$B" psql -X -q -A -F'|' -P footer=off -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c 'SHOW DATABASES' \
    | awk -F'|' 'NR==1 { for (i = 1; i <= NF; i++) if ($i == "paused") c = i; next } $1 == "ptmarket" { print $c }'
}
PTM_PGB_CONTAINER="$B" PTM_PGB_PAUSE_MAX=3 "$INFRA/scripts/pgbouncer-pause.sh" >/dev/null || fail "pause com prazo curto falhou"
[ "$(db_paused)" = 1 ] || fail "(c) a base devia estar em pausa (o script já terminou)"
back=0
for _ in $(seq 1 20); do
  [ "$(db_paused)" = 0 ] && { back=1; break; }
  sleep 0.5
done
[ "$back" = 1 ] || fail "(c) o watchdog não retomou a base sozinho"
docker logs "$B" 2>&1 | grep -q '"event":"pgbouncer_pause_watchdog_resume".*"resume":"ok"' \
  || fail "(c) o watchdog retomou sem deixar a linha JSON nos logs do contentor"
[ "$(as_app -c 'SELECT 1')" = 1 ] || fail "(c) depois do watchdog a app não entra"

echo "== (d) troca: PAUSE → vedação → promoção → RESUME com o host novo (RELOAD)"
start_writers d
sleep 2
PTM_PGB_CONTAINER="$B" "$INFRA/scripts/pgbouncer-pause.sh" >/dev/null || fail "pgbouncer-pause.sh falhou"
ok_at_pause=$(progress_ok d)
# O standby apanha o WAL todo antes de o primário ser vedado (nenhuma escrita confirmada fica para trás).
lsn=$(su_sql "$P" 'SELECT pg_current_wal_lsn()')
caught=0
for _ in $(seq 1 30); do
  [ "$(su_sql "$S" "SELECT pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn")" = t ] && { caught=1; break; }
  sleep 0.5
done
[ "$caught" = 1 ] || fail "(d) o standby não apanhou o primário"
PTM_PG_CONTAINER="$P" "$INFRA/scripts/pg-fence.sh" >/dev/null || fail "pg-fence.sh falhou"
PTM_PG_OLD_PRIMARY_FENCED=yes PTM_PG_CONTAINER="$S" "$INFRA/scripts/pg-promote.sh" >/dev/null \
  || fail "pg-promote.sh falhou"
out=$(PTM_PGB_CONTAINER="$B" PTM_PGB_PRIMARY_HOST="$S_DATA_IP" "$INFRA/scripts/pgbouncer-resume.sh") \
  || fail "pgbouncer-resume.sh com o host novo falhou"
grep -q "\"host\":\"$S_DATA_IP\"" <<<"$out" || fail "(d) resume sem o host novo: $out"
sleep 3
stop_writers d
read -r ok err max sent prc <<<"$(writer_results d)"
[ "$err" = 0 ] && [ "$prc" = 0 ] || fail "(d) erros na troca: $err (persistente rc=$prc): $(writer_errors d)"
[ "$ok" -gt "$ok_at_pause" ] || fail "(d) sem escritas depois da troca"
[ "$(count_rows "$S" d-n)" = "$ok" ] || fail "(d) novo primário com $(count_rows "$S" d-n) linhas d-n ≠ $ok escritas"
[ "$(count_rows "$S" d-p)" = "$sent" ] || fail "(d) novo primário com $(count_rows "$S" d-p) linhas d-p ≠ $sent"
[ "$(as_app -c 'SELECT pg_is_in_recovery()')" = f ] || fail "(d) a app não está no primário promovido"

echo "== (e) login: recusas"
refused() { # descrição url password_var
  local out
  if out=$(docker exec -e "PW_VAR=$3" "$CL" bash -c 'PGPASSWORD=${!PW_VAR} exec psql -X -At "$1" -c "SELECT 1"' \
           _ "$2" 2>&1); then
    fail "$1: devia ser recusado (saída: $out)"
  fi
  grep -Eqi 'FATAL|failed|SSL|not allowed' <<<"$out" || fail "$1: recusado sem erro de login ($out)"
}
refused "postgres pelo PgBouncer" "$(url postgres)" SU_PW
refused "ptmarket_migrator pelo PgBouncer" "$(url ptmarket_migrator)" MG_PW
refused "app sem TLS" "$(url ptmarket_app ptmarket disable)" APP_PW
refused "app na consola de admin por TCP" "$(url ptmarket_app pgbouncer)" APP_PW
[ "$(as_app -c 'SELECT 1')" = 1 ] || fail "(e) controlo: a app com TLS devia entrar"

echo "OK: isolamento db_user pause troca login"
