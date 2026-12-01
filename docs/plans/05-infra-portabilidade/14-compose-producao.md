# 14 — Compose de produção: stack completa, fechada e sem segredos no git (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 02, 09, 10, 11, 13 · **Paralelo com:** Rust (06, 18, 07)

## Objetivo
Um VPS Debian vazio com Docker (o primeiro é na LigaHosting, UE, descartável) passa a servir a plataforma com `docker compose pull && docker compose up -d`, e pode ser deitado fora sem perder nada.

## Pode alterar
- `infra/docker-compose.prod.yml` (criar; faz `include` de `infra/compose/{postgres,pgbouncer}.yml`) · `infra/compose/redis.conf.example`, `infra/scripts/tests/compose-prod-lint.sh`, `infra/env/{api,worker,web,edge,postgres,release}.env.example` (criar; os exemplos têm **só nomes e comentários**) · `infra/README.md` · `docs/CUSTOS.md`

## Não tocar
- `infra/docker-compose.dev.yml`, `infra/.env.example` — dev fica como está.
- Qualquer ficheiro com valores reais: vivem em `/etc/ptmarket/*.env` no VPS (root, 0600), postos pelo owner.

## Contexto exato (documento do owner §1 e §3, decisões de 01/12; não ler specs)
```
Serviços: edge (Caddy), web (Next), api, worker, pgbouncer, postgres, redis, migrate (profile "tools"). Um só stack serve ptmarket.pt, lojaportugal.pt, admin.ptmarket.pt e os domínios das Câmaras: o tenant vem do Host. O mesmo ficheiro serve o staging (temporário por versão, ou no VPS de testes do owner): só mudam os ficheiros de /etc/ptmarket e APP_ENV=staging.
Imagens: ${PTM_REGISTRY}/ptmarket-<svc>@${<SVC>_DIGEST}, de /etc/ptmarket/release.env (sempre por digest).
Redes: `edge` 172.31.250.0/24 (edge, web, api) → na API TRUSTED_PROXY_CIDRS=172.31.250.0/24; `data` internal: true (api, worker, pgbouncer, postgres, redis); `egress` (worker: Telegram, Discord, B2; api: Turnstile, HIBP, R2). Só o edge publica portas: 443. Nada mais tem `ports`.
Todos: read_only + tmpfs, cap_drop ALL, no-new-privileges, não root, pids_limit, limite de memória, restart unless-stopped, logs json-file 10 MB × 5, healthcheck, depends_on com condition: service_healthy.
api: APP_ENV=production; liga ao PgBouncer; healthcheck = binário `healthcheck`; stop_grace_period 30s (SHUTDOWN_GRACE_SECS=25). Exige TRUSTED_PROXY_CIDRS, INTERNAL_PROXY_TOKEN, CSRF_KEY, PLATFORM_ADMIN_HOST, TURNSTILE_SECRET, ACCOUNT_HASH_KEY, TOTP_ENC_KEY, STORAGE_DRIVER=s3 + S3_* (cartão 06) e CDN_PUBLIC_URL=https://cdn.ptmarket.pt (cartão 18). web: o mesmo CDN_PUBLIC_URL (CSP, cartão 19).
worker: stop_grace_period 60s; recusa ALERT_DEV_LOG_ONLY, WORM sem https e retenção < 730/3650 dias.
redis: appendonly yes + maxmemory-policy noeviction + maxmemory definido + password (redis.conf fora do git). Sem Redis a API falha fechado (503): mantém-se. "Descartável" (decisão do owner) = nenhum dado persistente de negócio depende dele numa migração planeada; a prova é o `drain-check` = 0 (cartão 12).
postgres: fragmento do cartão 09; pgaudit em $PGDATA/log com rotação (não vai para o WORM).
Volumes: pgdata, redisdata, certificados do edge. Sem volume de media: as imagens vivem no R2 e saem de cdn.ptmarket.pt; a origem responde 404 a /media/*.
Backups (cartão 11, Storage Box): temporizadores do systemd no host (dump diário, base semanal, prune); a falha envia um aviso pelos canais ALERT_*, sem dados.
```

## Feito quando
- [ ] `docker compose -f infra/docker-compose.prod.yml config` valida com valores fictícios gerados pelo teste; o stack sobe localmente com as imagens `local` do cartão 13 (`/health/ready` → 200 e uma página pública responde pelo edge com o Host de um canal). `docs/CUSTOS.md` com as linhas novas (VPS LigaHosting, 2.º VPS temporário no cutover, R2, Storage Box, registo de imagens a 0 €).
- [ ] Teste novo `compose-prod-lint.sh` chumba se: um serviço além do `edge` tiver `ports`; houver `latest` ou imagem sem digest; um `.env.example` tiver valor depois do `=`; faltar healthcheck, limite de memória, `read_only` ou `no-new-privileges`; o Redis não tiver `noeviction` + `appendonly`; `postgres`/`redis` estiverem numa rede não interna; faltar `CDN_PUBLIC_URL` em `api` ou `web`.

## Prova (um comando)
`infra/scripts/tests/compose-prod-lint.sh` → esperado: `OK: portas imagens segredos endurecimento redis redes cdn`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Dev intacto — `DEV_CHECK_NO_UP=1 infra/scripts/dev-check.sh`; `edge-dev-test.sh` e `pgbouncer-test.sh`.
