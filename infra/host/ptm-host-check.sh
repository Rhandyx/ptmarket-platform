#!/usr/bin/env bash
# Vigia do HOST (épico 05/14), corrido pelo ptm-host-check.timer a cada 5 min (como root: precisa do docker).
# Cada problema dá um aviso pelo infra/host/ptm-alert.sh (canais ALERT_* do worker.env; sem dados sensíveis; um por
# problema por hora) e uma linha JSON no journal. Verifica:
#   1. disco do host: uso de cada caminho de PTM_DISK_PATHS (omissão "/ /var/lib/docker") ≥ PTM_DISK_WARN_PCT (85).
#   2. Postgres (cartão 11, Médio 4): uso do volume do PGDATA ≥ PTM_PGDATA_WARN_PCT (80) e pg_wal ≥ PTM_PG_WAL_WARN_MB
#      (6144; o slot de replicação retém até 8 GB e o archive parado também faz crescer o pg_wal); no primário,
#      archive parado (pg_stat_archiver: falhou depois do último sucesso, ou sem sucesso há PTM_ARCHIVE_MAX_AGE_MIN
#      = 15 min).
#   3. backups: backup-shipper sem estado "healthy" e ficheiros na fila há mais de PTM_SPOOL_MAX_AGE_MIN (60) (o envio
#      para a Storage Box está a falhar).
#   4. logs do Postgres ($PGDATA/log, um ficheiro por hora ou 64 MB, prod.conf; o pgaudit não vai para o WORM, por
#      isso estes ficheiros são prova e não se apagam por volume de logs):
#      - total ≥ PTM_PG_LOG_ALERT_MB (1024): aviso CRÍTICO, sem apagar nada (pode ser uma inundação para empurrar
#        provas para fora);
#      - por idade: só os de mais de PTM_PG_LOG_MIN_DAYS (30) dias;
#      - por espaço: só se o espaço livre do volume do PGDATA ficar abaixo de PTM_PG_LOG_DISK_MIN_FREE_PCT (10 %),
#        os mais antigos até voltar ao limiar, com aviso CRÍTICO antes e depois. Nunca o ficheiro em escrita.
#   5. firewall do host (cartão 16, pré-requisito do deploy): a cadeia DOCKER-USER tem de ter regras com os
#      comentários "ptm-fw:origin" (443 só da Cloudflare), "ptm-fw:egress" (saída só para destinos conhecidos, sem
#      RFC1918/metadata/gateway) e "ptm-fw:storagebox"; falta algum (ou iptables ilegível) = aviso CRÍTICO.
#      PTM_FW_MARKERS substitui a lista.
# Contentores: PTM_PG_CONTAINER (omissão ptmarket-postgres-1), PTM_SHIPPER_CONTAINER (ptmarket-backup-shipper-1).
# PTM_HOST_CHECK_DRY_RUN=1: não apaga logs (só diz o que apagaria). Saída: 0 (os problemas vão por aviso); ≠ 0 só se
# o próprio script falhar (o systemd chama então o ptm-alert@ desta unidade).
set -euo pipefail
export LC_ALL=C
HERE=$(cd "$(dirname "$0")" && pwd -P)
ALERT="$HERE/ptm-alert.sh"
PG=${PTM_PG_CONTAINER:-ptmarket-postgres-1}
SHIP=${PTM_SHIPPER_CONTAINER:-ptmarket-backup-shipper-1}
num() { [[ ${!1:-} =~ ^[0-9]{1,7}$ ]] && echo "${!1}" || echo "$2"; }
DISK_PCT=$(num PTM_DISK_WARN_PCT 85)
PGDATA_PCT=$(num PTM_PGDATA_WARN_PCT 80)
WAL_MB=$(num PTM_PG_WAL_WARN_MB 6144)
ARCH_MIN=$(num PTM_ARCHIVE_MAX_AGE_MIN 15)
SPOOL_MIN=$(num PTM_SPOOL_MAX_AGE_MIN 60)
LOG_MIN_DAYS=$(num PTM_PG_LOG_MIN_DAYS 30)
LOG_ALERT_MB=$(num PTM_PG_LOG_ALERT_MB 1024)
LOG_MIN_FREE=$(num PTM_PG_LOG_DISK_MIN_FREE_PCT 10)

out() { printf '{"ts":"%s","event":"host_check","check":"%s","status":"%s"%s}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:+,$3}"; }
warn() { # warn <check> <chave> <mensagem> [campos json]
  out "$1" warning "${4:-}"
  "$ALERT" "$2" "$3" >/dev/null || out "$1" alert_failed
}
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }

