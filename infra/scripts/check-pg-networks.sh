#!/usr/bin/env bash
# Antes de subir infra/compose/postgres.yml (épico 05/11): o Postgres não pode ter saída. A rede `data` é criada pelo
# compose como interna; a rede `replication` é EXTERNA (criada fora do compose, ponta do túnel WireGuard) e, se não for
# --internal, devolve ao Postgres uma rota de saída. Este script falha se ela não existir ou não for interna.
#   infra/scripts/check-pg-networks.sh <rede-de-replicação>     (ex.: "$PTM_PG_REPLICATION_NETWORK" ou ptmarket-replication)
# Uso típico: infra/scripts/check-pg-networks.sh ptmarket-replication && docker compose ... -f infra/compose/postgres.yml up -d
# Criar a rede certa: docker network create --internal --subnet <CIDR do túnel> ptmarket-replication
# Saída: exit 0 + linha JSON ok; exit 1 + linha JSON de erro.
set -euo pipefail
export LC_ALL=C
fail() {
  printf '{"ts":"%s","event":"pg_network_check","status":"error","detail":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >&2
  exit 1
}
[ $# -eq 1 ] || { echo "uso: check-pg-networks.sh <rede-de-replicação>" >&2; exit 1; }
net=$1
[[ $net =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "nome de rede inválido"
internal=$(docker network inspect -f '{{.Internal}}' "$net" 2>/dev/null) || fail "rede $net inexistente"
[ "$internal" = true ] || fail "a rede $net não é --internal: o Postgres teria saída (recriar com --internal)"
printf '{"ts":"%s","event":"pg_network_check","status":"ok","network":"%s","internal":"true"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$net"
