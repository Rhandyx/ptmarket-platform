#!/usr/bin/env bash
# Promove um standby a primário (épico 05/09) com pg_promote(wait => true), no VPS do standby.
# ANTES, obrigatório: vedar o primário antigo com infra/scripts/pg-fence.sh no VPS dele (pára o contentor e escreve
#   PTM_FENCED no PGDATA, que o compose recusa arrancar). Cortar o túnel NÃO é vedação: o primário antigo
#   continuava a aceitar escritas das aplicações do seu VPS. Dois primários = dados divergentes.
#   VPS do primário sem resposta: ANTES de promover, destruí-lo no fornecedor, ou desanexar-lhe o disco, ou apagar o
#   PGDATA em modo rescue. Nunca basta desligá-lo (ao voltar a ligar, o docker reabre-o como primário).
# Uso: PTM_PG_OLD_PRIMARY_FENCED=yes PTM_PG_CONTAINER=<nome ou id do contentor do standby> infra/scripts/pg-promote.sh
#   (opcional PTM_PG_PROMOTE_WAIT_SECS, por omissão 60)
# Depois do pg_promote: ALTER SYSTEM RESET primary_conninfo/primary_slot_name + reload (o promovido deixa de
#   apontar para o antigo) e uma linha JSON no stdout (hora, contentor, LSN, timeline) para o registo da operação.
# A seguir: apontar as aplicações para o novo primário; o primário antigo só volta como standby novo
#   (pg-standby-init.sh, que apaga o PGDATA vedado), nunca com o PGDATA antigo.
set -euo pipefail
fail() { echo "pg-promote: $*" >&2; exit 1; }

C="${PTM_PG_CONTAINER:-}"
[ -n "$C" ] || fail "PTM_PG_CONTAINER em falta"
[[ $C =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "PTM_PG_CONTAINER inválido"
[ "${PTM_PG_OLD_PRIMARY_FENCED:-}" = yes ] \
  || fail "recusado: vedar primeiro o primário antigo (infra/scripts/pg-fence.sh) e confirmar com PTM_PG_OLD_PRIMARY_FENCED=yes"
WAIT="${PTM_PG_PROMOTE_WAIT_SECS:-60}"
[[ $WAIT =~ ^[1-9][0-9]{0,3}$ ]] || fail "PTM_PG_PROMOTE_WAIT_SECS inválido"

q() { docker exec -u postgres -- "$C" psql -X -q -At -v ON_ERROR_STOP=1 -d postgres -c "$1"; }

[ "$(q 'SELECT pg_is_in_recovery()')" = t ] || fail "$C não está em recuperação (não é standby); nada feito"
[ "$(q "SELECT pg_promote(true, $WAIT)")" = t ] || fail "pg_promote não terminou em ${WAIT}s"
[ "$(q 'SELECT pg_is_in_recovery()')" = f ] || fail "$C continua em recuperação depois do pg_promote"
q 'ALTER SYSTEM RESET primary_conninfo' >/dev/null
q 'ALTER SYSTEM RESET primary_slot_name' >/dev/null
[ "$(q 'SELECT pg_reload_conf()')" = t ] || fail "pg_reload_conf falhou"
lsn=$(q 'SELECT pg_current_wal_lsn()')
tli=$(q 'SELECT substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8)')
printf '{"ts":"%s","event":"pg_promote","container":"%s","lsn":"%s","timeline":"%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$C" "$lsn" "$tli"
