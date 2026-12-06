#!/usr/bin/env bash
# Backups da BD (épico 05/11): retenção na Storage Box (não tem regras de ciclo de vida). Corre DENTRO do contentor
# backup-shipper (o único com rede para a Storage Box), diário, depois do dump:
#   docker exec <backup-shipper> /opt/ptm-backup/prune.sh
# Retenção (decisão do owner):
#   - dumps: todos os dos últimos 30 dias + o 1.º de cada mês civil (UTC) nos 12 meses mais recentes (o atual
#     incluído);
#   - PITR 14 dias: ficam os backups base acabados nos últimos 14 dias + o mais recente anterior a esse corte (a
#     âncora: é dele que se parte para um ponto de há 14 dias) e o WAL a partir do início da âncora. Os ficheiros
#     .history ficam sempre. Sem âncora (nenhum base com mais de 14 dias) não se apaga WAL nenhum.
# Só apaga dentro de BACKUP_SFTP_PATH e só nomes com o formato exato destes scripts e do WAL-G; o resto fica. Cada
# ficheiro apagado leva a sua assinatura (<nome>.sig; "-rm": pode não existir).
# Restos de envios interrompidos (*.part): os de dumps saem com 2 dias (pela data do nome); os de WAL e de bases
# saem com o WAL/base a que pertencem.
# Variáveis extra: BACKUP_PRUNE_NOW (data ISO 8601 UTC; para testes) e BACKUP_PRUNE_DRY_RUN=1 (só lista).
# Proteção contra um VPS comprometido que apague tudo: snapshots da Storage Box (ver infra/README.md, "Backups").
# Sucesso: uma linha JSON no stdout com as contagens. Falha: exit 1 + linha JSON no stderr.
set -Eeuo pipefail
# shellcheck source=wal-archive.sh
. "$(dirname "$(readlink -f "$0")")/wal-archive.sh"

bk_init backup_prune
bk_load_config ship

if [ -n "${BACKUP_PRUNE_NOW:-}" ]; then
  now=$(date -u -d "$BACKUP_PRUNE_NOW" +%s 2>/dev/null) || bk_fail args "BACKUP_PRUNE_NOW inválida"
else
  now=$(date -u +%s)
