# 00 — Índice do épico 05: Infraestrutura, portabilidade e migração sem downtime

Decisão do owner de 01/12/2026; respostas às perguntas no mesmo dia (secção no fim). Fonte principal: `docs/INFRA_PORTABILIDADE.md`. Conciliado com: ESTADO (decisões e dívidas), spec 08 §1 e §3, spec 12 §1 e §3, spec 13 §3, `docs/CUSTOS.md`, `infra/`. Cada executor lê **só o seu cartão**. **Este épico não cria migrations.**

**Papéis (owner, 01/12):** frontend Next.js = **agy** (Antigravity); tudo o resto = Claude Code. Nos cartões do agy (03, 19) a auditoria e a prova em browser são do Claude Code.

**Regra de entrega:** igual à do épico 04 (nunca testes vermelhos entre cartões). Cartões de infra: o teste em `infra/scripts/tests/` do próprio cartão + `DEV_CHECK_NO_UP=1 infra/scripts/dev-check.sh`. Nenhum cartão faz `down -v` nem toca em `infra/postgres/init/`.

## Ordem de execução (a ordem manda)
| Passo | Cartão | Executor | Modelo | Depende de | Pastas |
|---|---|---|---|---|---|
| 1 | 01 Regra expand & contract + verificador | db-architect | sonnet | — | `docs/runbooks`, `infra/scripts` |
| 1∥ | 02 Caddyfile versionado + edge de dev (com CDN de dev) | infra-ops | opus | — | `infra/caddy`, compose dev |
| 1∥ | 09 Postgres de produção: WAL, replicação, donos | db-architect | opus | — | `infra/postgres/{conf,bootstrap}`, `infra/compose` |
| 1∥ | 12 Worker: `drain-check` | go-integrations | opus | — | `workers-go` |
| 1∥ | 04 API: paragem graciosa no SIGTERM | rust-core | sonnet | vez na fila Rust | `backend-rust` |
| 2 | 05 API: `/health/live` e `/health/ready` | rust-core | sonnet | 04 | `backend-rust` |
| 2∥ | 03 Next: reenvio do IP real | **agy** | — | 02 | `frontend-web/src/lib/api` |
| 2∥ | 11 Backups para a Storage Box, restauro provado | db-architect | opus | 09 | `infra/backup`, `infra/postgres` |
| 2∥ | 10 PgBouncer com PAUSE/RESUME | db-architect | opus | 09, 02 | `infra/pgbouncer`, compose dev |
| 3 | 06 Storage: drivers `s3` (produção) e `local` (dev) | rust-core | opus | 05 | `backend-rust` |
| 3∥ | 13 Dockerfiles (api, worker, web, migrate) | infra-ops | sonnet | 04, 05, 12 | um `Dockerfile` por pasta |
| 4 | 18 Catálogo: chave relativa → URL da CDN | rust-core | opus | 06 | `backend-rust/src/catalog`, `config.rs` |
| 4∥ | 14 Compose de produção | infra-ops | opus | 02, 09, 10, 11, 13 | `infra/` |
| 5 | 07 Media: pipeline WebP (sem rota) | rust-core | opus | 06, 18 | `backend-rust` |
| 5∥ | 19 CSP: imagens da CDN em todos os domínios | **agy** | — | 18 | `frontend-web/src/proxy.ts` |
| 5∥ | 15 ghcr (Actions ou build no Mac) + `deploy.sh` | infra-ops | opus | 01, 13, 14 | `.github`, `infra/scripts` |
| 5∥ | 16 Cloudflare: origem fechada, domínios, checklist do owner | infra-ops | opus | 02, 14 | `infra/caddy/sites`, `infra/scripts` |
| 6 | 17 Runbook de cutover + ensaio local | infra-ops | opus | todos | `docs/runbooks`, `infra/scripts` |
| — | ~~08 Edge: `/media/*`~~ | — | — | **removido (decisão do owner)** | — |

