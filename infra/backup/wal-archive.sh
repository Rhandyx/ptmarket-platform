#!/usr/bin/env bash
# Backups da BD (épico 05/11): archive_command do Postgres + funções comuns dos outros scripts de infra/backup/.
#
# archive_command (infra/postgres/conf/prod.conf): /opt/ptm-backup/wal-archive.sh "%p" "%f"
# Corre DENTRO do contentor do Postgres (que NÃO tem rede de saída), como postgres, com o PGDATA como diretório
# atual. Só escreve na FILA LOCAL (volume próprio, partilhado com o contentor backup-shipper):
#   1. `wal-g wal-push` para uma pasta privada da fila (.staging/), já comprimido (lz4) e cifrado com a chave PÚBLICA
#      OpenPGP do owner (BACKUP_RECIPIENT_KEY_FILE; o VPS nunca tem a privada);
#   2. assinatura (ssh-keygen -Y sign, chave de assinatura própria do VPS, BACKUP_SIGNING_KEY_FILE) de uma
#      "declaração" que liga stream (BACKUP_SFTP_PATH) + caminho lógico + tamanho + sha256 do ficheiro cifrado (+ sha256
#      do segmento em claro); confirmada logo contra o allowed_signers;
#   3. fsync e publicação na fila com `ln` (nunca substitui): primeiro a assinatura, depois os dados.
# Sucesso (exit 0) só com o ficheiro completo, assinado e com fsync na fila. O envio para a Storage Box é do
# backup-shipper (infra/backup/ship.sh), o único contentor com rede para fora.
# Falha: exit 1 + uma linha JSON no stderr (vai para o log do Postgres; o alerta liga-se no cartão 14). Fila acima de
# BACKUP_SPOOL_MAX_MB = falha (o Postgres guarda o WAL em pg_wal e repete).
#
# Os outros scripts fazem `. wal-archive.sh` para usar as funções bk_* (sem correr o archive).
# Configuração: variáveis do ambiente ou, se faltarem, do ficheiro BACKUP_ENV_FILE (omissão
# /etc/ptmarket/backup/backup.env; nomes em infra/env/backup.env.example). O ficheiro é lido, nunca executado.
set -Eeuo pipefail
export LC_ALL=C

BK_VARS="BACKUP_SFTP_HOST BACKUP_SFTP_PORT BACKUP_SFTP_USER BACKUP_SFTP_PATH BACKUP_RECIPIENT BACKUP_RECIPIENT_KEY_FILE BACKUP_SSH_KEY_FILE BACKUP_KNOWN_HOSTS_FILE BACKUP_SPOOL_DIR BACKUP_SPOOL_MAX_MB BACKUP_SIGNING_KEY_FILE BACKUP_ALLOWED_SIGNERS_FILE BACKUP_SHIP_INTERVAL BACKUP_SHIP_MAX_BACKOFF"
BK_EVENT=backup
BK_TMP=
BK_DETAIL=
BK_STAGING=
# Assinaturas: principal e namespace fixos (o allowed_signers restringe a chave a este namespace).
BK_SIG_PRINCIPAL=ptm-backup
BK_SIG_NAMESPACE=ptmarket-backup
BK_SIG_VERSION=ptmarket-backup-v1
# Caminhos lógicos (relativos a BACKUP_SFTP_PATH, iguais na fila e na Storage Box).
BK_REL_RE='^(dump|wal/wal_005|wal/basebackups_005)/[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*$'

# Valor seguro para JSON e para logs: só caracteres inofensivos, uma linha, no máximo 300.
bk_clean() { printf '%s' "$1" | tr '\n\t' '  ' | tr -c 'A-Za-z0-9 ._:/()@,+=#-' '_' | cut -c1-300; }

