#!/usr/bin/env bash
# Backups da BD (épico 05/11): restauro para um volume VAZIO, a partir da Storage Box. Corre no host de restauro (só
# precisa de docker e bash); o trabalho é feito em contentores descartáveis:
#   restore.sh dump --key <privada.asc> --allowed-signers <allowed_signers> --volume <volume> [--name ptmarket-AAAAMMDDTHHMMSSZ]
#   restore.sh pitr --key <privada.asc> --allowed-signers <allowed_signers> --volume <volume> --target-time '2026-12-05 10:00:00+00'
# Opções comuns: --config-dir (omissão /etc/ptmarket/backup/shipper: backup.env, ssh_key, known_hosts deste host)
#                --image (omissão ptmarket/postgres:18.1-pgaudit) --shipper-image (omissão ptmarket/backup-shipper:1)
#                --network (rede com acesso à Storage Box; omissão bridge) --timeout (segundos da recuperação PITR;
#                omissão 3600).
# --allowed-signers: a cópia do OWNER (cofre, junto da chave privada; 0644), nunca a que venha da Storage Box.
# Passphrase da chave privada: BACKUP_KEY_PASSPHRASE no ambiente ou pedida no terminal (nunca no argv nem em -e).
# Anti-recuo: sem --name, um dump com mais de BACKUP_RESTORE_MAX_DUMP_AGE_H (omissão 26) horas, ou um base com mais de
# BACKUP_RESTORE_MAX_BASE_AGE_H (omissão 192) horas antes do alvo, é recusado sem --allow-old; o nome e a idade do
# escolhido saem sempre numa linha JSON, e a timeline final da recuperação também (aviso se não for a mais alta).
#
# Fases:
#   1. descarga — contentor da imagem do shipper, COM rede e SEM a chave: sftp (known_hosts fixado) só de ficheiros
#      cifrados e das assinaturas para um volume temporário; verifica TODAS as assinaturas (stream + caminho +
#      conteúdo) contra o allowed_signers dado e falha fechado (ficheiro sem assinatura válida = recusa);
#   2. restauro — contentor da imagem do Postgres SEM rede. A chave privada e a passphrase chegam pelo stdin a um
#      tmpfs só do root (0700): nunca no ambiente do contentor, em `docker inspect`, em disco ou ao alcance do
#      utilizador postgres. Volta a verificar todas as assinaturas ANTES de decifrar seja o que for.
#      dump — initdb + globais (sem passwords) + pg_restore --create da BD ptmarket; o dump decifrado (gpg do root) só
#             passa em pipe para o psql/pg_restore do postgres;
#      pitr — wal-g backup-fetch (root) do último base acabado antes do alvo; o postgresql.auto.conf do backup (e um
#             standby.signal/recovery.signal) vai para /var/lib/postgresql/ptm-restore/ (quarentena, fora do PGDATA)
#             e fica um vazio; a recuperação corre com uma configuração mínima própria (sem ssl_passphrase_command,
#             archive_mode=off, só pgaudit, hba/ident próprios) e restore_command = este script (__wal), que verifica
#             a assinatura de cada segmento e pede a decifra a um ajudante root (wal-g wal-fetch) por um tmpfs.
#             Assinatura inválida = exit 126: a recuperação ABORTA (nunca acaba mais cedo em silêncio).
#             recovery_target_action=promote; fica uma timeline nova.
# Depois: subir o compose de produção com PTM_PG_VOLUME=<volume> (ver infra/README.md, "Backups"). Falha: exit 1 +
# linha JSON no stderr; o volume criado por este script é apagado.
set -euo pipefail
export LC_ALL=C

