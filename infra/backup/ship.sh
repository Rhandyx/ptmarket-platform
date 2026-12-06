#!/usr/bin/env bash
# Backups da BD (épico 05/11): backup-shipper — envia a fila local (cifrada e assinada pelo contentor do Postgres)
# para a Storage Box. É o ÚNICO contentor ligado à rede `storagebox` (infra/compose/postgres.yml); tem a chave SSH e o
# known_hosts, e NÃO tem a chave de assinatura nem a de cifra (só o allowed_signers, público).
#   ship.sh           — ciclo contínuo (entrypoint do contentor): envia, espera BACKUP_SHIP_INTERVAL s; em erro repete
#                       com espera a dobrar até BACKUP_SHIP_MAX_BACKOFF s;
#   ship.sh --once    — um só envio (testes e operação manual); exit 0 só se a fila ficou toda enviada.
# Por envio:
#   1. cada ficheiro da fila tem de ter a sua assinatura válida (bk_verify: stream + caminho + conteúdo); senão fica
#      e há alerta;
#   2. o que já existe na Storage Box com o mesmo nome NUNCA é substituído: se for igual (byte a byte, ou o mesmo
#      segmento WAL em claro com assinatura válida) conta como enviado; se for diferente, o nosso sobe como
#      <nome>.conflict-<sha8> (com a sua .sig), sai da fila e há uma linha JSON crítica ("level":"critical"); assim um
#      nome plantado nunca bloqueia a fila. Para comparar só se descarrega (para o tmpfs) o que tem o tamanho do local;
#   3. envio da assinatura e depois dos dados, cada um com put para "<nome>.part-<aleatório>" + `rename -l` (rename SFTP
#      clássico: falha se o destino existir) e confirmação do tamanho (ls -ln) na mesma sessão; o que não ficar como
#      ficheiro normal com o nome normal (ex.: pasta plantada) sobe como cópia de conflito (ponto 2);
#   4. só então apaga da fila (sentinelas de um base por último, quando já não há partes desse base na fila).
# Fila acima de 80 % de BACKUP_SPOOL_MAX_MB: aviso; acima de 100 %: erro (o contentor do Postgres recusa escrever).
# Linhas JSON: ok no stdout (só quando enviou algo, ou sempre com --once); warning/error no stderr.
set -Eeuo pipefail
# shellcheck source=wal-archive.sh
. "$(dirname "$(readlink -f "$0")")/wal-archive.sh"

SELF=$(readlink -f "$0")
SHIP_ALIVE=/tmp/ptm-ship.alive
SHIPPED=0
SHIP_RC=0

ship_err() { # passo detalhe → linha de erro sem sair (o envio continua com os outros ficheiros)
  bk_log error step "$1" detail "$2"
  SHIP_RC=1
}

# ship_sizes ficheiro → "tipo tamanho caminho" por entrada (tipo: 1.º carácter do modo; - = ficheiro normal), a partir
# da saída `ls -ln` do último sftp. Num nome que é uma pasta, o ls mostra o conteúdo ("<nome>/...").
ship_sizes() { { grep -v '^sftp> ' "$BK_TMP/sftp.out" || true; } | awk 'NF >= 6 {print substr($1, 1, 1), $5, $NF}' > "$1"; }
# ship_rsize caminho ficheiro → tamanho, só se for um ficheiro normal (vazio se não existe ou não é ficheiro).
ship_rsize() { awk -v n="$1" '$1 == "-" && $3 == n {print $2; exit}' "$2"; }
# ship_rkind caminho ficheiro → "-" ficheiro normal, outro carácter = outro tipo, "d" = pasta com conteúdo, vazio = nada.
ship_rkind() {
  awk -v n="$1" '$3 == n {print $1; f = 1; exit} index($3, n "/") == 1 {d = 1} END {if (!f && d) print "d"}' "$2"
}

