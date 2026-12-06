#!/usr/bin/env bash
# Prova dos backups da BD (épico 05/11), com o compose de produção (infra/compose/postgres.yml: postgres +
# backup-shipper) e as imagens novas (infra/postgres/Dockerfile e infra/backup/shipper/Dockerfile, etiquetas de teste):
#   rede        — o Postgres não tem rota de saída nem chega ao sftp (nome nem IP) nem à Internet; só o backup-shipper
#                 está na rede `storagebox` e chega ao sftp; o shipper é 10001, sem capabilities, rootfs só de leitura,
#                 sem chave de assinatura nem de cifra; o Postgres sem chave SSH; a fila num volume próprio;
#   erro        — chave SSH errada e host desconhecido (no shipper): exit ≠ 0 + linha JSON, sem segredos; a fila fica;
#   conflito    — o shipper nunca substitui um remoto que já existe com conteúdo diferente (erro + alerta, o remoto
#                 fica, o local fica na fila); um remoto igual conta como enviado;
#   dump        — backup-dump.sh (só na fila) → shipper → restore.sh dump para um volume vazio → contagens de todas as
#                 tabelas iguais e audit.audit_verify_chain sem quebras;
#   assinatura  — um dump forjado (cifrado com a chave pública, assinado por outra chave) e um base forjado (sem
#                 assinatura válida) são recusados pelo restauro, sem recuar em silêncio para um backup anterior;
#   renomeado   — um segmento WAL verdadeiro (com a sua assinatura) posto com o nome do seguinte é recusado pelo
#                 restauro e pelo restore_command (exit 126, a recuperação aborta);
#   autoconf    — um postgresql.auto.conf malicioso no base (recovery_end_command e ssl_passphrase_command que criam
#                 marcadores, shared_preload_libraries inexistente) não é executado: recuperação com config mínima,
#                 marcadores ausentes, o ficheiro em quarentena e um auto.conf vazio no PGDATA;
#   pitr        — backup-base.sh + 3 escritas, a 2.ª com a Storage Box em baixo (o archive_command continua a dar 0, a
#                 fila guarda o segmento cifrado, o shipper falha e repete; na volta sobe tudo, WAL contíguo, cada
#                 segmento com assinatura) → restore.sh pitr para antes da 3.ª → só 2, cadeia sem quebras;
#   cifrado     — nada no destino é legível sem a chave privada; todos os ficheiros têm assinatura; a fila fica vazia;
#   prune       — datas simuladas (no shipper): 14 d de PITR (âncora), 30 diários + 12 mensais, nada fora da pasta;
#   sentinela   — no prune, uma sentinela sem assinatura válida não decide a idade de um base; um dump com data
#                 ilegível fica (aviso);
#   ajudante    — no contentor de restauro, o postgres não consegue pôr ligações em out/ nem work/ do ajudante root, e
#                 pedidos com ligações simbólicas em req/ não mexem na chave nem a expõem;
#   recuo       — dumps recentes apagados na Storage Box: o restauro recusa o antigo sem --allow-old (mostra nome e
#                 idade) e aceita-o com --allow-old;
#   plantado    — o nome do próximo segmento plantado na Storage Box: o shipper envia <nome>.conflict-<sha8>, a fila
#                 esvazia, linha crítica; o PITR usa a cópia de conflito;
#   ligacao     — o shipper não cria nada na raiz da fila nem em wal/; uma ligação simbólica plantada numa pasta-folha
#                 nunca conta como "já publicado" e uma num componente do caminho faz o lado do Postgres recusar;
#   redeext     — infra/scripts/check-pg-networks.sh e o wrapper pg-up.sh recusam uma rede de replicação que não seja
#                 --internal (o wrapper nem chega ao compose);
#   timeline    — um .history apagado (segmento assinado da timeline 2 sem o 00000002.history) faz o PITR falhar;
#   pasta       — pastas plantadas em nomes remotos (segmento futuro e .history no PITR, dump e cópia de conflito do
#                 dump, dump e segmento antigos no prune) são ignoradas com aviso e nunca abortam; um dump que só
#                 existe como pasta é recusado com uma mensagem clara;
#   transitorio — uma falha de envio sem nada no nome (pasta remota sem escrita) fica na fila e repete, sem cópia de
#                 conflito.
# Ficheiros extra sem assinatura válida (base forjado, segmento renomeado, cópia de conflito inválida, pasta plantada
# num nome) ficam fora do restauro com aviso; os necessários continuam a falhar fechado (restore_command → 126).
# Storage Box simulada: contentor SFTP descartável (OpenSSH, chroot, só SFTP, só chave pública, porta 23) e chaves
# (SSH do servidor e do cliente, OpenPGP cv25519 do "owner", SSH ed25519 de assinatura do VPS e de um intruso) geradas
# no momento numa pasta temporária (mktemp -d; respeita TMPDIR), apagada no fim. Tudo com prefixo ptm-bkp-test-:
# projeto compose, redes, volumes, imagens e contentores; removidos no fim (trap). Não toca no compose nem nos volumes
# de dev.
# Desvios do compose de produção (só no teste): a rede `replication` é uma rede interna de teste e um encaminhador TCP
# descartável (socat, numa rede de teste própria + a `data`) publica a 5432 em 127.0.0.1 para o sqlx do host; o
# Postgres não publica porta nenhuma e a `data` continua interna. A Storage Box simulada liga-se à rede `storagebox`
# do próprio compose (criada com `up --no-start` antes do 1.º arranque).
# Saída esperada: OK: dump pitr cifrado prune erro rede conflito assinatura renomeado autoconf ajudante recuo plantado ligacao redeext sentinela timeline pasta transitorio
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../.."   # infra/
INFRA=$PWD
ROOT=$(cd .. && pwd)
fail() { echo "ERRO: $*" >&2; exit 1; }
# grep que lê a entrada toda (com pipefail, um grep -q a seguir a "docker logs" dá SIGPIPE ao docker e falha ao acaso).
grep_all() { grep "$@" >/dev/null; }
docker info >/dev/null 2>&1 || fail "Docker não está a correr"
SQLX="$(command -v sqlx || true)"
[ -n "$SQLX" ] || SQLX="$HOME/.cargo/bin/sqlx"
[ -x "$SQLX" ] || fail "sqlx-cli não encontrado (PATH ou ~/.cargo/bin/sqlx)"
unset BACKUP_KEY_PASSPHRASE PGPASSWORD

ID="ptm-bkp-test-$$"
IMAGE="ptm-bkp-test-postgres:$$"
SHIP_IMAGE="ptm-bkp-test-shipper:$$"
SFTPD_IMAGE="ptm-bkp-test-sftpd:$$"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ptm-bkp-test.XXXXXXXX")   # macOS: mktemp -d sem modelo ignora o TMPDIR
TMP=$(cd "$TMP" && pwd -P)
chmod 700 "$TMP"
COMPOSE=(docker compose -f "$INFRA/compose/postgres.yml")
PRIMARY=("${COMPOSE[@]}" --env-file "$TMP/primary.env" -p "$ID-p")
cleanup() {
  set +e
  docker rm -f "$ID-sftp" "$ID-fwd" "$ID-rd" "$ID-rp" >/dev/null 2>&1   # antes do down: estão nas redes do compose
  "${PRIMARY[@]}" down -v --remove-orphans >/dev/null 2>&1
  docker network rm "$ID-p_storagebox" "$ID-p-data" "$ID-fwdnet" "$ID-repl" "$ID-extnet" >/dev/null 2>&1
  docker volume rm "$ID-p-pgdata" "$ID-p_backup-spool" "$ID-rd-pgdata" "$ID-rp-pgdata" "$ID-rx-pgdata" \
    "$ID-ro-pgdata" "$ID-ro-pgdata-restore-stage" "$ID-rt-pgdata" "$ID-rt-pgdata-restore-stage" \
    "$ID-rd-pgdata-restore-stage" "$ID-rp-pgdata-restore-stage" "$ID-rx-pgdata-restore-stage" >/dev/null 2>&1
  docker image rm "$SFTPD_IMAGE" "$IMAGE" "$SHIP_IMAGE" >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

USED=$(docker network inspect $(docker network ls -q) -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null || true)
pick_subnet() {
  local s
  for _ in $(seq 1 200); do
    s="10.$((200 + RANDOM % 50)).$((RANDOM % 256))"
    case " $USED " in *" $s.0/24 "*) continue ;; esac
    USED="$USED $s.0/24"
    echo "$s"
    return 0
  done
  return 1
}
R=$(pick_subnet) || fail "sem sub-rede livre"
PD=$(pick_subnet) || fail "sem sub-rede livre"
P_DATA_IP=$PD.10

echo "== imagens (Postgres e backup-shipper com etiquetas de teste + servidor SFTP descartável)"
docker build -q -t "$IMAGE" "$INFRA/postgres" >/dev/null
docker build -q -t "$SHIP_IMAGE" "$INFRA/backup/shipper" >/dev/null
docker run --rm --entrypoint wal-g "$IMAGE" --version | grep -q '^wal-g version v3\.0\.10[[:space:]]' \
  || fail "wal-g v3.0.10 em falta na imagem"
if docker run --rm --entrypoint sh "$SHIP_IMAGE" -c 'command -v postgres psql pg_dump wal-g gpg' >/dev/null 2>&1; then
  fail "a imagem do shipper não pode ter nada do Postgres, wal-g nem gpg"
fi
mkdir -p "$TMP/sftpd"
cat > "$TMP/sftpd/sshd_config" <<'EOF'
Port 23
HostKey /etc/ssh/ssh_host_ed25519_key
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
AuthorizedKeysFile /etc/ssh/authorized_%u
AllowUsers bkp
Subsystem sftp internal-sftp
Match User bkp
  ChrootDirectory /srv/sftp
  ForceCommand internal-sftp
  AllowTcpForwarding no
  X11Forwarding no
  PermitTTY no
