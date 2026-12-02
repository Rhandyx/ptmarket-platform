# 02 — Caddyfile versionado + edge de dev igual à produção (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** — · **Paralelo com:** 01, 04, 09, 12

## Objetivo
Um único conjunto de rotas Caddy serve dev e produção: `/api/*` no mesmo domínio, `Host` preservado e IP real do cliente entregue de forma fiável. Em dev, o edge faz também de CDN local das imagens. Fecha a dívida "proxy de dev/produção" do ESTADO.

## Pode alterar
- `infra/caddy/{Caddyfile,routes.caddy,sites/dev.caddy,errors/5xx.html}`, `infra/scripts/tests/edge-dev-test.sh` (criar) · `infra/README.md` · `infra/docker-compose.dev.yml` (editar: só o serviço novo `edge`, com `profiles: ["edge"]`)

## Não tocar
- `backend-rust/**`, `frontend-web/**`, `migrations/**`, `infra/postgres/**` — outros cartões, o épico 04 e o agy.
- Serviços e volumes existentes do compose de dev — sem `down -v`.

## Contexto exato (não ler specs)
```
Caddyfile (global): admin off; servers { trusted_proxies static {$EDGE_TRUSTED_PROXIES}; client_ip_headers CF-Connecting-IP }; import sites/{$EDGE_ENV}.caddy (dev: lista vazia = nenhum proxy é de confiança)
routes.caddy = snippet (ptm_routes), igual em dev e prod:
 1. Apagar do pedido X-Internal-Token, X-Forwarded-Host e X-Forwarded-For vindos de fora.
 2. /health/*, /healthz, /readyz → 404 (só rede interna). /media/* → 404 (em produção as imagens saem de https://cdn.ptmarket.pt, nunca da origem).
 3. /api/* → reverse_proxy {$API_UPSTREAM} (request_body max_size 1MB); o resto → reverse_proxy {$WEB_UPSTREAM}. Nos dois: header_up CF-Connecting-IP {client_ip} (SEMPRE reescrito; o valor do cliente nunca passa); Host intacto (nunca header_up Host); lb_try_duration 15s + lb_try_interval 250ms (um deploy não dá 502).
 4. encode zstd gzip; sem cabeçalho Server. CSP/HSTS continuam a ser do Next (não duplicar).
 5. handle_errors 502/503/504 → errors/5xx.html + Retry-After: 30. HTML válido, lang="pt-PT", sem JS, contraste AA, 375 px. Texto: "Estamos a atualizar a plataforma. Volte a tentar dentro de momentos."
sites/dev.caddy: https://localhost, https://*.localhost { tls internal; [CDN de dev] ; import ptm_routes }
 CDN de dev (SÓ neste ficheiro, antes do import): /media/* → file_server sobre {$MEDIA_LOCAL_ROOT} (a pasta do driver `local`, montada só de leitura); só GET/HEAD; só ^/media/[a-z0-9][a-z0-9/_-]{0,200}\.webp$; Content-Type image/webp; X-Content-Type-Options nosniff; sem listagem. Em dev a API usa CDN_PUBLIC_URL=https://localhost:${DEV_EDGE_PORT}/media.
Compose dev: imagem caddy com tag exata + digest; 127.0.0.1:${DEV_EDGE_PORT:-3101}:443; rede com subnet fixa 172.31.250.0/24; extra_hosts host.docker.internal:host-gateway; API e Next correm no host (portas por variável; o porto 3000 é de outro projeto).
A API decide o tenant pelo Host e só aceita CF-Connecting-IP de um peer que esteja em TRUSTED_PROXY_CIDRS.
```

## Feito quando
- [ ] `caddy validate` passa; com o perfil `edge`, `https://demo-camara.localhost:3101/` chega ao Next e `/api/v1/…` à API com o mesmo Host. README: como subir, que peer a API vê em dev (para `TRUSTED_PROXY_CIDRS`), o valor de `CDN_PUBLIC_URL` em dev e que o Next de dev pode voltar a HTTP (o TLS é do Caddy; o cookie `__Host-` continua `Secure`).
- [ ] Teste novo: `edge-dev-test.sh` (upstreams de eco descartáveis) cobre Host preservado, `CF-Connecting-IP: 1.2.3.4` forjado substituído pelo IP real, `X-Internal-Token` forjado removido, `/health/ready` → 404, upstream parado → página 5xx, e a CDN de dev (ficheiro `.webp` → 200; `/media/../x`, `/media/a.svg` e `POST` recusados).

## Prova (um comando)
`infra/scripts/tests/edge-dev-test.sh` → esperado: `OK: host ip token health 5xx media`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Infra de dev — `DEV_CHECK_NO_UP=1 infra/scripts/dev-check.sh` continua `OK`. Página 5xx — prova em browser (375/1440 px, claro e escuro, axe 0).

## Nota da auditoria do cartão 03 (02/12/2026): condições obrigatórias de confiança no IP
O Next reenvia à API o `CF-Connecting-IP` que recebe (cartão 03). Para não ser forjável:
- **Dev:** o Next e a API escutam só em `127.0.0.1` (`next start/dev -H 127.0.0.1`; hoje o Next escuta também na LAN). O README diz que `TRUSTED_PROXY_CIDRS` fica vazio quando não há edge e, com o edge, contém só o peer que a API vê, nunca redes largas.
- **Produção (registar para o 14):** o Next nunca é publicado no host, só é alcançável pelo Caddy. A `TRUSTED_PROXY_CIDRS` da API contém só a rede ou o IP do Next e do Caddy. O Caddy, atrás da Cloudflare, tem `EDGE_TRUSTED_PROXIES` só com os CIDRs da Cloudflare.
- Juntar ao `edge-dev-test.sh`: um `X-Forwarded-For` forjado também é apagado.
