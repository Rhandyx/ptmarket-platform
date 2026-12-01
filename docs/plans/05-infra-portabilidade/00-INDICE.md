# 00 — Índice do épico 05: Infraestrutura, portabilidade e migração sem downtime

Decisão do owner de 01/12/2026. Fonte principal: `docs/INFRA_PORTABILIDADE.md`. Conciliado com: ESTADO (decisões e dívidas), spec 08 §1 e §3, spec 12 §1 e §3, spec 13 §3, `docs/CUSTOS.md`, `infra/`. Cada executor lê **só o seu cartão**. **Este épico não cria migrations** (a próxima continua livre para o épico 04).

**Regra de entrega:** igual à do épico 04 (nunca testes vermelhos entre cartões). Cartões de infra: o teste em `infra/scripts/tests/` do próprio cartão + `DEV_CHECK_NO_UP=1 infra/scripts/dev-check.sh`. Nenhum cartão faz `down -v` nem toca em `infra/postgres/init/`.

## Ordem de execução (a ordem manda)
| Passo | Cartão | Agente | Modelo | Depende de | Pastas |
|---|---|---|---|---|---|
| 1 | 01 Regra expand & contract + verificador | db-architect | sonnet | — | `docs/runbooks`, `infra/scripts` |
| 1∥ | 02 Caddyfile versionado + edge de dev | infra-ops | opus | — | `infra/caddy`, compose dev |
| 1∥ | 09 Postgres de produção: WAL, replicação, donos | db-architect | opus | — | `infra/postgres/{conf,bootstrap}`, `infra/compose` |
| 1∥ | 12 Worker: `drain-check` | go-integrations | opus | — | `workers-go` |
| 1∥ | 04 API: paragem graciosa no SIGTERM | rust-core | sonnet | vez na fila Rust | `backend-rust` |
| 2 | 05 API: `/health/live` e `/health/ready` | rust-core | sonnet | 04 | `backend-rust` |
| 2∥ | 08 Edge: `/media/*` no próprio domínio | infra-ops | sonnet | 02 | `infra/caddy`, compose dev |
| 2∥ | 03 Next: reenvio do IP real | frontend-ui | opus | 02 | `frontend-web/src/lib/api` |
| 2∥ | 11 Backups: dump + WAL, restauro provado | db-architect | opus | 09 | `infra/backup`, `infra/postgres` |
| 3 | 06 Storage: drivers `local` e `s3` | rust-core | opus | 05 | `backend-rust` |
| 3∥ | 10 PgBouncer com PAUSE/RESUME | db-architect | opus | 09, 08 | `infra/pgbouncer`, compose dev |
| 3∥ | 13 Dockerfiles (api, worker, web, migrate) | infra-ops | sonnet | 04, 05, 12 | um `Dockerfile` por pasta, `next.config.ts` |
| 4 | 07 Media: pipeline WebP (sem rota) | rust-core | opus | 06 | `backend-rust` |
| 4∥ | 14 Compose de produção | infra-ops | opus | 02, 08, 09, 10, 11, 13 | `infra/` |
| 5 | 15 GitHub Actions → ghcr + `deploy.sh` | infra-ops | opus | 01, 13, 14 | `.github`, `infra/scripts` |
| 5∥ | 16 Cloudflare: Origin CA, origem fechada, domínios | infra-ops | opus | 02, 14 | `infra/caddy/sites`, `infra/scripts` |
| 6 | 17 Runbook de cutover + ensaio local | infra-ops | opus | todos | `docs/runbooks`, `infra/scripts` |

## Filas (para não colidir com o épico 04, que corre em paralelo)
```
Rust (a MESMA fila única do épico 04; um cartão de cada vez): … 04/06 → 04 → 05 → 06 → 07
Compose de dev (um escritor de cada vez):                        02 → 08 → 10
BD de infra (sem migrations):                                    09 → 11 ∥ 10
Frontend: 03 e a linha do 13 em next.config.ts só entre cartões do épico 04 (nunca com 08–12 a meio)
Livres desde já: 01, 02, 09, 12
```
`security-auditor` obrigatório: 02, 03, 05, 06, 07, 08, 09, 10, 11, 12, 14, 15, 16. `ux-reviewer`: 02 (página 5xx), 03 (login pelo edge), 17 (ensaio).

## Passos do supervisor
- **Agente `infra-ops` não existe.** Proposta: criá-lo (Sonnet por omissão; ferramentas iguais às do `db-architect`) com uma regra `.claude/rules/infra.md`. Até lá, os cartões `infra-ops` correm com o `db-architect`. Não mexi em `.claude/`.
- Depois do 01: acrescentar a `.claude/rules/sql.md` "toda a migration nova segue `docs/runbooks/migrations-expand-contract.md`" e uma linha no `_CARTAO.md`.
- Depois do 05: `npm run gen:api` (o `openapi.json` ganha 2 rotas), numa altura em que nenhum cartão de frontend esteja aberto.
- 06 e 07 pedem dependências novas (cliente S3; encoder WebP com perdas): aprovar antes do `cargo add`.
- 15: fazer o push do workflow só depois de `git remote -v` (conta pessoal). Acrescentar a `docs/CUSTOS.md` o que cada cartão marcar.