if [ "${1:-}" = __fetch ] || [ "${1:-}" = __restore ] || [ "${1:-}" = __wal ] || [ "${1:-}" = __helper ]; then
  # ===== Dentro dos contentores descartáveis (bash 5 das imagens) ===================================================
  phase=$1
  mode=${2:-}
  arg=${3:-}
  # shellcheck source=wal-archive.sh
  . /opt/ptm-backup/wal-archive.sh
  STAGE=/staging         # data/<caminho lógico>, sig/<caminho lógico>.sig, STREAM, NAME
  W=$STAGE/data/wal      # WALG_FILE_PREFIX
  X=/run/ptm-xchg        # pedidos do restore_command ao ajudante (tmpfs)
  K=/run/ptm-key         # chave privada + passphrase (tmpfs 0700 do root)
  RC=/run/ptm-recovery   # configuração mínima da recuperação + cópia do allowed_signers
  WAL_RE='^([0-9A-F]{24}(\.partial)?|[0-9A-F]{24}\.[0-9A-F]{8}\.backup|[0-9A-F]{8}\.history)$'

  # Verifica toda a descarga; falha fechado. Ligações simbólicas, ficheiros especiais e sem assinatura = recusa.
  # verify_stage [strict|lenient] — strict: qualquer ficheiro sem assinatura válida aborta. lenient (descarga do
  # PITR): um ficheiro extra que falhe sai da descarga com aviso e fica em REJECTED; se for preciso ao restauro (um
  # ficheiro do base escolhido, um segmento pedido pela recuperação) o restauro falha fechado nesse momento.
  verify_stage() {
    local mode=${1:-strict} n=0 f
    [ -z "$(find "$STAGE" -type l -print -quit)" ] || bk_fail verify "ligações simbólicas na descarga"
    [ -z "$(find "$STAGE/data" ! -type f ! -type d -print -quit)" ] || bk_fail verify "ficheiros especiais na descarga"
    (cd "$STAGE/data" && find . -type f -printf '%P\n') | sort > "$BK_TMP/stage.list"
    while IFS= read -r f; do
      if bk_verify "$STAGE/data/$f" "$f" "$STAGE/sig/$f.sig"; then
        n=$((n + 1))
        continue
      fi
      [ "$mode" = lenient ] || bk_fail verify "$BK_DETAIL"
      bk_log warning step ignored detail "$BK_DETAIL (fora da descarga; recusado se for preciso)"
      echo "$f" >> "$STAGE/REJECTED"
      rm -f -- "$STAGE/data/$f" "$STAGE/sig/$f.sig"
    done < "$BK_TMP/stage.list"
    [ "$n" -gt 0 ] || bk_fail verify "nada descarregado com assinatura válida"
    BK_VERIFIED=$n
  }

  # wal_check segmento → 0 verificado; 1 inexistente (fim normal do WAL); 2 recusado (BK_DETAIL); 3 rejeitado na
  # descarga (sem assinatura válida na Storage Box).
  wal_check() {
    local f=$1 c e
    for c in "$W/wal_005/$f".*; do
      [ -f "$c" ] && [ ! -L "$c" ] || continue   # pastas plantadas não contam
      e=${c#"$W/wal_005/$f."}
      [[ $e =~ ^[a-z0-9]+$ ]] || continue   # outro nome (ex.: <seg>.00000028.backup.lz4)
      [ "$e" = lz4 ] || { BK_DETAIL="$f: compressão inesperada ($e)"; return 2; }
    done
    if [ -s "$STAGE/REJECTED" ] && grep -qx "wal/wal_005/$f.lz4" "$STAGE/REJECTED"; then
      BK_DETAIL="$f: na Storage Box sem assinatura válida (tratado como inexistente)"
      return 3
    fi
    [ -f "$W/wal_005/$f.lz4" ] || return 1
    bk_verify "$W/wal_005/$f.lz4" "wal/wal_005/$f.lz4" "$STAGE/sig/wal/wal_005/$f.lz4.sig" || return 2
    return 0
  }

  # Troca com o ajudante: req/ do postgres (só nomes de pedidos); out/ do root 0755 (respostas 0644, só leitura para o
  # postgres); work/ do root 0700 (saída do wal-g). O root nunca escreve nem faz chown em caminhos do postgres.
  xchg_setup() {
    install -d -o root -g root -m 0755 "$X/out"
    install -d -o root -g root -m 0700 "$X/work"
    install -d -o postgres -g postgres -m 0700 "$X/req"
  }
  # wal-g só como root, com a chave no tmpfs e a passphrase só no ambiente deste processo. Sem prefetch:
  # WALG_DOWNLOAD_CONCURRENCY=1 (o wal-fetch só faz prefetch com concorrência > 1); e o diretório de prefetch, se
  # existisse, ficaria em work/ (root 0700).
  walg_dec() {
    env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$X/work" LANG=C.UTF-8 WALG_FILE_PREFIX="$W" \
      WALG_DOWNLOAD_CONCURRENCY=1 WALG_PREFETCH_DIR="$X/work/prefetch" \
      WALG_PGP_KEY_PATH="$K/key.asc" WALG_PGP_KEY_PASSPHRASE="$(cat "$K/pass")" wal-g "$@"
  }
  # Ajudante root: decifra só segmentos com assinatura válida, um pedido de cada vez; os nomes vêm de req/ (do
  # postgres) e são validados; a resposta é feita em work/ e só depois movida para out/.
  helper_loop() {
    local r f
    trap - ERR EXIT
    set +e
    while [ ! -e "$X/stop" ]; do
      for r in "$X"/req/*; do
        [ -e "$r" ] || [ -L "$r" ] || continue
        f=${r##*/}
        rm -f -- "$r"
        if [[ $f == *.done ]]; then
          f=${f%.done}
          [[ $f =~ $WAL_RE ]] && rm -f -- "$X/out/$f" "$X/out/$f.err"
          continue
        fi
        [[ $f =~ $WAL_RE ]] || continue
        rm -f -- "$X/out/$f" "$X/out/$f.err" "$X/work/$f"
        if wal_check "$f" && walg_dec wal-fetch "$f" "$X/work/$f" >>"$X/work/helper.log" 2>&1 \
           && [ -f "$X/work/$f" ] && [ ! -L "$X/work/$f" ]; then
          chmod 0644 "$X/work/$f"
          mv -f -- "$X/work/$f" "$X/out/$f"
        else
          rm -f -- "$X/work/$f"
          : > "$X/out/$f.err"
        fi
      done
      sleep 0.1
    done
  }

  # Um <nome>.conflict-<sha8>[-n] (enviado pelo shipper quando o nome normal já existia na Storage Box) substitui o
  # nome normal se este não tiver assinatura válida; a cópia de conflito tem de ser válida para o nome normal.
  resolve_conflicts() {
    local d=$1 c relc orig
    (cd "$d" && find . -type f -printf '%P\n') | grep -E '\.conflict-[0-9a-f]{8}(-[0-9]+)?$' | sort > "$BK_TMP/conflicts" || true
    while IFS= read -r relc; do
      orig=${relc%.conflict-*}
      if ! bk_verify "$d/$relc" "$orig" "$STAGE/sig/$relc.sig"; then
        bk_log warning step conflict detail "$relc: cópia de conflito sem assinatura válida, descartada"
        rm -f -- "$d/$relc" "$STAGE/sig/$relc.sig"
        continue
      fi
      if [ -f "$d/$orig" ] && bk_verify "$d/$orig" "$orig" "$STAGE/sig/$orig.sig"; then
        rm -f -- "$d/$relc" "$STAGE/sig/$relc.sig"
      else
        rm -rf -- "$d/$orig" "$STAGE/sig/$orig.sig"
        mkdir -p "$STAGE/sig/$(dirname "$orig")"
        mv -- "$d/$relc" "$d/$orig"
        mv -- "$STAGE/sig/$relc.sig" "$STAGE/sig/$orig.sig"
        bk_log warning step conflict detail "$orig: usada a cópia de conflito $relc (o nome normal não tinha assinatura válida)"
      fi
    done < "$BK_TMP/conflicts"
  }

  # idade em horas (arredondada para baixo) entre duas datas epoch.
  age_h() { echo $(( ($1 - $2) / 3600 )); }

  if [ "$phase" = __wal ]; then
    # restore_command (como postgres, sem chave). Qualquer erro = exit 126 (a recuperação aborta); 1 = não existe.
    f=$mode
    p=$arg
    BK_EVENT=backup_restore_wal
    wal_fail() { trap - ERR; bk_log error step "$1" detail "$2"; exit 126; }
    trap 'wal_fail unexpected "linha $LINENO"' ERR
    BK_TMP=$(mktemp -d /tmp/ptm-wal.XXXXXXXX)
    trap 'rm -rf "$BK_TMP"' EXIT
    BACKUP_ALLOWED_SIGNERS_FILE=$RC/allowed_signers
    BACKUP_SFTP_PATH=$(cat "$STAGE/STREAM")
    [[ $f =~ $WAL_RE ]] || wal_fail args "nome de WAL inesperado: $f"
    rc=0
    wal_check "$f" || rc=$?
    [ "$rc" != 1 ] || exit 1
    # Rejeitado na descarga = inexistente: se for preciso antes do alvo, o Postgres falha ("recovery ended before
    # configured recovery target was reached"); depois do alvo (leitura antecipada) não estraga um restauro bom.
    # ATENÇÃO: isto depende de o alvo (--target-time) ser obrigatório. Num futuro modo latest/immediate, falhar se
    # REJECTED tiver segmentos (salvo --allow-old), porque aí "inexistente" acabaria a recuperação mais cedo em silêncio.
    if [ "$rc" = 3 ]; then bk_log warning step wal_rejected detail "$BK_DETAIL"; exit 1; fi
    [ "$rc" = 0 ] || wal_fail verify "$BK_DETAIL"
    : > "$X/req/$f"
    for _ in $(seq 1 3000); do
      if [ -f "$X/out/$f" ] && [ ! -L "$X/out/$f" ]; then
        cp -- "$X/out/$f" "$p"
        : > "$X/req/$f.done"
        exit 0
      fi
      if [ -e "$X/out/$f.err" ]; then
        : > "$X/req/$f.done"
        wal_fail decrypt "$f: o ajudante recusou ou não conseguiu decifrar"
      fi
      sleep 0.1
    done
    wal_fail decrypt "$f: o ajudante não respondeu em 300 s"
  fi

  bk_init backup_restore

  if [ "$phase" = __helper ]; then
    # Só o ajudante (prova de que um postgres malicioso não chega à chave por out/ ou work/).
    BACKUP_ALLOWED_SIGNERS_FILE=$RC/allowed_signers
    BACKUP_SFTP_PATH=$(cat "$STAGE/STREAM")
    xchg_setup
    helper_loop
    exit 0
  fi

  if [ "$phase" = __fetch ]; then
    umask 022   # o contentor de restauro (root e postgres) lê a descarga
    bk_load_config ship
    BACKUP_ALLOWED_SIGNERS_FILE=/run/ptm-restore/allowed_signers
    [ -r "$BACKUP_ALLOWED_SIGNERS_FILE" ] || bk_fail config "--allowed-signers ilegível no contentor (tem de ser 0644)"
    D=$STAGE/dl
    mkdir -p "$D"
    if [ "$mode" = dump ]; then
      lnames=$(bk_sftp_ls "$BK_REMOTE/dump" l) || bk_fail sftp "listar dumps: $(bk_last_detail)"
      # Só ficheiros normais; uma pasta (ou outra coisa) plantada com um nome de dump é ignorada com aviso.
      names=$(awk '$1 == "-" {print $2}' <<<"$lnames")
      awk '$1 != "-" {print $2}' <<<"$lnames" | grep '^ptmarket-' | while IFS= read -r x; do
        bk_log warning step not_a_file detail "dump/$x não é um ficheiro: ignorado"
      done || true
      if [ -z "$arg" ]; then
        # O mais recente com o par completo; se não tiver assinaturas válidas o restauro recusa (nunca recua sozinho).
        arg=$(printf '%s\n' "$names" | sed -nE 's/^(ptmarket-[0-9]{8}T[0-9]{6}Z)\.dump\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?$/\1/p' | sort -u \
              | while IFS= read -r c; do
                  if grep -Eq "^$c\.globals\.sql\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?\$" <<<"$names"; then echo "$c"; fi
                done | tail -n1)
        [ -n "$arg" ] || bk_fail fetch "nenhum dump completo em $BK_REMOTE/dump"
        # Anti-recuo: sem --name, um dump mais velho do que BACKUP_RESTORE_MAX_DUMP_AGE_H (omissão 26 h) é recusado
        # sem --allow-old (os mais recentes podem ter sido apagados na Storage Box).
        e=$(date -u -d "${arg:9:4}-${arg:13:2}-${arg:15:2} ${arg:18:2}:${arg:20:2}:${arg:22:2}" +%s) \
          || bk_fail fetch "data ilegível no nome $arg"
        age=$(age_h "$(date -u +%s)" "$e")
        max=${BACKUP_RESTORE_MAX_DUMP_AGE_H:-26}
        [[ $max =~ ^[0-9]{1,6}$ ]] || bk_fail args "BACKUP_RESTORE_MAX_DUMP_AGE_H inválido"
        bk_log ok phase choose dump "$arg" age_h "$age"
        if [ "$age" -ge "$max" ] && [ "${RESTORE_ALLOW_OLD:-0}" != 1 ]; then
          bk_fail old "o dump mais recente ($arg) tem ${age} h (> ${max} h): recusado sem --allow-old (dumps recentes apagados?)"
        fi
      fi
      dumpre="^$arg\.(dump|globals\.sql)\.gpg(\.conflict-[0-9a-f]{8}(-[0-9]+)?)?\$"
      grep -Eq "^$arg\.dump\.gpg" <<<"$names" && grep -Eq "^$arg\.globals\.sql\.gpg" <<<"$names" \
        || bk_fail fetch "dump $arg incompleto ou inexistente"
      mkdir -p "$D/dump"
      { grep -E "$dumpre" <<<"$names" || true; } | while IFS= read -r x; do
        printf -- '-get %s %s\n-get %s %s\n' "$BK_REMOTE/dump/$x" "$D/dump/$x" "$BK_REMOTE/dump/$x.sig" "$D/dump/$x.sig"
      done > "$BK_TMP/get.batch"
      bk_sftp "$BK_TMP/get.batch" || bk_fail sftp "descarregar $arg: $BK_DETAIL"
      echo "$arg" > "$STAGE/NAME"
    else
      mkdir -p "$D/wal"
      # "-": uma entrada ilegível ou estranha não aborta a descarga (fica registada como aviso); o que faltar e for preciso
      # falha depois (verify_stage, escolha do base, wal_check / alvo não atingido).
      printf -- '-get -R %s %s/\n-get -R %s %s/\n' "$BK_REMOTE/wal/basebackups_005" "$D/wal" \
        "$BK_REMOTE/wal/wal_005" "$D/wal" > "$BK_TMP/get.batch"
      bk_sftp "$BK_TMP/get.batch" || bk_fail sftp "descarregar o PITR: $BK_DETAIL"
      { grep -v '^sftp> ' "$BK_TMP/sftp.err" | grep . | head -n 20 || true; } | while IFS= read -r x; do
        bk_log warning step sftp_get detail "$x"
      done
      find "$D" -type f \( -name '*.part' -o -name '*.part-[0-9]*' \) -delete
    fi
    chmod -R a+rX "$D"   # o sftp copia os modos remotos (0640); o restore_command (postgres) tem de ler
    # Assinaturas para uma árvore à parte (o wal-g só vê dados); assinaturas sem dados não contam.
    (cd "$D" && find . -type f -name '*.sig' -printf '%P\n') | while IFS= read -r s; do
      mkdir -p "$STAGE/sig/$(dirname "$s")"
      mv -- "$D/$s" "$STAGE/sig/$s"
    done
    mkdir -p "$STAGE/sig"
    resolve_conflicts "$D"
    if [ "$mode" = dump ]; then
      for x in dump globals.sql; do
        [ -f "$D/dump/$arg.$x.gpg" ] || bk_fail fetch "dump $arg: $arg.$x.gpg em falta ou ilegível na Storage Box"
      done
    else
      # Pastas plantadas (vazias ou esvaziadas) não entram na descarga.
      find "$D" -mindepth 3 -depth -type d -empty -print | while IFS= read -r x; do
        bk_log warning step not_a_file detail "${x#"$D"/}: pasta (não é um ficheiro), ignorada"
        rmdir -- "$x"
      done
    fi
    mv "$D" "$STAGE/data"
    printf '%s\n' "$BACKUP_SFTP_PATH" > "$STAGE/STREAM"
    : > "$STAGE/REJECTED"
    if [ "$mode" = dump ]; then verify_stage strict; else verify_stage lenient; fi
    bk_log ok phase fetch verified "$BK_VERIFIED"
    exit 0
  fi

  # ---- __restore: como root; o Postgres corre como postgres (gosu) e nunca vê a chave ------------------------------
  [ "$(stat -c '%u %a' "$K")" = "0 700" ] || bk_fail key "$K tem de ser um tmpfs 0700 do root"
  install -d -m 0755 "$RC"
  install -m 0644 /run/ptm-restore/allowed_signers "$RC/allowed_signers"
  BACKUP_ALLOWED_SIGNERS_FILE=$RC/allowed_signers
  BACKUP_SFTP_PATH=$(cat "$STAGE/STREAM")
  bk_valid_path "$BACKUP_SFTP_PATH" || bk_fail verify "STREAM inválido na descarga"
  # Segredos pelo stdin: 1.ª linha a passphrase (pode ser vazia), depois a chave privada armada.
  IFS= read -r pass || true
  printf '%s' "$pass" > "$K/pass"
  unset pass
  cat > "$K/key.asc"
  chmod 0600 "$K/pass" "$K/key.asc"
  grep -q 'BEGIN PGP PRIVATE KEY BLOCK' "$K/key.asc" || bk_fail key "o stdin não trouxe uma chave privada OpenPGP"
  wipe_key() { rm -f "$K/key.asc" "$K/pass"; rm -rf "$K/gnupg"; }

  # 1. Todas as assinaturas, ANTES de decifrar ou usar qualquer ficheiro.
  verify_stage

  PGDATA=/var/lib/postgresql/18/docker
  install -d -o postgres -g postgres -m 0755 "$(dirname "$PGDATA")"
  install -d -o postgres -g postgres -m 0700 "$PGDATA"
  [ -z "$(ls -A "$PGDATA")" ] || bk_fail volume "o volume não está vazio"
  pg_log=/tmp/restore-pg.log
  last_log() { grep -v '^[[:space:]]*$' "$pg_log" 2>/dev/null | tail -n1 || true; }
  as_pg() { gosu postgres env PGOPTIONS='-c pgaudit.log=none' "$@"; }

  if [ "$mode" = dump ]; then
    name=$(cat "$STAGE/NAME")
    [[ $name =~ ^ptmarket-[0-9]{8}T[0-9]{6}Z$ ]] || bk_fail args "nome de dump inválido"
    for x in dump globals.sql; do
      [ -f "$STAGE/data/dump/$name.$x.gpg" ] || bk_fail verify "dump $name.$x.gpg em falta"
    done
    export GNUPGHOME=$K/gnupg
    mkdir -m 0700 "$GNUPGHOME"
    gpg --batch --quiet --import "$K/key.asc" 2>/dev/null || bk_fail key "a chave dada não é uma chave privada OpenPGP"
    dec() {
      gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-file "$K/pass" --decrypt "$1" \
        2>"$BK_TMP/gpg.err"
    }
    # Decifra os globais primeiro (pequenos) só para validar chave e passphrase antes de criar o cluster.
    dec "$STAGE/data/dump/$name.globals.sql.gpg" > /dev/null \
      || bk_fail decrypt "não foi possível decifrar com a chave dada: $(tail -n1 "$BK_TMP/gpg.err")"
    gosu postgres initdb -D "$PGDATA" -U postgres --auth-local=peer --auth-host=scram-sha-256 >/dev/null 2>&1 \
      || bk_fail initdb "initdb falhou"
    gosu postgres pg_ctl -D "$PGDATA" -w -t 120 -l "$pg_log" \
      -o "-c listen_addresses='' -c unix_socket_directories=/var/run/postgresql -c shared_preload_libraries=pgaudit" \
      start >/dev/null || bk_fail start "$(last_log)"
    dec "$STAGE/data/dump/$name.globals.sql.gpg" | sed '/^CREATE ROLE postgres;$/d' \
      | as_pg psql -X -q -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d postgres >/dev/null 2>"$BK_TMP/sql.err" \
      || bk_fail globals "$(grep . "$BK_TMP/sql.err" | tail -n1 || true)"
    dec "$STAGE/data/dump/$name.dump.gpg" \
      | as_pg pg_restore -h /var/run/postgresql -U postgres -d postgres --create --exit-on-error 2>"$BK_TMP/sql.err" \
      || bk_fail pg_restore "$(grep . "$BK_TMP/sql.err" | tail -n1 || true)"
    gosu postgres pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null || bk_fail stop "$(last_log)"
    gpgconf --kill all 2>/dev/null || true
    wipe_key
    bk_log ok mode dump dump "$name" verified "$BK_VERIFIED"
    exit 0
  fi

  # pitr
  target=$arg
  t_epoch=$(date -u -d "$target" +%s 2>/dev/null) || bk_fail args "--target-time inválido"
  base=""
  best=0
  for s in "$W"/basebackups_005/base_*_backup_stop_sentinel.json; do
    [ -e "$s" ] || continue
    ft=$(grep -oE '"FinishTime":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}' "$s" | head -n1 \
         | sed -E 's/.*"FinishTime":"//; s/T/ /' || true)
    [ -n "$ft" ] || continue
    e=$(date -u -d "$ft UTC" +%s)
    n=$(basename "$s" _backup_stop_sentinel.json)
    if [ "$e" -lt "$t_epoch" ] && [ "$e" -ge "$best" ] && [ -d "$W/basebackups_005/$n" ]; then
      best=$e
      base=$n
    fi
  done
  [ -n "$base" ] || bk_fail base "nenhum backup base acabado antes de $target"
  # Anti-recuo: base mais velho do que BACKUP_RESTORE_MAX_BASE_AGE_H (omissão 192 h = 8 dias) em relação ao alvo é
  # recusado sem --allow-old (bases recentes apagados?).
  age=$(age_h "$t_epoch" "$best")
  max=${BACKUP_RESTORE_MAX_BASE_AGE_H:-192}
  [[ $max =~ ^[0-9]{1,6}$ ]] || bk_fail args "BACKUP_RESTORE_MAX_BASE_AGE_H inválido"
  bk_log ok phase choose base "$base" age_h "$age"
  if [ -s "$STAGE/REJECTED" ] && grep -Eq "^wal/basebackups_005/$base(/|_backup_stop_sentinel\.json$)" "$STAGE/REJECTED"; then
    bk_fail verify "o base $base tem ficheiros sem assinatura válida na Storage Box"
  fi
  if [ "$age" -ge "$max" ] && [ "${RESTORE_ALLOW_OLD:-0}" != 1 ]; then
    bk_fail old "o base mais recente antes do alvo ($base) tem ${age} h (> ${max} h): recusado sem --allow-old"
  fi
  # Timeline mais alta vista na descarga (segmentos e .history): a da recuperação tem de ficar acima dela.
  max_tli=$(find "$W/wal_005" -maxdepth 1 -type f -printf '%f\n' | sed -nE 's/^([0-9A-F]{8})([0-9A-F]{16})?(\.history)?\..*$/\1/p' | sort -u | tail -n1)
  xchg_setup
  walg_dec backup-fetch "$PGDATA" "$base" >"$BK_TMP/walg.log" 2>&1 \
    || bk_fail backup_fetch "$base: $(grep . "$BK_TMP/walg.log" | tail -n1 || true)"
  chown -R postgres:postgres "$PGDATA"
  chmod 0700 "$PGDATA"
  # Configuração vinda do backup: em quarentena, fora do PGDATA (o operador revê e repõe o que quiser).
  Q=/var/lib/postgresql/ptm-restore
  install -d -m 0700 "$Q"
  for c in postgresql.auto.conf standby.signal recovery.signal; do
    if [ -e "$PGDATA/$c" ] || [ -L "$PGDATA/$c" ]; then mv -- "$PGDATA/$c" "$Q/$c.from-backup"; fi
  done
  install -o postgres -g postgres -m 0600 /dev/null "$PGDATA/postgresql.auto.conf"
  gosu postgres touch "$PGDATA/recovery.signal"
  cat > "$RC/postgresql.conf" <<EOF
