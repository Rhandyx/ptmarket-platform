#!/usr/bin/env bash
# Veda o primário antigo (épico 05/09), no VPS DELE, antes de promover o standby (pg-promote.sh exige-o):
#   1. tira a política de reinício e pára o contentor (paragem limpa, até 120 s);
#   2. escreve o marcador PTM_FENCED (com a data) na raiz do PGDATA, num contentor descartável sem rede.
# Com o marcador, o entrypoint de infra/compose/postgres.yml recusa arrancar (exit 64): nem um `docker compose up`
# nem o `restart: unless-stopped` reabrem este nó para escritas. Único caminho de volta: standby novo com
# infra/scripts/pg-standby-init.sh (apaga este PGDATA). Nunca apagar o marcador à mão.
# Uso: PTM_PG_CONTAINER=<nome ou id do contentor do primário antigo> infra/scripts/pg-fence.sh
set -euo pipefail
fail() { echo "pg-fence: $*" >&2; exit 1; }

C="${PTM_PG_CONTAINER:-}"
[ -n "$C" ] || fail "PTM_PG_CONTAINER em falta"
[[ $C =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "PTM_PG_CONTAINER inválido"
docker container inspect -- "$C" >/dev/null 2>&1 || fail "contentor $C não existe"

VOLUME=$(docker container inspect -f \
  '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql"}}{{.Name}}{{end}}{{end}}' -- "$C")
IMAGE=$(docker container inspect -f '{{.Config.Image}}' -- "$C")
[[ $VOLUME =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "volume do PGDATA de $C não encontrado (montagem em /var/lib/postgresql)"
[[ $IMAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.:/@-]*$ ]] || fail "imagem de $C inválida"

docker update --restart=no -- "$C" >/dev/null
docker stop -t 120 -- "$C" >/dev/null
[ "$(docker container inspect -f '{{.State.Running}}' -- "$C")" = false ] || fail "$C continua a correr"

docker run --rm --network none -u postgres -v "$VOLUME:/var/lib/postgresql" --entrypoint bash -- "$IMAGE" -euc '
  [ -f "$PGDATA/PG_VERSION" ] || { echo "sem PGDATA em $PGDATA" >&2; exit 3; }
  printf "PTM_FENCED %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PGDATA/PTM_FENCED"
  [ -s "$PGDATA/PTM_FENCED" ]
' || fail "FALHOU a escrita de PTM_FENCED: o contentor $C está PARADO mas SEM marcador (um compose up reabre-o para escritas). Antes de qualquer docker compose up: docker rm -f $C && docker volume rm $VOLUME; não promover o standby até isso estar feito"

printf '{"ts":"%s","event":"pg_fence","container":"%s","volume":"%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$C" "$VOLUME"