# 1. Disco do host.
for p in ${PTM_DISK_PATHS:-/ /var/lib/docker}; do
  [ -d "$p" ] || continue
  pct=$(df -P "$p" | awk 'NR==2 {sub("%", "", $5); print $5}')
  if [[ $pct =~ ^[0-9]+$ ]] && [ "$pct" -ge "$DISK_PCT" ]; then
    warn disk "disk:${p//\//_}" "disco do host ${p} a ${pct}% (limiar ${DISK_PCT}%)" "\"path\":\"$p\",\"pct\":$pct"
  else
    out disk ok "\"path\":\"$p\",\"pct\":${pct:-null}"
  fi
done

# 2. Postgres: volume do PGDATA, pg_wal, archive.
if running "$PG"; then
  read -r vol_pct wal_mb < <(docker exec -u postgres "$PG" bash -c \
    'p=$(df -P "$PGDATA" | awk "NR==2 {sub(\"%\", \"\", \$5); print \$5}"); w=$(du -sm "$PGDATA/pg_wal" | cut -f1); echo "$p $w"')
  if [ "${vol_pct:-0}" -ge "$PGDATA_PCT" ]; then
    warn pgdata pgdata:disk "volume do PGDATA a ${vol_pct}% (limiar ${PGDATA_PCT}%)" "\"pct\":$vol_pct"
  else
    out pgdata ok "\"pct\":${vol_pct:-null}"
  fi
  if [ "${wal_mb:-0}" -ge "$WAL_MB" ]; then
    warn pg_wal pgdata:wal "pg_wal com ${wal_mb} MB (limiar ${WAL_MB} MB): archive parado ou standby/slot atrasado" "\"mb\":$wal_mb"
  else
    out pg_wal ok "\"mb\":${wal_mb:-null}"
  fi
  sql='SELECT pg_is_in_recovery(), coalesce(extract(epoch FROM now() - last_archived_time)::bigint, -1),
              coalesce(last_failed_time > last_archived_time OR (last_failed_time IS NOT NULL AND last_archived_time IS NULL), false)
       FROM pg_stat_archiver'
  IFS='|' read -r recovery age failing < <(docker exec -u postgres "$PG" psql -X -q -At -d postgres -c "$sql")
  if [ "$recovery" = f ]; then
    if [ "$failing" = t ] || [ "$age" = -1 ] || [ "$age" -gt $((ARCH_MIN * 60)) ]; then
      # Sem sucesso nenhum ainda (age -1) só é problema se também já falhou.
      if [ "$failing" = t ] || [ "$age" != -1 ]; then
        warn archive pg:archive "archive do WAL parado ou a falhar (último sucesso há ${age}s; limiar ${ARCH_MIN} min)" "\"age_s\":$age"
      else
        out archive ok "\"age_s\":null"
      fi
    else
      out archive ok "\"age_s\":$age"
    fi
  fi
else
  warn postgres pg:down "contentor do Postgres (${PG}) não está a correr"
fi

# 3. Backups: shipper e idade da fila.
if running "$SHIP"; then
  health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$SHIP")
  if [ "$health" != healthy ]; then
    warn shipper shipper:health "backup-shipper com estado ${health} (ciclo de envio parado)"
  else
    out shipper ok
  fi
  if old=$(docker exec "$SHIP" find /var/lib/ptm-backup-spool -type f ! -name .ship.lock -mmin +"$SPOOL_MIN" -print -quit) \
     && [ -n "$old" ]; then
    warn spool shipper:spool "fila dos backups com ficheiros há mais de ${SPOOL_MIN} min (envio para a Storage Box a falhar)"
  else
    out spool ok
  fi
else
  warn shipper shipper:down "contentor do backup-shipper (${SHIP}) não está a correr"
fi