# Recuperação PITR (restore.sh): configuração mínima; nada do backup é lido (postgresql.auto.conf em quarentena).
listen_addresses = ''
unix_socket_directories = '/var/run/postgresql'
hba_file = '$RC/pg_hba.conf'
ident_file = '$RC/pg_ident.conf'
shared_preload_libraries = 'pgaudit'
ssl = off
ssl_passphrase_command = ''
archive_mode = off
archive_command = ''
hot_standby = off
logging_collector = off
log_destination = 'stderr'
restore_command = 'bash /opt/ptm-backup/restore.sh __wal "%f" "%p"'
recovery_end_command = ''
archive_cleanup_command = ''
recovery_target_time = '$target'
recovery_target_action = 'promote'
EOF
  echo 'local all postgres peer' > "$RC/pg_hba.conf"
  : > "$RC/pg_ident.conf"
  chmod 0644 "$RC/postgresql.conf" "$RC/pg_hba.conf" "$RC/pg_ident.conf"

  helper_loop &
  hpid=$!
  gosu postgres env -i PATH=/usr/local/bin:/usr/lib/postgresql/18/bin:/usr/bin:/bin HOME=/tmp LANG=C.UTF-8 \
    postgres -D "$PGDATA" -c "config_file=$RC/postgresql.conf" >"$pg_log" 2>&1 &
  pid=$!
  # Vivo e não zombie (o root sem CAP_KILL não pode usar kill -0 num processo do postgres).
  pg_alive() { local s; s=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null) || return 1; [ -n "$s" ] && [ "$s" != Z ]; }
  stop_all() { touch "$X/stop"; wait "$hpid" 2>/dev/null || true; wipe_key; }
  deadline=$(($(date +%s) + ${RESTORE_TIMEOUT:-3600}))
  while :; do
    if ! pg_alive "$pid"; then
      wait "$pid" || true
      stop_all
      d=$(grep -h '"event":"backup_restore_wal","status":"error"' "$pg_log" | tail -n1 || true)
      rej=$( { grep '^wal/wal_005/' "$STAGE/REJECTED" 2>/dev/null || true; } | sed 's|^wal/wal_005/||' | tr '\n' ' ')
      bk_fail recovery "${d:-$(last_log)}${rej:+ | segmentos rejeitados na descarga: $rej}"
    fi
    if [ "$(gosu postgres psql -X -At -h /var/run/postgresql -U postgres -d postgres \
            -c 'SELECT pg_is_in_recovery()' 2>/dev/null || true)" = f ]; then
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      gosu postgres kill "$pid" 2>/dev/null || true
      stop_all
      bk_fail recovery "tempo esgotado"
    fi
    sleep 1
  done
  tli=$(gosu postgres psql -X -At -h /var/run/postgresql -U postgres -d postgres \
          -c "SELECT lpad(upper(to_hex(timeline_id)), 8, '0') FROM pg_control_checkpoint()" 2>/dev/null || true)
  gosu postgres pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null || { stop_all; bk_fail stop "$(last_log)"; }
  wait "$pid" || true
  stop_all
  prefetch=none
  if [ -e "$X/work/.wal-g" ] || [ -e "$X/work/prefetch" ] || [ -e "$X/out/.wal-g" ]; then prefetch=present; fi
  if [ -z "$tli" ] || [ -z "$max_tli" ] || ! [[ $tli > $max_tli ]]; then
    if [ "${RESTORE_ALLOW_OLD:-0}" = 1 ]; then
      bk_log warning step timeline detail "timeline final ${tli:-?} não está acima da mais alta vista (${max_tli:-?}): falta um .history?"
    else
      bk_fail timeline "timeline final ${tli:-?} não está acima da mais alta vista (${max_tli:-?}): falta um .history na Storage Box? (só com --allow-old)"
    fi
  fi
  bk_log ok mode pitr base "$base" target "$target" verified "$BK_VERIFIED" quarantine "ptm-restore" \
    timeline "$((16#${tli:-0}))" max_timeline_seen "$((16#${max_tli:-0}))" prefetch "$prefetch"
  exit 0