## Filas (para não colidir com o épico 04, que corre em paralelo)
```
Rust (a MESMA fila única do épico 04; um cartão de cada vez): … 04/06 → 04 → 05 → 06 → 18 → 07
Compose de dev (um escritor de cada vez):                        02 → 10
BD de infra (sem migrations):                                    09 → 11 ∥ 10
Frontend (agy): 03 e 19, um de cada vez e nunca com outro trabalho do agy a meio em src/lib/api ou proxy.ts
Livres desde já: 01, 02, 09, 12
```
`security-auditor` obrigatório: 02, 03, 05, 06, 07, 09, 10, 11, 12, 14, 15, 16, 18, 19. Prova em browser (Claude Code): 02 (página 5xx), 03 (login pelo edge), 19 (imagens e CSP), 17 (ensaio).

## Passos do supervisor
- **Agente `infra-ops` não existe.** Proposta: criá-lo (Sonnet por omissão; ferramentas iguais às do `db-architect`) com uma regra `.claude/rules/infra.md`. Até lá, os cartões `infra-ops` correm com o `db-architect`. Não mexi em `.claude/`.
- Depois do 01: acrescentar a `.claude/rules/sql.md` "toda a migration nova segue `docs/runbooks/migrations-expand-contract.md`" e uma linha no `_CARTAO.md`.
- Depois do 05 e do 18: `npm run gen:api` (2 rotas novas; descrições dos campos de imagem), com o agy parado.
- Antes do 13: pedir ao agy a linha `output: "standalone"` em `frontend-web/next.config.ts`.
- 06 e 07 pedem dependências novas (cliente S3; encoder WebP com perdas): aprovar antes do `cargo add`.
- 18: confirmar se `infra/scripts/dev-seed-montra.sql` grava imagens `/media/…`; se sim, passar a chaves relativas num passo à parte.
- 15: push do workflow só depois de `git remote -v` (conta pessoal). Acrescentar a `docs/CUSTOS.md` o que cada cartão marcar.

## Conflitos e como ficaram resolvidos (depois das respostas do owner)
1. **Imagens:** `cdn.ptmarket.pt` direto (decisão do owner; o proxy `/media/*` do cartão 08 foi removido). A BD guarda só a chave relativa; a API monta o URL com `CDN_PUBLIC_URL`, validado no arranque (18); a CSP passa a `img-src 'self' https://cdn.ptmarket.pt` em todos os domínios, incluindo os das Câmaras (19). 3 tamanhos `thumb`/`card`/`full`. Produção só `s3` (R2); em dev o driver `local` + o edge de dev fazem de CDN (02, 06). A regra "só `/media/…`" do 04/05 **é substituída** pelo 18.
2. **Redis:** fail-closed (503) mantém-se, com `appendonly` + `noeviction`. "Descartável" = nenhum dado persistente de negócio depende dele numa migração planeada; a prova é o `drain-check` = 0 (12). Fechado.
3. **Backups vs WORM:** separados em tudo. Backups na Hetzner Storage Box (11); WORM continua B2 Object Lock GOVERNANCE; o pgaudit não vai para nenhum dos dois.
4. **Proxy:** um só `routes.caddy` para dev e produção (02, 16), Host preservado, `/api/*` no mesmo domínio; o Caddy reescreve sempre `CF-Connecting-IP`, o Next reenvia-o (03) e `TRUSTED_PROXY_CIDRS` = rede interna do compose (14). Origin Certificate + mTLS + firewall na cadeia `DOCKER-USER`. Câmaras: CNAME, só subdomínios, por script.
5. **`/healthz`/`/readyz` já existem:** as rotas novas entram ao lado; as antigas saem mais tarde (expand & contract).
6. **Spec 12 "sem CI pago":** o workflow só constrói imagens, por etiqueta ou à mão; sem plano pago, com build no Mac como recurso (15).

