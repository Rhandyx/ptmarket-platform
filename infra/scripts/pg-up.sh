#!/usr/bin/env bash
# Sobe o PostgreSQL de produção (infra/compose/postgres.yml: postgres + backup-shipper) sozinho, sem o compose de
# produção (épico 05/11): antes do `up` corre infra/scripts/check-pg-networks.sh com a rede de replicação do ficheiro de
# ambiente e recusa se ela não for --internal (o Postgres teria saída para a Internet). O nome da rede vem do próprio
# `docker compose ... config` (rede `replication`), com os mesmos ficheiros, variáveis da shell e opções do "$@", para
# coincidir com o que sobe.
#   infra/scripts/pg-up.sh <ficheiro-de-ambiente> [opções do docker compose antes do up, ex.: -p projeto]
# A configuração resolvida (que tem passwords) nunca é impressa: só se extrai o nome da rede.
# Épico 05/14: em produção a stack inteira sobe pelo infra/docker-compose.prod.yml; o entrypoint do Postgres recusa
# arrancar (exit 64) se a rede de replicação lhe der rota por omissão, por isso um `docker compose up` direto já não
# abre saída. Este wrapper continua a verificar antes de subir (falha mais cedo, com uma mensagem clara).
set -euo pipefail
export LC_ALL=C
[ $# -ge 1 ] || { echo "uso: pg-up.sh <ficheiro-de-ambiente> [opções do docker compose]" >&2; exit 1; }
env_file=$1
shift
[ -f "$env_file" ] && [ -r "$env_file" ] || { echo "pg-up.sh: ficheiro de ambiente ilegível" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd -P)
compose=(docker compose --env-file "$env_file" -f "$here/../compose/postgres.yml" "$@")
cfg=$("${compose[@]}" config 2>/dev/null) || { echo "pg-up.sh: docker compose config falhou (variáveis em falta?)" >&2; exit 1; }
net=$(awk '/^networks:/ {n = 1; next} /^[^ ]/ {n = 0} n && /^  replication:/ {r = 1; next} n && /^  [^ ]/ {r = 0}
           n && r && /^    name:/ {print $2; exit}' <<<"$cfg" | tr -d '"'"'"'')
unset cfg
[ -n "$net" ] || { echo "pg-up.sh: rede replication não encontrada na configuração" >&2; exit 1; }
"$here/check-pg-networks.sh" "$net"
exec "${compose[@]}" up -d --wait