fi

# ===== No host (bash 3.2 do macOS ou bash do Linux) =================================================================
fail() {
  printf '{"ts":"%s","event":"backup_restore","status":"error","detail":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(printf '%s' "$*" | tr -c 'A-Za-z0-9 ._:/()@,+=#-' '_')" >&2
  exit 1
}
usage() {
  sed -n '3,5p' "$0" | sed 's/^# *//' >&2
  exit 1
}
[ $# -ge 1 ] || usage
MODE=$1
shift
case "$MODE" in dump | pitr) ;; *) usage ;; esac
KEY="" ALLOWED="" VOL="" NAME="" TARGET="" CFG=/etc/ptmarket/backup/shipper IMAGE=ptmarket/postgres:18.1-pgaudit
SHIPPER_IMAGE=ptmarket/backup-shipper:1 NET=bridge TIMEOUT=3600 ALLOW_OLD=0
while [ $# -gt 0 ]; do
  if [ "$1" = --allow-old ]; then ALLOW_OLD=1; shift; continue; fi
  [ $# -ge 2 ] || usage
  case "$1" in
    --key) KEY=$2 ;;
    --allowed-signers) ALLOWED=$2 ;;
    --volume) VOL=$2 ;;
    --name) NAME=$2 ;;
    --target-time) TARGET=$2 ;;
    --config-dir) CFG=$2 ;;
    --image) IMAGE=$2 ;;
    --shipper-image) SHIPPER_IMAGE=$2 ;;
    --network) NET=$2 ;;
    --timeout) TIMEOUT=$2 ;;
    *) usage ;;
  esac
  shift 2
