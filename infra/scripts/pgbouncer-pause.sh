#!/usr/bin/env bash
# PAUSE no PgBouncer (épico 05/10), 1.º passo do cutover: espera que as transações em curso acabem, fecha as
# ligações ao primário e retém os pedidos novos (não os recusa) até ao pgbouncer-resume.sh. Os clientes só
# falham se a pausa passar do timeout deles (query_wait_timeout = 60 s no pgbouncer.ini; pausa aceite até 30 s).
# Consola de admin só local: docker exec no contentor, socket Unix, utilizador pgbouncer (mesmo UID), sem password.
# Pausa sem fim impossível: antes do PAUSE arranca DENTRO do contentor (docker exec -d) um watchdog que faz RESUME
# sozinho ao fim de PTM_PGB_PAUSE_MAX segundos; sobrevive à morte deste script e da sessão SSH. O
# pgbouncer-resume.sh cancela-o. Se disparar, deixa uma linha JSON nos logs do contentor
# ("event":"pgbouncer_pause_watchdog_resume").
# Variáveis:
#   PTM_PGB_CONTAINER (obrigatória) — contentor do PgBouncer.
#   PTM_PGB_PAUSE_TIMEOUT (omissão 30) — segundos à espera do PAUSE; passado o prazo faz RESUME e sai com erro
#     (uma transação presa não deixa o cutover a meio).
#   PTM_PGB_PAUSE_MAX (omissão 45, máximo 120) — prazo do watchdog: o cutover tem de acabar antes. Se disparar a
#     meio, a pausa acaba contra o host antigo (vedado): erros para os clientes, nunca escrita no primário antigo.
# Sinais INT/TERM/HUP durante este script: RESUME e saída com erro.
# Saída: uma linha JSON (hora, contentor, segundos até à pausa, prazo do watchdog) para o registo do cutover.
# Códigos: 0 em pausa; 1 falhou e o RESUME foi confirmado; 4 RESUME NÃO confirmado (recuperar à mão: README).
set -euo pipefail
export LC_ALL=C
fail() { echo "pgbouncer-pause.sh: $*" >&2; exit 1; }
C=${PTM_PGB_CONTAINER:-}
[ -n "$C" ] || fail "PTM_PGB_CONTAINER em falta"
T=${PTM_PGB_PAUSE_TIMEOUT:-30}
[[ $T =~ ^[1-9][0-9]{0,2}$ ]] || fail "PTM_PGB_PAUSE_TIMEOUT inválido (1 a 999 s)"
MAX=${PTM_PGB_PAUSE_MAX:-45}
[[ $MAX =~ ^[1-9][0-9]{0,2}$ ]] && [ "$MAX" -le 120 ] || fail "PTM_PGB_PAUSE_MAX inválido (1 a 120 s)"
DB=ptmarket
WD=/run/pgbouncer/pause-watchdog.pid
admin() { docker exec "$C" psql -X -q -At -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c "$1"; }
# Coluna `paused` da base ptmarket em SHOW DATABASES (procurada pelo cabeçalho, não pela posição).
paused() {
  docker exec "$C" psql -X -q -A -F '|' -P footer=off -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer \
    -c 'SHOW DATABASES' \
    | awk -F'|' -v db="$DB" 'NR==1 { for (i = 1; i <= NF; i++) if ($i == "paused") c = i; next }
                             $1 == db { print $c }'
}
watchdog_cancel() {
  docker exec -e WD="$WD" "$C" sh -c '[ -f "$WD" ] && kill $(cut -d" " -f2 "$WD") 2>/dev/null; rm -f "$WD"' || :
}
# RESUME e confirmação pelo estado (nunca se engole o erro): não retomada → "RESUME NÃO confirmado", código 4.
resume_confirm() {
  local out rc=0 st
  out=$(admin "RESUME $DB" 2>&1) || rc=$?
  st=$(paused 2>/dev/null) || st="?"
  if [ "$st" != 0 ]; then
    echo "pgbouncer-pause.sh: RESUME NÃO confirmado (paused=$st, rc=$rc: $out); recuperar à mão (infra/README.md, PgBouncer)" >&2
    exit 4
  fi
  watchdog_cancel
}
abort() { trap - INT TERM HUP; resume_confirm; fail "$1"; }

docker container inspect "$C" >/dev/null 2>&1 || fail "contentor $C não existe"
[ "$(paused)" = 0 ] || fail "a base $DB não existe no PgBouncer ou já está em pausa"

# Watchdog dentro do contentor (o pid fica no tmpfs; o resume.sh mata-o). Um watchdog antigo é cancelado antes.
watchdog_cancel
docker exec -d -e MAX="$MAX" -e DB="$DB" -e WD="$WD" "$C" bash -c '
  sleep "$MAX" & s=$!
  echo "$$ $s" > "$WD"
  wait "$s" || exit 0
  rm -f "$WD"
  if psql -X -q -At -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c "RESUME $DB" >/dev/null 2>&1; then
    r=ok; else r=erro; fi
  printf "{\"ts\":\"%s\",\"event\":\"pgbouncer_pause_watchdog_resume\",\"db\":\"%s\",\"after_s\":%s,\"resume\":\"%s\"}\n" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DB" "$MAX" "$r" > /proc/1/fd/2 2>/dev/null || :'
armed=0
for _ in $(seq 1 50); do
  if docker exec -e WD="$WD" "$C" test -s "$WD"; then armed=1; break; fi
  sleep 0.1
done
[ "$armed" = 1 ] || { watchdog_cancel; fail "o watchdog não arrancou; PAUSE não feito"; }

trap 'abort "interrompido por sinal; RESUME feito"' INT TERM HUP
t0=$(date +%s)
if ! docker exec "$C" timeout "$T" psql -X -q -At -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer \
     -c "PAUSE $DB" >/dev/null; then
  abort "PAUSE não terminou em ${T}s (transação presa?); RESUME feito, cutover abortado"
fi
[ "$(paused)" = 1 ] || abort "PAUSE sem efeito; RESUME feito"
trap - INT TERM HUP
printf '{"ts":"%s","event":"pgbouncer_pause","container":"%s","db":"%s","seconds":%d,"watchdog_s":%d}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$C" "$DB" "$(( $(date +%s) - t0 ))" "$MAX"