# bk_log estado [chave valor]... → uma linha JSON (ok no stdout; warning/error no stderr).
bk_log() {
  local status=$1 line
  shift
  line="{\"ts\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"event\":\"$BK_EVENT\",\"status\":\"$status\""
  while [ $# -ge 2 ]; do
    line="$line,\"$1\":\"$(bk_clean "$2")\""
    shift 2
  done
  if [ "$status" = ok ]; then printf '%s}\n' "$line"; else printf '%s}\n' "$line" >&2; fi
}

# bk_fail passo detalhe → linha JSON de erro e exit 1 (nunca > 125: o archiver do Postgres trata esses à parte).
bk_fail() {
  trap - ERR
  bk_log error step "$1" detail "${2:-}"
  exit 1
}

bk_cleanup() {
  if [ -n "$BK_STAGING" ] && [ -d "$BK_STAGING" ]; then rm -rf "$BK_STAGING"; fi
  if [ -n "$BK_TMP" ] && [ -d "$BK_TMP" ]; then rm -rf "$BK_TMP"; fi
}

# bk_init evento — diretório temporário (só nomes, chaves públicas, declarações e saídas de ferramentas) e traps.
bk_init() {
  BK_EVENT=$1
  umask 0027
  trap 'bk_fail unexpected "linha $LINENO, rc $?"' ERR
  trap bk_cleanup EXIT
  BK_TMP=$(mktemp -d /tmp/ptm-backup.XXXXXXXX)
  mkdir -m 0700 "$BK_TMP/gnupg"
  : > "$BK_TMP/gnupg/common.conf"   # sem keyboxd nem agentes: só operações com a chave pública em ficheiro
}

bk_require_postgres_user() {
  [ "$(id -un)" = postgres ] || bk_fail user "correr como postgres (docker exec -u postgres)"
}

bk_valid_path() { # caminho absoluto, sem espaços, sem '.'/'..' nem '//', nunca só '/'
  [[ $1 =~ ^(/[A-Za-z0-9_][A-Za-z0-9._-]*)+$ ]] || return 1
  case "/$1/" in */./* | */../*) return 1 ;; esac
  return 0
}

# Lê o BACKUP_ENV_FILE (NOME=valor; só nomes conhecidos; o ambiente prevalece). Sem validação.
bk_read_env_file() {
  local file=${BACKUP_ENV_FILE:-/etc/ptmarket/backup/backup.env} line name value
  if [ -r "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
      [[ $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || bk_fail config "linha inválida em $file"
      name=${BASH_REMATCH[1]}
      value=${BASH_REMATCH[2]}
      [[ $value =~ ^\"(.*)\"$ ]] && value=${BASH_REMATCH[1]}
      case " $BK_VARS " in *" $name "*) ;; *) bk_fail config "variável desconhecida em $file: $name" ;; esac
      [ -n "${!name:-}" ] || printf -v "$name" '%s' "$value"
    done < "$file"
  elif [ -n "${BACKUP_ENV_FILE:-}" ]; then
    bk_fail config "BACKUP_ENV_FILE ilegível: $file"
  fi
}

# bk_load_config papel — pg (contentor do Postgres: cifrar, assinar, publicar na fila) ou ship (backup-shipper e
# descarga do restauro: sftp).
bk_load_config() {
  local role=$1 v
  bk_read_env_file
  : "${BACKUP_SPOOL_DIR:=/var/lib/ptm-backup-spool}"
  : "${BACKUP_SPOOL_MAX_MB:=20480}"
  : "${BACKUP_ALLOWED_SIGNERS_FILE:=/etc/ptmarket/backup/allowed_signers}"
  [ -n "${BACKUP_SFTP_PATH:-}" ] || bk_fail config "falta BACKUP_SFTP_PATH"
  bk_valid_path "$BACKUP_SFTP_PATH" || bk_fail config "BACKUP_SFTP_PATH inválido (absoluto, sem '..', nunca '/')"
  [[ $BACKUP_SPOOL_MAX_MB =~ ^[0-9]{1,9}$ ]] && [ "$BACKUP_SPOOL_MAX_MB" -ge 64 ] \
    || bk_fail config "BACKUP_SPOOL_MAX_MB inválido (MB, mínimo 64)"
  for v in BACKUP_SPOOL_DIR BACKUP_ALLOWED_SIGNERS_FILE; do
    bk_valid_path "${!v}" || bk_fail config "$v inválido"
  done
  BK_REMOTE=$BACKUP_SFTP_PATH
  if [ "$role" = pg ]; then
    : "${BACKUP_RECIPIENT_KEY_FILE:=/etc/ptmarket/backup/recipient.asc}"
    : "${BACKUP_SIGNING_KEY_FILE:=/etc/ptmarket/backup/signing_key}"
    [ -n "${BACKUP_RECIPIENT:-}" ] || bk_fail config "falta BACKUP_RECIPIENT"
    BACKUP_RECIPIENT=$(printf '%s' "$BACKUP_RECIPIENT" | tr -d ' ' | tr 'a-f' 'A-F')
    [[ $BACKUP_RECIPIENT =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] \
      || bk_fail config "BACKUP_RECIPIENT tem de ser a impressão digital completa (40 ou 64 hex)"
    for v in BACKUP_RECIPIENT_KEY_FILE BACKUP_SIGNING_KEY_FILE; do
      bk_valid_path "${!v}" || bk_fail config "$v inválido"
    done
    return 0
  fi
  : "${BACKUP_SFTP_PORT:=23}"
  : "${BACKUP_SSH_KEY_FILE:=/etc/ptmarket/backup/ssh_key}"
  : "${BACKUP_KNOWN_HOSTS_FILE:=/etc/ptmarket/backup/known_hosts}"
  : "${BACKUP_SHIP_INTERVAL:=15}"
  : "${BACKUP_SHIP_MAX_BACKOFF:=300}"
  for v in BACKUP_SFTP_HOST BACKUP_SFTP_USER; do
    [ -n "${!v:-}" ] || bk_fail config "falta $v"
  done
  [[ $BACKUP_SFTP_HOST =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || bk_fail config "BACKUP_SFTP_HOST inválido"
  [[ $BACKUP_SFTP_PORT =~ ^[0-9]{1,5}$ ]] && [ "$BACKUP_SFTP_PORT" -ge 1 ] && [ "$BACKUP_SFTP_PORT" -le 65535 ] \
    || bk_fail config "BACKUP_SFTP_PORT inválido"
  [[ $BACKUP_SFTP_USER =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || bk_fail config "BACKUP_SFTP_USER inválido"
  for v in BACKUP_SHIP_INTERVAL BACKUP_SHIP_MAX_BACKOFF; do
    [[ ${!v} =~ ^[0-9]{1,4}$ ]] && [ "${!v}" -ge 1 ] && [ "${!v}" -le 3600 ] || bk_fail config "$v inválido (1–3600 s)"
  done
  for v in BACKUP_SSH_KEY_FILE BACKUP_KNOWN_HOSTS_FILE; do
    bk_valid_path "${!v}" || bk_fail config "$v inválido"
  done
  BK_SSH_OPTS=(-F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes
    -o "UserKnownHostsFile=$BACKUP_KNOWN_HOSTS_FILE" -o GlobalKnownHostsFile=/dev/null -o UpdateHostKeys=no
    -o IdentitiesOnly=yes -o "IdentityFile=$BACKUP_SSH_KEY_FILE" -o IdentityAgent=none
    -o PubkeyAuthentication=yes -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no
    -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR)
}

# A chave de cifra tem de ser exatamente a pública do owner (BACKUP_RECIPIENT), utilizável para cifrar, e nunca a
# privada.
bk_check_recipient() {
  local f=$BACKUP_RECIPIENT_KEY_FILE out fpr pub
  [ -r "$f" ] || bk_fail recipient "BACKUP_RECIPIENT_KEY_FILE ilegível"
  out=$(gpg --homedir "$BK_TMP/gnupg" --batch --no-autostart --with-colons --show-keys "$f" 2>/dev/null) \
    || bk_fail recipient "BACKUP_RECIPIENT_KEY_FILE não é uma chave OpenPGP"
  if grep -Eq '^(sec|ssb):' <<<"$out"; then
    bk_fail recipient "BACKUP_RECIPIENT_KEY_FILE contém a chave PRIVADA: no VPS só pode estar a pública"
  fi
  [ "$(grep -c '^pub:' <<<"$out" || true)" = 1 ] || bk_fail recipient "BACKUP_RECIPIENT_KEY_FILE tem de ter uma só chave"
  pub=$(grep '^pub:' <<<"$out")
  fpr=$(awk -F: '/^pub:/{p=1; next} p && /^fpr:/{print $10; exit}' <<<"$out")
  [ "$fpr" = "$BACKUP_RECIPIENT" ] || bk_fail recipient "a impressão digital da chave não é a de BACKUP_RECIPIENT"
  case "$(cut -d: -f2 <<<"$pub")" in r | e) bk_fail recipient "chave revogada ou expirada" ;; esac
  [[ $(cut -d: -f12 <<<"$pub") == *E* ]] || bk_fail recipient "a chave não tem uma subchave de cifra válida"
}

# A chave de assinatura (SSH ed25519, só deste uso) tem de estar no allowed_signers com o principal fixo.
bk_check_signer() {
  local pub
  [ -r "$BACKUP_SIGNING_KEY_FILE" ] || bk_fail signer "BACKUP_SIGNING_KEY_FILE ilegível"
  [ -r "$BACKUP_ALLOWED_SIGNERS_FILE" ] || bk_fail signer "BACKUP_ALLOWED_SIGNERS_FILE ilegível"
  pub=$(ssh-keygen -y -P '' -f "$BACKUP_SIGNING_KEY_FILE" 2>/dev/null | cut -d' ' -f1,2) \
    || bk_fail signer "BACKUP_SIGNING_KEY_FILE não é uma chave privada SSH sem passphrase"
  [[ $pub =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+$ ]] || bk_fail signer "a chave de assinatura tem de ser ed25519"
  grep -E "^$BK_SIG_PRINCIPAL[[:space:]]" "$BACKUP_ALLOWED_SIGNERS_FILE" | grep -qF -- "$pub" \
    || bk_fail signer "a chave de assinatura não está no allowed_signers (principal $BK_SIG_PRINCIPAL)"
}

# Cifra o stdin para a chave pública (em fluxo; nada em claro no disco).
bk_encrypt() {
  gpg --homedir "$BK_TMP/gnupg" --batch --no-autostart --no-tty --quiet --trust-model always \
    --compress-algo none --recipient-file "$BACKUP_RECIPIENT_KEY_FILE" --encrypt --output -
}

# bk_walg prefixo-local comando... — wal-g com ambiente limpo (sem ~/.walg.json nem variáveis herdadas) e só o
# armazenamento local cifrado (uma pasta privada da fila).
bk_walg() {
  local prefix=$1
  shift
  timeout "${BK_WALG_TIMEOUT:-600}" env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$BK_TMP" LANG=C.UTF-8 \
    PGHOST=/var/run/postgresql PGPORT=5432 PGUSER=postgres PGDATABASE=postgres \
    WALG_FILE_PREFIX="$prefix" WALG_PGP_KEY_PATH="$BACKUP_RECIPIENT_KEY_FILE" \
    WALG_COMPRESSION_METHOD=lz4 wal-g "$@"
}

# ---- Assinaturas ----------------------------------------------------------------------------------------------------
# Ficheiro <dados>.sig = declaração (estas 6 linhas, por esta ordem) + assinatura SSH (ssh-keygen -Y sign) dela:
#   ptmarket-backup-v1
#   stream <BACKUP_SFTP_PATH>
#   path <caminho lógico, ex.: wal/wal_005/000000010000000000000003.lz4>
#   size <bytes do ficheiro cifrado>
#   sha256 <sha256 do ficheiro cifrado>
#   source-sha256 <sha256 do segmento WAL em claro, ou ->
# Um ficheiro verdadeiro com outro nome, de outro stream ou alterado falha a verificação.

# bk_statement ficheiro caminho-lógico sha256-origem → declaração no stdout.
bk_statement() {
  printf '%s\nstream %s\npath %s\nsize %s\nsha256 %s\nsource-sha256 %s\n' "$BK_SIG_VERSION" "$BACKUP_SFTP_PATH" "$2" \
    "$(stat -c %s "$1")" "$(sha256sum < "$1" | cut -c1-64)" "$3"
}

# bk_sign ficheiro caminho-lógico [sha256-origem] → cria <ficheiro>.sig e confirma-o contra o allowed_signers.
bk_sign() {
  local f=$1 rel=$2 src=${3:--}
  bk_statement "$f" "$rel" "$src" > "$BK_TMP/sign.st"
  ssh-keygen -Y sign -q -f "$BACKUP_SIGNING_KEY_FILE" -n "$BK_SIG_NAMESPACE" < "$BK_TMP/sign.st" \
    > "$BK_TMP/sign.sig" 2>"$BK_TMP/sign.err" || bk_fail sign "$rel: $(grep . "$BK_TMP/sign.err" | tail -n1 || true)"
  cat "$BK_TMP/sign.st" "$BK_TMP/sign.sig" > "$f.sig"
  bk_verify "$f" "$rel" "$f.sig" || bk_fail sign "$BK_DETAIL"
}

# bk_verify ficheiro caminho-lógico assinatura → 0 se a assinatura, por uma chave do BACKUP_ALLOWED_SIGNERS_FILE
# (principal e namespace fixos), cobre exatamente este stream, este caminho e este conteúdo. Senão BK_DETAIL e 1.
bk_verify() {
  local f=$1 rel=$2 sig=$3 st="$BK_TMP/verify.st" blk="$BK_TMP/verify.blk"
  BK_DETAIL=""
  [[ $rel =~ $BK_REL_RE ]] || { BK_DETAIL="$rel: caminho inesperado"; return 1; }
  [ -f "$f" ] && [ ! -L "$f" ] || { BK_DETAIL="$rel: ficheiro em falta"; return 1; }
  [ -f "$sig" ] && [ ! -L "$sig" ] || { BK_DETAIL="$rel: sem assinatura"; return 1; }
  [ "$(stat -c %s "$sig")" -le 4096 ] || { BK_DETAIL="$rel: assinatura inválida (tamanho)"; return 1; }
  head -n 6 "$sig" > "$st"
  tail -n +7 "$sig" > "$blk"
  bk_statement "$f" "$rel" - | head -n 5 > "$BK_TMP/verify.exp"
  head -n 5 "$st" | cmp -s - "$BK_TMP/verify.exp" \
    || { BK_DETAIL="$rel: a declaração assinada não corresponde ao nome/conteúdo"; return 1; }
  sed -n 6p "$st" | grep -Eqx 'source-sha256 ([0-9a-f]{64}|-)' \
    || { BK_DETAIL="$rel: declaração inválida"; return 1; }
  [ "$(head -n 1 "$blk")" = '-----BEGIN SSH SIGNATURE-----' ] && [ "$(tail -n 1 "$blk")" = '-----END SSH SIGNATURE-----' ] \
    || { BK_DETAIL="$rel: assinatura inválida (formato)"; return 1; }
  ssh-keygen -Y verify -f "$BACKUP_ALLOWED_SIGNERS_FILE" -I "$BK_SIG_PRINCIPAL" -n "$BK_SIG_NAMESPACE" -s "$blk" \
    < "$st" >/dev/null 2>&1 || { BK_DETAIL="$rel: assinatura inválida"; return 1; }
  return 0
}

# Linha source-sha256 de uma assinatura (reconhece o mesmo segmento WAL cifrado duas vezes).
bk_sig_source() { sed -n 's/^source-sha256 \([0-9a-f]\{64\}\)$/\1/p' "$1" | head -n1; }

# ---- Fila local (volume partilhado com o backup-shipper) ------------------------------------------------------------
# Dono postgres (uid/gid 999); ficheiros 0640. O entrypoint do compose cria a estrutura: raiz e wal/ 0750 (o shipper,
# grupo 999, não cria nada lá), .staging/ 0700, wal/basebackups_005, wal/wal_005, dump/ e as pastas de
# cada base 0770. Nas pastas 0770 o shipper apaga o que enviou, mas também PODE criar ficheiros e ligações simbólicas:
# por isso este lado recusa ligações simbólicas em cada componente do caminho e só aceita um "já publicado" que seja
# um ficheiro normal com uma assinatura válida.
# .staging/ (0700, só do postgres) tem o que ainda não está assinado; o shipper ignora tudo o que começa por '.'.

# bk_spool_init tipo → BK_STAGING privada; recusa se a fila passou de BACKUP_SPOOL_MAX_MB.
bk_spool_init() {
  local kind=$1 used
  [ -d "$BACKUP_SPOOL_DIR" ] && [ -w "$BACKUP_SPOOL_DIR" ] || bk_fail spool "fila $BACKUP_SPOOL_DIR em falta ou sem escrita"
  bk_spool_nolink .staging
  mkdir -p -m 0700 "$BACKUP_SPOOL_DIR/.staging"
  bk_spool_nolink .staging
  used=$(du -sm "$BACKUP_SPOOL_DIR" 2>/dev/null | cut -f1 || true)
  if [ -n "$used" ] && [ "$used" -ge "$BACKUP_SPOOL_MAX_MB" ]; then
    bk_fail spool_full "fila com ${used} MB >= BACKUP_SPOOL_MAX_MB=${BACKUP_SPOOL_MAX_MB} (Storage Box ou shipper parados?)"
  fi
  # Restos de execuções interrompidas: o archiver é um só; base e dump saem ao fim de um dia.
  if [ "$kind" = wal ]; then
    find "$BACKUP_SPOOL_DIR/.staging" -mindepth 1 -maxdepth 1 -name 'wal-*' -exec rm -rf {} +
  else
    find "$BACKUP_SPOOL_DIR/.staging" -mindepth 1 -maxdepth 1 -name "$kind-*" -mmin +1440 -exec rm -rf {} +
  fi
  # Pastas vazias de bases já enviados (o shipper também as apaga; isto é só arrumação).
  if [ "$kind" = base ] && [ -d "$BACKUP_SPOOL_DIR/wal/basebackups_005" ] && [ ! -L "$BACKUP_SPOOL_DIR/wal/basebackups_005" ]; then
    find "$BACKUP_SPOOL_DIR/wal/basebackups_005" -mindepth 1 -depth -type d -empty -mmin +60 -delete 2>/dev/null || true
  fi
  BK_STAGING=$(mktemp -d "$BACKUP_SPOOL_DIR/.staging/$kind-XXXXXXXX")
}

# bk_spool_nolink caminho-lógico → falha se a fila ou algum componente existente do caminho for uma ligação simbólica.
bk_spool_nolink() {
  local p=$BACKUP_SPOOL_DIR c parts
  [ ! -L "$p" ] || bk_fail spool "a fila é uma ligação simbólica"
  IFS=/ read -ra parts <<<"$1"
  for c in "${parts[@]}"; do
    p="$p/$c"
    [ ! -L "$p" ] || bk_fail spool "ligação simbólica na fila: $p"
  done
}

# bk_spool_published caminho-lógico → 0 só se já estiver na fila um ficheiro normal com uma assinatura válida.
bk_spool_published() {
  local q=$BACKUP_SPOOL_DIR/$1
  [ -f "$q" ] && [ ! -L "$q" ] && [ -f "$q.sig" ] && [ ! -L "$q.sig" ] && bk_verify "$q" "$1" "$q.sig"
}

# bk_spool_mkdir caminho-lógico-da-pasta → cria cada componente na fila com 0770.
bk_spool_mkdir() {
  local p=$BACKUP_SPOOL_DIR c parts
  [ ! -L "$p" ] || bk_fail spool "a fila é uma ligação simbólica"
  IFS=/ read -ra parts <<<"$1"
  for c in "${parts[@]}"; do
    p="$p/$c"
    [ ! -L "$p" ] || bk_fail spool "ligação simbólica na fila: $p"
    [ -d "$p" ] || mkdir -m 0770 "$p" 2>/dev/null || { [ -d "$p" ] && [ ! -L "$p" ]; } \
      || bk_fail spool "não foi possível criar $p"
  done
}

# bk_publish pasta-staging prefixo [sha256-origem] → assina e publica na fila cada ficheiro da pasta como
# <prefixo>/<caminho relativo>; os sentinelas do WAL-G por último. Por ficheiro: assinatura → fsync → ln (nunca
# substitui) da assinatura e depois dos dados → fsync da pasta. Um nome que já esteja na fila fica como está (é o
# mesmo segmento, já completo).
bk_publish() {
  local src=$1 prefix=$2 srcsum=${3:--} list="$BK_TMP/publish.list" f rel q d
  (cd "$src" && find . -type f -printf '%P\n') > "$BK_TMP/publish.all"
  { grep -v '_backup_stop_sentinel\.json$' "$BK_TMP/publish.all" | sort || true
    grep '_backup_stop_sentinel\.json$' "$BK_TMP/publish.all" | sort || true; } > "$list"
  while IFS= read -r f; do
    rel="$prefix/$f"
    [[ $rel =~ $BK_REL_RE ]] && [[ $f != *.sig ]] || bk_fail publish "nome inesperado: $f"
    q="$BACKUP_SPOOL_DIR/$rel"
    bk_spool_nolink "$(dirname "$rel")"
    if bk_spool_published "$rel"; then
      rm -f -- "$src/$f"
      continue
    fi
    rm -f -- "$q"   # um ficheiro ou ligação plantado sem assinatura válida não conta (pasta do postgres)
    bk_sign "$src/$f" "$rel" "$srcsum"
    chmod 0640 "$src/$f" "$src/$f.sig"
    sync -- "$src/$f" "$src/$f.sig"
    d=$(dirname "$rel")
    bk_spool_mkdir "$d"
    rm -f -- "$q.sig"   # resto de uma publicação interrompida (uma assinatura sem dados nunca é enviada)
    ln -- "$src/$f.sig" "$q.sig"
    ln -- "$src/$f" "$q"
    sync -- "$BACKUP_SPOOL_DIR/$d"
    rm -f -- "$src/$f" "$src/$f.sig"
  done < "$list"
}

# ---- SFTP (só no backup-shipper e na descarga do restauro) ----------------------------------------------------------

# bk_sftp ficheiro-batch → 0/≠0; stdout em $BK_TMP/sftp.out; em erro, BK_DETAIL = última linha do stderr.
bk_sftp() {
  local rc=0
  sftp "${BK_SSH_OPTS[@]}" -P "$BACKUP_SFTP_PORT" -b "$1" "$BACKUP_SFTP_USER@$BACKUP_SFTP_HOST" \
    >"$BK_TMP/sftp.out" 2>"$BK_TMP/sftp.err" </dev/null || rc=$?
  if [ "$rc" != 0 ]; then
    # A causa (chave recusada, host desconhecido, rede) e não o "Connection closed" que vem depois.
    BK_DETAIL=$(grep -E 'Permission denied|Host key|IDENTIFICATION HAS CHANGED|Could not resolve|Connection refused|timed out|No route|Failure|denied' \
                  "$BK_TMP/sftp.err" | tail -n1 || true)
    [ -n "$BK_DETAIL" ] || BK_DETAIL=$(grep -v '^remote delete .*No such file' "$BK_TMP/sftp.err" | grep . | tail -n1 || true)
    BK_DETAIL="sftp rc=$rc: $BK_DETAIL"
    printf '%s' "$BK_DETAIL" > "$BK_TMP/sftp.detail"
  fi
  return "$rc"
}

# Detalhe do último erro do sftp (também quando o bk_sftp correu num subshell, ex.: x=$(bk_sftp_ls ...)).
bk_last_detail() { cat "$BK_TMP/sftp.detail" 2>/dev/null || true; }

# Linhas "-mkdir" para cada componente de um caminho absoluto (ignoram "já existe").
bk_mkdir_lines() {
  local p="" c rest=${1#/}
  while [ -n "$rest" ]; do
    c=${rest%%/*}
    p="$p/$c"
    printf -- '-mkdir %s\n' "$p"
    if [ "$rest" = "$c" ]; then rest=""; else rest=${rest#*/}; fi
  done
}

