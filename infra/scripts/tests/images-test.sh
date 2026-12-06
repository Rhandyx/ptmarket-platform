#!/usr/bin/env bash
# Prova das imagens (épico 05, cartão 13). Uso: images-test.sh <tag>   (as imagens vêm de build-images.sh <tag>)
#  - cada imagem corre como não root (Config.User);
#  - a API sem variáveis sai com "erro de arranque" e código != 0, sem imprimir o ambiente;
#  - docker history --no-trunc e as camadas (docker save) não têm .env, chaves nem credenciais de dev/tokens;
#  - a imagem web não tem src/, e2e/ nem tests/; a API não tem a feature de testes nem o binário openapi;
#  - imprime o tamanho de cada imagem.
# Saída esperada: OK: api worker web migrate
set -euo pipefail
export LC_ALL=C
TAG="${1:?uso: images-test.sh <tag>}"
NAMES="api worker web migrate"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ptm-images-test.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FALHOU: $*" >&2; exit 1; }

for n in $NAMES; do
  docker image inspect "ptmarket/$n:$TAG" >/dev/null 2>&1 || fail "imagem ptmarket/$n:$TAG não existe (correr build-images.sh $TAG)"
done

# 1. plataforma, utilizador não root, tamanhos, labels
for n in $NAMES; do
  img="ptmarket/$n:$TAG"
  user="$(docker image inspect -f '{{.Config.User}}' "$img")"
  case "$user" in ""|root|0|0:*|root:*) fail "$n corre como root (User='$user')";; esac
  arch="$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$img")"
  [ "$arch" = "linux/amd64" ] || fail "$n não é linux/amd64 ($arch)"
  for l in title version revision created; do
    v="$(docker image inspect -f "{{index .Config.Labels \"org.opencontainers.image.$l\"}}" "$img")"
    [ -n "$v" ] || fail "$n sem label org.opencontainers.image.$l"
  done
  # Segredos em ENV da imagem (nomes sensíveis com valor).
  if docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img" | grep -Eq '^(INTERNAL_PROXY_TOKEN|DATABASE_[A-Z_]*URL|[A-Z_]*(PASSWORD|SECRET|TOKEN|KEY))=.+'; then
    fail "$n tem variável sensível no ENV da imagem"
  fi
  echo "$n: user=$user"
done

# 2. API sem variáveis: erro de arranque, código != 0, sem imprimir ambiente
out="$WORK/api-run.txt"
set +e
docker run --rm --network none --read-only --platform linux/amd64 "ptmarket/api:$TAG" >"$out" 2>&1
code=$?
set -e
[ "$code" -ne 0 ] || fail "a API arrancou sem variáveis (código 0)"
grep -q 'erro de arranque' "$out" || fail "a API não disse 'erro de arranque'"
[ "$(wc -l <"$out")" -le 5 ] || fail "a API imprimiu demasiado ao falhar (ambiente?)"
if grep -Eq '(PATH=|HOME=|HOSTNAME=|postgres://)' "$out"; then fail "a API imprimiu ambiente/URLs ao falhar"; fi
echo "api sem variáveis: código $code, 'erro de arranque' presente"

# 3. histórico e camadas
for n in $NAMES; do
  img="ptmarket/$n:$TAG"
  hist="$WORK/$n-history.txt"
  docker history --no-trunc --format '{{.CreatedBy}}' "$img" >"$hist"
  if grep -Eqi '(\.env([^.]|$)|dev_migrator|PRIVATE KEY|INTERNAL_PROXY_TOKEN=[^ ]|\.pem|id_rsa)' "$hist"; then
    fail "docker history de $n tem referência a segredo"
  fi
  root="$WORK/$n-fs"; mkdir -p "$root"
  docker save "$img" -o "$WORK/$n.tar"
  mkdir "$WORK/$n-save" && tar -xf "$WORK/$n.tar" -C "$WORK/$n-save"
  # Extrai todas as camadas (blobs que são tar); ignora manifests/configs.
  # Um ficheiro não extraído é um ficheiro não verificado: contar falhas de extração das camadas.
  xfail=0
  while IFS= read -r f; do
    tar -tf "$f" >/dev/null 2>&1 || continue
    tar -xf "$f" -C "$root" 2>>"$WORK/$n-tar.err" || xfail=$((xfail + 1))
  done < <(find "$WORK/$n-save" -type f)
  [ "$xfail" -eq 0 ] || fail "$n: $xfail camada(s) não extraídas por completo ($(head -3 "$WORK/$n-tar.err"))"
  rm -rf "$WORK/$n-save" "$WORK/$n.tar"
  bad="$(cd "$root" && find . \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.key' -o -name 'id_rsa*' -o -name 'id_ed25519*' \) \
        -not -path './etc/ssl/*' -not -path './usr/share/ca-certificates/*' -not -path './usr/lib/ssl/*' -not -path '*/node_modules/*' -not -name '.env.example' | head -5)"
  [ -z "$bad" ] || fail "$n tem ficheiros de segredo: $bad"
  # Strings de segredo no conteúdo, binários incluídos, só no código NOSSO (/app, /usr/local): as libs do SO e o
  # node trazem "BEGIN PRIVATE KEY" de fábrica. node_modules fora: pacotes de terceiros.
  hit="$(cd "$root" && grep -rl -a -E 'BEGIN [A-Z ]*PRIVATE KEY' --exclude-dir=node_modules app usr/local 2>/dev/null | head -3 || true)"
  [ -z "$hit" ] || fail "$n tem chaves privadas: $hit"
  # Credenciais com valor, no rootfs INTEIRO (node_modules incluído): URLs com password, tokens de cloud/GitHub/Stripe,
  # o papel de dev e o token interno. Allowlist: certificados públicos do SO, as libs partilhadas do SO e o binário do
  # node das bases (fixadas por digest; dados binários com sequências aleatórias tipo AKIA…).
  hit="$(cd "$root" && find . -type f -not -path './nodejs/bin/node' -not -path '*/ssl/*' -not -path '*/ca-certificates/*' \
        -not -path './usr/lib/x86_64-linux-gnu/*' -not -path './lib/x86_64-linux-gnu/*' -print0 \
        | xargs -0 grep -l -a -E 'dev_migrator|INTERNAL_PROXY_TOKEN=[A-Za-z0-9]|postgres(ql)?://[^:/@[:space:]"]+:[^@/[:space:]"]+@|AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{20,}|sk_live_[A-Za-z0-9]{10,}|rk_live_[A-Za-z0-9]{10,}' 2>/dev/null | head -3 || true)"
  [ -z "$hit" ] || fail "$n tem credenciais/tokens: $hit"
  # Tamanho do rootfs extraído (estável; o Size do docker varia com o containerd: comprimido vs descompactado).
  echo "camadas de $n: sem .env, chaves nem credenciais; tamanho $(du -sm "$root" | cut -f1) MiB"
done

# 4. conteúdo específico
web="$WORK/web-fs"
for d in app/src app/e2e app/tests; do [ ! -e "$web/$d" ] || fail "a imagem web contém $d"; done
[ -f "$web/app/server.js" ] || fail "web sem server.js"
[ -d "$web/app/.next/static" ] || fail "web sem .next/static"
[ ! -e "$WORK/api-fs/usr/local/bin/openapi" ] || fail "a API contém o binário openapi"
for b in ptmarket-api ptmarket-admin healthcheck; do [ -x "$WORK/api-fs/usr/local/bin/$b" ] || fail "api sem $b"; done
for b in worker verify-audit drain-check; do [ -x "$WORK/worker-fs/usr/local/bin/$b" ] || fail "worker sem $b"; done
[ -x "$WORK/migrate-fs/usr/local/bin/sqlx" ] || fail "migrate sem sqlx"
[ -f "$WORK/migrate-fs/app/check-migration-compat.sh" ] || fail "migrate sem check-migration-compat.sh"
[ -f "$WORK/migrate-fs/app/bootstrap/event-triggers.sql" ] || fail "migrate sem bootstrap SQL"
ls "$WORK"/migrate-fs/app/migrations/*.sql >/dev/null 2>&1 || fail "migrate sem migrations"
[ ! -e "$WORK/migrate-fs/app/migrations/tests" ] || fail "migrate contém migrations/tests (testes de dev)"

# 5. web arranca em linux/amd64: o sharp (único addon nativo, trocado para o alvo) carrega e o server.js responde.
docker run --rm --network none --read-only --platform linux/amd64 "ptmarket/web:$TAG" \
  -e "const s=require('/app/node_modules/sharp');if(!s.versions||!s.versions.vips)process.exit(1)" \
  || fail "web: o sharp não carrega em linux/amd64"
WEB_PORT="${WEB_TEST_PORT:-3198}"
cid="$(docker run -d --rm --platform linux/amd64 -p "127.0.0.1:$WEB_PORT:3000" -e CDN_PUBLIC_URL=https://cdn.ptmarket.pt "ptmarket/web:$TAG")"
trap 'docker rm -f "$cid" >/dev/null 2>&1 || true; cleanup' EXIT
hdr="$WORK/web-headers.txt"
for _ in $(seq 1 60); do
  curl -s -D "$hdr" -o /dev/null "http://127.0.0.1:$WEB_PORT/nao-existe-imagens-test" 2>/dev/null && break
  sleep 1
done
grep -q '^HTTP/1.1 404' "$hdr" || fail "web: /nao-existe não deu 404 ($(head -1 "$hdr" 2>/dev/null))"
grep -qi "^content-security-policy:.*img-src 'self' https://cdn.ptmarket.pt blob: data:" "$hdr" \
  || fail "web: CSP sem a origem da CDN de runtime"
docker rm -f "$cid" >/dev/null
echo "web: server.js responde 404 com CSP (CDN de runtime); sharp carrega"

echo "OK: $NAMES"
