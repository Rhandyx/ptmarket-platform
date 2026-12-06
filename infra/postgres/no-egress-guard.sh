#!/usr/bin/env bash
# Guarda "Postgres sem saída" (épico 05/14). Corre no entrypoint do infra/compose/postgres.yml, antes do Postgres,
# e recusa (exit 64) se a rota por omissão (0.0.0.0/0 ou ::/0) do contentor sair pela interface que tem
# PTM_PG_REPLICATION_IP. Rede interna = sem rota por omissão nela; uma rede externa que não seja --internal dava ao
# Postgres saída para a Internet (o compose não verifica o `internal` de uma rede externa).
# Também o corre o infra/scripts/tests/compose-prod-lint.sh contra tabelas de rotas fictícias (PTM_ROUTE_FILE e
# PTM_ROUTE6_FILE; omissão /proc/net/route e /proc/net/ipv6_route).
# /proc/net/route tem os endereços na ordem da máquina; o IP é montado na mesma ordem (amd64/arm64).
set -euo pipefail
fail() { echo "postgres.yml: $*; recusado" >&2; exit 64; }
route=${PTM_ROUTE_FILE:-/proc/net/route}
route6=${PTM_ROUTE6_FILE:-/proc/net/ipv6_route}
rip=${PTM_PG_REPLICATION_IP:-}
[[ $rip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "PTM_PG_REPLICATION_IP inválido"
IFS=. read -r o1 o2 o3 o4 <<<"$rip"
ipn=$(( (10#$o4 << 24) | (10#$o3 << 16) | (10#$o2 << 8) | 10#$o1 ))
[ -r "$route" ] || fail "tabela de rotas ilegível"
repl_if='' default_if=''
while read -r ifc dst _gw _fl _rc _use _met msk _rest; do
  [ "$ifc" = Iface ] && continue
  [[ $dst =~ ^[0-9A-Fa-f]{8}$ && $msk =~ ^[0-9A-Fa-f]{8}$ ]] || continue
  if (( 16#$msk == 0 )); then default_if="$default_if $ifc"; continue; fi
  if (( (ipn & 16#$msk) == 16#$dst )); then repl_if=$ifc; fi
done < "$route"
[ -n "$repl_if" ] || fail "interface da rede replication não encontrada"
if [ -r "$route6" ]; then
  while read -r dst6 plen _r1 _r2 _r3 _r4 _r5 _r6 _r7 ifc6; do
    if [ "$dst6" = 00000000000000000000000000000000 ] && [ "$plen" = 00 ] && [ "$ifc6" != lo ]; then
      default_if="$default_if $ifc6"
    fi
  done < "$route6"
fi
case " $default_if " in
  *" $repl_if "*) fail "a rede replication dá saída (rota por omissão por $repl_if): tem de ser --internal" ;;
esac
exit 0
