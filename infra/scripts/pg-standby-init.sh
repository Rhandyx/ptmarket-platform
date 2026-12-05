#!/usr/bin/env bash
# Cria o PGDATA de um standby (épico 05/09), no VPS do standby, ANTES do 1.º arranque do compose:
#   pg_basebackup -R (standby.signal + primary_conninfo) com slot próprio (-C -S), WAL por streaming, TLS
#   verify-full contra o ca.crt de PTM_PG_TLS_DIR. Corre num contentor descartável com a imagem de produção,
#   ligado à rede da replicação com o IP do standby (a origem tem de estar em PTM_PG_REPLICATION_CIDR do primário).
# Depois: docker compose --env-file <ficheiro> -f infra/compose/postgres.yml up -d --wait (o mesmo ficheiro do
#   primário; com standby.signal o Postgres arranca em hot standby e o init/ não corre).
# Papéis, selagem da caixa negra, event triggers e histórico Omnibus vêm na cópia física: nada se reaplica à mão.
#
# Ambiente (obrigatório):
#   PTM_PG_PRIMARY_HOST          IP/nome do primário na rede da replicação (túnel WireGuard)
#   PTM_PG_REPLICATOR_PASSWORD   password do ptmarket_replicator (só do ambiente; vai para ~/.pgpass no volume, 0600)
#   PTM_PG_SLOT                  nome do slot no primário ([a-z0-9_], 1–63), um por standby
#   PTM_PG_REPLICATION_NETWORK   rede docker da replicação neste VPS
#   PTM_PG_REPLICATION_IP        IP do standby nessa rede (o mesmo do compose)
#   PTM_PG_TLS_DIR               pasta com ca.crt (a CA que assinou o server.crt do primário)
# Opcional: PTM_PG_IMAGE (ptmarket/postgres:18.1-pgaudit), PTM_PG_VOLUME (ptmarket-pgdata).
# Recusa um volume que já tenha dados, exceto o de um antigo primário vedado por pg-fence.sh (marcador PTM_FENCED
# na raiz do PGDATA) e só com PTM_PG_WIPE_FENCED=yes: esse PGDATA é apagado (as escritas divergentes do primário
# antigo perdem-se) e o nó volta como standby. Recusa também se houver QUALQUER contentor, em qualquer estado,
# associado ao volume (docker rm primeiro). Se falhar, apaga o volume que criou (o slot, se chegou a ser criado no
# primário, tem de ser apagado lá: SELECT pg_drop_replication_slot('<slot>');).
set -euo pipefail
fail() { echo "pg-standby-init: $*" >&2; exit 1; }

for v in PTM_PG_PRIMARY_HOST PTM_PG_REPLICATOR_PASSWORD PTM_PG_SLOT PTM_PG_REPLICATION_NETWORK \
         PTM_PG_REPLICATION_IP PTM_PG_TLS_DIR; do
  [ -n "${!v:-}" ] || fail "$v em falta no ambiente"