# ship_put lista-de-envio ok falhas → envia cada "o-quê caminho destino" (o-quê: both|sig|data) em duas fases, sem
# depender do texto dos erros do sftp:
#   (a) `-put` para <destino>.part-<aleatório> e `ls -ln` do .part: sem o tamanho local = falha de envio (quota, erro do
#       servidor): `ship_err`, fica na fila e repete;
#   (b) `-rename -l` (nunca substitui) e `ls -ln` do .part e do nome final: se o .part ainda existir, o nome está
#       ocupado (pasta plantada, etc.) → "falhas" (cópia de conflito); com o nome final no tamanho certo e sem .part,
#       foi enviado → "ok". O .part é sempre apagado com `-rm`. 1 = sem ligação.
ship_put() {
  local list=$1 okf=$2 failf=$3 what rel dest R L sfx x parts good occ
  [ -s "$list" ] || return 0
  : > "$BK_TMP/put.map"
  while read -r what rel dest; do
    case $what in both) parts=".sig ." ;; sig) parts=".sig" ;; *) parts="." ;; esac
    echo "$rel $dest part-$RANDOM$RANDOM $parts" >> "$BK_TMP/put.map"
  done < "$list"
  # (a)
  {
    while read -r what rel dest; do bk_mkdir_lines "$(dirname "$BK_REMOTE/$dest")"; done < "$list" | sort -u
    while read -r rel dest sfx parts; do
      for x in $parts; do
        [ "$x" = . ] && x=""
        printf -- '-put %s %s\n' "$BACKUP_SPOOL_DIR/$rel$x" "$BK_REMOTE/$dest$x.$sfx"
      done
    done < "$BK_TMP/put.map"
    while read -r rel dest sfx parts; do
      for x in $parts; do
        [ "$x" = . ] && x=""
        printf -- '-ls -ln %s\n' "$BK_REMOTE/$dest$x.$sfx"
      done
    done < "$BK_TMP/put.map"
  } > "$BK_TMP/put.batch"
  bk_sftp "$BK_TMP/put.batch" || { ship_err sftp "$BK_DETAIL"; return 1; }
  ship_sizes "$BK_TMP/puta.sizes"
  : > "$BK_TMP/put.map2"
  while read -r rel dest sfx parts; do
    good=1
    for x in $parts; do
      [ "$x" = . ] && x=""
      [ "$(ship_rsize "$BK_REMOTE/$dest$x.$sfx" "$BK_TMP/puta.sizes")" = "$(stat -c %s "$BACKUP_SPOOL_DIR/$rel$x")" ] || good=0
    done
    if [ "$good" = 1 ]; then
      echo "$rel $dest $sfx $parts" >> "$BK_TMP/put.map2"
    else
      ship_err put "$rel: envio para .part incompleto ou falhado, fica na fila"
    fi
  done < "$BK_TMP/put.map"
  # (b) rename das que subiram inteiras; ls de confirmação; limpeza de todos os .part
  {
    while read -r rel dest sfx parts; do
      for x in $parts; do
        [ "$x" = . ] && x=""
        printf -- '-rename -l %s %s\n' "$BK_REMOTE/$dest$x.$sfx" "$BK_REMOTE/$dest$x"
      done
    done < "$BK_TMP/put.map2"
    while read -r rel dest sfx parts; do
      printf -- '-ls -ln %s\n-ls -ln %s\n' "$BK_REMOTE/$dest" "$BK_REMOTE/$dest.sig"
      for x in $parts; do
        [ "$x" = . ] && x=""
        printf -- '-ls -ln %s\n' "$BK_REMOTE/$dest$x.$sfx"
      done
    done < "$BK_TMP/put.map2"
    while read -r rel dest sfx parts; do
      for x in $parts; do
        [ "$x" = . ] && x=""
        printf -- '-rm %s\n' "$BK_REMOTE/$dest$x.$sfx"
      done
    done < "$BK_TMP/put.map"
  } > "$BK_TMP/put.batch"
  bk_sftp "$BK_TMP/put.batch" || { ship_err sftp "$BK_DETAIL"; return 1; }
  ship_sizes "$BK_TMP/putb.sizes"
  while read -r rel dest sfx parts; do
    L=$BACKUP_SPOOL_DIR/$rel
    R=$BK_REMOTE/$dest
    occ=0
    for x in $parts; do
      [ "$x" = . ] && x=""
      [ -z "$(ship_rkind "$R$x.$sfx" "$BK_TMP/putb.sizes")" ] || occ=1
    done
    if [ "$occ" = 1 ]; then
      echo "$rel" >> "$failf"   # o rename não pôs o nome normal: está ocupado
    elif [ "$(ship_rsize "$R" "$BK_TMP/putb.sizes")" = "$(stat -c %s "$L")" ] \
         && [ "$(ship_rsize "$R.sig" "$BK_TMP/putb.sizes")" = "$(stat -c %s "$L.sig")" ]; then
      echo "$rel" >> "$okf"
    else
      echo "$rel" >> "$failf"   # o .part saiu mas o nome final não ficou como o nosso: conflito
    fi
  done < "$BK_TMP/put.map2"
}