EOF
cat > "$TMP/sftpd/Dockerfile" <<EOF
FROM $IMAGE
RUN apt-get update && apt-get install -y --no-install-recommends openssh-server socat && rm -rf /var/lib/apt/lists/* \\
 && rm -f /etc/ssh/ssh_host_* && useradd -M -d /srv/sftp -s /usr/sbin/nologin -u 2000 -p '*' bkp \\
 && mkdir -p /srv/sftp/backups /run/sshd && chmod 755 /srv/sftp && chown bkp:bkp /srv/sftp/backups
COPY sshd_config /etc/ssh/sshd_config
ENTRYPOINT ["/bin/sh", "-c", "install -m 0600 /seed/host_key /etc/ssh/ssh_host_ed25519_key && install -m 0644 /seed/authorized_keys /etc/ssh/authorized_bkp && exec /usr/sbin/sshd -D -e"]
EOF
docker build -q -t "$SFTPD_IMAGE" "$TMP/sftpd" >/dev/null

echo "== chaves descartáveis (SSH do servidor e do cliente; OpenPGP do owner; assinatura do VPS e de um intruso)"
mkdir -p "$TMP/seed" "$TMP/etc/postgres" "$TMP/etc/shipper" "$TMP/owner"
PASS=$(openssl rand -hex 24)
PASS="$PASS" HOST_UID="$(id -u):$(id -g)" docker run --rm -e HOME=/tmp -e PASS -e HOST_UID -v "$TMP:/x" --entrypoint bash "$IMAGE" -c '
  set -euo pipefail
  ssh-keygen -q -t ed25519 -N "" -C storagebox -f /x/seed/host_key
  ssh-keygen -q -t ed25519 -N "" -C intruso -f /x/seed/other_host_key
  ssh-keygen -q -t ed25519 -N "" -C ptm-backup -f /x/etc/shipper/ssh_key
  ssh-keygen -q -t ed25519 -N "" -C errada -f /x/etc/shipper/wrong_key
  ssh-keygen -q -t ed25519 -N "" -C ptm-backup-sign -f /x/etc/postgres/signing_key
  ssh-keygen -q -t ed25519 -N "" -C intruso-sign -f /x/owner/attacker_key
  rm -f /x/etc/postgres/signing_key.pub /x/etc/shipper/ssh_key.pub /x/etc/shipper/wrong_key.pub
  ssh-keygen -y -f /x/etc/shipper/ssh_key > /x/seed/authorized_keys
  echo "[storagebox]:23 $(cut -d" " -f1,2 /x/seed/host_key.pub)" > /x/etc/shipper/known_hosts
  echo "[storagebox]:23 $(cut -d" " -f1,2 /x/seed/other_host_key.pub)" > /x/etc/shipper/known_hosts_other
  # allowed_signers do owner (cofre): a pública de assinatura do VPS, só para o namespace dos backups.
  echo "ptm-backup namespaces=\"ptmarket-backup\" $(ssh-keygen -y -f /x/etc/postgres/signing_key | cut -d" " -f1,2)" \
    > /x/owner/allowed_signers
  cp /x/owner/allowed_signers /x/etc/postgres/allowed_signers
  cp /x/owner/allowed_signers /x/etc/shipper/allowed_signers
  export GNUPGHOME=/tmp/g; mkdir -m 700 $GNUPGHOME
  gpg --batch --quiet --pinentry-mode loopback --passphrase "$PASS" \
    --quick-gen-key "PTM Backup Teste <bkp@teste.invalid>" ed25519 cert 1d 2>/dev/null
  fpr=$(gpg --with-colons --list-keys 2>/dev/null | awk -F: "/^fpr:/{print \$10; exit}")
  gpg --batch --quiet --pinentry-mode loopback --passphrase "$PASS" --quick-add-key "$fpr" cv25519 encr 1d 2>/dev/null
  gpg --armor --export "$fpr" > /x/etc/postgres/recipient.asc
  gpg --batch --pinentry-mode loopback --passphrase "$PASS" --armor --export-secret-keys "$fpr" \
    > /x/owner/secret.asc 2>/dev/null
  echo "$fpr" > /x/owner/fpr
  gpg --with-colons --list-keys "$fpr" 2>/dev/null | awk -F: "/^sub:/{print \$5; exit}" > /x/owner/subkeyid
  gpgconf --kill all
  chown -R "$HOST_UID" /x/seed /x/etc /x/owner'
FPR=$(cat "$TMP/owner/fpr")
SUBKEY=$(cat "$TMP/owner/subkeyid")
cat > "$TMP/etc/postgres/backup.env" <<EOF
BACKUP_SFTP_PATH=/backups/ptmarket
BACKUP_RECIPIENT=$FPR
EOF
cat > "$TMP/etc/shipper/backup.env" <<EOF
BACKUP_SFTP_HOST=storagebox
BACKUP_SFTP_PORT=23
BACKUP_SFTP_USER=bkp
BACKUP_SFTP_PATH=/backups/ptmarket
BACKUP_SHIP_INTERVAL=1
BACKUP_SHIP_MAX_BACKOFF=2
EOF
chmod 644 "$TMP/owner/allowed_signers" "$TMP/etc/postgres/allowed_signers" "$TMP/etc/shipper/allowed_signers"
# Chaves privadas legíveis só por quem as usa no contentor (postgres uid 999: assinatura; shipper uid 10001: SSH). No
# Docker Desktop os ficheiros aparecem com o uid de quem lê (0600 serve, e o ssh exige-o); num host Linux aparecem com
# o uid do host (0644, dentro da pasta 0700, e o ssh não se queixa porque o dono não é o utilizador).
chmod 600 "$TMP/etc/postgres/signing_key" "$TMP/etc/shipper/ssh_key" "$TMP/etc/shipper/wrong_key"
if [ "$(docker run --rm -u postgres -v "$TMP/etc/postgres:/e:ro" --entrypoint stat "$IMAGE" -c %u /e/signing_key)" != 999 ]; then
  chmod 644 "$TMP/etc/postgres/signing_key" "$TMP/etc/shipper/ssh_key" "$TMP/etc/shipper/wrong_key"
fi
[ ! -e "$TMP/etc/postgres/secret.asc" ] && ! grep -rlq 'PRIVATE KEY BLOCK' "$TMP/etc" || fail "chave privada OpenPGP na pasta do VPS"
grep -rlqF -- "$(sed -n 3p "$TMP/etc/postgres/signing_key")" "$TMP/etc/shipper" && fail "chave de assinatura na pasta do shipper"
grep -rlqF -- "$(sed -n 3p "$TMP/etc/shipper/ssh_key")" "$TMP/etc/postgres" && fail "chave SSH na pasta do Postgres"

docker network create --internal --subnet "$R.0/24" "$ID-repl" >/dev/null
BKNET="$ID-p_storagebox"   # rede `storagebox` do compose (projeto $ID-p)
sftp_up() {
  docker start "$ID-sftp" >/dev/null 2>&1 \
    || docker run -d --name "$ID-sftp" --network "$BKNET" --network-alias storagebox -v "$TMP/seed:/seed:ro" \
         "$SFTPD_IMAGE" >/dev/null
  for _ in $(seq 1 30); do
    if docker logs "$ID-sftp" 2>&1 | grep_all 'Server listening'; then return 0; fi
    sleep 0.5
  done
  fail "servidor SFTP não arrancou"
}
srv() { docker exec "$ID-sftp" bash -c "$1"; }
# vps_sign stream ficheiro-remoto... → assina cada ficheiro (no sftp) como o VPS faria; escreve <ficheiro>.sig.
vps_sign() {
  local stream=$1 d="$TMP/vsign" i=0 f
  shift
  rm -rf "$d"
  mkdir -p "$d"
  for f in "$@"; do
    i=$((i + 1))
    docker cp -q "$ID-sftp:$f" "$d/$i"
    printf '%s %s\n' "$i" "${f#/srv/sftp$stream/}" >> "$d/list"
  done
  docker run --rm --network none -e STREAM="$stream" -v "$d:/w" -v "$TMP/etc/postgres:/k:ro" \
    -v "$INFRA/backup:/opt/ptm-backup:ro" --entrypoint bash "$IMAGE" -c '
    set -euo pipefail
    . /opt/ptm-backup/wal-archive.sh
    BK_TMP=$(mktemp -d)
    BACKUP_SFTP_PATH=$STREAM BACKUP_SIGNING_KEY_FILE=/k/signing_key BACKUP_ALLOWED_SIGNERS_FILE=/k/allowed_signers
    while read -r i rel; do bk_sign "/w/$i" "$rel"; done < /w/list
    chmod a+r /w/*' || fail "vps_sign falhou"
  i=0
  for f in "$@"; do
    i=$((i + 1))
    docker exec -i "$ID-sftp" sh -c "cat > $f.sig && chown bkp:bkp $f.sig" < "$d/$i.sig"
  done
}
RB=/srv/sftp/backups/ptmarket

echo "== Storage Box simulada + compose de produção (postgres sem saída + backup-shipper)"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$ID-ca" \
  -keyout "$TMP/ca.key" -out "$TMP/ca.crt" 2>/dev/null
mkdir -p "$TMP/tls"
openssl req -newkey rsa:2048 -nodes -subj "/CN=$ID-pg" -keyout "$TMP/tls/server.key" -out "$TMP/server.csr" 2>/dev/null
printf 'subjectAltName=IP:%s\n' "$P_DATA_IP" > "$TMP/ext.cnf"
openssl x509 -req -in "$TMP/server.csr" -CA "$TMP/ca.crt" -CAkey "$TMP/ca.key" -CAcreateserial -days 1 \
  -extfile "$TMP/ext.cnf" -out "$TMP/tls/server.crt" 2>/dev/null
cp "$TMP/ca.crt" "$TMP/tls/ca.crt"
rm -f "$TMP/ca.key" "$TMP/server.csr" "$TMP/ext.cnf" "$TMP/ca.srl"
chmod 644 "$TMP/tls/"*
pw() { openssl rand -hex 24; }
MIG_PASS=$(pw)
cat > "$TMP/primary.env" <<EOF
PTM_PG_IMAGE=$IMAGE
PTM_BACKUP_SHIPPER_IMAGE=$SHIP_IMAGE
PTM_PG_REPLICATION_NETWORK=$ID-repl
PTM_PG_REPLICATION_CIDR=$R.0/27
PTM_PG_REPLICATION_IP=$R.10
PTM_PG_TLS_DIR=$TMP/tls
POSTGRES_PASSWORD=$(pw)
PTM_MIGRATOR_PASSWORD=$MIG_PASS
PTM_APP_PASSWORD=$(pw)
PTM_WORKER_PASSWORD=$(pw)
PTM_PG_DATA_NETWORK=$ID-p-data
PTM_PG_DATA_SUBNET=$PD.0/24
PTM_PG_DATA_IP=$P_DATA_IP
PTM_PG_VOLUME=$ID-p-pgdata
PTM_BACKUP_CONFIG_DIR=$TMP/etc
EOF
"${PRIMARY[@]}" up --no-start --no-build >/dev/null 2>&1 || fail "compose up --no-start falhou"
docker network inspect "$BKNET" >/dev/null 2>&1 || fail "rede storagebox do compose em falta ($BKNET)"
sftp_up
"${PRIMARY[@]}" up -d --no-build >/dev/null 2>&1 || { "${PRIMARY[@]}" logs >&2; fail "compose não subiu"; }
P=$("${PRIMARY[@]}" ps -q postgres)
S=$("${PRIMARY[@]}" ps -q backup-shipper)
for _ in $(seq 1 90); do
  if docker exec "$P" pg_isready -q -h "$P_DATA_IP" -d ptmarket 2>/dev/null; then break; fi
  sleep 1
done
docker exec "$P" pg_isready -q -h "$P_DATA_IP" -d ptmarket || { docker logs "$P" >&2; fail "primário não ficou pronto"; }
su_sql() { docker exec -u postgres "$1" psql -X -q -At -v ON_ERROR_STOP=1 -d ptmarket -c "$2"; }
mig_sql() {
  PGPASSWORD="$MIG_PASS" docker exec -e PGPASSWORD "$P" psql -X -q -At -v ON_ERROR_STOP=1 \
    "host=$P_DATA_IP dbname=ptmarket user=ptmarket_migrator sslmode=verify-full sslrootcert=/run/ptm-pg/ca.crt" -c "$1"
}
[ "$(su_sql "$P" 'SHOW archive_command')" = '/opt/ptm-backup/wal-archive.sh "%p" "%f"' ] || fail "archive_command"
[ "$(su_sql "$P" 'SHOW archive_timeout')" = 1min ] || fail "archive_timeout"
[ "$(docker container inspect -f '{{json .HostConfig.CapDrop}} {{json .HostConfig.SecurityOpt}}' "$P")" \
  = '["ALL"] ["no-new-privileges:true"]' ] || fail "cap_drop/no-new-privileges em falta"
for d in /opt/ptm-backup /etc/ptmarket/backup; do
  if docker exec -u postgres "$P" touch "$d/x" 2>/dev/null; then fail "$d não está montada só de leitura"; fi
done
docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
  < "$INFRA/postgres/bootstrap/prod-hardening.sql" >/dev/null
# sqlx do host → encaminhador (rede de teste própria com a porta publicada + a `data`, que continua interna) →
# Postgres (TLS ponta a ponta).
docker network create "$ID-fwdnet" >/dev/null
docker run -d --name "$ID-fwd" --network "$ID-fwdnet" -p 127.0.0.1::5432 --entrypoint socat "$SFTPD_IMAGE" \
  TCP-LISTEN:5432,fork,reuseaddr "TCP:$P_DATA_IP:5432" >/dev/null
docker network connect "$ID-p-data" "$ID-fwd"
PORT=$(docker port "$ID-fwd" 5432/tcp | head -n1 | sed 's/.*://')
out=$(PGPASSWORD="$MIG_PASS" "$SQLX" migrate run --source "$ROOT/migrations" \
  --database-url "postgres://ptmarket_migrator@127.0.0.1:${PORT}/ptmarket?sslmode=require" 2>&1) \
  || fail "migrations falharam: $(tail -n 5 <<<"$out")"
docker exec -i -u postgres "$P" psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
  < "$INFRA/postgres/bootstrap/event-triggers.sql" >/dev/null
for s in a b c; do
  mig_sql "INSERT INTO tenants (slug, custom_domain, name) VALUES ('bkp-src-$s', 'bkp-src-$s.test', 'Bkp $s')" \
    >/dev/null
done

echo "== rede: o Postgres sem saída; só o backup-shipper chega à Storage Box"
nets_of() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1"; }
case " $(nets_of "$P") " in *" $BKNET "*) fail "o Postgres está na rede storagebox" ;; esac
[ "$(nets_of "$S")" = "$BKNET " ] || fail "o shipper tem de estar só na rede storagebox: $(nets_of "$S")"
docker exec "$P" awk 'NR > 1 && $2 == "00000000" {f = 1} END {exit f}' /proc/net/route \
  || fail "o Postgres tem rota por omissão (saída)"
SFTP_IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$BKNET\").IPAddress}}" "$ID-sftp")
for dst in "storagebox/23" "$SFTP_IP/23" "1.1.1.1/443"; do
  if docker exec "$P" timeout 5 bash -c "exec 3<>/dev/tcp/$dst" 2>/dev/null; then fail "o Postgres chega a $dst"; fi
done
docker exec "$S" timeout 5 bash -c 'exec 3<>/dev/tcp/storagebox/23' || fail "o shipper não chega ao sftp"
[ "$(docker inspect -f '{{.Config.User}} {{json .HostConfig.CapDrop}} {{json .HostConfig.SecurityOpt}} {{.HostConfig.ReadonlyRootfs}}' "$S")" \
  = '10001:10001 ["ALL"] ["no-new-privileges:true"] true' ] || fail "shipper: utilizador/capabilities/rootfs"
docker exec "$S" sh -c 'test ! -e /etc/ptmarket/backup/signing_key && test ! -e /etc/ptmarket/backup/recipient.asc' \
  || fail "o shipper não pode ter a chave de assinatura nem a de cifra"
docker exec "$P" sh -c 'test ! -e /etc/ptmarket/backup/ssh_key && test ! -e /etc/ptmarket/backup/known_hosts' \
  || fail "o Postgres não pode ter a chave SSH"
SPOOL=/var/lib/ptm-backup-spool
[ "$(docker inspect -f "{{range .Mounts}}{{if eq .Destination \"$SPOOL\"}}{{.Name}}{{end}}{{end}}" "$P")" = "$ID-p_backup-spool" ] \
  || fail "a fila tem de estar no volume próprio $ID-p_backup-spool"
RED_OK=1

echo "== redeext: check-pg-networks.sh recusa uma rede de replicação que não seja --internal"
docker network create "$ID-extnet" >/dev/null
rc=0
out=$("$INFRA/scripts/check-pg-networks.sh" "$ID-extnet" 2>&1) || rc=$?
[ "$rc" = 1 ] && grep -q '"status":"error".*internal' <<<"$out" || fail "check-pg-networks.sh devia recusar $ID-extnet: $out"
sed "s|^PTM_PG_REPLICATION_NETWORK=.*|PTM_PG_REPLICATION_NETWORK=$ID-extnet|" "$TMP/primary.env" > "$TMP/w.env"
rc=0
out=$("$INFRA/scripts/pg-up.sh" "$TMP/w.env" -p "$ID-w" 2>&1) || rc=$?
[ "$rc" = 1 ] && grep -q '"status":"error".*internal' <<<"$out" || fail "pg-up.sh devia recusar $ID-extnet: $out"
[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$ID-w")" ] || fail "pg-up.sh subiu contentores"
docker network rm "$ID-extnet" >/dev/null
"$INFRA/scripts/check-pg-networks.sh" "$ID-repl" | grep -q '"status":"ok"' || fail "check-pg-networks.sh recusou a rede interna"
REDEEXT_OK=1

echo "== ligacao: o shipper não cria nada na raiz nem em wal/; ligações plantadas recusadas/ignoradas"
[ "$(docker exec "$P" stat -c '%a' "$SPOOL" "$SPOOL/wal" "$SPOOL/.staging" "$SPOOL/wal/wal_005" "$SPOOL/wal/basebackups_005" "$SPOOL/dump" | tr '\n' ' ')" \
  = "750 750 700 770 770 770 " ] || fail "modos da fila inesperados"
if docker exec "$S" ln -s /tmp "$SPOOL/evil" 2>/dev/null; then fail "o shipper criou uma ligação na raiz da fila"; fi
if docker exec "$S" mkdir "$SPOOL/wal/evil" 2>/dev/null; then fail "o shipper criou uma pasta em wal/"; fi
docker exec "$S" ln -s /var/lib/postgresql "$SPOOL/wal/basebackups_005/base_000000010000000000000077"
rc=0
out=$(docker exec -u postgres "$P" bash -c '. /opt/ptm-backup/wal-archive.sh; bk_init backup_base; bk_load_config pg
  bk_spool_mkdir wal/basebackups_005/base_000000010000000000000077/tar_partitions' 2>&1) || rc=$?
[ "$rc" = 1 ] && grep -q '"step":"spool","detail":"liga' <<<"$out" || fail "uma ligação no caminho devia ser recusada (rc=$rc: $out)"
docker exec "$S" rm -f "$SPOOL/wal/basebackups_005/base_000000010000000000000077"
NEXTSEG=$(su_sql "$P" "SELECT pg_walfile_name(pg_current_wal_lsn())")
docker exec "$S" ln -s /var/lib/postgresql/18/docker/PG_VERSION "$SPOOL/wal/wal_005/$NEXTSEG.lz4"
docker exec "$S" ln -s /var/lib/postgresql/18/docker/PG_VERSION "$SPOOL/wal/wal_005/$NEXTSEG.lz4.sig"

wait_archived() { # segmento → espera que o arquivo (fila local) chegue lá (last_archived_wal >= segmento)
  local last
  for _ in $(seq 1 90); do
    last=$(su_sql "$P" "SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver")
    if [ -n "$last" ] && ! [[ "$last" < "$1" ]]; then return 0; fi
    sleep 1
  done
  fail "o WAL $1 não foi arquivado (último: ${last:-nenhum}; $(su_sql "$P" "SELECT failed_count || ' falhas, ' || coalesce(last_failed_wal, '-') FROM pg_stat_archiver"); $(docker logs "$P" 2>&1 | grep '"event":"backup_wal"' | tail -n1))"
}
wait_remote() { # caminho lógico → espera que os dados e a assinatura estejam na Storage Box
  for _ in $(seq 1 60); do
    if srv "test -s $RB/$1 && test -s $RB/$1.sig"; then return 0; fi
    sleep 1
  done
  fail "$1 não chegou à Storage Box ($(docker logs "$S" 2>&1 | tail -n1))"
}
switch_wal() { su_sql "$P" "SELECT pg_walfile_name(pg_switch_wal())"; }
SEG0=$(switch_wal)
[ "$SEG0" = "$NEXTSEG" ] || fail "o segmento mudou entre plantar e arquivar (archive_timeout): repetir o teste"
wait_archived "$SEG0"
[ "$(su_sql "$P" 'SELECT failed_count FROM pg_stat_archiver')" = 0 ] || fail "archive_command falhou"
wait_remote "wal/wal_005/$SEG0.lz4"
[ "$(docker exec "$P" cat /var/lib/postgresql/18/docker/PG_VERSION)" = 18 ] || fail "PG_VERSION mexido pela ligação plantada"
srv "test \"\$(head -c 5 $RB/wal/wal_005/$SEG0.lz4)\" != 18" || fail "a ligação plantada foi enviada como segmento"
LIGACAO_OK=1

echo "== transitorio: envio que falha sem nada no nome (pasta remota sem escrita) → fica na fila, sem cópia de conflito"
srv "chmod 555 $RB/wal/wal_005"
su_sql "$P" "SELECT pg_logical_emit_message(false, 'ptm-bkp-test', 'transitorio')" >/dev/null   # sem WAL novo não há troca
SEGT=$(switch_wal)
wait_archived "$SEGT"
for _ in $(seq 1 30); do
  docker logs "$S" 2>&1 | grep_all "\"step\":\"put\",\"detail\":\"wal/wal_005/$SEGT.lz4: envio para .part" && break
  sleep 1
done
docker logs "$S" 2>&1 | grep_all "\"step\":\"put\",\"detail\":\"wal/wal_005/$SEGT.lz4: envio para .part" \
  || fail "transitorio: sem a linha de erro do envio"
docker exec "$P" test -f "$SPOOL/wal/wal_005/$SEGT.lz4" || fail "transitorio: o segmento devia ficar na fila"
srv "ls $RB/wal/wal_005 | grep -q '^$SEGT\.lz4\.conflict'" && fail "transitorio: não devia haver cópia de conflito"
docker logs "$S" 2>&1 | grep_all "\"level\":\"critical\",\"detail\":\"wal/wal_005/$SEGT" && fail "transitorio: tratado como conflito"
srv "chmod 755 $RB/wal/wal_005"
wait_remote "wal/wal_005/$SEGT.lz4"
TRANSITORIO_OK=1
spool_files() { docker exec "$P" sh -c "find $SPOOL -mindepth 1 -name '.*' -prune -o -type f -print | wc -l" | tr -d ' '; }
for _ in $(seq 1 30); do [ "$(spool_files)" = 0 ] && break; sleep 1; done
[ "$(spool_files)" = 0 ] || fail "a fila não esvaziou depois do envio: $(docker exec "$P" find "$SPOOL" -type f)"

echo "== erro: chave SSH errada e host desconhecido (shipper: exit ≠ 0, linha JSON, sem segredos, a fila fica)"
"${PRIMARY[@]}" stop backup-shipper >/dev/null 2>&1
ship_once() { "${PRIMARY[@]}" run --rm --no-deps -T "$@" backup-shipper --once; }
out=$(docker exec -u postgres "$P" /opt/ptm-backup/backup-dump.sh) || fail "backup-dump.sh falhou: $out"
DN=$(sed -nE 's/.*"dump":"(ptmarket-[0-9]{8}T[0-9]{6}Z)".*/\1/p' <<<"$out")
[ -n "$DN" ] || fail "backup-dump.sh sem a linha JSON de sucesso: $out"
[ "$(docker exec "$P" sh -c "ls $SPOOL/dump/ | grep -cE '^$DN\.(dump|globals\.sql)\.gpg(\.sig)?\$'" | tr -d ' ')" = 4 ] \
  || fail "o dump (2 ficheiros + 2 assinaturas) devia estar na fila"