## Coerência legal (PT/ES)
- **RGPD:** backups na UE (Hetzner), encriptados, retenção máxima de 12 meses; apagamentos reaplicados depois de um restauro; o IP real passa a constar da caixa negra (spec 13); EXIF/GPS removidos das fotografias. As imagens são pedidas a `cdn.ptmarket.pt` também nos sites das Câmaras (sem cookies): referir na política de privacidade. **Subcontratantes novos** (Cloudflare R2, Hetzner, LigaHosting, GitHub para imagens sem dados pessoais): registo de tratamento e DPA, para o jurista.
- **Omnibus / IVA / Art. 53.º:** nada muda; a regra 01 proíbe "contract" em `product_price_history` e em dados fiscais; a replicação física leva o histórico inteiro.
- **WCAG 2.2:** página 5xx acessível (02); `width`/`height`/`alt` das imagens (07, 19). **NIS2:** restauro testado, origem fechada, runbook.

## Riscos
- PgBouncer em modo `transaction` é o ponto mais delicado (RLS por GUC): o 10 pára se houver estado de sessão.
- Perda **não planeada** do Redis: perdem-se leituras da caixa negra ainda no stream e tarefas Asynq já publicadas (aceite com a definição do owner; a rever se o volume crescer).
- A confirmar na documentação pelos executores: Origin Certificate + custom hostnames (16), WebP com perdas na crate `image` (07), WAL-G sobre SSH com chave pública (11).
- A CSP alargada vale para todos os Hosts: um erro na validação da origem abriria a CSP (19 falha fechado).
- Firewall: UFW não filtra portas publicadas pelo Docker (16). Storage Box sem ciclo de vida nem "só escrita": depende do `prune.sh` e dos snapshots ligados pelo owner (11).

## Respostas do owner (01/12/2026)
1. **Imagens:** `cdn.ptmarket.pt` direto, com a CSP alargada em todos os domínios; 3 tamanhos mantêm-se. Cartão 08 removido; cartões novos 18 e 19.
2. **Redis:** fail-closed mantém-se; "descartável" só na migração planeada. Pergunta fechada.
3. **Backups:** Hetzner Storage Box; 14 dias PITR, 30 diários, 12 mensais; chave privada de restauro offline no cofre pessoal do owner (nunca no repo nem no VPS).
4. **Builds:** `ghcr.io` privado, só por etiqueta ou à mão; se o gratuito não chegar, build local no Mac (`docker buildx`, `linux/amd64`); sem plano pago.
5. **Contas:** VPS inicial na LigaHosting (UE), descartável. O owner cria à mão na Cloudflare o Origin Certificate, o mTLS, o bucket R2 e o `clientes.ptmarket.pt` (checklist nos cartões 16 e 17).
6. **Operação:** pausa até 30 s aceite; staging temporário por versão ou no VPS de testes do owner, sem custo extra.
7. **Papéis:** frontend = agy; resto = Claude Code (03 e 19 são do agy).

## Custos finais por mês (valores a confirmar e datar em `docs/CUSTOS.md` no dia da contratação)
| Item | Valor |
|---|---|
| VPS LigaHosting (UE), mensal, sem fidelização | o do plano escolhido pelo owner; + alguns dias de 2.º VPS em cada cutover |
| Hetzner Storage Box (backups) | ≈ 4 € (plano mais pequeno) |
| Cloudflare R2 (media, `cdn.ptmarket.pt`) | ≈ 0 € até 10 GB; depois ≈ 0,015 $/GB, sem custo de saída |
| Cloudflare (Origin Certificate, mTLS, for SaaS até 100 hostnames) | 0 € (depois 0,10 $/hostname) |
| `ghcr.io` privado + GitHub Actions | 0 € (sem plano pago; recurso: build no Mac) |
| Staging | 0 € fixos (VPS temporário pago ao dia, ou o VPS de testes do owner) |
| WORM (B2), Telegram, Discord | sem alteração (0 €) |