# ship_files lista → envia os ficheiros (caminhos lógicos) da lista.
ship_files() {
  local list=$1 rel R L st dk sk f s1 why crel rsz rssz sum
  local cand="$BK_TMP/cand" chk="$BK_TMP/chk" up="$BK_TMP/up" ok="$BK_TMP/ok" conf="$BK_TMP/conf" fail="$BK_TMP/fail"
  local T=/tmp/ptm-ship-cmp cmp_max=$((48 * 1024 * 1024))
  for f in "$cand" "$chk" "$up" "$ok" "$conf" "$fail"; do : > "$f"; done
  while IFS= read -r rel; do
    if bk_verify "$BACKUP_SPOOL_DIR/$rel" "$rel" "$BACKUP_SPOOL_DIR/$rel.sig"; then
      echo "$rel" >> "$cand"
    else
      ship_err verify "$BK_DETAIL"
    fi
  done < "$list"
  [ -s "$cand" ] || return 0

  # O que já existe na Storage Box, com o tipo e o tamanho (ls -ln do nome exato; "-" = um nome em falta não é erro).
  while IFS= read -r rel; do
    printf -- '-ls -ln %s\n-ls -ln %s\n' "$BK_REMOTE/$rel" "$BK_REMOTE/$rel.sig"
  done < "$cand" > "$BK_TMP/exists.batch"
  bk_sftp "$BK_TMP/exists.batch" || { ship_err sftp "$BK_DETAIL"; return 0; }
  ship_sizes "$BK_TMP/remote.sizes"
  while IFS= read -r rel; do
    R=$BK_REMOTE/$rel
    dk=$(ship_rkind "$R" "$BK_TMP/remote.sizes")
    sk=$(ship_rkind "$R.sig" "$BK_TMP/remote.sizes")
    if { [ -n "$dk" ] && [ "$dk" != - ]; } || { [ -n "$sk" ] && [ "$sk" != - ]; }; then
      printf '%s\t%s\n' "$rel" "na Storage Box esse nome não é um ficheiro" >> "$conf"
    elif [ -z "$dk$sk" ]; then
      echo "both $rel $rel" >> "$up"
    else
      st=$([ -n "$dk" ] && echo 1 || echo 0)$([ -n "$sk" ] && echo 1 || echo 0)
      echo "$st $rel" >> "$chk"
    fi
  done < "$cand"

  # Nomes que já existem: comparar um ficheiro de cada vez (descarga para o tmpfs só do que tem o tamanho do local e
  # é pequeno), sem nunca substituir.
  rm -rf "$T"
  mkdir -m 0700 "$T"
  while read -r st rel; do
    R=$BK_REMOTE/$rel
    L=$BACKUP_SPOOL_DIR/$rel
    rsz=$(ship_rsize "$R" "$BK_TMP/remote.sizes")
    rssz=$(ship_rsize "$R.sig" "$BK_TMP/remote.sizes")
    rm -f "$T/d" "$T/s"
    {
      if [ "${st:0:1}" = 1 ] && [ "${rsz:-x}" = "$(stat -c %s "$L")" ] && [ "$rsz" -le "$cmp_max" ]; then
        printf -- '-get %s %s\n' "$R" "$T/d"
      fi
      if [ "${st:1:1}" = 1 ] && [ "${rssz:-99999}" -le 4096 ]; then printf -- '-get %s %s\n' "$R.sig" "$T/s"; fi
    } > "$BK_TMP/get.batch"
    if [ -s "$BK_TMP/get.batch" ] && ! bk_sftp "$BK_TMP/get.batch"; then
      rm -rf "$T"
      ship_err sftp "$BK_DETAIL"
      return 0
    fi
    case $st in
      1?)
        if [ -f "$T/d" ] && cmp -s "$L" "$T/d"; then
          if [ "$st" = 10 ]; then
            echo "sig $rel $rel" >> "$up"   # dados iguais já lá; falta a assinatura
          elif [ -f "$T/s" ] && { cmp -s "$L.sig" "$T/s" || bk_verify "$T/d" "$rel" "$T/s"; }; then
            echo "$rel" >> "$ok"
          else
            printf '%s\t%s\n' "$rel" "já existe na Storage Box com uma assinatura inválida" >> "$conf"
          fi
        elif [ "$st" = 11 ] && [ -f "$T/d" ] && [ -f "$T/s" ] && s1=$(bk_sig_source "$L.sig") && [ -n "$s1" ] \
             && bk_verify "$T/d" "$rel" "$T/s" && [ "$(bk_sig_source "$T/s")" = "$s1" ]; then
          echo "$rel" >> "$ok"   # o mesmo segmento WAL, cifrado de outra vez (archive repetido)
        else
          printf '%s\t%s\n' "$rel" "já existe na Storage Box com conteúdo diferente" >> "$conf"
        fi
        ;;
      01)
        if [ -f "$T/s" ] && cmp -s "$L.sig" "$T/s"; then
          echo "data $rel $rel" >> "$up"   # envio anterior interrompido entre a assinatura e os dados
        else
          printf '%s\t%s\n' "$rel" "já existe na Storage Box uma assinatura diferente" >> "$conf"
        fi
        ;;
    esac
    rm -f "$T/d" "$T/s"
  done < "$chk"
  rm -rf "$T"

  # Envio normal; o que não ficar confirmado com o nome normal (ex.: uma pasta plantada nesse nome) é um conflito.
  ship_put "$up" "$ok" "$fail" || return 0
  while IFS= read -r rel; do
    printf '%s\t%s\n' "$rel" "não foi possível pôr o nome normal na Storage Box (existe lá algo com esse nome?)" >> "$conf"
  done < "$fail"

  # Conflitos: o nome normal nunca é substituído; o nosso ficheiro sobe como <nome>.conflict-<sha8>[-n] (com a sua
  # .sig, válida para o nome normal) e sai da fila; uma linha JSON crítica. O restauro usa a cópia de conflito.
  if [ -s "$conf" ]; then
    while IFS=$'\t' read -r rel why; do
      sum=$(sed -n 's/^sha256 \([0-9a-f]\{8\}\).*/\1/p' "$BACKUP_SPOOL_DIR/$rel.sig" | head -n1)
      printf -- '-ls -ln %s\n-ls -ln %s\n' "$BK_REMOTE/$rel.conflict-$sum" "$BK_REMOTE/$rel.conflict-$sum.sig"
    done < "$conf" > "$BK_TMP/cexists.batch"
    bk_sftp "$BK_TMP/cexists.batch" || { ship_err sftp "$BK_DETAIL"; return 0; }
    ship_sizes "$BK_TMP/conf.sizes"
    : > "$BK_TMP/cup"
    while IFS=$'\t' read -r rel why; do
      L=$BACKUP_SPOOL_DIR/$rel
      sum=$(sed -n 's/^sha256 \([0-9a-f]\{8\}\).*/\1/p' "$L.sig" | head -n1)
      crel=$rel.conflict-$sum
      if [ "$(ship_rsize "$BK_REMOTE/$crel" "$BK_TMP/conf.sizes")" = "$(stat -c %s "$L")" ] \
         && [ "$(ship_rsize "$BK_REMOTE/$crel.sig" "$BK_TMP/conf.sizes")" = "$(stat -c %s "$L.sig")" ]; then
        echo "$rel" >> "$ok"   # cópia de conflito já enviada antes
        continue
      fi
      if [ -n "$(ship_rkind "$BK_REMOTE/$crel" "$BK_TMP/conf.sizes")$(ship_rkind "$BK_REMOTE/$crel.sig" "$BK_TMP/conf.sizes")" ]; then
        crel=$rel.conflict-$sum-$(date +%s)$RANDOM   # alguém também plantou o nome de conflito
      fi
      bk_log error step conflict level critical detail "$rel: $why; não substituído, enviado como ${crel##*/}"
      SHIP_RC=1
      echo "both $rel $crel" >> "$BK_TMP/cup"
    done < "$conf"
    : > "$BK_TMP/cfail"
    ship_put "$BK_TMP/cup" "$ok" "$BK_TMP/cfail" || return 0
    if [ -s "$BK_TMP/cfail" ]; then
      # Também o nome de conflito estava ocupado (pasta plantada?): uma 2.ª tentativa com um sufixo novo.
      : > "$BK_TMP/cup2"
      while IFS= read -r rel; do
        sum=$(sed -n 's/^sha256 \([0-9a-f]\{8\}\).*/\1/p' "$BACKUP_SPOOL_DIR/$rel.sig" | head -n1)
        echo "both $rel $rel.conflict-$sum-$(date +%s)$RANDOM" >> "$BK_TMP/cup2"
      done < "$BK_TMP/cfail"
      : > "$BK_TMP/cfail2"
      ship_put "$BK_TMP/cup2" "$ok" "$BK_TMP/cfail2" || return 0
      while IFS= read -r rel; do ship_err confirm "$rel: nem a cópia de conflito ficou confirmada; fica na fila"; done < "$BK_TMP/cfail2"
    fi
  fi

  # Só agora apaga da fila o que está confirmado na Storage Box (dados primeiro; uma assinatura órfã não é enviada).
  while IFS= read -r rel; do
    rm -f -- "$BACKUP_SPOOL_DIR/$rel"
    rm -f -- "$BACKUP_SPOOL_DIR/$rel.sig"
    SHIPPED=$((SHIPPED + 1))
  done < "$ok"
}