done
IMAGE="${PTM_PG_IMAGE:-ptmarket/postgres:18.1-pgaudit}"
VOLUME="${PTM_PG_VOLUME:-ptmarket-pgdata}"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]*$'
ipv4_ok() {
  local o
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in 1 2 3 4; do (( 10#${BASH_REMATCH[$o]} <= 255 )) || return 1; done
}
[[ $PTM_PG_SLOT =~ ^[a-z0-9_]{1,63}$ ]] || fail "PTM_PG_SLOT inválido (só [a-z0-9_], 1–63)"
[[ $PTM_PG_PRIMARY_HOST =~ $NAME_RE ]] || fail "PTM_PG_PRIMARY_HOST inválido (IPv4 ou nome)"
[[ $VOLUME =~ $NAME_RE ]] || fail "PTM_PG_VOLUME inválido"
[[ $PTM_PG_REPLICATION_NETWORK =~ $NAME_RE ]] || fail "PTM_PG_REPLICATION_NETWORK inválido"
[[ $IMAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.:/@-]*$ ]] || fail "PTM_PG_IMAGE inválido"
ipv4_ok "$PTM_PG_REPLICATION_IP" || fail "PTM_PG_REPLICATION_IP inválido (IPv4)"
[[ $PTM_PG_TLS_DIR != *:* ]] || fail "PTM_PG_TLS_DIR não pode ter ':'"
[ -s "$PTM_PG_TLS_DIR/ca.crt" ] || fail "falta $PTM_PG_TLS_DIR/ca.crt"
docker image inspect -- "$IMAGE" >/dev/null 2>&1 || fail "imagem $IMAGE não existe (docker compose -f infra/compose/postgres.yml build)"
docker network inspect -- "$PTM_PG_REPLICATION_NETWORK" >/dev/null 2>&1 \
  || fail "rede $PTM_PG_REPLICATION_NETWORK não existe"

CREATED=0
if docker volume inspect -- "$VOLUME" >/dev/null 2>&1; then
  # Qualquer contentor associado ao volume (a correr, parado, em reinício, em pausa) = recusa: um em ciclo de
  # reinício podia arrancar a meio da cópia.
  users=$(docker ps -aq --filter "volume=$VOLUME" | tr '\n' ' ')
  [ -z "${users// /}" ] \
    || fail "o volume $VOLUME está associado ao(s) contentor(es) ${users% }; remover primeiro (docker rm -f <contentor>)"
  # Vazio: usa-o. Antigo primário vedado (PTM_FENCED, pg-fence.sh): apaga o PGDATA e volta como standby.
  # Outro conteúdo: recusa (nunca se sobrepõe um PGDATA vivo).
  st=$(docker run --rm --network none -v "$VOLUME:/var/lib/postgresql" --entrypoint bash -- "$IMAGE" -c '
    if [ -z "$(ls -A /var/lib/postgresql)" ]; then echo empty
    elif [ -e "$PGDATA/PTM_FENCED" ]; then echo fenced
    else echo data; fi')
  case "$st" in
    empty) ;;
    fenced)
      [ "${PTM_PG_WIPE_FENCED:-}" = yes ] \
        || fail "o volume $VOLUME é de um antigo primário vedado (PTM_FENCED); apagá-lo perde as escritas divergentes desse primário. Para continuar: PTM_PG_WIPE_FENCED=yes"
      echo "pg-standby-init: $VOLUME é de um antigo primário vedado (PTM_FENCED): a apagar o PGDATA (as escritas divergentes do primário antigo perdem-se)" >&2
      docker run --rm --network none -v "$VOLUME:/var/lib/postgresql" --entrypoint find -- "$IMAGE" \
        /var/lib/postgresql -mindepth 1 -delete
      ;;
    *) fail "o volume $VOLUME já tem dados e não está vedado; recusado (nunca se sobrepõe um PGDATA)" ;;
  esac
else
  docker volume create -- "$VOLUME" >/dev/null
  CREATED=1
fi
cleanup_on_error() {
  if [ "$CREATED" -eq 1 ]; then
    docker volume rm -- "$VOLUME" >/dev/null 2>&1 || true
  fi
}
trap 'cleanup_on_error' ERR
trap 'cleanup_on_error; exit 130' INT TERM

# A password entra pelo ambiente do contentor (-e sem valor: não aparece na linha de comandos) e fica só no
# ~/.pgpass do postgres dentro do volume (0600); o primary_conninfo escrito pelo -R não a contém.
docker run --rm --name "ptm-pg-basebackup-$$" \
  --network "$PTM_PG_REPLICATION_NETWORK" --ip "$PTM_PG_REPLICATION_IP" \
  -u postgres \
  -v "$VOLUME:/var/lib/postgresql" \
  -v "$PTM_PG_TLS_DIR/ca.crt:/run/ptm-pg/ca.crt:ro" \
  -e PTM_PG_REPLICATOR_PASSWORD \
  -e PRIMARY="$PTM_PG_PRIMARY_HOST" -e SLOT="$PTM_PG_SLOT" \
  --entrypoint bash -- "$IMAGE" -euo pipefail -c '
    umask 077
    pw=$(printf "%s" "$PTM_PG_REPLICATOR_PASSWORD" | sed -e "s/\\\\/\\\\\\\\/g" -e "s/:/\\\\:/g")
    printf "*:5432:replication:ptmarket_replicator:%s\n" "$pw" > "$HOME/.pgpass"
    unset PTM_PG_REPLICATOR_PASSWORD pw
    chmod 0600 "$HOME/.pgpass"
    mkdir -p "$(dirname "$PGDATA")"
    pg_basebackup \
      -d "host=$PRIMARY port=5432 user=ptmarket_replicator sslmode=verify-full sslrootcert=/run/ptm-pg/ca.crt application_name=$SLOT" \
      -D "$PGDATA" -R -X stream -C -S "$SLOT" --checkpoint=fast --no-password
    [ -f "$PGDATA/standby.signal" ] || { echo "pg_basebackup não escreveu standby.signal" >&2; exit 1; }
    grep -q "^primary_slot_name = '"'"'$SLOT'"'"'" "$PGDATA/postgresql.auto.conf" \
      || { echo "primary_slot_name em falta no postgresql.auto.conf" >&2; exit 1; }
    if grep -q "password=" "$PGDATA/postgresql.auto.conf"; then
      echo "primary_conninfo tem password; recusado" >&2; exit 1
    fi
  '
trap - ERR INT TERM
echo "pg-standby-init: OK — volume $VOLUME pronto (slot $PTM_PG_SLOT no primário). Agora: docker compose -f infra/compose/postgres.yml up -d --wait"
