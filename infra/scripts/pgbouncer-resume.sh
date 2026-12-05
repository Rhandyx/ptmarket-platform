#!/usr/bin/env bash
# RESUME no PgBouncer (épico 05/10), último passo do cutover. Com PTM_PGB_PRIMARY_HOST, antes do RESUME troca o
# host do primário no runtime.ini do contentor (tmpfs), faz RELOAD e confirma em SHOW DATABASES; os pedidos
# retidos seguem para o novo primário. Sem ela, só RESUME (ex.: pausa abortada). Depois do RESUME confirmado
# cancela o watchdog do pgbouncer-pause.sh (até lá ele fica como rede de segurança).
# Ordem do cutover: pgbouncer-pause.sh → pg-fence.sh (VPS do primário antigo) → pg-promote.sh →
#   PTM_PGB_PRIMARY_HOST=<novo> pgbouncer-resume.sh → atualizar PTM_PGB_PRIMARY_HOST no ficheiro de ambiente do VPS
#   (um restart do contentor volta a ler a variável; com o valor antigo cai no primário vedado e falha fechado).
# Variáveis:
#   PTM_PGB_CONTAINER (obrigatória) — contentor do PgBouncer.
#   PTM_PGB_PRIMARY_HOST (opcional) — IP ou nome do novo primário (tem de estar no SAN do certificado: verify-full).
# Saída: uma linha JSON (hora, contentor, host) para o registo do cutover.
# Códigos: 0 retomada; 1 falhou antes do RESUME (continua em pausa; o watchdog retoma no prazo);
#   4 RESUME NÃO confirmado (recuperar à mão: README).
set -euo pipefail
export LC_ALL=C
fail() { echo "pgbouncer-resume.sh: $*" >&2; exit 1; }
C=${PTM_PGB_CONTAINER:-}
[ -n "$C" ] || fail "PTM_PGB_CONTAINER em falta"
NEW=${PTM_PGB_PRIMARY_HOST:-}
if [ -n "$NEW" ] && ! [[ $NEW =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})$ ]]; then
  fail "PTM_PGB_PRIMARY_HOST inválido"
fi
DB=ptmarket
WD=/run/pgbouncer/pause-watchdog.pid
admin() { docker exec "$C" psql -X -q -At -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c "$1"; }
col() { # coluna de SHOW DATABASES da base ptmarket (procurada pelo cabeçalho)
  docker exec "$C" psql -X -q -A -F '|' -P footer=off -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer \
    -c 'SHOW DATABASES' \
    | awk -F'|' -v db="$DB" -v want="$1" 'NR==1 { for (i = 1; i <= NF; i++) if ($i == want) c = i; next }
                                         $1 == db { print $c }'
}
docker container inspect "$C" >/dev/null 2>&1 || fail "contentor $C não existe"
if [ -n "$NEW" ]; then
  # Só a linha da base ptmarket; o resto do runtime.ini (TLS) fica igual.
  docker exec -e NEW="$NEW" "$C" bash -euc '
    f=/run/pgbouncer/runtime.ini
    grep -q "^ptmarket = host=" "$f" || { echo "runtime.ini sem a linha da base ptmarket" >&2; exit 1; }
    sed "s|^ptmarket = host=[^ ]*|ptmarket = host=$NEW|" "$f" > "$f.new"
    mv "$f.new" "$f"' || fail "não consegui trocar o host no runtime.ini"
  admin RELOAD >/dev/null || fail "RELOAD falhou (base continua em pausa; corrigir e repetir)"
  [ "$(col host)" = "$NEW" ] || fail "depois do RELOAD o host da base $DB não é $NEW (base continua em pausa)"
fi
# RESUME e confirmação pelo estado (um RESUME que dá erro porque o watchdog já retomou conta como retomado).
rc=0
out=$(admin "RESUME $DB" 2>&1) || rc=$?
st=$(col paused 2>/dev/null) || st="?"
if [ "$st" != 0 ]; then
  echo "pgbouncer-resume.sh: RESUME NÃO confirmado (paused=$st, rc=$rc: $out); recuperar à mão (infra/README.md, PgBouncer)" >&2
  exit 4
fi
docker exec -e WD="$WD" "$C" sh -c '[ -f "$WD" ] && kill $(cut -d" " -f2 "$WD") 2>/dev/null; rm -f "$WD"' \
  || echo "pgbouncer-resume.sh: aviso: não consegui cancelar o watchdog (o RESUME dele não faz mal)" >&2
printf '{"ts":"%s","event":"pgbouncer_resume","container":"%s","db":"%s","host":"%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$C" "$DB" "$(col host)"
