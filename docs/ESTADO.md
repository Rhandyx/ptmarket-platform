# COMEÇA AQUI — estado do projeto

> Nova conversa: o owner escreve **"começa aqui"**. Lê este ficheiro primeiro, depois só o que a próxima tarefa pede.
> Mantido pelo supervisor (sessão principal, Opus). Secções recentes no topo. Máx. ~40 linhas: o histórico está no git.

## Retomar aqui (02/12/2026)
- **11 e 12 devolvidos ao `agy`** (por commitar, NÃO meus): auditorias sem nada acima de Baixo. A prova do 12 passou, mas os dois e2e falham por desenho (axe num contexto sem JS). O 11 tem 2 bloqueantes de UI (Suspense invisível sem JS e overflow com `q` longo). A lista está em "Devolução do supervisor" no fim de cada cartão. Quando o owner avisar: repetir a prova (scripts em scratchpad `ux11/`, `ux12/`) e correr os e2e com `E2E_BACKEND=1 E2E_BASE_URL=http://demo-portal.localhost:3100`. Depois, commits separados: 11 primeiro (apaga `src/app/page.tsx`), depois 12. Os dois são independentes no código.
- **`0391334` (meu):** `StoreProfile.address` = `storefront_address` (antes lia a `address_json` deprecada, vazia). O seed demo repõe a `category_id` depois de um `remove`. **Decisão do owner (02/12), DSA art. 30.º:** a morada física/comercial passa a ser obrigatória no registo da loja, com aviso explícito de que fica pública na montra; uma loja sem morada não pode ser publicada. Nunca expor a `fiscal_address` como recurso. **Dívida/cartão para DEPOIS de fechar o 11 e o 12:** validação no onboarding (API + UI do `agy`), bloqueio da publicação sem `storefront_address` (BD/API), destino das lojas já ativas sem morada, e o texto do aviso validado pelo jurista.
- **Stack de prova reaproveitável:** `devstack/` da sessão `9ddc58c6…` (api.env/web.env, certificado, edge.mjs). A prova de 02/12 usou `next start` (produção) em :3100 com Host `demo-portal.localhost` (Chromium e WebKit resolvem-no); a API corre de `backend-rust/target/debug/ptmarket-api`. Não há Nu validator local (falta Java).
- **Épico 05:** 01 commitado (`9d8a713`). Próximos sem tocar em `frontend-web/`: 02 (Caddy), 04 (SIGTERM), 09 (Postgres produção), 12 (worker drain-check). Os Rust (04 → 05 → 06 → 18 → 07) em fila única.
- **Stack de prova:** binário e chaves em scratchpad de sessão (perdem-se): gerar de novo como em `docs/ESTADO.md` 27/11 (`api.env`/`web.env`, cert autoassinado, edge :3101). Contas de dev: `infra/scripts/dev-seed-staff.sql` (password/PHC novos se se perderem; `sponsor.*` já têm TOTP: sem o segredo, repor com uma conta nova `enrollN`).