done
docker info >/dev/null 2>&1 || fail "Docker não está a correr"
[ -n "$KEY" ] && [ -f "$KEY" ] && [ -r "$KEY" ] || fail "--key: ficheiro da chave privada ilegível"
[ -n "$ALLOWED" ] && [ -f "$ALLOWED" ] && [ -r "$ALLOWED" ] || fail "--allowed-signers: ficheiro ilegível (obrigatório)"
grep -Eq '^ptm-backup[[:space:]]' "$ALLOWED" || fail "--allowed-signers sem nenhuma linha do principal ptm-backup"
[ -d "$CFG" ] || fail "--config-dir inexistente"
echo "$VOL" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$' || fail "--volume inválido"
echo "$NET" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$' || fail "--network inválida"
echo "$TIMEOUT" | grep -Eq '^[0-9]{1,6}$' || fail "--timeout inválido"
if [ "$MODE" = dump ]; then
  [ -z "$TARGET" ] || fail "--target-time é só para pitr"
  [ -z "$NAME" ] || echo "$NAME" | grep -Eq '^ptmarket-[0-9]{8}T[0-9]{6}Z$' || fail "--name inválido"
else
  [ -z "$NAME" ] || fail "--name é só para dump"
  echo "$TARGET" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' \
    || fail "--target-time: AAAA-MM-DD HH:MM:SS com fuso (ex.: +00 ou Z)"
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || fail "imagem $IMAGE inexistente (construir infra/postgres/Dockerfile)"
docker image inspect "$SHIPPER_IMAGE" >/dev/null 2>&1 \
  || fail "imagem $SHIPPER_IMAGE inexistente (construir infra/backup/shipper/Dockerfile)"
