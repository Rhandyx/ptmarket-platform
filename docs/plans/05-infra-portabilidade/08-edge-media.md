# 08 — Edge: `/media/*` no próprio domínio (pasta local ou bucket) (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** sonnet · **Depende de:** 02 (06 para a prova com S3) · **Paralelo com:** Rust, BD; **fila do compose de dev** (02 → 08 → 10)

## Objetivo
As imagens saem de `https://<qualquer canal>/media/…` (portal e domínios das Câmaras), com cache longa, venham de uma pasta ou de um bucket. A CSP `img-src 'self'` não muda.

## Pode alterar
- `infra/caddy/media-{off,local,s3}.caddy`, `infra/scripts/tests/edge-media-test.sh` (criar) · `infra/caddy/routes.caddy` (editar: só a linha de `/media/*`) · `infra/docker-compose.dev.yml` (editar: só variáveis/volume do `edge`) · `infra/README.md`

## Não tocar
- `frontend-web/src/proxy.ts` (CSP) e `backend-rust/**` — a decisão é não os mudar.
- Bucket do WORM (`ptmarket-audit-worm`) e os dos backups — nunca são origem de `/media`.

## Contexto exato (decisão do arquiteto sobre o documento do owner §2; não ler specs)
```
routes.caddy: handle /media/* { import media-{$MEDIA_MODE}.caddy }      MEDIA_MODE = off | local | s3
Comum: só GET e HEAD (resto 405). Caminho ^/media/[a-z0-9][a-z0-9/_-]{0,200}\.webp$ ; fora disto 404 sem tocar na origem. Nunca listar pastas.
Resposta 200: Content-Type image/webp (forçado), Cache-Control "public, max-age=31536000, immutable", X-Content-Type-Options nosniff, Content-Security-Policy "default-src 'none'; sandbox", Cross-Origin-Resource-Policy same-origin; apagar Set-Cookie, x-amz-* e Server.
404/5xx da origem: Cache-Control "no-store" (um erro nunca fica 1 ano em cache).
off: 404.  local: file_server sobre {$MEDIA_LOCAL_ROOT}, montado só de leitura (dev e demo).
s3: retirar o prefixo /media e reverse_proxy {$MEDIA_UPSTREAM} (https), com header_up Host do upstream e SEM Cookie, Authorization, CF-Connecting-IP nem X-Request-Id (a origem não recebe nada do visitante). O upstream é fixo por variável: nenhum valor do pedido escolhe o destino (sem proxy aberto).
Em produção MEDIA_UPSTREAM = o domínio público do bucket (ex.: https://cdn.ptmarket.pt no R2); trocar de fornecedor = mudar esta variável e as S3_* da API.
Porquê proxy e não CDN direta: a montra só aceita /media/… do próprio domínio (CSP img-src 'self'; 04/05) e os domínios das Câmaras não devem carregar recursos de um domínio da plataforma. A Cloudflare faz cache na edge por hostname; o VPS só é tocado na 1.ª vez de cada imagem.
```

## Feito quando
- [ ] Os três modos validam (`caddy validate`); README com as variáveis e o aviso "bucket de media: leitura pública de objetos, sem listagem".
- [ ] Teste novo: `edge-media-test.sh` cobre, em `local` e em `s3` (gateway de dev, bucket `ptmarket-media-dev`): 200 com os cabeçalhos certos; `POST` → 405; `/media/../x`, `/media/a.svg`, `/media/A.webp` → 404; objeto inexistente → 404 `no-store`; o cookie do pedido não chega à origem (origem de eco); `off` → 404.

## Prova (um comando)
`infra/scripts/tests/edge-media-test.sh` → esperado: `OK: local s3 off`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Edge de dev (02) — `infra/scripts/tests/edge-dev-test.sh`. Montra com imagens (04/11–12), se já existir: sem erros de CSP na consola.
