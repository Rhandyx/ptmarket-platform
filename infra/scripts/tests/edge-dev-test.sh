#!/usr/bin/env bash
# Prova do edge (épico 05, cartão 02): as rotas de infra/caddy com upstreams de eco descartáveis.
# Rede, ecos, edge e cliente com nomes únicos; tudo é apagado no fim. Não toca no compose de dev.
# Saída esperada: OK: host headers ip token health 5xx media
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../.."   # infra/
INFRA=$PWD
fail() { echo "ERRO: $*" >&2; exit 1; }
docker info >/dev/null 2>&1 || fail "Docker não está a correr"

# A imagem do edge é a do compose (tag + digest): o teste prova o que o dev corre.
CADDY_IMG=$(awk '/^  edge:/{e=1} e && /image: caddy:/{print $2; exit}' docker-compose.dev.yml)
[ -n "$CADDY_IMG" ] || fail "imagem do serviço edge não encontrada no compose"
CURL_IMG=curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40

ID="ptm-edgetest-$$"
SUBNET=172.31.251.0/24
EDGE_IP=172.31.251.240
CLIENT_IP=172.31.251.241
HOST=demo-camara.localhost
TMP=$(mktemp -d)
cleanup() {
  docker rm -f "$ID-edge" "$ID-api" "$ID-web" >/dev/null 2>&1 || true
  docker network rm "$ID" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# 0. Configuração válida.
docker run --rm -v "$INFRA/caddy:/etc/caddy:ro" -e EDGE_ENV=dev -e EDGE_TRUSTED_PROXIES= \
  -e API_UPSTREAM=api:8080 -e WEB_UPSTREAM=web:8080 "$CADDY_IMG" \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
  || fail "caddy validate falhou"

# O hash da CSP da página 5xx tem de ser o do <style> do ficheiro.
style_hash=$(python3 -I -c '
import re, sys, hashlib, base64
s = re.search(r"<style>(.*?)</style>", open(sys.argv[1]).read(), re.S).group(1)
print(base64.b64encode(hashlib.sha256(s.encode()).digest()).decode())' "$INFRA/caddy/errors/5xx.html")
grep -q "sha256-$style_hash" "$INFRA/caddy/routes.caddy" \
  || fail "o hash do <style> de errors/5xx.html não coincide com a CSP de routes.caddy"

# Ecos: devolvem o que lhes chegou (Host, IP, token, X-Forwarded-For, peer).
mkdir -p "$TMP/echo" "$TMP/media/stores/s1"
cat > "$TMP/echo/Caddyfile" <<'EOF'
{
	admin off
}
:8080 {
	# Um upstream que tenta enfraquecer os cabeçalhos: o edge impõe os seus, salvo o Cache-Control.
	@weak path /api/v1/cached /lojas-fracas
	header @weak {
		Cache-Control "public, max-age=60"
		X-Frame-Options SAMEORIGIN
		Content-Security-Policy "default-src *"
		Referrer-Policy unsafe-url
		X-Content-Type-Options none
	}
	respond `who={$WHO}
host={hostport}
cfip={header.CF-Connecting-IP}
tok={header.X-Internal-Token}
xff={header.X-Forwarded-For}
` 200
}
EOF
printf 'RIFF\x1a\x00\x00\x00WEBPVP8L\x0d\x00\x00\x00\x2f\x00\x00\x00\x10\x07\x10\x11\x11\x88\x88\xfe\x07\x00' \
  > "$TMP/media/stores/s1/card.webp"
printf '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$TMP/media/a.svg"
chmod -R a+rX "$TMP"

docker network create --subnet "$SUBNET" "$ID" >/dev/null
for who in api web; do
  docker run -d --name "$ID-$who" --network "$ID" -e WHO="$who" -v "$TMP/echo:/etc/echo:ro" "$CADDY_IMG" \
    caddy run --config /etc/echo/Caddyfile --adapter caddyfile >/dev/null
done
docker run -d --name "$ID-edge" --network "$ID" --ip "$EDGE_IP" \
  -e EDGE_ENV=dev -e EDGE_TRUSTED_PROXIES= -e API_UPSTREAM="$ID-api:8080" -e WEB_UPSTREAM="$ID-web:8080" \
  -v "$INFRA/caddy:/etc/caddy:ro" -v "$TMP/media:/srv/media:ro" \
  --read-only --tmpfs /config --tmpfs /data --cap-drop ALL --cap-add NET_BIND_SERVICE \
  --security-opt no-new-privileges:true "$CADDY_IMG" >/dev/null

# Cliente com IP fixo na rede de teste: é este o "IP real" que tem de chegar aos upstreams.
# Imprime os cabeçalhos da resposta, uma linha em branco e o corpo.
req() {
  docker run --rm --network "$ID" --ip "$CLIENT_IP" "$CURL_IMG" -sk --path-as-is -D - \
    --resolve "$HOST:443:$EDGE_IP" "$@" 2>/dev/null | tr -d '\r'
}
status() { head -1 <<<"$1" | awk '{print $2}'; }
hdr() { awk -v h="$(tr '[:upper:]' '[:lower:]' <<<"$2"):" 'tolower($1)==h{sub(/^[^:]*: */,""); print; exit}' <<<"$1"; }
body_has() { grep -qx -- "$2" <<<"$1"; }

for _ in $(seq 1 50); do
  [ "$(status "$(req "https://$HOST/")")" = 200 ] && break
  sleep 0.2
done

# host: /api/* vai à API e o resto ao Next, com o Host do browser intacto.
r=$(req "https://$HOST/api/v1/catalog/stores")
[ "$(status "$r")" = 200 ] || fail "host: /api/v1 não chegou à API ($(status "$r"))"
body_has "$r" "who=api" || fail "host: /api/v1 não foi para a API"
body_has "$r" "host=$HOST" || fail "host: a API não recebeu Host=$HOST"
r=$(req "https://$HOST/lojas")
body_has "$r" "who=web" || fail "host: / não foi para o Next"
body_has "$r" "host=$HOST" || fail "host: o Next não recebeu Host=$HOST"
[ -z "$(hdr "$r" Server)" ] || fail "host: a resposta traz cabeçalho Server"

# headers: a API leva os cabeçalhos de segurança impostos pelo edge; o Next leva XFO e nosniff.
API_CSP="default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
for p in /api/v1/catalog/stores /api/v1/cached; do
  r=$(req "https://$HOST$p")
  [ "$(hdr "$r" Content-Security-Policy)" = "$API_CSP" ] || fail "headers: $p sem a CSP da API"
  [ "$(hdr "$r" X-Frame-Options)" = DENY ] || fail "headers: $p sem X-Frame-Options: DENY"
  [ "$(hdr "$r" X-Content-Type-Options)" = nosniff ] || fail "headers: $p sem nosniff"
  [ "$(hdr "$r" Referrer-Policy)" = no-referrer ] || fail "headers: $p sem Referrer-Policy: no-referrer"
  [ "$(hdr "$r" Cross-Origin-Resource-Policy)" = same-origin ] || fail "headers: $p sem CORP same-origin"
  [ "$(hdr "$r" Strict-Transport-Security)" = max-age=31536000 ] || fail "headers: $p sem HSTS"
  [ "$(grep -ci '^x-frame-options:' <<<"$r")" = 1 ] || fail "headers: $p com X-Frame-Options repetido"
  [ "$(grep -ci '^cache-control:' <<<"$r")" = 1 ] || fail "headers: $p com Cache-Control repetido ou ausente"
done
[ "$(hdr "$(req "https://$HOST/api/v1/catalog/stores")" Cache-Control)" = no-store ] || fail "headers: API sem no-store por defeito"
[ "$(hdr "$(req "https://$HOST/api/v1/cached")" Cache-Control)" = "public, max-age=60" ] \
  || fail "headers: o Cache-Control da API foi substituído"
for p in /lojas /lojas-fracas; do
  r=$(req "https://$HOST$p")
  [ "$(hdr "$r" X-Frame-Options)" = DENY ] || fail "headers: $p sem X-Frame-Options: DENY"
  [ "$(hdr "$r" X-Content-Type-Options)" = nosniff ] || fail "headers: $p sem nosniff"
done
r=$(req "https://$HOST/lojas-fracas")
[ "$(hdr "$r" Content-Security-Policy)" = "default-src *" ] || fail "headers: o edge mexeu na CSP do Next"

# ip: CF-Connecting-IP e X-Forwarded-For forjados não passam; chega o IP real do cliente.
r=$(req -H "CF-Connecting-IP: 1.2.3.4" -H "X-Forwarded-For: 6.6.6.6" "https://$HOST/api/v1/x")
body_has "$r" "cfip=$CLIENT_IP" || fail "ip: CF-Connecting-IP não foi substituído pelo IP real ($(grep '^cfip=' <<<"$r"))"
! grep -q '1\.2\.3\.4\|6\.6\.6\.6' <<<"$r" || fail "ip: um IP forjado chegou ao upstream"
r=$(req -H "CF-Connecting-IP: 1.2.3.4" "https://$HOST/")
body_has "$r" "cfip=$CLIENT_IP" || fail "ip: CF-Connecting-IP forjado chegou ao Next"

# token: X-Internal-Token (e X-Forwarded-Host) de fora são apagados.
r=$(req -H "X-Internal-Token: forjado" -H "X-Forwarded-Host: outra.localhost" "https://$HOST/api/v1/x")
body_has "$r" "tok=" || fail "token: X-Internal-Token forjado chegou à API"
! grep -q 'outra\.localhost' <<<"$r" || fail "token: X-Forwarded-Host forjado chegou à API"
r=$(req -H "X-Internal-Token: forjado" "https://$HOST/")
body_has "$r" "tok=" || fail "token: X-Internal-Token forjado chegou ao Next"

# health: saúde só na rede interna; caminhos com `..` recusados.
for p in /health/ready /health/live /health /healthz /readyz; do
  [ "$(status "$(req "https://$HOST$p")")" = 404 ] || fail "health: $p não deu 404"
done
for p in /api/../health/ready /api/%2e%2e/health/ready /x/..; do
  [ "$(status "$(req "https://$HOST$p")")" = 400 ] || fail "health: $p não deu 400"
done

# media: CDN de dev só para .webp válidos, só GET/HEAD, sem listagem.
r=$(req "https://$HOST/media/stores/s1/card.webp")
[ "$(status "$r")" = 200 ] || fail "media: .webp não deu 200 ($(status "$r"))"
[ "$(hdr "$r" Content-Type)" = image/webp ] || fail "media: Content-Type não é image/webp"
[ "$(hdr "$r" X-Content-Type-Options)" = nosniff ] || fail "media: falta nosniff"
[ "$(status "$(req -I "https://$HOST/media/stores/s1/card.webp")")" = 200 ] || fail "media: HEAD não deu 200"
for p in /media/../x /media/%2e%2e/a.svg; do
  [ "$(status "$(req "https://$HOST$p")")" = 400 ] || fail "media: $p não foi recusado"
done
for p in /media/a.svg /media/stores/ /media/stores/s1 /media/Stores/s1/card.webp /media/stores/s1/nao-existe.webp; do
  [ "$(status "$(req "https://$HOST$p")")" = 404 ] || fail "media: $p não deu 404"
done
r=$(req -X POST -d x "https://$HOST/media/stores/s1/card.webp")
[ "$(status "$r")" = 405 ] || fail "media: POST não deu 405 ($(status "$r"))"

# 5xx: upstream parado → página estática com Retry-After (depois dos 15 s de tentativas).
docker stop -t 1 "$ID-web" >/dev/null
r=$(req "https://$HOST/")
[ "$(status "$r")" = 502 ] || fail "5xx: upstream parado não deu 502 ($(status "$r"))"
[ "$(hdr "$r" Retry-After)" = 30 ] || fail "5xx: falta Retry-After: 30"
grep -q 'Estamos a atualizar a plataforma. Volte a tentar dentro de momentos.' <<<"$r" \
  || fail "5xx: a página não tem o texto esperado"
grep -q "style-src 'sha256-$style_hash'" <<<"$(hdr "$r" Content-Security-Policy)" || fail "5xx: CSP sem o hash do <style>"
[ -z "$(hdr "$r" Server)" ] || fail "5xx: a página traz cabeçalho Server"
[ "$(hdr "$r" Referrer-Policy)" = no-referrer ] || fail "5xx: falta Referrer-Policy: no-referrer"
[ "$(hdr "$r" X-Frame-Options)" = DENY ] || fail "5xx: falta X-Frame-Options: DENY"
r=$(req "https://$HOST/api/v1/x")
body_has "$r" "who=api" || fail "5xx: a API deixou de responder com o Next parado"

echo "OK: host headers ip token health 5xx media"