KEY_LINE=$(sed -n 3p "$TMP/etc/shipper/ssh_key")
WRONG_LINE=$(sed -n 3p "$TMP/etc/shipper/wrong_key")
SIGN_LINE=$(sed -n 3p "$TMP/etc/postgres/signing_key")
no_secrets() { # descrição saída
  if grep -qF -- "$KEY_LINE" <<<"$2" || grep -qF -- "$WRONG_LINE" <<<"$2" || grep -qF -- "$SIGN_LINE" <<<"$2" \
     || grep -qF -- "$PASS" <<<"$2" || grep -q 'PRIVATE KEY' <<<"$2"; then
    fail "$1: a saída tem segredos"
  fi
}
rc=0
out=$(ship_once -e BACKUP_SSH_KEY_FILE=/etc/ptmarket/backup/wrong_key 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "chave SSH errada: devia sair com 1 (rc=$rc: $out)"
grep -Eq '^\{"ts":"[0-9T:-]+Z","event":"backup_ship","status":"error","step":"sftp","detail":".*Permission denied' \
  <<<"$out" || fail "chave SSH errada: sem a linha JSON esperada: $out"
no_secrets "chave SSH errada" "$out"
[ "$(docker exec "$P" sh -c "ls $SPOOL/dump/*.gpg 2>/dev/null | wc -l" | tr -d ' ')" = 2 ] \
  || fail "o dump não enviado devia ficar na fila (cifrado)"
rc=0
out=$("${PRIMARY[@]}" run --rm --no-deps -T -e BACKUP_KNOWN_HOSTS_FILE=/etc/ptmarket/backup/known_hosts_other \
  --entrypoint bash backup-shipper /opt/ptm-backup/prune.sh 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "host desconhecido: devia sair com 1 (rc=$rc: $out)"
grep -Eq '"event":"backup_prune","status":"error".*Host key verification failed' <<<"$out" \
  || fail "host desconhecido: sem a linha JSON esperada: $out"
no_secrets "host desconhecido" "$out"
ERRO_OK=1

echo "== conflito: o shipper nunca substitui um remoto diferente; um remoto igual conta como enviado"
srv "mkdir -p $RB/dump && printf forjado > $RB/dump/$DN.dump.gpg && chown -R bkp:bkp $RB/dump"
for x in globals.sql.gpg globals.sql.gpg.sig; do
  docker exec "$P" cat "$SPOOL/dump/$DN.$x" | docker exec -i "$ID-sftp" sh -c "cat > $RB/dump/$DN.$x && chown bkp:bkp $RB/dump/$DN.$x"
done
rc=0
out=$(ship_once 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "conflito: devia sair com 1 (rc=$rc: $out)"
grep -Eq "\"step\":\"conflict\",\"level\":\"critical\",\"detail\":\"dump/$DN\.dump\.gpg: j[^\"]*enviado como $DN\.dump\.gpg\.conflict-[0-9a-f]{8}\"" \
  <<<"$out" || fail "conflito: sem a linha JSON crítica esperada: $out"
[ "$(srv "cat $RB/dump/$DN.dump.gpg")" = forjado ] || fail "conflito: o remoto foi substituído"
srv "test ! -e $RB/dump/$DN.dump.gpg.sig && ls $RB/dump | grep -Eq '^$DN\.dump\.gpg\.conflict-[0-9a-f]{8}\$' \
     && ls $RB/dump | grep -Eq '^$DN\.dump\.gpg\.conflict-[0-9a-f]{8}\.sig\$'" || fail "conflito: cópia de conflito (com .sig) em falta"
[ "$(spool_files)" = 0 ] || fail "conflito: a fila devia esvaziar (cópia de conflito enviada, igual contado)"
srv "rm -f $RB/dump/$DN.dump.gpg"   # o plantado (sem assinatura) sai; a cópia de conflito fica
"${PRIMARY[@]}" start backup-shipper >/dev/null 2>&1
CONFLITO_OK=1

echo "== dump → shipper → restore.sh dump para um volume vazio → contagens iguais e cadeia sem quebras"
COUNTS_SQL="SELECT string_agg(format('%s.%s=%s', n.nspname, c.relname,
    (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', n.nspname, c.relname),
                                          false, true, '')))[1]::text), ',' ORDER BY n.nspname, c.relname)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'"
CHAIN_SQL="SELECT count(*) FROM (SELECT DISTINCT chain_key, retention_class::text AS c FROM audit.audit_events) k,
  LATERAL audit.audit_verify_chain(k.chain_key, k.c, now() - interval '1 day', now() + interval '1 day')"
counts_src=$(su_sql "$P" "$COUNTS_SQL")
[ "$(su_sql "$P" "SELECT count(*) FROM audit.audit_events")" -ge 3 ] || fail "sem eventos de auditoria na origem"
out=$(docker exec -u postgres "$P" /opt/ptm-backup/backup-dump.sh) || fail "backup-dump.sh falhou"
grep -Eq '^\{"ts":"[0-9T:-]+Z","event":"backup_dump","status":"ok","dump":"ptmarket-[0-9]{8}T[0-9]{6}Z"\}$' <<<"$out" \
  || fail "backup-dump.sh sem a linha JSON de sucesso: $out"
DN2=$(sed -nE 's/.*"dump":"(ptmarket-[0-9]{8}T[0-9]{6}Z)".*/\1/p' <<<"$out")
wait_remote "dump/$DN2.dump.gpg"
wait_remote "dump/$DN2.globals.sql.gpg"
[ "$(srv "ls $RB/dump | grep -cE '^ptmarket-[0-9]{8}T[0-9]{6}Z\.(dump|globals\.sql)\.gpg(\.conflict-[0-9a-f]{8})?$'")" = 4 ] \
  || fail "na Storage Box deviam estar 2 dumps: $(srv "ls $RB/dump")"
for _ in $(seq 1 30); do [ "$(spool_files)" = 0 ] && break; sleep 1; done
[ "$(spool_files)" = 0 ] || fail "a fila não esvaziou"
restore() { # modo volume [args...]
  local mode=$1 vol=$2
  shift 2
  BACKUP_KEY_PASSPHRASE="$PASS" "$INFRA/backup/restore.sh" "$mode" --key "$TMP/owner/secret.asc" \
    --allowed-signers "$TMP/owner/allowed_signers" --volume "$vol" --config-dir "$TMP/etc/shipper" --image "$IMAGE" \
    --shipper-image "$SHIP_IMAGE" --network "$BKNET" --timeout 300 "$@"
}
# Pastas plantadas: uma com o nome de uma cópia de conflito do dump e um "dump" mais recente que só existe como pastas.
FD=ptmarket-20991231T000001Z
srv "cd $RB/dump && mkdir $DN2.dump.gpg.conflict-0badc0de $FD.dump.gpg $FD.globals.sql.gpg \
     && chown bkp:bkp $DN2.dump.gpg.conflict-0badc0de $FD.dump.gpg $FD.globals.sql.gpg"
out=$(restore dump "$ID-rd-pgdata" 2>&1) || fail "restore.sh dump falhou: $out"
grep -q "\"step\":\"not_a_file\",\"detail\":\"dump/$FD.dump.gpg" <<<"$out" || fail "pasta: dump-pasta devia ser ignorada: $out"
no_secrets "restore.sh dump" "$out"
grep -q "\"mode\":\"dump\",\"dump\":\"$DN2\",\"verified\":\"2\"" <<<"$out" || fail "restore.sh dump: $out"
start_restored() { # nome volume
  docker run -d --name "$1" --network none -v "$2:/var/lib/postgresql" "$IMAGE" postgres \
    -c shared_preload_libraries=pgaudit >/dev/null
  for _ in $(seq 1 60); do
    if docker exec -u postgres "$1" psql -X -At -d ptmarket -c 'SELECT 1' >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  docker logs "$1" >&2
  fail "o Postgres restaurado ($1) não arrancou"
}
start_restored "$ID-rd" "$ID-rd-pgdata"
[ "$(su_sql "$ID-rd" "$COUNTS_SQL")" = "$counts_src" ] || fail "contagens diferentes depois do restauro do dump"
[ "$(su_sql "$ID-rd" "$CHAIN_SQL")" = 0 ] || fail "audit_verify_chain com quebras depois do restauro do dump"
[ "$(su_sql "$ID-rd" "SELECT count(*) FROM pg_event_trigger WHERE evtname IN ('audit_ddl_end', 'audit_ddl_drop')")" = 2 ] \
  || fail "event triggers em falta depois do restauro do dump"
[ "$(su_sql "$ID-rd" "SELECT rolbypassrls::text FROM pg_roles WHERE rolname = 'ptmarket_app'")" = false ] \
  || fail "papéis não repostos pelos globais"
rc=0
out=$(restore dump "$ID-rd-pgdata" 2>&1) || rc=$?
[ "$rc" != 0 ] && grep -q 'associado a um contentor\|não está vazio' <<<"$out" \
  || fail "restore.sh devia recusar um volume em uso/não vazio: $out"
rc=0
out=$(restore dump "$ID-rx-pgdata" --name "$FD" 2>&1) || rc=$?
[ "$rc" != 0 ] && grep -q "\"step\":\"fetch\",\"detail\":\"dump $FD incompleto ou inexistente" <<<"$out" \
  || fail "pasta: um dump que só existe como pasta devia ser recusado com clareza: $out"
srv "cd $RB/dump && rmdir $DN2.dump.gpg.conflict-0badc0de $FD.dump.gpg $FD.globals.sql.gpg"
DUMP_OK=1

echo "== recuo: dumps recentes apagados na Storage Box → o antigo é recusado sem --allow-old"
OLD=ptmarket-20261101T000000Z
srv "cd $RB/dump && cp $DN2.dump.gpg $OLD.dump.gpg && cp $DN2.globals.sql.gpg $OLD.globals.sql.gpg && chown bkp:bkp $OLD.*"
vps_sign /backups/ptmarket "$RB/dump/$OLD.dump.gpg" "$RB/dump/$OLD.globals.sql.gpg"
srv "mkdir -p /srv/sftp/hold && cd $RB/dump && mv $DN.* $DN2.* /srv/sftp/hold/"
rc=0
out=$(restore dump "$ID-ro-pgdata" 2>&1) || rc=$?
[ "$rc" != 0 ] && grep -Eq "\"phase\":\"choose\",\"dump\":\"$OLD\",\"age_h\":\"[0-9]+\"" <<<"$out" \
  && grep -q '"step":"old"' <<<"$out" || fail "o dump antigo devia ser recusado sem --allow-old: $out"
out=$(restore dump "$ID-ro-pgdata" --allow-old 2>&1) || fail "restore.sh dump --allow-old falhou: $out"
grep -q "\"mode\":\"dump\",\"dump\":\"$OLD\"" <<<"$out" || fail "--allow-old: $out"
docker volume rm "$ID-ro-pgdata" >/dev/null
srv "rm -f $RB/dump/$OLD.* && mv /srv/sftp/hold/* $RB/dump/ && rmdir /srv/sftp/hold"
RECUO_OK=1

echo "== assinatura (1/2): dump forjado, cifrado com a chave pública e assinado por outra chave → recusado"
FN=ptmarket-20991231T000000Z
HOST_UID="$(id -u):$(id -g)" docker run --rm --network none -e HOME=/tmp -e HOST_UID -e FN="$FN" -v "$TMP:/x" \
  --entrypoint bash "$IMAGE" -c '
  set -euo pipefail
  export GNUPGHOME=$(mktemp -d)
  mkdir -p /x/forged && cd /x/forged
  echo "CREATE ROLE intruso SUPERUSER LOGIN;" \
    | gpg -q --batch --trust-model always --recipient-file /x/etc/postgres/recipient.asc -e -o "$FN.globals.sql.gpg"
  echo "forjado" | gpg -q --batch --trust-model always --recipient-file /x/etc/postgres/recipient.asc -e -o "$FN.dump.gpg"
  for f in "$FN.globals.sql.gpg" "$FN.dump.gpg"; do
    printf "ptmarket-backup-v1\nstream /backups/ptmarket\npath dump/%s\nsize %s\nsha256 %s\nsource-sha256 -\n" \
      "$f" "$(stat -c %s "$f")" "$(sha256sum < "$f" | cut -c1-64)" > st
    ssh-keygen -Y sign -q -f /x/owner/attacker_key -n ptmarket-backup < st > s
    cat st s > "$f.sig"
  done
  rm -f st s
  chown -R "$HOST_UID" /x/forged'
for f in "$TMP"/forged/*; do
  docker exec -i "$ID-sftp" sh -c "cat > $RB/dump/$(basename "$f") && chown bkp:bkp $RB/dump/$(basename "$f")" < "$f"
done
rc=0
out=$(restore dump "$ID-rx-pgdata" 2>&1) || rc=$?
[ "$rc" != 0 ] && grep -Eq "\"step\":\"verify\",\"detail\":\"dump/$FN\.(dump|globals\.sql)\.gpg: assinatura inv[^\"]*\"" <<<"$out" \
  || fail "o dump forjado devia ser recusado (assinatura inválida): $out"
docker volume inspect "$ID-rx-pgdata" >/dev/null 2>&1 && fail "o volume do restauro recusado devia ser apagado"
srv "rm -f $RB/dump/$FN.*"

echo "== autoconf + PITR: postgresql.auto.conf malicioso no base; base + 3 escritas (a 2.ª com a Storage Box em baixo)"
su_sql "$P" "ALTER SYSTEM SET recovery_end_command = 'touch /var/lib/postgresql/ptm-pwned-recovery-end'" >/dev/null
su_sql "$P" "ALTER SYSTEM SET ssl_passphrase_command = 'touch /var/lib/postgresql/ptm-pwned-ssl'" >/dev/null
su_sql "$P" "ALTER SYSTEM SET shared_preload_libraries = 'pgaudit,ptm_nao_existe'" >/dev/null
out=$(docker exec -u postgres "$P" /opt/ptm-backup/backup-base.sh) || fail "backup-base.sh falhou: $out"
grep -Eq '"event":"backup_base","status":"ok","backup":"base_[0-9A-F]{24}"' <<<"$out" \
  || fail "backup-base.sh sem a linha JSON de sucesso: $out"
for g in recovery_end_command ssl_passphrase_command shared_preload_libraries; do
  su_sql "$P" "ALTER SYSTEM RESET $g" >/dev/null
done
BASE=$(sed -E 's/.*"backup":"(base_[0-9A-F]{24})".*/\1/' <<<"$out")
wait_remote "wal/basebackups_005/${BASE}_backup_stop_sentinel.json"
srv "test -d $RB/wal/basebackups_005/$BASE/tar_partitions && test -z \"\$(find $RB/wal/basebackups_005/$BASE -type f ! -name '*.sig' -exec sh -c 'test -s \"\$1.sig\" || echo \$1' _ {} \;)\"" \
  || fail "backup base $BASE incompleto ou sem assinaturas na Storage Box"
mig_sql "INSERT INTO tenants (slug, custom_domain, name) VALUES ('bkp-w1', 'bkp-w1.test', 'W1')" >/dev/null
docker stop "$ID-sftp" >/dev/null
fails_before=$(su_sql "$P" 'SELECT failed_count FROM pg_stat_archiver')
mig_sql "INSERT INTO tenants (slug, custom_domain, name) VALUES ('bkp-w2', 'bkp-w2.test', 'W2')" >/dev/null
SEG2=$(switch_wal)
wait_archived "$SEG2"
[ "$(su_sql "$P" 'SELECT failed_count FROM pg_stat_archiver')" = "$fails_before" ] \
  || fail "com a Storage Box em baixo o archive_command devia continuar a dar 0 (só escreve na fila)"
docker exec "$P" test -f "$SPOOL/wal/wal_005/$SEG2.lz4" || fail "$SEG2 devia esperar na fila"
docker exec "$P" test -f "$SPOOL/wal/wal_005/$SEG2.lz4.sig" || fail "$SEG2 devia estar assinado na fila"
if docker exec "$P" grep -rqF bkp-w2 "$SPOOL"; then fail "a fila local tem texto em claro"; fi
for _ in $(seq 1 30); do
  docker logs "$S" 2>&1 | grep_all '"event":"backup_ship","status":"error","step":"sftp"' && break
  sleep 1
done
docker logs "$S" 2>&1 | grep_all '"event":"backup_ship","status":"error","step":"sftp"' \
  || fail "o shipper devia registar a falha do envio (linha JSON)"
sftp_up
wait_remote "wal/wal_005/$SEG2.lz4"
PLANT=$(su_sql "$P" "SELECT pg_walfile_name(pg_current_wal_lsn())")
srv "mkdir $RB/wal/wal_005/$PLANT.lz4 && chown bkp:bkp $RB/wal/wal_005/$PLANT.lz4"   # pasta, não ficheiro
T=$(su_sql "$P" "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'")
sleep 1
mig_sql "INSERT INTO tenants (slug, custom_domain, name) VALUES ('bkp-w3', 'bkp-w3.test', 'W3')" >/dev/null
SEG3=$(switch_wal)
[ "$SEG3" = "$PLANT" ] || fail "o segmento mudou entre plantar e arquivar (archive_timeout): repetir o teste"
wait_archived "$SEG3"
for _ in $(seq 1 60); do
  srv "ls $RB/wal/wal_005 | grep -Eq '^$SEG3\.lz4\.conflict-[0-9a-f]{8}\.sig\$'" && break
  sleep 1
done
srv "ls $RB/wal/wal_005 | grep -Eq '^$SEG3\.lz4\.conflict-[0-9a-f]{8}\$'" || fail "plantado: cópia de conflito de $SEG3 em falta"
srv "test -d $RB/wal/wal_005/$SEG3.lz4" || fail "plantado: a pasta plantada foi mexida"
docker logs "$S" 2>&1 | grep_all "\"step\":\"conflict\",\"level\":\"critical\",\"detail\":\"wal/wal_005/$SEG3.lz4" \
  || fail "plantado: sem a linha crítica do shipper"
for _ in $(seq 1 30); do [ "$(spool_files)" = 0 ] && break; sleep 1; done
[ "$(spool_files)" = 0 ] || fail "a fila não esvaziou: $(docker exec "$P" find "$SPOOL" -type f; docker logs "$S" 2>&1 | tail -n 6)"
# WAL contíguo na Storage Box (timeline 1): nenhum buraco entre o primeiro e o último segmento; todos assinados.
segs=$(srv "ls $RB/wal/wal_005" | sed -nE 's/^00000001([0-9A-F]{16})\.lz4(\.conflict-[0-9a-f]{8})?\.sig$/\1/p' | sort -u)
prev=""
for s in $segs; do
  n=$(( 16#${s:0:8} * 256 + 16#${s:8:8} ))
  if [ -n "$prev" ] && [ "$n" != $((prev + 1)) ]; then fail "buraco no WAL arquivado antes de $s"; fi
  prev=$n
done
[ "$(echo "$segs" | wc -w | tr -d ' ')" -ge 5 ] || fail "poucos segmentos arquivados: $segs"
LAST=00000001$(echo "$segs" | tail -n1)
NEXT=$(printf '00000001%08X%08X' $(( (prev + 1) / 256 )) $(( (prev + 1) % 256 )))

echo "== assinatura (2/2): plantar um base forjado (cópia do verdadeiro com outro nome, sentinela sem assinatura)"
FB=base_0000000100000000000000FE
srv "cd $RB/wal/basebackups_005 && cp -a $BASE $FB && cp ${BASE}_backup_stop_sentinel.json ${FB}_backup_stop_sentinel.json \
     && chown -R bkp:bkp $FB ${FB}_backup_stop_sentinel.json"

echo "== renomeado: plantar um segmento verdadeiro com o nome do seguinte ($SEG2 → $NEXT) e uma cópia de conflito inválida"
srv "cd $RB/wal/wal_005 && cp $SEG2.lz4 $NEXT.lz4 && cp $SEG2.lz4.sig $NEXT.lz4.sig && chown bkp:bkp $NEXT.lz4 $NEXT.lz4.sig \
     && printf lixo > $SEG2.lz4.conflict-deadbeef && printf lixo > $SEG2.lz4.conflict-deadbeef.sig \
     && chown bkp:bkp $SEG2.lz4.conflict-deadbeef $SEG2.lz4.conflict-deadbeef.sig \
     && mkdir $NEXT.zst 00000002.history.zst && chown bkp:bkp $NEXT.zst 00000002.history.zst \
     && printf x > 0000000100000000000000AA.ilegivel && chown bkp:bkp 0000000100000000000000AA.ilegivel \
     && chmod 000 0000000100000000000000AA.ilegivel"
# restore_command (o mesmo código da recuperação), sem a verificação global: recusa = 126 (aborta), em falta = 1.
mkdir -p "$TMP/stage/data/wal/wal_005" "$TMP/stage/sig/wal/wal_005" "$TMP/rc"
docker cp -q "$ID-sftp:$RB/wal/wal_005/$NEXT.lz4" "$TMP/stage/data/wal/wal_005/$NEXT.lz4"
docker cp -q "$ID-sftp:$RB/wal/wal_005/$NEXT.lz4.sig" "$TMP/stage/sig/wal/wal_005/$NEXT.lz4.sig"
echo /backups/ptmarket > "$TMP/stage/STREAM"
cp "$TMP/owner/allowed_signers" "$TMP/rc/allowed_signers"
chmod -R a+rX "$TMP/stage" "$TMP/rc"
restore_command() {
  docker run --rm --network none -u postgres -v "$TMP/stage:/staging:ro" -v "$INFRA/backup:/opt/ptm-backup:ro" \
    -v "$TMP/rc:/run/ptm-recovery:ro" --tmpfs /run/ptm-xchg --entrypoint bash "$IMAGE" \
    /opt/ptm-backup/restore.sh __wal "$1" pg_wal/RECOVERYXLOG
}
rc=0
out=$(restore_command "$NEXT" 2>&1) || rc=$?
[ "$rc" = 126 ] && grep -q '"event":"backup_restore_wal","status":"error","step":"verify"' <<<"$out" \
  || fail "restore_command devia recusar o segmento renomeado com 126 (rc=$rc: $out)"
rc=0
out=$(restore_command 00000001000000FF000000FF 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "restore_command: segmento inexistente devia dar 1 (rc=$rc: $out)"
RENOMEADO_OK=1

echo "== ajudante: o postgres não chega à chave por out/ nem work/; ligações em req/ não mexem na chave"
docker run --rm --network none -u root --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add SETUID --cap-add SETGID --security-opt no-new-privileges -v "$TMP/stage:/staging:ro" \
  -v "$INFRA/backup:/opt/ptm-backup:ro" -v "$TMP/rc:/run/ptm-recovery:ro" --tmpfs /run/ptm-key:mode=0700 \
  --tmpfs /run/ptm-xchg:mode=0755 --entrypoint bash "$IMAGE" -c '
  K=/run/ptm-key
  X=/run/ptm-xchg
  F=000000010000000000000099
  printf "SEGREDO-DE-TESTE\n" > $K/key.asc; : > $K/pass; chmod 0600 $K/key.asc $K/pass
  bash /opt/ptm-backup/restore.sh __helper 2>/dev/null &
  for _ in $(seq 1 50); do [ -d $X/req ] && break; sleep 0.1; done
  pg() { gosu postgres bash -c "$1"; }
  ko() { echo "$1" >&2; touch $X/stop; exit 1; }
  pg "ln -s $K/key.asc $X/out/$F" 2>/dev/null && ko "o postgres criou uma ligação em out/"
  pg "ln -s $K/key.asc $X/work/$F" 2>/dev/null && ko "o postgres criou uma ligação em work/"
  pg "ln -s $K $X/req/$F" || ko "req/ devia ser do postgres"
  for _ in $(seq 1 50); do [ -e $X/out/$F.err ] && break; sleep 0.1; done
  [ -e $X/out/$F.err ] || ko "o ajudante não respondeu ao pedido"
  pg "ln -s $K/key.asc $X/req/$F.done"
  for _ in $(seq 1 50); do [ ! -e $X/out/$F.err ] && break; sleep 0.1; done
  [ ! -e $X/out/$F.err ] || ko "o ajudante não tratou o .done"
  [ "$(stat -c "%U %a" $K) $(stat -c "%U %a" $K/key.asc)" = "root 700 root 600" ] && grep -q SEGREDO-DE-TESTE $K/key.asc \
    || ko "a chave ou a pasta dela foram mexidas"
  pg "cat $K/key.asc" 2>/dev/null && ko "o postgres leu a chave"
  pg "grep -rqs SEGREDO-DE-TESTE $X" && ko "o segredo apareceu em $X"
  [ "$(stat -c "%U %a" $X/out) $(stat -c "%U %a" $X/work)" = "root 755 root 700" ] || ko "modos de out/ e work/"
  touch $X/stop
  wait
' || fail "ajudante: um postgres malicioso conseguiu mexer na troca ou na chave"
AJUDANTE_OK=1

echo "== PITR: restore.sh pitr para antes da 3.ª escrita"
out=$(restore pitr "$ID-rp-pgdata" --target-time "$T" 2>&1) || fail "restore.sh pitr falhou: $out"
no_secrets "restore.sh pitr" "$out"
grep -q "\"mode\":\"pitr\",\"base\":\"$BASE\"" <<<"$out" || fail "restore.sh pitr: $out"
grep -q "\"step\":\"conflict\",\"detail\":\"wal/wal_005/$SEG3.lz4: usada" <<<"$out" \
  || fail "plantado: o restauro devia usar a cópia de conflito de $SEG3: $out"
grep -q '"timeline":"2","max_timeline_seen":"1","prefetch":"none"' <<<"$out" || fail "timeline/prefetch: $out"
grep -q "\"step\":\"not_a_file\",\"detail\":\"wal/wal_005/$NEXT.zst" <<<"$out" || fail "pasta: segmento-pasta devia ser ignorado: $out"
grep -q '"step":"sftp_get","detail":".*0000000100000000000000AA.ilegivel' <<<"$out" || fail "entrada ilegível sem aviso: $out"
grep -q "\"step\":\"ignored\",\"detail\":\"wal/basebackups_005/$FB" <<<"$out" || fail "base forjado devia ser ignorado: $out"
grep -q "\"step\":\"ignored\",\"detail\":\"wal/wal_005/$NEXT.lz4: a declara" <<<"$out" || fail "renomeado devia ser ignorado: $out"
grep -q "\"step\":\"conflict\",\"detail\":\"wal/wal_005/$SEG2.lz4.conflict-deadbeef: c" <<<"$out" \
  || fail "a cópia de conflito inválida devia ser descartada: $out"
ASSINATURA_OK=1
srv "cd $RB/wal && rm -rf basebackups_005/$FB basebackups_005/${FB}_backup_stop_sentinel.json wal_005/$NEXT.lz4 wal_005/$NEXT.lz4.sig \
     wal_005/$SEG2.lz4.conflict-deadbeef wal_005/$SEG2.lz4.conflict-deadbeef.sig wal_005/$NEXT.zst wal_005/00000002.history.zst wal_005/0000000100000000000000AA.ilegivel"
grep -q '"step":"timeline"' <<<"$out" && fail "aviso de timeline inesperado: $out"
grep -Eq '"phase":"choose","base":"base_[0-9A-F]{24}","age_h":"0"' <<<"$out" || fail "base escolhido/idade em falta: $out"
PLANTADO_OK=1
docker run --rm --network none -v "$ID-rp-pgdata:/v" --entrypoint bash "$IMAGE" -c '
  set -e
  test ! -e /v/ptm-pwned-recovery-end || { echo "recovery_end_command do backup executado" >&2; exit 1; }
  test ! -e /v/ptm-pwned-ssl || { echo "ssl_passphrase_command do backup executado" >&2; exit 1; }
  q=/v/ptm-restore/postgresql.auto.conf.from-backup
  grep -q ptm_nao_existe "$q" && grep -q ptm-pwned-recovery-end "$q" || { echo "quarentena sem o auto.conf do backup" >&2; exit 1; }
  test -f /v/18/docker/postgresql.auto.conf && test ! -s /v/18/docker/postgresql.auto.conf \
    || { echo "o PGDATA devia ficar com um postgresql.auto.conf vazio" >&2; exit 1; }
' || fail "autoconf: o postgresql.auto.conf do backup não ficou neutralizado"
start_restored "$ID-rp" "$ID-rp-pgdata"
[ "$(su_sql "$ID-rp" "SELECT string_agg(slug, ',' ORDER BY slug) FROM tenants WHERE slug LIKE 'bkp-w_'")" = "bkp-w1,bkp-w2" ] \
  || fail "PITR: esperado só bkp-w1,bkp-w2 ($(su_sql "$ID-rp" "SELECT string_agg(slug, ',') FROM tenants WHERE slug LIKE 'bkp-w_'"))"
[ "$(su_sql "$ID-rp" 'SELECT pg_is_in_recovery()')" = f ] || fail "PITR: o restaurado ficou em recuperação"
[ "$(su_sql "$ID-rp" "$CHAIN_SQL")" = 0 ] || fail "audit_verify_chain com quebras depois do PITR"
[ "$(su_sql "$ID-rp" "SELECT current_setting('recovery_end_command') || '|' || current_setting('ssl_passphrase_command')")" = '|' ] \
  || fail "autoconf: o restaurado tem comandos vindos do backup"
AUTOCONF_OK=1

echo "== timeline: um .history apagado (segmento assinado da timeline 2, sem 00000002.history) → o PITR falha"
TL2=000000020000000000000099.lz4
srv "cp $RB/wal/wal_005/$SEG2.lz4 $RB/wal/wal_005/$TL2 && chown bkp:bkp $RB/wal/wal_005/$TL2"
vps_sign /backups/ptmarket "$RB/wal/wal_005/$TL2"
rc=0
out=$(restore pitr "$ID-rt-pgdata" --target-time "$T" 2>&1) || rc=$?
[ "$rc" != 0 ] && grep -q '"step":"timeline"' <<<"$out" || fail "o PITR devia falhar com um .history apagado: $out"
docker volume inspect "$ID-rt-pgdata" >/dev/null 2>&1 && fail "o volume do restauro recusado devia ser apagado"
srv "rm -f $RB/wal/wal_005/$TL2 $RB/wal/wal_005/$TL2.sig"
TIMELINE_OK=1
PITR_OK=1

srv "rm -rf $RB/wal/wal_005/$SEG3.lz4"   # a pasta plantada sai; a cópia de conflito fica
echo "== cifrado: nada no destino é legível sem a chave privada; tudo assinado"
srv '
  set -euo pipefail
  cd /srv/sftp/backups/ptmarket
  for s in bkp-src-a bkp-w1 bkp-w2 bkp-w3; do
    if grep -rqF "$s" .; then echo "texto claro ($s) no destino" >&2; exit 1; fi
  done
  for f in dump/*.gpg; do [ "$(head -c 5 "$f")" != PGDMP ] || { echo "dump em claro: $f" >&2; exit 1; }; done
  for f in $(find . -type f ! -name "*.sig" | sort); do
    test -s "$f.sig" || { echo "sem assinatura: $f" >&2; exit 1; }
  done
  export GNUPGHOME=$(mktemp -d)
  n=0
  for f in $(find . -type f ! -name "*.json" ! -name "*.sig" | sort); do
    out=$(gpg --batch --list-packets "$f" 2>&1 || true)
    grep -q "pubkey enc packet: .*keyid '"$SUBKEY"'" <<<"$out" || { echo "não cifrado para a chave do owner: $f" >&2; exit 1; }
    grep -q "No secret key" <<<"$out" || { echo "decifrável sem a chave privada: $f" >&2; exit 1; }
    n=$((n + 1))
  done
  [ "$n" -ge 10 ] || { echo "poucos ficheiros verificados: $n" >&2; exit 1; }
' || fail "ficheiros legíveis sem a chave ou sem assinatura"
[ "$(spool_files)" = 0 ] || fail "a fila local não ficou vazia: $(docker exec "$P" find "$SPOOL" -type f)"
CIFRADO_OK=1

echo "== prune com datas simuladas no shipper (BACKUP_PRUNE_NOW=2026-12-05T03:00:00Z)"
srv '
  set -euo pipefail
  R=/srv/sftp/backups; S=$R/prune-sim; D=$S/dump; B=$S/wal/basebackups_005; W=$S/wal/wal_005
  mkdir -p $D $B $W $R/outside/dump $R/prune-sim-other/dump $R/prune-sim-other/wal/wal_005
  t=$(date -u -d 2025-10-01T02:00:00Z +%s); end=$(date -u -d 2026-12-05T02:00:00Z +%s)
  while [ $t -le $end ]; do
    n=ptmarket-$(date -u -d @$t +%Y%m%dT%H%M%SZ); echo x > $D/$n.dump.gpg; echo x > $D/$n.globals.sql.gpg
    t=$((t + 86400))
  done
  echo x > $D/LEIA-ME.txt
  echo x > $D/ptmarket-20261101T020000Z.dump.gpg.part
  echo x > $D/ptmarket-20261204T020000Z.dump.gpg.part
  now=$(date -u -d 2026-12-05T03:00:00Z +%s)
  for spec in 28:10 21:20 15:30 8:40 1:50; do
    days=${spec%%:*}; seg=0000000100000000000000${spec#*:}; b=base_$seg
    mkdir -p $B/$b/tar_partitions; echo x > $B/$b/tar_partitions/part_001.tar.lz4; echo "{}" > $B/$b/metadata.json
    printf "{\"StartWalFileName\":\"%s\",\"FinishTime\":\"%s\"}" $seg \
      "$(date -u -d @$((now - days * 86400)) +%Y-%m-%dT%H:%M:%S.123456Z)" > $B/${b}_backup_stop_sentinel.json
  done
  mkdir -p $B/base_000000010000000000000005/tar_partitions $B/base_000000010000000000000055
  echo x > $B/base_000000010000000000000005/tar_partitions/part_001.tar.lz4
  for x in 05 10 15 20 25 2F 30 35 40 50 55; do echo x > $W/0000000100000000000000${x}.lz4; done
  echo x > $W/000000010000000000000010.00000028.backup.lz4
  echo x > $W/00000002.history.lz4
  echo x > $W/nao-mexer.txt
  echo x > $R/outside/dump/ptmarket-20250101T020000Z.dump.gpg
  echo x > $R/prune-sim-other/dump/ptmarket-20250101T020000Z.dump.gpg
  echo x > $R/prune-sim-other/wal/wal_005/000000010000000000000001.lz4
  chown -R bkp:bkp $R/prune-sim $R/outside $R/prune-sim-other'
SB=/srv/sftp/backups/prune-sim/wal/basebackups_005
vps_sign /backups/prune-sim $SB/base_0000000100000000000000{10,20,30,40,50}_backup_stop_sentinel.json
srv "set -e; B=$SB; F=base_0000000100000000000000F0; mkdir -p \$B/\$F/tar_partitions; echo x > \$B/\$F/tar_partitions/part_001.tar.lz4
  printf '{\"StartWalFileName\":\"0000000100000000000000F0\",\"FinishTime\":\"2025-11-01T00:00:00.000000Z\"}' > \$B/\${F}_backup_stop_sentinel.json
  echo x > /srv/sftp/backups/prune-sim/dump/ptmarket-20260115T990000Z.dump.gpg
  chown -R bkp:bkp /srv/sftp/backups/prune-sim"
srv "S=/srv/sftp/backups/prune-sim; mkdir \$S/dump/ptmarket-20260510T030000Z.dump.gpg \$S/wal/wal_005/000000010000000000000011.lz4
  echo x > \$S/wal/basebackups_005/base_000000010000000000000030_backup_stop_sentinel.json.part-123
  chown -R bkp:bkp \$S"
snap() { srv 'cd /srv/sftp/backups && find prune-sim outside prune-sim-other | sort | sha256sum'; }
before=$(snap)
prune() { docker exec -e BACKUP_PRUNE_NOW=2026-12-05T03:00:00Z "$@" "$S" /opt/ptm-backup/prune.sh; }
out=$(prune -e BACKUP_SFTP_PATH=/backups/prune-sim -e BACKUP_PRUNE_DRY_RUN=1) || fail "prune.sh (dry-run) falhou: $out"
[ "$(snap)" = "$before" ] || fail "prune.sh em dry-run apagou ficheiros"
out=$(prune -e BACKUP_SFTP_PATH=/backups/prune-sim 2>&1) || fail "prune.sh falhou: $out"
grep -q '"step":"sentinel","detail":"ignorada: wal/basebackups_005/base_0000000100000000000000F0_backup_stop_sentinel.json: sem assinatura"' <<<"$out" \
  || fail "sentinela: a sentinela sem assinatura devia ser ignorada: $out"
grep -q '"step":"dump_date"' <<<"$out" || fail "sentinela/M6: o dump com data ilegível devia dar aviso: $out"
srv "test -f /srv/sftp/backups/prune-sim/dump/ptmarket-20260115T990000Z.dump.gpg" || fail "o dump com data ilegível foi apagado"
SENTINELA_OK=1
grep -q '"step":"not_a_file","detail":"dump/ptmarket-20260510T030000Z.dump.gpg' <<<"$out" || fail "pasta: prune sem aviso: $out"
srv "test -d /srv/sftp/backups/prune-sim/dump/ptmarket-20260510T030000Z.dump.gpg \
     && test -d /srv/sftp/backups/prune-sim/wal/wal_005/000000010000000000000011.lz4 \
     && test ! -e /srv/sftp/backups/prune-sim/wal/basebackups_005/base_000000010000000000000030_backup_stop_sentinel.json.part-123" \
  || fail "pasta: o prune mexeu nas pastas plantadas ou deixou a .part órfã da sentinela"
PASTA_OK=1
grep -Eq '"event":"backup_prune","status":"ok","dumps_deleted":"[0-9]+","bases_deleted":"3","wal_deleted":"7","parts_deleted":"2","anchor":"base_000000010000000000000030"' \
  <<<"$out" || fail "prune.sh: contagens inesperadas: $out"
srv '
  set -euo pipefail
  S=/srv/sftp/backups/prune-sim
  cd $S/dump
  [ "$(ls | grep -cE "^ptmarket-[0-9]{8}T020000Z\.dump\.gpg$")" = 41 ] || { echo "dumps: $(ls | wc -l)" >&2; exit 1; }
  [ "$(ls | grep -cE "^ptmarket-[0-9]{8}T020000Z\.globals\.sql\.gpg$")" = 41 ] || { echo "globais" >&2; exit 1; }
  [ "$(ls -d *.dump.gpg | awk -F"[-T]" "\$2 >= 20261106" | wc -l)" = 30 ] || { echo "30 diários" >&2; exit 1; }
  [ "$(ls -d *.dump.gpg | grep -E "^ptmarket-[0-9]{6}01T" | tr "\n" " ")" = "ptmarket-20260101T020000Z.dump.gpg ptmarket-20260201T020000Z.dump.gpg ptmarket-20260301T020000Z.dump.gpg ptmarket-20260401T020000Z.dump.gpg ptmarket-20260501T020000Z.dump.gpg ptmarket-20260601T020000Z.dump.gpg ptmarket-20260701T020000Z.dump.gpg ptmarket-20260801T020000Z.dump.gpg ptmarket-20260901T020000Z.dump.gpg ptmarket-20261001T020000Z.dump.gpg ptmarket-20261101T020000Z.dump.gpg ptmarket-20261201T020000Z.dump.gpg " ] \
    || { echo "12 mensais" >&2; exit 1; }
  [ "$(ls -d *.dump.gpg | awk -F"[-T]" "\$2 < 20260101" | wc -l)" = 0 ] || { echo "dumps antigos ficaram" >&2; exit 1; }
  test -f LEIA-ME.txt && test -f ptmarket-20261204T020000Z.dump.gpg.part && test ! -e ptmarket-20261101T020000Z.dump.gpg.part \
    || { echo "LEIA-ME/.part" >&2; exit 1; }
  cd $S/wal/basebackups_005
  [ "$(ls | tr "\n" " ")" = "base_000000010000000000000030 base_000000010000000000000030_backup_stop_sentinel.json base_000000010000000000000030_backup_stop_sentinel.json.sig base_000000010000000000000040 base_000000010000000000000040_backup_stop_sentinel.json base_000000010000000000000040_backup_stop_sentinel.json.sig base_000000010000000000000050 base_000000010000000000000050_backup_stop_sentinel.json base_000000010000000000000050_backup_stop_sentinel.json.sig base_000000010000000000000055 base_0000000100000000000000F0 base_0000000100000000000000F0_backup_stop_sentinel.json " ] \
    || { echo "bases: $(ls | tr "\n" " ")" >&2; exit 1; }
  cd $S/wal/wal_005
  [ "$(ls | tr "\n" " ")" = "000000010000000000000011.lz4 000000010000000000000030.lz4 000000010000000000000035.lz4 000000010000000000000040.lz4 000000010000000000000050.lz4 000000010000000000000055.lz4 00000002.history.lz4 nao-mexer.txt " ] \
    || { echo "WAL: $(ls | tr "\n" " ")" >&2; exit 1; }
  cd /srv/sftp/backups
  test -f outside/dump/ptmarket-20250101T020000Z.dump.gpg && test -f prune-sim-other/dump/ptmarket-20250101T020000Z.dump.gpg \
    && test -f prune-sim-other/wal/wal_005/000000010000000000000001.lz4 || { echo "apagou fora da pasta" >&2; exit 1; }
' || fail "prune.sh: retenção errada"
for bad in / /backups/.. /backups/../outside; do
  rc=0
  out=$(prune -e "BACKUP_SFTP_PATH=$bad" 2>&1) || rc=$?
  [ "$rc" = 1 ] && grep -q '"step":"config"' <<<"$out" || fail "prune.sh devia recusar BACKUP_SFTP_PATH=$bad: $out"
done
srv 'test -f /srv/sftp/backups/outside/dump/ptmarket-20250101T020000Z.dump.gpg' || fail "prune.sh apagou fora da pasta"
out=$(docker exec "$S" /opt/ptm-backup/prune.sh) || fail "prune.sh no destino real falhou: $out"
grep -q '"dumps_deleted":"0","bases_deleted":"0","wal_deleted":"0"' <<<"$out" \
  || fail "prune.sh apagou backups recentes: $out"
PRUNE_OK=1

[ "${ERRO_OK:-0}${DUMP_OK:-0}${PITR_OK:-0}${CIFRADO_OK:-0}${PRUNE_OK:-0}${RED_OK:-0}${CONFLITO_OK:-0}${ASSINATURA_OK:-0}${RENOMEADO_OK:-0}${AUTOCONF_OK:-0}${AJUDANTE_OK:-0}${RECUO_OK:-0}${PLANTADO_OK:-0}${LIGACAO_OK:-0}${REDEEXT_OK:-0}${SENTINELA_OK:-0}${TIMELINE_OK:-0}${PASTA_OK:-0}${TRANSITORIO_OK:-0}" \
  = 1111111111111111111 ] || fail "provas em falta"
echo "OK: dump pitr cifrado prune erro rede conflito assinatura renomeado autoconf ajudante recuo plantado ligacao redeext sentinela timeline pasta transitorio"