# Um envio completo (num processo próprio: um erro inesperado nunca mata o ciclo).
ship_cycle() {
  local quiet=$1 lfd used rel all main sent b
  bk_init backup_ship
  all=$BK_TMP/all
  main=$BK_TMP/main
  sent=$BK_TMP/sent
  bk_load_config ship
  [ -d "$BACKUP_SPOOL_DIR" ] || bk_fail spool "fila $BACKUP_SPOOL_DIR em falta"
  exec {lfd}>>"$BACKUP_SPOOL_DIR/.ship.lock" || bk_fail spool "sem escrita na fila (grupo 999?)"
  flock -w 600 "$lfd" || bk_fail lock "outro envio ocupa a fila há 10 min"

  used=$(du -sm "$BACKUP_SPOOL_DIR" 2>/dev/null | cut -f1 || true)
  if [ -n "$used" ] && [ "$used" -ge "$BACKUP_SPOOL_MAX_MB" ]; then
    ship_err spool_full "fila com ${used} MB >= BACKUP_SPOOL_MAX_MB=${BACKUP_SPOOL_MAX_MB}: o Postgres deixou de arquivar"
  elif [ -n "$used" ] && [ $((used * 10)) -ge $((BACKUP_SPOOL_MAX_MB * 8)) ]; then
    bk_log warning step spool_high detail "fila com ${used} MB (>= 80 % de BACKUP_SPOOL_MAX_MB=${BACKUP_SPOOL_MAX_MB})"
  fi

  (cd "$BACKUP_SPOOL_DIR" && find . -mindepth 1 -name '.*' -prune -o -type f ! -name '*.sig' -printf '%P\n') \
    | sort > "$all"
  : > "$main"
  : > "$sent"
  while IFS= read -r rel; do
    if ! [[ $rel =~ $BK_REL_RE ]]; then
      ship_err spool "nome inesperado na fila (não enviado): $rel"
    elif [ ! -e "$BACKUP_SPOOL_DIR/$rel.sig" ]; then
      ship_err verify "$rel: sem assinatura na fila (não enviado)"
    elif [[ $rel =~ ^wal/basebackups_005/base_[0-9A-F]{24}_backup_stop_sentinel\.json$ ]]; then
      echo "$rel" >> "$sent"
    else
      echo "$rel" >> "$main"
    fi
  done < "$all"
  ship_files "$main"
  # Sentinela de um base só quando já não há partes desse base na fila (subiram todas antes).
  : > "$BK_TMP/sent.ready"
  while IFS= read -r rel; do
    b=${rel%_backup_stop_sentinel.json}
    if [ -z "$(find "$BACKUP_SPOOL_DIR/$b" -type f 2>/dev/null | head -n1)" ]; then echo "$rel" >> "$BK_TMP/sent.ready"; fi
  done < "$sent"
  ship_files "$BK_TMP/sent.ready"

  # Arrumação: pastas vazias de bases já enviados e assinaturas órfãs antigas.
  if [ -d "$BACKUP_SPOOL_DIR/wal/basebackups_005" ]; then
    find "$BACKUP_SPOOL_DIR/wal/basebackups_005" -mindepth 1 -depth -type d -empty -mmin +10 -delete 2>/dev/null || true
  fi
  (cd "$BACKUP_SPOOL_DIR" && find . -mindepth 1 -name '.*' -prune -o -type f -name '*.sig' -mmin +1440 -printf '%P\n') \
    | while IFS= read -r rel; do
        [ -e "$BACKUP_SPOOL_DIR/${rel%.sig}" ] || rm -f -- "$BACKUP_SPOOL_DIR/$rel"
      done

  # Linha ok: quando enviou algo, ou no fim de um --once sem erros (os erros já saíram, um por linha).
  if [ "$SHIPPED" -gt 0 ] || { [ "$quiet" = 0 ] && [ "$SHIP_RC" = 0 ]; }; then
    bk_log ok shipped "$SHIPPED" seen "$(wc -l < "$all" | tr -d ' ')"
  fi
  exit "$SHIP_RC"
}

ship_loop() {
  local vals interval max delay=0
  trap 'exit 0' TERM INT
  while :; do
    touch "$SHIP_ALIVE"
    vals=$( (bk_read_env_file && echo "${BACKUP_SHIP_INTERVAL:-15} ${BACKUP_SHIP_MAX_BACKOFF:-300}") 2>/dev/null || true)
    read -r interval max <<<"$vals" || true
    [[ ${interval:-} =~ ^[0-9]{1,4}$ ]] && [ "$interval" -ge 1 ] || interval=15
    [[ ${max:-} =~ ^[0-9]{1,4}$ ]] && [ "$max" -ge "$interval" ] || max=300
    if bash "$SELF" --cycle; then
      delay=$interval
    else
      delay=$((delay * 2))
      [ "$delay" -ge "$interval" ] || delay=$interval
      [ "$delay" -le "$max" ] || delay=$max
    fi
    sleep "$delay" &
    wait $! || true
  done
}

case "${1:-}" in
  "") ship_loop ;;
  --once) ship_cycle 0 ;;
  --cycle) ship_cycle 1 ;;
  *) echo "uso: ship.sh [--once]" >&2; exit 1 ;;
esac