# bk_sftp_ls dir-remoto [l] → um nome (sem caminho) por linha; com "l", "tipo nome" (tipo d ou -).
# Pasta inexistente = lista vazia.
bk_sftp_ls() {
  local dir=$1 mode=${2:-}
  if [ "$mode" = l ]; then printf -- '-ls -l %s\n' "$dir"; else printf -- '-ls -1 %s\n' "$dir"; fi > "$BK_TMP/ls.batch"
  bk_sftp "$BK_TMP/ls.batch" || return 1
  if [ "$mode" = l ]; then
    { grep -v '^sftp> ' "$BK_TMP/sftp.out" || true; } | awk -v d="$dir/" '{n=$NF; if (index(n, d) == 1) n = substr(n, length(d) + 1);
      if (n != "." && n != "..") print substr($1, 1, 1), n}'
  else
    { grep -v '^sftp> ' "$BK_TMP/sftp.out" || true; } | awk -v d="$dir/" '{n=$0; if (index(n, d) == 1) n = substr(n, length(d) + 1);
      if (n != "." && n != "..") print n}'
  fi
}

bk_archive_main() {
  [ $# -eq 2 ] || { echo "uso: wal-archive.sh <%p> <%f>" >&2; exit 1; }
  bk_init backup_wal
  local p=$1 f=$2 src
  [[ $f =~ ^([0-9A-F]{24}(\.partial)?|[0-9A-F]{24}\.[0-9A-F]{8}\.backup|[0-9A-F]{8}\.history)$ ]] \
    || bk_fail args "nome de WAL inesperado: $f"
  [ -f "$p" ] || bk_fail args "ficheiro de WAL inexistente: $f"
  bk_load_config pg
  # Já publicado (o Postgres repete um archive que acabou mas cujo .done se perdeu): o da fila é o mesmo segmento.
  bk_spool_nolink wal/wal_005
  if bk_spool_published "wal/wal_005/$f.lz4"; then exit 0; fi
  bk_check_recipient
  bk_check_signer
  bk_spool_init wal
  src=$(sha256sum < "$p" | cut -c1-64)
  bk_walg "$BK_STAGING" wal-push "$p" >"$BK_TMP/walg.log" 2>&1 \
    || bk_fail walg_push "$f: $(grep . "$BK_TMP/walg.log" | tail -n1 || true)"
  [ -f "$BK_STAGING/wal_005/$f.lz4" ] || bk_fail walg_push "$f: o wal-g não escreveu wal_005/$f.lz4"
  bk_publish "$BK_STAGING" wal "$src"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  bk_archive_main "$@"
fi