# 4. Logs do Postgres. Lista "<mtime> <bytes> <nome>" (só nomes do log_filename do prod.conf), mais antigo primeiro;
#    os do nome mais recente (.json do jsonlog e .log do stderr da mesma hora) estão em escrita e nunca se apagam.
pg_log_list() {
  docker exec -u postgres "$PG" bash -c \
    'find "$PGDATA/log" -maxdepth 1 -type f -name "postgresql-*" -printf "%T@ %s %f\n" 2>/dev/null' | sort -n
}
pg_free() { # "<bytes totais> <bytes livres>" do sistema de ficheiros do PGDATA
  docker exec -u postgres "$PG" bash -c 'df -P -B1 "$PGDATA" | awk "NR==2 {print \$2, \$4}"'
}
pg_log_rm() { [ $# -eq 0 ] || docker exec -u postgres "$PG" bash -c 'cd "$PGDATA/log" && rm -f -- "$@"' rm "$@"; }
if running "$PG"; then
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(pg_log_list)
  total=0 current=''
  for f in ${files[@]+"${files[@]}"}; do total=$((total + $(cut -d' ' -f2 <<<"$f"))); done
  if [ ${#files[@]} -gt 0 ]; then current=$(awk '{print $3}' <<<"${files[${#files[@]} - 1]}"); current=${current%.*}; fi
  now=$(date +%s) old=() cand=()
  for f in ${files[@]+"${files[@]}"}; do
    read -r mt sz name <<<"$f"
    [[ $name =~ ^postgresql-[0-9]{8}-[0-9]{6}\.(json|log|csv)$ ]] || continue
    [ "${name%.*}" != "$current" ] || continue
    cand+=("$sz $name")
    if [ $((now - ${mt%.*})) -gt $((LOG_MIN_DAYS * 86400)) ]; then old+=("$name"); fi
  done
  # Por idade (retenção mínima cumprida).
  if [ ${#old[@]} -gt 0 ] && [ "${PTM_HOST_CHECK_DRY_RUN:-0}" != 1 ]; then pg_log_rm "${old[@]}"; fi
  total_mb=$((total / 1024 / 1024))
  out pg_log ok "\"files\":${#files[@]},\"deleted_age\":${#old[@]},\"mb\":$total_mb,\"alert_mb\":$LOG_ALERT_MB"
  # Volume alto: só aviso (nada se apaga por isto).
  if [ "$total_mb" -ge "$LOG_ALERT_MB" ]; then
    warn pg_log pg:logsize "CRÍTICO: logs do Postgres com ${total_mb} MB (limiar ${LOG_ALERT_MB} MB): possível inundação; nada apagado, ver o disco" "\"mb\":$total_mb"
  fi
  # Disco em risco: apagar os mais antigos até o espaço livre voltar ao limiar, com aviso antes e depois.
  read -r fs_total fs_free < <(pg_free)
  if [[ ${fs_total:-} =~ ^[0-9]+$ && ${fs_free:-} =~ ^[0-9]+$ ]] && [ "$fs_total" -gt 0 ]; then
    free_pct=$((fs_free * 100 / fs_total))
    if [ "$free_pct" -lt "$LOG_MIN_FREE" ]; then
      need=$((fs_total * LOG_MIN_FREE / 100 - fs_free)) del=() freed=0
      for c in ${cand[@]+"${cand[@]}"}; do
        [ "$freed" -lt "$need" ] || break
        read -r sz name <<<"$c"
        case " ${old[*]-} " in *" $name "*) continue ;; esac
        del+=("$name"); freed=$((freed + sz))
      done
      warn pg_log_disk pg:logdisk_before "CRÍTICO: volume do PGDATA com ${free_pct}% livre (limiar ${LOG_MIN_FREE}%): a apagar ${#del[@]} ficheiros de log antigos (pgaudit perdido)" "\"free_pct\":$free_pct,\"delete\":${#del[@]}"
      if [ ${#del[@]} -gt 0 ] && [ "${PTM_HOST_CHECK_DRY_RUN:-0}" != 1 ]; then pg_log_rm "${del[@]}"; fi
      read -r fs_total fs_free < <(pg_free)
      after=$((fs_free * 100 / fs_total))
      warn pg_log_disk pg:logdisk_after "CRÍTICO: apagados ${#del[@]} ficheiros de log do Postgres ($((freed / 1024 / 1024)) MB); volume do PGDATA com ${after}% livre" "\"free_pct\":$after,\"deleted\":${#del[@]}"
    fi
  fi
fi

# 5. Firewall do host (cartão 16): regras marcadas na DOCKER-USER.
markers=${PTM_FW_MARKERS:-ptm-fw:origin ptm-fw:egress ptm-fw:storagebox}
if rules=$(iptables -S DOCKER-USER 2>/dev/null); then
  missing=''
  for m in $markers; do
    grep -q -- "--comment \"\{0,1\}$m\"\{0,1\}\( \|$\)" <<<"$rules" || missing="$missing $m"
  done
  if [ -n "$missing" ]; then
    warn firewall fw:missing "CRÍTICO: firewall do host sem as regras${missing} na DOCKER-USER (443 e saída abertas; cartão 16)"
  else
    out firewall ok
  fi
else
  warn firewall fw:unreadable "CRÍTICO: cadeia DOCKER-USER ilegível (iptables em falta ou sem a cadeia): firewall do host por confirmar"
fi
exit 0
