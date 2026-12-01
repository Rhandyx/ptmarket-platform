# 13 — Imagens Docker da API, worker, web e migrações (épico: 05-infra-portabilidade)

**Agente:** infra-ops · **Modelo:** sonnet · **Depende de:** 04, 05 (binário `healthcheck`), 12 (`drain-check`) · **Paralelo com:** 09–11

## Objetivo
Quatro imagens reprodutíveis, construídas fora do VPS, pequenas e sem segredos, prontas para o `pull && up -d`.

## Pode alterar
- `backend-rust/Dockerfile`, `workers-go/Dockerfile`, `frontend-web/Dockerfile`, `infra/migrate/Dockerfile`, `.dockerignore` na raiz, `infra/scripts/build-images.sh`, `infra/scripts/tests/images-test.sh` (criar) · `infra/README.md`

## Não tocar
- `frontend-web/next.config.ts` e `frontend-web/src/**` — o frontend é do agy: a linha `output: "standalone"` é **pedida ao agy pelo supervisor antes deste cartão** (pré-requisito; se faltar, parar e reportar).
- Código de `backend-rust/src`, `workers-go/internal`; `.env*` de qualquer pasta — nunca ler, copiar nem pôr no contexto de build.

## Contexto exato (documento do owner §3; não ler specs)
```
Comum: multi-stage; imagens base com tag exata + digest; linux/amd64 (o VPS é amd64; o Mac do owner é arm64: usar sempre `docker buildx --platform linux/amd64`); utilizador não root; sem shell nem gestor de pacotes na imagem final quando possível; labels OCI (o endereço do repositório vem do CI, nunca escrito à mão); nenhum ARG/ENV com segredos; nada de `latest`. Contexto de build = raiz do repo.
.dockerignore: .git, **/.env*, **/*.pem, **/*.key, docs/, **/target, **/node_modules, **/.next, .claude/, infra/data, e2e, relatórios de teste.
api: cargo build --release --locked com SQLX_OFFLINE=true (a pasta .sqlx/ está no git; o build.rs depende de migrations/). SEM a feature `test-support` (o binário recusa-a em produção). Inclui `ptmarket-api`, `ptmarket-admin` (criar o 1.º super_admin) e `healthcheck`. HEALTHCHECK = `healthcheck` (/health/live).
worker: binários estáticos `worker`, `verify-audit`, `drain-check`.
web: Next `output: "standalone"`; só o necessário para correr; nenhuma variável NEXT_PUBLIC_ com segredos; INTERNAL_PROXY_TOKEN, API_INTERNAL_URL e CDN_PUBLIC_URL só em runtime.
migrate: sqlx-cli (versão fixada) + migrations/ + infra/postgres/bootstrap/*.sql + check-migration-compat.sh (cartão 01). Corre como migrator, direto ao Postgres; não tem papel de superuser.
postgres: continua a ser `infra/postgres/Dockerfile` (não é deste cartão).
build-images.sh <tag>: constrói as quatro localmente (buildx, linux/amd64), sem push; o push é do cartão 15.
```

## Feito quando
- [ ] As quatro imagens constroem a partir de um clone limpo, sem BD a correr, no Mac (arm64) para `linux/amd64`.
- [ ] Teste novo `images-test.sh`: cada imagem corre como não root; a API sem variáveis sai com `erro de arranque` e código ≠ 0 (sem imprimir ambiente); `docker history --no-trunc` e uma pesquisa nas camadas não encontram `.env`, `dev_migrator`, chaves nem tokens; a imagem web não contém `src/` nem `e2e/`; imprime o tamanho de cada uma.

## Prova (um comando)
`infra/scripts/build-images.sh local && infra/scripts/tests/images-test.sh local` → esperado: `OK: api worker web migrate`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Frontend — `cd frontend-web && npm run verify` (só correr; não editar); o painel abre em `https://localhost:3101/painel` com o Next de dev atrás do edge (02).
