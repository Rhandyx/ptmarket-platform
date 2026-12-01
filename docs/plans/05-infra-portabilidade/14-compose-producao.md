# 14 — Compose de produção: stack completa, fechada e sem segredos no git (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** opus · **Depende de:** 02, 08, 09, 10, 11, 13 · **Paralelo com:** Rust (06, 07)

## Objetivo
Um VPS Debian vazio com Docker passa a servir a plataforma com `docker compose pull && docker compose up -d`, e pode ser deitado fora sem perder nada.

## Pode alterar
- `infra/docker-compose.prod.yml` (criar; faz `include` de `infra/compose/{postgres,pgbouncer}.yml`) · `infra/compose/redis.conf.example`, `infra/scripts/tests/compose-prod-lint.sh`, `infra/env/{api,worker,web,edge,postgres,release}.env.example` (criar; os exemplos têm **só nomes e comentários**) · `infra/README.md` · `docs/CUSTOS.md`

## Não tocar
- `infra/docker-compose.dev.yml`, `infra/.env.example` — dev fica como está.
- Qualquer ficheiro com valores reais: vivem em `/etc/ptmarket/*.env` no VPS (root, 0600), postos pelo owner.

## Contexto exato (documento do owner §1 e §3, ESTADO "Para o owner / produção"; não ler specs)
```
Serviços: edge (Caddy), web (Next), api, worker, pgbouncer, postgres, redis, migrate (profile "tools"). Um só stack serve ptmarket.pt, lojaportugal.pt, admin.ptmarket.pt e os domínios das Câmaras: o tenant vem do Host.
Imagens: ${PTM_REGISTRY}/ptmarket-<svc>@${<SVC>_DIGEST}, de /etc/ptmarket/release.env (sempre por digest).
Redes: `edge` 172.31.250.0/24 (edge, web, api) → na API TRUSTED_PROXY_CIDRS=172.31.250.0/24; `data` internal: true (api, worker, pgbouncer, postgres, redis); `egress` (worker: Telegram, Discord, B2; api: Turnstile, HIBP, S3). Só o edge publica portas: 443. Nada mais tem `ports`.
Todos: read_only + tmpfs, cap_drop ALL, no-new-privileges, não root, pids_limit, limite de memória, restart unless-stopped, logs json-file 10 MB × 5, healthcheck, depends_on com condition: service_healthy.
api: APP_ENV=production; liga ao PgBouncer; healthcheck = binário `healthcheck`; stop_grace_period 30s (SHUTDOWN_GRACE_SECS=25). Exige TRUSTED_PROXY_CIDRS, INTERNAL_PROXY_TOKEN, CSRF_KEY, PLATFORM_ADMIN_HOST, TURNSTILE_SECRET, ACCOUNT_HASH_KEY, TOTP_ENC_KEY (+ STORAGE_DRIVER=s3 e S3_* do cartão 06).
worker: stop_grace_period 60s; recusa ALERT_DEV_LOG_ONLY, WORM sem https e retenção < 730/3650 dias.
redis: appendonly yes + maxmemory-policy noeviction + maxmemory definido + password (redis.conf fora do git). Não é "apagável a quente": só fica descartável quando o `drain-check` (cartão 12) dá 0.
postgres: fragmento do cartão 09; pgaudit em $PGDATA/log com rotação (não vai para o WORM).
Volumes: pgdata, redisdata, certificados do edge. Sem volume de media em produção.
Backups (cartão 11): temporizador do systemd no host; a falha envia um aviso pelos canais ALERT_*, sem dados.
```

## Feito quando
- [ ] `docker compose -f infra/docker-compose.prod.yml config` valida com valores fictícios gerados pelo teste; o stack sobe localmente com as imagens `local` do cartão 13 (`/health/ready` → 200 e uma página pública responde pelo edge com o Host de um canal). `docs/CUSTOS.md` com as linhas novas (VPS, 2.º VPS temporário no cutover, media no R2, registo de imagens), com estimativa e "por decidir".
- [ ] Teste novo `compose-prod-lint.sh` chumba se: um serviço além do `edge` tiver `ports`; houver `latest` ou imagem sem digest; um `.env.example` tiver valor depois do `=`; faltar healthcheck, limite de memória, `read_only` ou `no-new-privileges`; o Redis não tiver `noeviction` + `appendonly`; `postgres`/`redis` estiverem numa rede não interna.

## Prova (um comando)
`infra/scripts/tests/compose-prod-lint.sh` → esperado: `OK: portas imagens segredos endurecimento redis redes`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Dev intacto — `DEV_CHECK_NO_UP=1 infra/scripts/dev-check.sh`; `edge-dev-test.sh`, `edge-media-test.sh` e `pgbouncer-test.sh`.