## Conflitos e como ficaram resolvidos
1. **Imagens (CDN vs `img-src 'self'`):** proxy `/media/*` no próprio domínio (cartão 08). A CSP e a regra do 04/05 não mudam; os domínios das Câmaras servem as suas imagens. O `cdn.ptmarket.pt` do documento passa a ser a **origem** (domínio do bucket), atrás do Caddy e da cache da Cloudflare. A BD guarda `/media/<chave>` (relativo, sem fornecedor). `StorageBackend` com drivers `local`/`s3` (06). **Desvio do documento:** 3 tamanhos (300/800/1600: spec 08 e contrato do 04/05), não 2; a rota de upload fica para o backoffice.
2. **Redis "100% descartável":** não o é hoje, e não é só o agrupamento de alertas. Vivem lá também o `audit:stream` (leituras da caixa negra por gravar), as contagens de 429 por resumir e as filas Asynq. Mantém-se `appendonly` + `noeviction` (decisão do owner). O Redis passa a ser **descartável no cutover planeado**, com prova: `drain-check` = 0 (12). Sem Redis: login com captcha, travões e inatividade 503, `ready` 503 sem tirar a API do tráfego (05).
3. **Backups vs WORM:** separados em tudo (11): bucket, credencial, formato e finalidade. O WORM continua B2 Object Lock GOVERNANCE, só raízes e eventos críticos. O pgaudit não vai para nenhum dos dois.
4. **Proxy:** um só `routes.caddy` para dev e produção (02, 16), Host preservado, `/api/*` no mesmo domínio; o Caddy reescreve sempre `CF-Connecting-IP`, o Next reenvia-o (03) e `TRUSTED_PROXY_CIDRS` = rede interna do compose (14). Origin CA + mTLS da Cloudflare + firewall na cadeia `DOCKER-USER`. Câmaras: CNAME, só subdomínios, por script; o registo automático no backoffice fica para o épico de backoffice.
5. **`/healthz`/`/readyz` já existem:** as rotas do documento entram ao lado e as antigas saem mais tarde (é a regra expand & contract aplicada a nós próprios).
6. **Spec 08 diz "local nas primeiras Câmaras"; o documento diz "zero estado local":** vale o documento (mais recente): produção recusa `STORAGE_DRIVER=local`; `local` fica para dev e demo.
7. **Spec 12 diz "sem CI pago":** o workflow só constrói imagens, por etiqueta ou à mão; os testes continuam locais.

## Coerência legal (PT/ES)
- **RGPD:** backups na UE, encriptados, com retenção curta; apagamentos reaplicados depois de um restauro; o IP real passa a constar da caixa negra (já previsto na spec 13); EXIF/GPS removidos das fotografias. **Novos subcontratantes** (Cloudflare R2, fornecedor de backups, GitHub para imagens sem dados pessoais): registo de tratamento e DPA, para o jurista.
- **Omnibus / IVA / Art. 53.º:** nada muda; a regra 01 proíbe "contract" em `product_price_history` e em dados fiscais; a replicação física leva o histórico inteiro.
- **WCAG 2.2:** página 5xx acessível (02); `width`/`height` das imagens (07). **NIS2:** restauro testado, origem fechada, runbook.

## Riscos
- PgBouncer em modo `transaction` é o ponto mais delicado (RLS por GUC): o 10 pára se houver estado de sessão.
- Perda **não planeada** do Redis: perdem-se as leituras da caixa negra ainda no stream e tarefas Asynq já publicadas (pergunta 2).
- Origin CA + custom hostnames e WebP com perdas na crate `image`: a confirmar na documentação pelos executores (16, 07).
- Firewall: UFW não filtra portas publicadas pelo Docker (16). Limites gratuitos do GitHub (15).

## Custos novos (estimativas a confirmar no dia; para o owner)
| Item | Estimativa/mês |
|---|---|
| VPS de produção (documento §1) | a preencher pelo owner; + alguns dias de 2.º VPS em cada cutover |
| Media no R2 | ≈ 0 € até 10 GB; depois ≈ 0,015 $/GB (sem custo de saída) |
| Backups da BD (B2/R2, ou Storage Box ≈ 4 €) | < 2 € no arranque |
| Registo de imagens e minutos de build (GitHub pessoal, privado) | 0 € dentro do plano gratuito; ≈ 4 $ se for preciso o plano pago |
| Cloudflare (Origin CA, mTLS, for SaaS até 100 hostnames) | 0 € |
| VPS de staging (a spec 12 exige staging antes de produção) | a decidir (pergunta 6) |

## Perguntas ao owner (nenhuma bloqueia 01, 02, 04, 09, 12)
1. **Imagens:** aceita o proxy `/media/*` no próprio domínio em vez de `cdn.ptmarket.pt` direto, e os 3 tamanhos? (Alternativa: CDN direta, com a CSP alargada em todos os domínios, incluindo os das Câmaras.)
2. **Redis:** chega "descartável em cutover planeado" (por omissão), ou quer investir num épico para o tornar descartável a qualquer momento (leituras da caixa negra síncronas e reconciliação das filas)?
3. **Backups:** fornecedor (B2 noutra conta, R2 ou Storage Box), retenção (14 dias PITR / 30 diários / 12 mensais) e onde guarda a chave privada de restauro.
4. **Registo e builds:** confirma o repositório pessoal privado e builds só por etiqueta ou à mão? Aceita ≈ 4 $/mês se os limites gratuitos não chegarem (alternativa: build no Mac)?
5. **Contas e fornecedor:** qual o VPS e a região (UE); cria na Cloudflare o Origin CA, o mTLS, o bucket R2 e o hostname `clientes.ptmarket.pt`?
6. **Operação:** aceita uma pausa até 30 s no cutover e novo login do staff inativo; quer um VPS de staging permanente (custo) ou um temporário por release?