abs() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")"); }
KEY=$(abs "$KEY")
ALLOWED=$(abs "$ALLOWED")
CFG=$(cd "$CFG" && pwd -P)
SCRIPTS=$(cd "$(dirname "$0")" && pwd -P)
if [ -z "${BACKUP_KEY_PASSPHRASE+x}" ]; then
  if [ -t 0 ]; then
    printf 'Passphrase da chave privada (vazio se não tiver): ' >&2
    IFS= read -rs BACKUP_KEY_PASSPHRASE
    echo >&2
  else
    BACKUP_KEY_PASSPHRASE=""
  fi
fi
case "$BACKUP_KEY_PASSPHRASE" in *"
"*) fail "a passphrase não pode ter mudanças de linha" ;; esac

STAGE_VOL="$VOL-restore-stage"
CREATED=0
OK=0
cleanup() {
  set +e
  docker volume rm "$STAGE_VOL" >/dev/null 2>&1
  if [ "$OK" != 1 ] && [ "$CREATED" = 1 ]; then docker volume rm "$VOL" >/dev/null 2>&1; fi
}
trap cleanup EXIT INT TERM

if docker volume inspect "$VOL" >/dev/null 2>&1; then
  [ -z "$(docker ps -aq --filter "volume=$VOL")" ] || fail "o volume $VOL está associado a um contentor"
  docker run --rm --network none -v "$VOL:/var/lib/postgresql" --entrypoint sh "$IMAGE" -c \
    'd=/var/lib/postgresql/18/docker; [ ! -e "$d" ] || [ -z "$(ls -A "$d")" ]' \
    || fail "o volume $VOL não está vazio (restauro só para um volume vazio)"