fi
month_idx() { echo $((10#${1:0:4} * 12 + 10#${1:4:2})); } # AAAAMM...
now_month=$(month_idx "$(date -u -d "@$now" +%Y%m)")
epoch_of() { date -u -d "$1" +%s 2>/dev/null; }
NAME_RE='^[A-Za-z0-9_][A-Za-z0-9._-]*$'
DEL="$BK_TMP/delete.batch"
: > "$DEL"
n_dump=0 n_base=0 n_wal=0 n_part=0

# ---- dumps ----------------------------------------------------------------------------------------------------------
D=$BK_REMOTE/dump
ldumps=$(bk_sftp_ls "$D" l) || bk_fail sftp "listar dumps: $(bk_last_detail)"
# Só ficheiros normais; uma pasta (ou outra coisa) plantada com um nome de dump fica, com aviso (nunca aborta o prune).
dumps=$(awk '$1 == "-" {print $2}' <<<"$ldumps")
{ awk '$1 != "-" {print $2}' <<<"$ldumps" | grep '^ptmarket-' || true; } | while IFS= read -r n; do
  bk_log warning step not_a_file detail "dump/$n não é um ficheiro: não apagado"
done
# Carimbos (AAAAMMDDTHHMMSSZ) distintos, por ordem; o 1.º de cada mês é o mensal.
stamps=$(printf '%s\n' "$dumps" | sed -nE 's/^ptmarket-([0-9]{8}T[0-9]{6}Z)\.(dump|globals\.sql)\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?$/\1/p' | sort -u)
keep_stamps=""
bad_stamps=""
prev_month=""
for s in $stamps; do
  # Data ilegível: nunca se apaga (fica e há aviso).
  e=$(epoch_of "${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}") \
    || { bad_stamps="$bad_stamps $s"; bk_log warning step dump_date detail "data ilegível, não apagado: ptmarket-$s"; continue; }
  m=${s:0:6}
  first_of_month=0
  if [ "$m" != "$prev_month" ]; then first_of_month=1; prev_month=$m; fi
  if [ "$e" -gt $((now - 30 * 86400)) ] \
     || { [ "$first_of_month" = 1 ] && [ $((now_month - $(month_idx "$m"))) -le 11 ]; }; then
    keep_stamps="$keep_stamps $s"
  fi
done
while IFS= read -r n; do
  [ -n "$n" ] || continue
  if [[ $n =~ ^ptmarket-([0-9]{8}T[0-9]{6}Z)\.(dump|globals\.sql)\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?$ ]]; then
    case " $keep_stamps $bad_stamps " in *" ${BASH_REMATCH[1]} "*) continue ;; esac
    echo "rm $D/$n" >> "$DEL"
    echo "-rm $D/$n.sig" >> "$DEL"
    n_dump=$((n_dump + 1))
  elif [[ $n =~ ^ptmarket-([0-9]{8})T([0-9]{6})Z\.(dump|globals\.sql)\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?(\.sig)?\.part(-[0-9]+)?$ ]]; then
    s=${BASH_REMATCH[1]}
    e=$(epoch_of "${s:0:4}-${s:4:2}-${s:6:2}") || continue
    if [ "$e" -lt $((now - 2 * 86400)) ]; then echo "rm $D/$n" >> "$DEL"; n_part=$((n_part + 1)); fi
  fi
done <<<"$dumps"

# ---- PITR: backups base + WAL ---------------------------------------------------------------------------------------
B=$BK_REMOTE/wal/basebackups_005
W=$BK_REMOTE/wal/wal_005
bases=$(bk_sftp_ls "$B" l) || bk_fail sftp "listar backups base: $(bk_last_detail)"
sentinels=$(awk '$1 == "-" {print $2}' <<<"$bases" | grep -E '^base_[0-9A-F]{24}_backup_stop_sentinel\.json$' || true)
: > "$BK_TMP/finish"
if [ -n "$sentinels" ]; then
  mkdir -p "$BK_TMP/sent"
  for n in $sentinels; do printf -- '-get %s %s\n-get %s %s\n' "$B/$n" "$BK_TMP/sent/$n" "$B/$n.sig" "$BK_TMP/sent/$n.sig"; done \
    > "$BK_TMP/get.batch"
  bk_sftp "$BK_TMP/get.batch" || bk_fail sftp "ler sentinelas: $BK_DETAIL"
  for n in $sentinels; do
    # Só uma sentinela com assinatura válida decide a idade de um base; as outras não contam (o base fica pelo nome).
    if ! bk_verify "$BK_TMP/sent/$n" "wal/basebackups_005/$n" "$BK_TMP/sent/$n.sig"; then
      bk_log warning step sentinel detail "ignorada: $BK_DETAIL"
      continue
    fi
    ft=$(grep -oE '"FinishTime":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}' "$BK_TMP/sent/$n" | head -n1 \
         | sed -E 's/.*"FinishTime":"//; s/T/ /' || true)
    [ -n "$ft" ] || bk_fail sentinel "sentinela sem FinishTime: $n"
    e=$(epoch_of "$ft UTC") || bk_fail sentinel "FinishTime inválido: $n"
    echo "$e ${n%_backup_stop_sentinel.json}" >> "$BK_TMP/finish"
  done
fi
cutoff=$((now - 14 * 86400))
anchor=$(sort -n "$BK_TMP/finish" | awk -v c="$cutoff" '$1 <= c {a = $0} END {print a}')
anchor_name=""
# Restos de envios de sentinelas (<sentinela>[.sig].part[-N]) na raiz de basebackups_005: saem quando a sentinela final
# já existe (o envio acabou) ou quando o base é mais antigo do que a âncora.
anchor_seg_p=${anchor#* }
anchor_seg_p=${anchor_seg_p#base_}
{ awk '$1 == "-" {print $2}' <<<"$bases" \
    | grep -E '^base_[0-9A-F]{24}_backup_stop_sentinel\.json(\.sig)?\.part(-[0-9]+)?$' || true; } | while IFS= read -r n; do
  b=${n%%_backup_stop_sentinel.json*}
  if grep -qxF "${b}_backup_stop_sentinel.json" <<<"$(awk '$1 == "-" {print $2}' <<<"$bases")" \
     || { [ -n "$anchor" ] && [[ ${b#base_} < $anchor_seg_p ]]; }; then
    echo "rm $B/$n"
  fi
done > "$BK_TMP/sentparts"
n_part=$((n_part + $(wc -l < "$BK_TMP/sentparts")))
cat "$BK_TMP/sentparts" >> "$DEL"
if [ -n "$anchor" ]; then
  anchor_epoch=${anchor%% *}
  anchor_name=${anchor#* }
  anchor_seg=${anchor_name#base_}

  # Linhas rm/rmdir de uma pasta inteira (sftp não tem rm -r).
  tree_rm() {
    local dir=$1 entries t n
    entries=$(bk_sftp_ls "$dir" l) || { BK_DETAIL=$(bk_last_detail); return 1; }
    while read -r t n; do
      [ -n "$n" ] || continue
      [[ $n =~ $NAME_RE ]] || { bk_log warning step unexpected_name detail "nome inesperado em $dir: fica"; continue; }
      if [ "$t" = d ]; then tree_rm "$dir/$n" || return 1; else echo "rm $dir/$n" >> "$DEL"; fi
    done <<<"$entries"
    echo "rmdir $dir" >> "$DEL"
  }
  # Bases mais antigos que a âncora: com sentinela, pelo FinishTime; sem sentinela (envio a meio), pelo nome.
  while read -r e n; do
    if [ "$e" -lt "$anchor_epoch" ]; then
      echo "rm $B/${n}_backup_stop_sentinel.json" >> "$DEL"
      echo "-rm $B/${n}_backup_stop_sentinel.json.sig" >> "$DEL"
      # Cópias de conflito da sentinela (o shipper envia-as quando o nome normal já existia).
      { awk '$1 != "d" {print $2}' <<<"$bases" \
          | grep -E "^${n}_backup_stop_sentinel\.json\.conflict-[0-9a-f]{8}(-[0-9]+)?(\.sig)?$" || true; } \
        | while IFS= read -r c; do echo "-rm $B/$c"; done >> "$DEL"
      if awk -v n="$n" '$1 == "d" && $2 == n {f = 1} END {exit !f}' <<<"$bases"; then
        tree_rm "$B/$n" || bk_fail sftp "listar $n: $BK_DETAIL"
      fi
      n_base=$((n_base + 1))
    fi
  done < "$BK_TMP/finish"
  while read -r t n; do
    [ "$t" = d ] && [[ $n =~ ^base_([0-9A-F]{24})$ ]] || continue
    grep -q " $n\$" "$BK_TMP/finish" && continue
    if [[ ${BASH_REMATCH[1]} < $anchor_seg ]]; then
      tree_rm "$B/$n" || bk_fail sftp "listar $n: $BK_DETAIL"
      n_base=$((n_base + 1))
    fi
  done <<<"$bases"

  lwals=$(bk_sftp_ls "$W" l) || bk_fail sftp "listar WAL: $(bk_last_detail)"
  wals=$(awk '$1 == "-" {print $2}' <<<"$lwals")
  { awk '$1 != "-" {print $2}' <<<"$lwals" | grep -E '^[0-9A-F]{24}' || true; } | while IFS= read -r n; do
    bk_log warning step not_a_file detail "wal/wal_005/$n não é um ficheiro: não apagado"
  done
  while IFS= read -r n; do
    [[ $n =~ ^([0-9A-F]{24})(\.[A-Za-z0-9.-]+)?$ ]] || continue   # .history (8 hex) nunca entra aqui
    if [[ ${BASH_REMATCH[1]} < $anchor_seg ]]; then
      echo "rm $W/$n" >> "$DEL"
      n_wal=$((n_wal + 1))
    fi
  done <<<"$wals"
fi

# Só caminhos dentro de BACKUP_SFTP_PATH (defesa extra; todos os nomes já foram validados).
while read -r _ p; do
  case "$p" in "$BK_REMOTE"/*) ;; *) bk_fail guard "caminho fora de BACKUP_SFTP_PATH" ;; esac
done < "$DEL"

if [ "${BACKUP_PRUNE_DRY_RUN:-0}" = 1 ]; then
  sed 's/^/dry-run: /' "$DEL"
elif [ -s "$DEL" ]; then
  # Cada linha com "-": uma falha não aborta o resto; no fim conta-se o que falhou (uma .sig em falta não conta).
  sed -i -e 's/^rm /-rm /' -e 's/^rmdir /-rmdir /' "$DEL"
  bk_sftp "$DEL" || bk_fail sftp "apagar: $BK_DETAIL"
  # Uma pasta que não ficou vazia (algo plantado lá dentro) é só aviso; um ficheiro que não saiu é erro.
  grep -E '^remote rmdir ' "$BK_TMP/sftp.err" | while IFS= read -r x; do bk_log warning step rmdir detail "$x"; done || true
  # Uma .sig com nome construído (pode não existir, ou ser uma pasta plantada) também é só aviso.
  { grep -E '^remote delete .*\.sig"?: ' "$BK_TMP/sftp.err" | grep -v 'No such file' || true; } | while IFS= read -r x; do
    bk_log warning step delete_sig detail "$x"
  done
  { grep -E '^remote delete ' "$BK_TMP/sftp.err" || true; } | { grep -Ev '\.sig"?: ' || true; } \
    > "$BK_TMP/del.fail"
  if [ -s "$BK_TMP/del.fail" ]; then
    bk_fail delete "$(wc -l < "$BK_TMP/del.fail" | tr -d ' ') falhas a apagar; 1.ª: $(head -n1 "$BK_TMP/del.fail")"
  fi
fi
bk_log ok dumps_deleted "$n_dump" bases_deleted "$n_base" wal_deleted "$n_wal" parts_deleted "$n_part" \
  anchor "${anchor_name:-none}" dry_run "${BACKUP_PRUNE_DRY_RUN:-0}"
