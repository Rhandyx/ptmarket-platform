#!/usr/bin/env bash
# Backups da BD (épico 05/11): dump lógico diário, DENTRO do contentor do Postgres (superuser pelo socket: a RLS é
# FORCE e nenhum papel BYPASSRLS com LOGIN entra pela rede).
#   docker exec -u postgres <contentor> /opt/ptm-backup/backup-dump.sh
# pg_dump -Fc da BD ptmarket + pg_dumpall --globals-only --no-role-passwords, cada um cifrado em fluxo para a chave
# PÚBLICA do owner (gpg, BACKUP_RECIPIENT) numa pasta privada da fila; nada em claro no disco. Depois cada ficheiro é
# assinado e publicado na fila como dump/ptmarket-<AAAAMMDDTHHMMSSZ>.{dump,globals.sql}.gpg; o backup-shipper envia-os.
# Sucesso: uma linha JSON no stdout. Falha: exit 1 + linha JSON no stderr.
set -Eeuo pipefail
# shellcheck source=wal-archive.sh
. "$(dirname "$(readlink -f "$0")")/wal-archive.sh"

bk_init backup_dump
bk_require_postgres_user
bk_load_config pg
bk_check_recipient
bk_check_signer
bk_spool_init dump

ts=$(date -u +%Y%m%dT%H%M%SZ)
while [ -e "$BACKUP_SPOOL_DIR/dump/ptmarket-$ts.dump.gpg" ]; do
  sleep 1
  ts=$(date -u +%Y%m%dT%H%M%SZ)
done
base=ptmarket-$ts
pg_dump -h /var/run/postgresql -U postgres -d ptmarket -Fc 2>"$BK_TMP/dump.err" | bk_encrypt > "$BK_STAGING/$base.dump.gpg" \
  || bk_fail pg_dump "$(grep . "$BK_TMP/dump.err" | tail -n1 || true)"
pg_dumpall -h /var/run/postgresql -U postgres --globals-only --no-role-passwords 2>"$BK_TMP/dump.err" \
  | bk_encrypt > "$BK_STAGING/$base.globals.sql.gpg" \
  || bk_fail pg_dumpall "$(grep . "$BK_TMP/dump.err" | tail -n1 || true)"
# O restauro só considera um dump com o par completo (dados + globais, cada um com a sua assinatura).
bk_publish "$BK_STAGING" dump
bk_log ok dump "$base"