else
  docker volume create "$VOL" >/dev/null
  CREATED=1
fi
docker volume rm "$STAGE_VOL" >/dev/null 2>&1 || true   # resto de um restauro interrompido
docker volume create "$STAGE_VOL" >/dev/null
docker run --rm --network none -v "$STAGE_VOL:/staging" --entrypoint chown "$IMAGE" 10001:10001 /staging

echo "== descarregar da Storage Box e verificar as assinaturas (contentor sem a chave)" >&2
docker run --rm --network "$NET" -u 10001:10001 --read-only --tmpfs /tmp:mode=1777,size=64m --cap-drop ALL \
  --security-opt no-new-privileges -v "$CFG:/etc/ptmarket/backup:ro" -v "$SCRIPTS:/opt/ptm-backup:ro" \
  -v "$ALLOWED:/run/ptm-restore/allowed_signers:ro" -v "$STAGE_VOL:/staging" -e RESTORE_ALLOW_OLD="$ALLOW_OLD" \
  -e BACKUP_RESTORE_MAX_DUMP_AGE_H="${BACKUP_RESTORE_MAX_DUMP_AGE_H:-26}" --entrypoint bash "$SHIPPER_IMAGE" \
  /opt/ptm-backup/restore.sh __fetch "$MODE" "$NAME" || fail "descarga ou verificação falhou"

