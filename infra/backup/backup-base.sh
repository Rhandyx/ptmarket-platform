#!/usr/bin/env bash
# Backups da BD (épico 05/11): backup base do PITR (semanal), DENTRO do contentor do Postgres e só no primário.
#   docker exec -u postgres <contentor> /opt/ptm-backup/backup-base.sh
# `wal-g backup-push` para uma pasta privada da fila (cifrado com a chave pública do owner), depois cada ficheiro é
# assinado e publicado na fila como wal/basebackups_005/... (o sentinela por último: um base sem sentinela não conta).
# O envio para a Storage Box é do backup-shipper. O backup só fecha quando o último WAL dele estiver arquivado
# (pg_backup_stop; o archive_command só escreve na fila, por isso é rápido); espera até BACKUP_BASE_TIMEOUT segundos
# (omissão 6 h) e falha.
# A fila precisa de espaço livre ≈ tamanho comprimido da BD (BACKUP_SPOOL_MAX_MB tem de o permitir).
# Sucesso: uma linha JSON no stdout. Falha: exit 1 + linha JSON no stderr.
set -Eeuo pipefail
# shellcheck source=wal-archive.sh
. "$(dirname "$(readlink -f "$0")")/wal-archive.sh"

bk_init backup_base
bk_require_postgres_user
bk_load_config pg
bk_check_recipient
bk_check_signer
[ -n "${PGDATA:-}" ] && [ -s "$PGDATA/PG_VERSION" ] || bk_fail pgdata "PGDATA em falta"
rec=$(psql -X -At -h /var/run/postgresql -U postgres -d postgres -c 'SELECT pg_is_in_recovery()' 2>/dev/null) \
  || bk_fail connect "sem ligação ao Postgres pelo socket"
[ "$rec" = f ] || bk_fail recovery "isto é um standby: o backup base corre só no primário"
bk_spool_init base

BK_WALG_TIMEOUT=${BACKUP_BASE_TIMEOUT:-21600}
bk_walg "$BK_STAGING" backup-push "$PGDATA" >"$BK_TMP/walg.log" 2>&1 \
  || bk_fail walg_backup_push "$(grep . "$BK_TMP/walg.log" | tail -n1 || true)"
name=$(sed -n 's/.*Wrote backup with name \(base_[0-9A-F]\{24\}\).*/\1/p' "$BK_TMP/walg.log" | tail -n1)
[ -n "$name" ] || bk_fail walg_backup_push "nome do backup não encontrado na saída do wal-g"
[ -s "$BK_STAGING/basebackups_005/${name}_backup_stop_sentinel.json" ] \
  || bk_fail walg_backup_push "$name: sentinela em falta"
# Reserva do nome (wal-g ≥ 3.0.10): só serve durante o backup; não vai para a Storage Box.
rm -rf -- "$BK_STAGING/backup_reservations"
bk_publish "$BK_STAGING/basebackups_005" wal/basebackups_005
bk_log ok backup "$name"
