# 05 — API: `/health/live` e `/health/ready` (Postgres, Redis, storage) (épico: 05-infra-portabilidade)

**Agente:** rust-core · **Modelo:** sonnet · **Depende de:** 04 · **Paralelo com:** infra/BD; **fila única Rust**

## Objetivo
O deploy e o compose passam a saber se a API está viva e se as três dependências respondem, sem expor detalhes.

## Pode alterar
- `backend-rust/src/http/{health,mod,openapi}.rs`, `src/storage.rs` (editar) · `backend-rust/src/bin/healthcheck.rs` (criar) · `backend-rust/openapi.json` (regenerar)

## Não tocar
- `/healthz` e `/readyz` — ficam iguais (corpo e testes atuais); saem num cartão "contract" futuro (regra do cartão 01).
- `frontend-web/**` — o `npm run gen:api` é passo do supervisor (ver índice), nunca em paralelo com o épico 04.

## Contexto exato (documento do owner §3; não ler specs)
```
GET /health/live  → 200 {"status":"ok"}. Sem BD, Redis nem storage. Nunca 503 (nem em paragem).
GET /health/ready → 200 {"status":"ready","checks":{"postgres":"ok","redis":"ok","storage":"ok"|"skipped"}}
                  → 503 {"status":"unavailable","checks":{…,"<nome>":"fail"}}
- postgres: `SELECT 1` na primária E na réplica (atrás do PgBouncer adquirir ligação não chega), timeout 1 s. redis: PING, 1 s.
- storage: `StorageBackend::ping()` (método novo do trait; NullStorage → "skipped", que não é falha), timeout 2 s, resultado guardado 30 s.
- As três em paralelo. Qualquer "fail" → 503. Em paragem (`draining` do cartão 04) → 503 sempre.
- O corpo só tem as palavras acima: nunca host, URL, utilizador, texto de erro ou versão. Erros reais → log `warn`.
- Sem sessão, sem tenant (fora do resolver de Host), sem rate-limit, sem evento na caixa negra, `Cache-Control: no-store`. A edge responde 404 a /health/* (cartão 02): só rede interna.
Decisão do arquiteto: o `ready` NÃO tira a API do tráfego (há uma só instância); serve o deploy, o compose e o monitor. Sem Redis a API continua como hoje: o login pede captcha, travões e inatividade das sessões dão 503 e a cache de Hosts continua a ser servida (decisão 4 do owner mantém-se).
bin/healthcheck.rs: binário mínimo (só std): GET http://127.0.0.1:<porta de BIND_ADDR>/health/live, sai com 0/1 (HEALTHCHECK de uma imagem sem shell, cartão 13); nunca imprime variáveis de ambiente.
```

## Feito quando
- [ ] As duas rotas existem, documentadas com `utoipa`; `/healthz` e `/readyz` intocados; `healthcheck` sai com 1 quando nada escuta.
- [ ] Teste novo: `health::ready_503_no_leak` (BD e Redis em baixo: 503, `checks` certos, corpo sem `segredo1`/`127.0.0.1`), `health::ready_storage_skipped`, `health::ready_503_when_draining`, `health::live_ok_when_draining`.

## Prova (um comando)
`cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api health` → esperado: verde.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- `/healthz` e `/readyz` — os testes atuais de `health.rs` passam sem alterações; `openapi.json` só ganha as duas rotas novas.