echo "== verificar de novo, decifrar e repor (contentor sem rede; chave pelo stdin para um tmpfs do root)" >&2
ARG=$NAME
[ "$MODE" = pitr ] && ARG=$TARGET
{ printf '%s\n' "$BACKUP_KEY_PASSPHRASE"; cat "$KEY"; } | docker run -i --rm --init --network none -u root --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID \
  --security-opt no-new-privileges -v "$VOL:/var/lib/postgresql" -v "$STAGE_VOL:/staging:ro" \
  -v "$SCRIPTS:/opt/ptm-backup:ro" -v "$ALLOWED:/run/ptm-restore/allowed_signers:ro" \
  --tmpfs /run/ptm-key:mode=0700,size=1m --tmpfs /run/ptm-xchg:mode=0755,size=128m \
  -e RESTORE_TIMEOUT="$TIMEOUT" -e RESTORE_ALLOW_OLD="$ALLOW_OLD" \
  -e BACKUP_RESTORE_MAX_BASE_AGE_H="${BACKUP_RESTORE_MAX_BASE_AGE_H:-192}" \
  --entrypoint bash "$IMAGE" /opt/ptm-backup/restore.sh __restore "$MODE" "$ARG" \
  || fail "restauro falhou"
OK=1
echo "Volume $VOL pronto. Próximos passos: infra/README.md, secção Backups (restauro)." >&2