## 01/12/2026 — Épico 04: 05, 08 e 13 commitados · épico 05 (infra) pedido ao arquiteto · PARADO a pedido do owner (alinhar antes de continuar)
- **Commitados:** 13 (`5a4008d`, seed da montra), 05 (`00b9221`, `/api/v1/catalog/*` + `StaffMe.totp_enrolled`), 08 (`68dab1c`, ativação do TOTP; prova em browser Chromium 1440 claro com JS e WebKit 375 escuro sem JS). Auditorias sem Crítico/Alto. **Próximo do 04:** 06 → 09; 10 → 11 ∥ 12.
- **Épico 05 infra** (fonte: `docs/INFRA_PORTABILIDADE.md`, do owner): cartões em `docs/plans/05-infra-portabilidade/`; respostas do owner (01/12) no `00-INDICE.md`: CDN `cdn.ptmarket.pt` direta (08 removido; 18 Rust URL da CDN, 19 CSP pelo agy), Redis fail-closed, backups na Hetzner Storage Box (14/30/12), `ghcr.io` privado com build no Mac, VPS LigaHosting, staging temporário. Podem arrancar: 01, 02, 04, 09, 12.
- **Papéis (CLAUDE.md, 01/12):** frontend Next.js = Antigravity (`agy`): épico 04 cartões 09–12 e épico 05 cartões 03/19. Claude Code faz o resto, mais as auditorias e as provas em browser do trabalho do `agy`. Commits do Claude Code com `git add` de ficheiros exatos (o `agy` tem trabalho em curso em `frontend-web/` e `.agent/`).
- **06 commitado (01/12):** `GET /api/v1/sponsors/mine` (só grants `sponsor_admin` do próprio, 2FA obrigatório, entidades ativas, sem teto), `schema.d.ts` regenerado; auditoria sem Crítico/Alto/Médio; 301 testes Rust verdes. **Desbloqueia o 09 (agy).** Dívida: teste do `impersonator_id` no evento da caixa negra do `/sponsors/mine`. Próximo meu: auditoria + prova em browser do 10 (agy); depois épico 05 (01, 02, 04, 09, 12).
- **10 commitado (`aae640f`, agy):** auditoria + prova aprovadas (URL `/\` corrigido; grelha 375 numa coluna). A CSP ainda bloqueia `NEXT_PUBLIC_CDN_URL`: não a definir antes do cartão 19 do épico 05; `NEXT_PUBLIC_CDN_URL` = `CDN_PUBLIC_URL` (cartão 18).
- **09 commitado (agy, 01/12):** `/painel/patrocinios` (aprovar/rejeitar/revogar, sem JS obrigatório). Auditoria + reauditoria sem Crítico/Alto/Médio; prova com backend real: 4 fluxos completos (375/1440, claro/escuro, teclado, axe, reflow 320, sem JS) verdes; `.ghost` do `Button` com contraste corrigido. Dívida (Baixos): NIF/razão social na lista (RGPD, ENI: só no ecrã de decisão ou mascarado; jurista), procura do item limitada a 500, `store_name` vindo do formulário. O e2e serializa os logins por janela TOTP (lock em `os.tmpdir()`): com 4 workers o último pode passar dos 180 s; correr por projeto ou subir o timeout. Falhas de TOTP repetidas ligam o captcha 24 h (chaves `mfa:<user>:login:fail:*` no Redis de dev). Contas `sponsor.camara.dev`/`sponsor.junta.dev` com TOTP (segredos no scratchpad da sessão). **Próximo (agy): 11 ∥ 12.**
- **Dev:** `infra/scripts/dev-seed-montra.sql` (canal `demo-portal.localhost`, Câmara `demo-camara.localhost`) e `infra/scripts/dev-seed-staff.sql` (sponsor_admin sem 2FA: `sponsor.camara.dev`, `sponsor.junta.dev` para o 09; `enroll1..4.dev`, já gastos 3 e 4). A password de dev das contas fica fora do repo (scratchpad da sessão; gerar outra e voltar a correr com um `phc` novo se se perder).
- **Decisões:** pesquisa 60/min por IP/64, sem Redis → 503; `categories` com `Cache-Control: public, max-age=60` + `Vary: Host`; cursor de lojas ≤ 1382; `devIndicators: false` no Next.
- **Dívida nova:** (a) login com o Redis em baixo pede captcha em vez de 503 (`identity/throttle.rs:98`), contra a decisão 4 do owner. (b) `/catalog/products?store=` faz 6–7 queries (falta `store_id_by_slug` no tenancy). (c) `tests/tenant_host.rs`: o UPDATE de `custom_commission_bps` pelo dono não muda linhas (FORCE RLS), o teste não prova o que parece. (d) Prova do 08: axe sem JS a 375 deu 2 violações só no cabeçalho, provável artefacto (CSS bloqueado na medição); repetir com CSS real. Erros de CSP `style-src` na consola em `next dev`: confirmar em build de produção. Botão ghost "Cancelar e terminar sessão" desalinhado ~24 px.

## 27/11/2026 — Épico 04 EM CURSO (`docs/plans/04-montra-publica-aprovacao/`, ordem no `00-INDICE.md`)
- **Épico 03:** 15, 17, 18, 19, 20 commitados (auditorias sem nada acima de Baixo; Baixos corrigidos). **21–25 em pausa** (decisão do owner). **26 commitado** (prova em browser aprovada). Épico 03 fechado até à pausa.
- **Épico 04:** cartões escritos (13). **Commitados:** par A (01 + 02, 0039), par B (03 + 04, 0040) e **07** (painel: login + 2FA; prova em browser com JS em Chromium/WebKit e sem JS). BD de dev na **0040**. **Próximo:** 05 (rotas `/catalog/*` + rate-limit da pesquisa + limites de slug/cursor, notas no cartão) → 06; 08 → 09; 13 (dados demo: `sponsor_entities` está vazia em dev); 10–12 (o 10 separa o layout do painel por route groups).
- **Decisões desta ronda:** views de catálogo com `security_barrier=false` + `OFFSET 0` (a RLS `portal_view` da dona é a barreira; páginas de 24 leem ~24 linhas); passkeys de staff só em `PLATFORM_ADMIN_HOST`; operationId `staff_login`; o pedido de patrocínio e as decisões da entidade recusam impersonação; `valid_from` ≤ agora + 366 dias; Set-Cookie copiado pelo Next só para `__Host-ptm_admin`/`__Host-ptm_session` com regras `__Host-`; o Next só reenvia `Host` com forma `nome[:porta]`.
- **Ambiente de prova em browser (dev):** não há `.env`. Chaves de dev geradas em scratchpad (`api.env`/`web.env`), API pelo binário copiado, Next dev em **HTTPS** com certificado autoassinado (o cookie `__Host-` precisa de Secure no WebKit) + Playwright `ignoreHTTPSErrors`. O porto 3000 é de outro projeto do owner (`sites-segjar`): usar 3100. Utilizador de dev `staff.dev@ptmarket.pt` (super_admin, criado pelo CLI com `APP_ENV=test`); os códigos de recuperação dele apareceram num log de sessão: **revogar antes de a BD de dev ter dados reais**.
- **Dívida nova:** (1) **proxy de dev/produção** para `/api/*` no mesmo domínio (o cliente do browser usa `baseUrl: ""` e não há rewrite nem reverse proxy no repo): cartão de infra com Caddy no `docker-compose.dev.yml` que espelhe a produção (Host preservado). (2) O Next não reenvia o IP real à API (travões por IP veem o IP do Next). (3) O layout raiz mostra o cabeçalho público também em `admin.ptmarket.pt` (separar por route groups no 04/10). (4) Jurista: NIF de ENI na lista da entidade (20); revogação imediata vs pré-aviso P2B. (5) `frame-src` do Turnstile em todas as rotas. (6) Validador Nu sem instalação local (não enviar HTML não publicado ao serviço online). (7) Índice `stores (tenant_id, name, id)` para a listagem de lojas do portal (hoje ordena em memória): próxima migration. (9) e2e `painel-login.spec.ts` não é repetível: o código errado de propósito acumula no travão de 2FA do utilizador de dev (usar um utilizador novo por corrida ou repor o contador). Aviso de hidratação no painel visto uma vez, não reproduzido. (8) `supports_click_collect` é true por omissão: as coordenadas (arredondadas a ~100 m) aparecem na maioria das lojas; rever o default com o owner/jurista (ENI).

## 26/11/2026 — Épico 03 (`docs/plans/03-patrocinio-comissoes/`, ordem no `00-INDICE.md`)
- **Feito e commitado:** 01, 02, 12, 03, 04, 13, 05, 06, 07, par A (08 + 16), 0034 (tiered), par B (08b + 14), 09 (0036), 10 (0037), 11 (0038) e, a 27/11, 15, 17, 18, 19, 20.
- **Nota de plano (owner, 27/11):** 21–25 em pausa; prioridade: Montra Pública + ecrã de aprovação do `sponsor_admin` (épico 04).
- **Como correu:** db-architect/rust-core em série no checkout principal, sem commits dos agentes; o supervisor revê, corre as suites, aplica em dev e commita. A auditoria pode correr em paralelo com o executor seguinte (só lê). Quando um executor pára no limite de turnos, retomá-lo com SendMessage. Corrigir uma migration aplicada em dev mas ainda não commitada: CREATE OR REPLACE em dev + `UPDATE _sqlx_migrations SET checksum = decode(sha384 do ficheiro,'hex')`.
- **CAOP:** `infra/data/geo/dicofre_caop2025.csv` + `infra/scripts/caop-to-dicofre-csv.py` (README "Seed DICOFRE"). Os códigos DTMNFR de 2025 têm 18 freguesias com letras (ex.: `0302FA`): validar sempre com `length()` + FK, nunca com regex só de algarismos.
- **Testes (sem `.env` no repo):** `cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api --no-fail-fast`; a mesma URL para `sqlx migrate run --source migrations`. O `build.rs` recompila quando `migrations/` muda (antes dava verde falso). O owner autorizou correr os testes (26/11).
- **Regras novas:**
  - `stores` tem grants por coluna (0029): uma coluna nova precisa de `GRANT INSERT/UPDATE (col)` à app.
  - Tabelas de referência levam a policy `migrator_all`.
  - Rotas de dinheiro/IBAN usam `RequireStoreOwner` (2FA), nunca `RequireStoreRole`.
  - Âmbito por loja (0035 + 14): escrita/leitura de backoffice em tabelas de loja só com `begin_store_tx(StoreScope)` (do `RequireStoreRole`/`RequireStoreOwner`) ou `begin_sponsor_tx(SponsorScope)` (do `RequireSponsorAdmin`); exceção: ator admin sem impersonação. Leitura pública só pelo portal. Uma tabela nova com `store_id` ou FK (em cadeia) para lojas precisa das 4 policies `store_scope_*` (o teste chumba). Um `national_portal` por país.
  - Arredondamento: Decimal → cêntimos só via `money::half_up` (half-up); `money/no_loose_round.rs` chumba `round_dp`/`round`/`round_sf` soltos em todo o `src/` (27/11).
  - Auditoria por loja (0038): `audit.audit_events` tem `store_scope_read` RESTRICTIVE para a app, **fail-closed** (só a loja de `app.store_id`, ou admin sem impersonação). As expressões estão inline (a `audit_seal` não deixa `audit` depender de `public`): mudar `app_store_id`/`app_is_platform_admin` obriga a uma alteração selada nova. Bootstrap: o `ptmarket_identity` tem EXECUTE em `audit_append_db` (0037); num cluster existente, reaplicar o bootstrap antes da 0037/0038.
  - Verificações (0036/0037): o ficheiro E o código cifrado da Certidão (`v1:<kid8hex>:<base64>`, CHECK) apagam-se até 30 dias depois da decisão; o worker apaga ambos num só UPDATE com `file_deleted_at`.
  - 0034 (27/11, aplicada em dev): `tiered_subscription` = só mensalidade, 0 bps. Com patrocínio `active` o plano não entra: desconto contra a âncora (800 ou exceção) e mensalidade 0 (`money::monthly_fee_due`; a cobrança usa esta, nunca `monthly_fee_for`).
- **Dívida do 08b (auditoria, 27/11), fechar antes de produção:** (1) `app_is_platform_admin()` confia só no GUC `app.actor_type='admin'`: passar a DEFINER (dona `ptmarket_identity`) com as verificações da porta da 0026 (super_admin ativo com TOTP + sessão de plataforma com MFA, não revogada), refazendo os seeds de admin nos testes SQL/Rust. (2) `store_sponsorships.decided_by` não é verificado na BD (a entidade pode gravar outro user): `WITH CHECK decided_by = app.actor_id`. (3) Convites da entidade (`initiated_by='sponsor'`) e criação de patrocínios pelo admin: épico futuro (a 0035 só deixa a loja pedir). O Alto (auditoria legível entre lojas) ficou fechado na 0038. (1) inclui atualizar a policy selada `store_scope_read` da 0038.
- **Dívida do 09–11 (auditorias, 27/11):** (a) `audit.audit_append` aceita `p_store_id` ≠ `app.store_id` (um handler com bug põe eventos na timeline de outra loja): recusar numa alteração selada futura, salvo ator admin/system. (b) Os eventos L1 de `product_variants`/`product_price_history` ficam sem `store_id` (o lojista não os vê): pôr a coluna ou preencher `v_store` na L1 (alteração selada). (c) `storage_key` não está na máscara da L1 (o super_admin vê-o na timeline; sem acesso ao ficheiro). Eventos nomeados de `secret`/`decide`: adenda do cartão 23.
- **Dívida:** a sessão absoluta de staff/sponsor_admin fica em 8 h, e não nas 12 h, por causa do CHECK `sessions_max_lifetime` da 0019 (precisa de uma migration nova). O `RequireTenantAdmin` dá 403 a quem não tem o papel e 404 a quem o tem noutro tenant (aceite). Mudar o `tenant_type` de um tenant que já tem lojas ou é canal não é revalidado (trigger em `tenants` futuro). `portal::with_badges` faz O(n·m) (≤100): trocar por HashMap.

## 26/11/2026 — Fase 2 CONCLUÍDA (épico `02-identidade-tenancy`, cartões em `docs/plans/02-identidade-tenancy/`)
- **Feito:** todos os cartões (01–24b, 20b/20c, 23a). Cada um passou pela auditoria ASVS (L3 em admin/identity) e os achados foram corrigidos na mesma ronda. No fim: Rust (suite completa), `run.sh` (com L2) e `npm run verify` verdes; o Go não muda desde o 24a.
- **Próximo:** épico 03 (spec 14). Os cartões estão em `docs/plans/03-patrocinio-comissoes/`; a ordem, os pares atómicos ([08 → 16], [08b → 14]) e o paralelismo estão em `00-INDICE.md`. **Antes do cartão 02, o supervisor obtém a CAOP da DGT** (dados abertos, versão mais recente) e converte-a para o CSV intermédio. Perguntas do owner no índice: nenhuma bloqueia o arranque. Depois deste épico: frontend de autenticação e backoffice (o 1.º cartão é a UI da timeline).
- **Dev:** BD na 0026 com L2; a cadeia selada termina em `0026_admin_read_events_v2`. Os `.env` locais (Rust e Go) precisam de `APP_ENV=development` (o owner acrescenta). Depois de mudar o `openapi.json`: `npm run gen:api`. Depois de mexer no bootstrap: 1) reaplicá-lo como superuser, 2) `sqlx migrate run`, 3) `event-triggers.sql` (se faltarem). Os executores Rust correm um de cada vez (o mesmo `target/`; o hook faz `cargo fmt`); Go e BD podem ir em paralelo com o Rust só se as migrations não estiverem a mudar.
- **Identidade (como está):**
  - **Emails:** hash sempre com `throttle::account_hash` (HMAC, `ACCOUNT_HASH_KEY`).
  - **Origin:** exigida no register e no login (clientes e staff) e no passkey anónimo.
  - **2FA:** obrigatório no servidor (`totp_enabled` ou papel admin; `RequireStoreOwner` exige-o sempre). `RequireStaffPreMfa` só no `/staff/me` e nas rotas de 2FA.
  - **TOTP:** AES-GCM `v1:<kid>` (`TOTP_ENC_KEY`, `TOTP_ENC_KEYS_OLD`).
  - **Recuperação:** códigos em HMAC por utilizador.
  - **`/api/v1/superadmin/*`:** 404 uniforme.
  - **1.º super_admin:** pelo CLI `ptmarket-admin` (função 0024; `infra/README.md`).
  - **Passkeys:** reautenticação de 10 min (`REAUTH_WINDOW`).
  - **Código partilhado:** elevação e rotação em `identity/elevate.rs`.
  - **Timeline:** lida só por `identity_admin_read_events`, que grava a própria leitura na cadeia; o GUC `app.session_id` só serve portas de BD.
  - **Produção:** `APP_ENV` obrigatório; em staging/production a API exige `TRUSTED_PROXY_CIDRS`, `INTERNAL_PROXY_TOKEN`, `CSRF_KEY`, `PLATFORM_ADMIN_HOST`, `TURNSTILE_SECRET` (sem chaves de teste), `ACCOUNT_HASH_KEY` e `TOTP_ENC_KEY`. O worker recusa `ALERT_DEV_LOG_ONLY`, WORM sem https e retenção abaixo de 730/3650.
- **Regras e lições (ler antes de mexer em `audit.*`):**
  - **Processo:** o topo da 0008 e a secção "Caixa negra" do `infra/README.md` (alteração selada → `audit_upgrade` → `audit_seal()`).
  - **DEFINER:** nenhuma DEFINER de `audit.*` lê `public`; a porta fica numa `identity_*` (padrão da 0025/0026).
  - **Migrations:** nunca `SET ROLE` para um papel sem acesso a `audit`.
  - **Tabelas novas:** levam o bloco L1 (topo da 0018).
  - **Rust:** `audit.*`, `portal_stores` e `identity_*` com `query_as` estático + casts.
  - **Executores:** muitas vezes chegam ao limite de turnos; retomá-los com SendMessage ("continua sem reler").

## Para o owner / produção (sem pressa)
- A view do portal mostra `legal_name`, NIF e contactos da loja (DSA art. 30.º, DL 7/2004 art. 10.º). Antes de aplicar a 0020 e a 0023 em produção, esvaziar o stream de auditoria. Confirmar que a chave B2 só tem Put/Get; testar o Telegram e o Discord reais.
- Redis de produção: `appendonly yes` + `maxmemory-policy noeviction` (o agrupamento de alertas vive lá). IP do servidor Next em `TRUSTED_PROXY_CIDRS` e o Next a reenviar o IP real; sem isso o SSR conta como um só IP no travão de Hosts (30/min).

## Decisões do owner (25–26/11; a fonte é a spec 13 + `docs/CUSTOS.md`)
1. WORM: um só bucket da plataforma, Backblaze B2, Object Lock GOVERNANCE, prefixo por tenant. Eventos 2 anos, raízes 10 anos. O pgaudit não vai para o WORM. Sem buckets das Câmaras (override futuro desligado).
2. Alertas imediatos Telegram + Discord, só para eventos críticos (IBAN, falhas de pagamento/faturação, login de superadmin, falha do verify-audit). Mais de 5 do mesmo kind/tenant em 5 min → resumo; `audit.*`, `verify_failure`, `superadmin_login` e sem tenant nunca se agrupam.
3. Timeline no Super-Admin, filtrável por tenant/loja/utilizador/encomenda: a API é o cartão 23; a UI é o 1.º cartão do épico de backoffice.
4. 429: o 1.º por chave/minuto é gravado de forma síncrona; os restantes contam-se e saem num resumo; Redis em baixo → 503 (vale também para o travão de Hosts fora da cache; a cache, mesmo expirada, continua a ser servida). Sessões: cliente 7 dias no máximo; staff 12 h/30 min; plataforma 8 h/15 min.
6. **Modelo comercial (26/11, spec 14 canónica):**
   - **Canais e catálogo:** `tenants` = canais com domínio (`custom_domain` continua NOT NULL) e `sponsor_entities` = Câmara, Junta ou Associação (N:N com as lojas por `store_sponsorships`: pending/active/rejected/expired/revoked). Catálogo universal em `lojaportugal.pt`, sem opt-out (`shipping_scope` controla a entrega); `stores.tenant_id` = canal nacional do país.
   - **Comissão:** patrocínio ativo → `MIN(commission_override_bps)` (0); senão `custom_commission_bps` (só super_admin); senão o plano (`commission_payg` 8%/6% marginal por defeito, ou `tiered_subscription` = só mensalidade de 5 € a 500 €/mês, 0% de comissão: 0034, 27/11), com escalões em `billing_plan_tiers` (nunca hardcoded). `sponsored_discount_cents` = (referência 8% ou exceção) − fee, sobre o subtotal sem portes, half-up. A cobrança das mensalidades fica para o épico de pagamentos.
   - **Painel e preços:** painel único `admin.ptmarket.pt` (âmbito pelo papel; `sponsor_admin`). Preço único por tipo de entidade, com ou sem domínio próprio. O domínio white-label (3 templates + PWA) é uma opção incluída a 0 €, que se ativa no arranque ou mais tarde (correção do owner, 26/11). Os valores:
     - Câmara: 12.500–14.500 € no Ano 1 + 2.700–3.600 €/ano (o triénio CCP do doc 01 §3.2 mantém-se).
     - Junta/Associação: 750–1.500 € + 1.200–1.800 €/ano. Pode operar só com selos e página dedicada ou ativar o domínio.
5. Pendentes: textos dos Termos/Privacidade (o owner traz um documento antigo; agente jurídico, só local; bloqueia a produção). IVA ES / NIF ES no futuro. Marca (fontes/paleta). Retenção da BD: default 10/2/1 anos.

## Dívida técnica conhecida
- Guarda de memberships de `ptmarket_identity`/`ptmarket_portal` só corre na 0022: repetir num job periódico do worker (alerta `audit.*`) e verificar também CREATEROLE/CREATEDB/REPLICATION.
- Go: tipos com nome sobre `[]byte` saem em base64 no log. Resumo de alertas sem dedupe por canal (falha parcial repete).
- `cargo deny` não instalado e sem `deny.toml`. API sem graceful shutdown no SIGTERM. `golangci-lint` não instalado.
- 0001/0007 criam papéis (corrida resolvida pelo bootstrap). Em produção, a BD deve ter dono `postgres` e o migrator não deve ter CREATEDB.
- Filtro por `store_id` na leitura da auditoria pelo lojista (anti-IDOR entre lojas): pô-lo no cartão desse endpoint.
- `infra/scripts/dev-check.sh` não corrido depois do 04. `run.sh` no modo `MIGRATIONS_TEST_URL` não verificado (o host não tem psql; agora exige também `MIGRATIONS_TEST_L2_URL`/`_L2_SUPER_URL`). HSTS preload só nos nossos domínios. `split_vat` PROVISÓRIO até haver paridade com o Moloni.
- **Identidade (da Fase 2):**
  - `form_started_at` vem do cliente: passar a carimbo HMAC.
  - Limite de 1 email "já tem conta" por cliente a cada 24 h.
  - Falta `nif_country`.
  - Alertas críticos às ~50 falhas de login por conta e às 10 de MFA (precisam de um kind crítico novo).
  - O logout anónimo não verifica a Origin.
  - Os testes de integração estão perto do limite da pool do Postgres.
  - O `RequireStoreRole` lê `stores` a partir de `identity` (trocar pela API de lojas).
  - Falta o enroll por token para os `tenant_admin` novos (convites no backoffice).
  - Comentário desatualizado na 0024:167 (checksum: não mexer).
  - O `dev-check` deve verificar `proacl`/`prosecdef` das DEFINER novas.
  - O CLI não foi testado num terminal real.
  - Passkeys sem prova em browser real (conditional UI).
  - `chain_ok` não deteta o corte do prefixo (a retenção deve gravar o piso).
  - Os helpers de teste estão copiados entre `tests/totp.rs` e `admin_timeline.rs`.
- WebKit: aviso intermitente de CSP em `<link nonce>`. `--toast-reserve` alto em mobile.

## Fase 1 (25/11/2026, concluída)
Fundação: PG 18.1 + Redis 8, papéis sem superuser, RLS FORCE, Omnibus por triggers, Rust (TenantTx, money, logs mascarados), Go (outbox → Asynq), Next 16 (CSP com nonce, componentes acessíveis). Provas e comandos: `infra/README.md`, `migrations/tests/run.sh`, `cargo test`, `go test ./...`, `npm run verify`.

## Pendentes operacionais
- **Push:** quando o owner o pede, faço eu `git push origin main`, depois de `git remote -v` (remote pessoal `Rhandyx`). Se o classificador bloquear, o owner corre `! git push origin main`.
- **Backup:** o owner faz duplo clique em `infra/scripts/backup-nvme.command` no fim de cada ronda: bundle git + memórias + `.env` numa única imagem encriptada AES-256 (password pedida no Terminal), copiada para o NVMe e para `Backups_PTMarket` no Google Drive pessoal (basta um dos dois; o Drive guarda os 10 mais recentes). O macOS bloqueia o acesso ao disco a partir do Claude Code.
- Worktrees partem do último commit enviado: depois de um push, os executores podem usar `isolation: worktree`. Nesta ronda os executores correram no checkout principal (pastas disjuntas, sem commits) e correu bem.
