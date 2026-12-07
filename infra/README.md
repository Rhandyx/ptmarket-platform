# Infra de desenvolvimento

Só desenvolvimento. Postgres 18 (+ pgaudit) + Redis + WORM local (S3 com Object Lock), portas apenas em 127.0.0.1.
Opcional: edge Caddy (perfil `edge`), com as mesmas rotas da produção; ver "Edge de dev" no fim.

- Subir: `docker compose -f infra/docker-compose.dev.yml up -d --wait` (a 1.ª vez constrói a imagem do Postgres)
- Verificar: `infra/scripts/dev-check.sh` (sobe se preciso; termina com `OK: pg18 uuidv7 papéis redis pgaudit worm`).
  `DEV_CHECK_NO_UP=1` verifica sem subir nada (ex.: testar a falha com o `worm` parado).
- Apagar tudo (inclui volumes): `docker compose -f infra/docker-compose.dev.yml down -v`
- Passwords e chaves: ver `infra/.env.example` (omissões de dev; `.env` real nunca versionado)

## Recriar a BD de dev (obrigatório depois de mudar `postgres/init/` ou o Dockerfile)
Os scripts de `postgres/init/` (papéis, pgaudit, caixa negra) só correm com volume novo. Para os aplicar:
`docker compose -f infra/docker-compose.dev.yml down -v && docker compose -f infra/docker-compose.dev.yml up -d --build --wait`
— **apaga os dados de dev** (BD, Redis e WORM local); depois correr as migrations. Os nomes dos volumes
(`pgdata`, `redisdata`, `wormdata`) mantêm-se.

URLs de ligação por papel:
- migrator: `postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket`
- app (API Rust): `postgres://ptmarket_app:dev_app@127.0.0.1:5432/ptmarket`
- worker (Go): `postgres://ptmarket_worker:dev_worker@127.0.0.1:5432/ptmarket`
- redis: `redis://127.0.0.1:6379`
- WORM (S3): `http://127.0.0.1:7070`, bucket `ptmarket-audit-worm`, região `us-east-1`

O superuser `postgres` serve só o init; nenhuma aplicação liga com ele.

## Caixa negra: bootstrap e selagem (spec 13; `init/03-audit-bootstrap.sh`)
Corre como superuser no 1.º arranque, em `template1` (as BDs do `sqlx::test` herdam) e em `ptmarket`;
o `migrations/tests/run.sh` corre o mesmo ficheiro no seu postgres descartável. É idempotente.
- Papéis `ptmarket_audit_owner`, `ptmarket_audit_writer` e `ptmarket_audit_retention`: NOLOGIN, sem
  SUPERUSER/BYPASSRLS/CREATEROLE, **sem membros** (nem o migrator, nem com ADMIN). Cria também
  `ptmarket_price_writer` (e app/worker, se faltarem) e dá ao migrator SET neles (sem INHERIT nem ADMIN), para
  as migrations seguirem sempre pelo ramo "já existe" (sem 23505 com `sqlx::test` em paralelo).
- Schema `audit` (dono `ptmarket_audit_owner`): o migrator tem USAGE + CREATE (cria objetos novos nas
  migrations; o CREATE não lhe dá poder sobre objetos selados, que não são dele).
  Schema `audit_admin` (dono `postgres`): `audit_seal()`, SECURITY DEFINER, EXECUTE só para o migrator.
- **Cada migration que cria ou altera objetos em `audit` termina com `SELECT audit_admin.audit_seal();`**:
  recusa funções SECURITY DEFINER fora da allowlist e sobrecargas; passa todos os objetos para
  `ptmarket_audit_owner`/`_writer`; tira ao migrator e a PUBLIC todos os privilégios em `audit.*` (ficam os
  GRANTs explícitos da migration); verifica donos, search_path das DEFINER, membros e dependências de objetos
  de papéis com LOGIN. Se falhar, a migration é desfeita.
- **Nova função SECURITY DEFINER em `audit` (duas pessoas):** o autor da migration pede; quem revê edita a
  ALLOWLIST (`v_allow_sig` + `v_allow_owner`, assinatura como `regprocedure` com `search_path=pg_catalog`, ex.:
  `audit.audit_day_root(date)`; a função tem de ter `SET search_path = pg_catalog, pg_temp`) em `init/03-audit-bootstrap.sh` e aplica-o como superuser no cluster existente,
  antes da migration:
  `docker compose -f infra/docker-compose.dev.yml exec -T -e PTM_BOOTSTRAP_DBS='template1 ptmarket' postgres bash -s < infra/postgres/init/03-audit-bootstrap.sh`
  (em produção, o mesmo ficheiro com `psql -U postgres` e a lista de BDs certa). É idempotente: papéis
  `IF NOT EXISTS`, GRANTs repetíveis, `CREATE OR REPLACE` da `audit_seal`. O pgaudit regista as duas coisas.
- `audit_seal()` e `audit_upgrade()` correm com `search_path = pg_catalog, pg_temp` e catálogos qualificados
  (`pg_catalog.pg_proc`, …): sem o `pg_temp` na lista, o PostgreSQL pesquisa-o **primeiro** para relações e
  tipos, e quem migra (`CREATE TEMP TABLE pg_proc …`) fazia a selagem ler catálogos falsos. Pela mesma razão a
  selagem recusa DEFINER de `audit.*` cujo `search_path` fixo não termine em `pg_temp`.
- **Alterar um objeto selado** (`ALTER TABLE audit.audit_events`, `CREATE OR REPLACE` de `_chain_insert`, …;
  duas pessoas): o migrator não é dono de nada em `audit.*`, por isso só o `audit_admin.audit_upgrade(nome,
  sha256)` (dono `postgres`, EXECUTE só do migrator) o faz, e só com SQL aprovado.
  1. O autor da migration escreve o SQL (nomes qualificados, tipos exatos) e pede a aprovação.
  2. Quem revê cola-o no bootstrap como uma nova entrada `INSERT INTO pg_temp.ptm_sealed_changes_new … $chg_<n>$
     … $chg_<n>$` (ver `0011_db_user`) e reaplica o bootstrap como superuser no cluster existente (comando acima).
     O sha256 é calculado na BD: `SELECT sha256 FROM audit_admin.sealed_changes WHERE name = '<nome>'` (como
     superuser) ou `sha256` do texto entre os dois `$chg_<n>$`, em UTF-8.
  3. Só depois a migration: `SELECT audit_admin.audit_upgrade('<nome>'::text, '<sha256>'::text);` e, no fim,
     `SELECT audit_admin.audit_seal();`. Nome inexistente, sha256 diferente ou já aplicada nesta BD → erro e a
     migration é desfeita. O sqlx fixa o checksum da migration e o superuser fixa o texto: os dois têm de bater.
  **Cadeia linear:** cada entrada indica a anterior (`INSERT … (name, requires, sql)`; `requires` NULL só na
  primeira): `0011_db_user` → `0012_hardening` → `0013_ddl_owner_exec` → `0014_mask_limits` →
  `0015_critical_timeline` → `0020_mask_v2` → `0023_mask_uuid` → `0025_admin_read_events` (timeline global do
  Super-Admin: `public.identity_admin_read_events`, dono `ptmarket_identity`, faz a porta e chama a selada) →
  `0026_admin_read_events_v2` (só com `session_user` = `ptmarket_app`, grava `admin.audit_timeline.read` na cadeia,
  24 h sem filtro seletivo, `chain_ok` com a cauda) → `0038_critical_kinds_commission` (kinds críticos
  `commission_base_change`, `billing_tiers_change`, `store_commission_override`, `sponsorship_revoked`, só com
  `success`; policy RESTRICTIVE `store_scope_read` em `audit_events`: só a loja de `app.store_id` ou o admin sem impersonação, só com `pg_catalog`) → `0041_platform_admin_gate` (dono de `public.app_is_platform_admin()` → `ptmarket_identity`, depois de conferir o corpo aprovado por sha256; `store_scope_read` passa a chamar essa DEFINER, que confirma na BD super_admin com TOTP + sessão da plataforma com MFA). O bootstrap recusa
  `requires` que não seja uma alteração aprovada ou uma cadeia com ramos; `audit_upgrade` recusa uma alteração cuja
  anterior não esteja em `sealed_changes_applied` nesta BD ("<nome> exige <anterior> aplicada antes").
  `audit_upgrade` sela antes e depois do `EXECUTE` (os objetos criados nascem com dono `postgres` e a selagem
  passa-os para owner/writer) e grava em `audit_admin.sealed_changes_applied`.
  `audit_seal`/`audit_upgrade` serializam-se com o advisory lock `hashtextextended('ptmarket:audit_seal', 0)`.
  A chave é pública: qualquer sessão pode segurá-lo (`pg_advisory_lock`) e **atrasar migrations** (DoS). Não forja
  nem altera nada e fica no pgaudit, por isso a chave não deriva de um segredo (decisão do cartão 03d). Mudar o texto de uma alteração
  já aplicada numa BD faz o bootstrap falhar (corrigir = nova alteração com outro nome). As tabelas
  `audit_admin.sealed_changes*` são do `postgres`, sem GRANT a ninguém.
  Na BD de dev (depois de mudar o bootstrap): reaplicar o bootstrap (comando acima) e só então
  `sqlx migrate run --source migrations --database-url <URL do migrator>`.
- **`db_user` (0011):** o migrator tem SET em `ptmarket_app`/`_worker`/`_price_writer` (precisa dele para os
  GRANT/OWNER e para os testes) e, com `SET ROLE` + `app.actor_type`, gravava eventos iguais aos da app. O
  `session_user` não muda com `SET ROLE` nem dentro de uma DEFINER (só o superuser o muda), por isso
  `_chain_insert` grava-o em `audit_events.db_user`, dentro do hash (linhas antigas, NULL, mantêm a fórmula
  antiga). `audit.audit_verify_actors(chain_key, classe, de, até)` (worker) assinala `actor_db_user_mismatch`
  (ator de pessoa/`system` gravado por um LOGIN que não é `ptmarket_app` nem `ptmarket_worker`),
  `db_label_mismatch` e `db_user_missing`. Em dev/CI os testes ligam como migrator e fazem `SET ROLE
  ptmarket_app`: esses eventos SÃO assinalados (o verify corre só na BD real). `audit_append` recusa
  `app.actor_type = 'db'` e qualquer valor fora da lista (PTA01): `'db'` só nasce em `audit_append_db`.
- **Endurecimento (0012, alteração aprovada `0012_hardening`):**
  - Máscara recursiva em **todos** os caminhos (`_chain_insert` aplica `audit_redact` a app, worker e db;
    idempotente): segredos (`password|secret|token|credential|passkey|split_key|api_?key|private|otp|totp|cvv|cvc|
    pan|authorization|_enc$|_hash$`) → `"[redacted]"`; PII em qualquer tabela (`email|phone|telefone|nif|nipc|
    vat_number|name$|full_name|first_name|last_name|address|morada|street|postal|zip|birth|ip$`) → `"[pii]"`;
    IBAN → 4 últimos. Em claro: chaves `*_id` e `name`/`legal_name` de `tenants`, `categories` e `products` ao
    nível das colunas (raiz de `changes` ou `changes.before/after`; aninhado volta a ser PII). O valor inteiro de
    uma chave mascarada é substituído (ex.: `address: {...}` → `"[pii]"`).
  - Dedupe do worker: id repetido com o mesmo conteúdo (`audit._event_content_hash`: campos do produtor, sem
    `chain_seq/prev_hash/hash/created_at`) → `false`; com conteúdo diferente (incluindo `occurred_at`) →
    **SQLSTATE `PTA03`** e nada gravado (o worker trata-o como veneno + alerta).
  - `audit_append_event`: erros de conversão → PTA02 com a chave e o SQLSTATE, nunca o valor; `lock_timeout` 2s
    durante a escrita (no corpo, reposto no fim).
  - `audit_verify_chain` (mesma assinatura) assinala também `bad_genesis` (seq 1 sem `prev_hash` a zeros),
    `gap_before` (a 1.ª linha da janela não continua a última anterior à janela, se existir) e `head_mismatch`
    (com `p_to > now()`: última linha da cadeia ≠ `audit_chain_heads`).
  - Defaults de `app.*` fora da transação (`ALTER DATABASE/ROLE … SET app.actor_type`) satisfazem o PTA01 em
    todas as sessões. O `pg_settings` não mostra GUCs personalizados (passo 0, provado no PG 18), por isso a BD
    não os recusa na escrita: `audit.audit_guc_defaults()` (worker) lista-os de `pg_db_role_setting`; o verify
    do cartão 09 alerta se devolver linhas.
- **L2: event triggers de DDL (0013, cartão 02/04):** `audit.audit_ddl_end()` (ddl_command_end) e
  `audit.audit_ddl_drop()` (sql_drop), INVOKER e seladas. Cada comando gera um evento `ddl.<tag>` (ou
  `ddl.drop_<tipo>`) na cadeia da plataforma, com `changes = {query_sha256 (do texto já mascarado, inteiro), query (mascarado:
  literal a seguir a PASSWORD/SECRET → '[redacted]'; cortado a 4096), truncated}`. Uma tabela nova em `public`
  (fora de `audit_events`/`outbox_events`, não partição) recebe sozinha `zz_audit_row` + `zz_audit_truncate`
  (ALWAYS): **as migrations novas não criam esses triggers à mão**. Qualquer papel não superuser (o migrator
  incluído) que desligue, troque, renomeie ou apague um `zz_audit_*` recebe `PTA04` (e o comando é desfeito).
  - `CREATE EVENT TRIGGER` exige superuser: os event triggers vivem em `postgres/bootstrap/event-triggers.sql`
    (idempotente), corrido **depois das migrations** pelo `migrations/tests/run.sh` e pelo `scripts/dev-check.sh`;
    em produção é um passo do deploy. Na BD de dev, depois de aplicar a 0013:
    `docker compose -f infra/docker-compose.dev.yml exec -T postgres psql -U postgres -d ptmarket -X -q -v ON_ERROR_STOP=1 -f - < infra/postgres/bootstrap/event-triggers.sql`
  - Alteração aprovada `0013_ddl_owner_exec`: EXECUTE em `audit_append_db` para `ptmarket_audit_owner`
    (`audit_ensure_partitions` corre como ele; cada partição criada fica em `ddl.create_table`).
  - Limites do PostgreSQL: objetos globais (CREATE/ALTER/DROP ROLE, GRANT de pertença) não disparam event
    triggers: só a L3 (pgaudit) os vê. Num GRANT/REVOKE o evento fica sem `target_id` (o alvo está em
    `changes.query`). As BDs do `sqlx::test` (criadas de `template1`, sem as funções) não têm L2: a prova da L2 é o
    `run.sh`. O superuser pode desligar a L2 (`event_triggers = off`, `ALTER EVENT TRIGGER … DISABLE`): fica no
    pgaudit (`pgaudit.log='all'` no `postgres`).
  - Volume: cada `audit_seal()` (fim de cada migration que mexe em `audit`) grava dezenas de `ddl.grant`/`ddl.revoke`
    (um por objeto de `audit.*`), na cadeia da plataforma. `ALTER TABLE … DETACH PARTITION` de uma tabela de
    `public` com L1 apaga os `zz_audit_*` clonados e é recusado (`PTA04`); hoje não há tabelas particionadas em `public`.
- **Máscara e limites (0014, alteração aprovada `0014_mask_limits`, cartão 02/03d):**
  - Chaves comparadas em minúsculas e sem acentos (`audit._redact_key`). Segredos (`"[redacted]"`) passam a
    incluir `senha|palavra-passe|segredo|chave|pwd|passw|access_key|api-key|jwt|bearer|cookie|session|signature|
    hmac|pin$|card_number|cartao|passport|passaporte`; `pan` só como token (`(^|[_-])pan($|[_-])`: `card_pan`
    mascarado, `company_id`/`expand_id`/`japan` em claro). PII (`"[pii]"`) inclui `nome|apelido|telemovel|
    contribuinte|nascimento|morada`. **Os segredos correm antes da exceção `*_id`** (`reset_token_id`,
    `secret_id`, `api_key_id` → `"[redacted]"`); a exceção `*_id` só vale para a PII.
  - Pares genéricos `{key|name|field, value}`: se a etiqueta for segredo/IBAN/PII, o `value` é mascarado.
  - Por valor (`audit._redact_text`), em todas as strings (também sob chaves neutras e em arrays) e em `reason` e
    `actor_label` (`target_id` não, é um id): e-mail → `"[pii]"`; JWT (`eyJ…` com três segmentos, ou três
    segmentos base64url ≥ 16) e prefixos `sk_`, `pk_live_`, `rk_`, `ghp_`, `xoxb-`/`xoxp-`, `AKIA…` →
    `"[redacted]"`; IBAN (ISO compacto ou em grupos de 4; `PT50` + 21 dígitos) → `****` + 4 últimos, no lugar.
  - `_redact_walk(text, jsonb, text)` mantém a assinatura e chama `audit._redact_node(…, profundidade)`:
    contentores abaixo da profundidade 16 → `"[depth]"`. A máscara é idempotente.
  - Limites em `_chain_insert`, medidos antes da máscara: `octet_length(changes::text)` ≤ 65536, profundidade de
    `changes` ≤ 16, `reason` ≤ 1024, `target_id` ≤ 256, `actor_label` ≤ 128 caracteres.
    **Eventos da aplicação** (`audit_append` chamado diretamente, `audit_append_event` do worker) → `PTA02` com
    mensagem fixa (nunca o valor) e nada gravado. **A auditoria nunca faz falhar uma escrita de negócio nem uma
    migration:** com ator `db`, dentro de um trigger (L1, `pg_trigger_depth() > 0`) ou de um event trigger de DDL
    (L2, pela pilha de chamadas) corta e marca: `target_id` → 180 caracteres + `…sha256:<hex>`; `reason`/
    `actor_label` → cortados com `…[truncated]`; folhas string > 4096 → `{"truncated": true, "bytes": n,
    "sha256": hex}` e, se ainda passar de 64 KiB, o `changes` inteiro fica esse marcador; profundidade → `"[depth]"`.
  - **Desvio do cartão:** "chr(0) em reason/actor_label/target_id → PTA02" é impossível: o PostgreSQL recusa NUL
    antes de a função correr (`chr(0)` → 54000, NUL no protocolo → 22021, `\u0000` em jsonb → 22P05). Não há
    verificação no código (seria inatingível); `migrations/tests/audit_mask_limits.sql` prova a recusa nativa
    nos quatro campos e que nada fica gravado.
- **Eventos críticos e timeline (0015, alteração aprovada `0015_critical_timeline`, cartão 02/09a):**
  - `audit.critical_kind(action, outcome, actor_type)` (INVOKER, IMMUTABLE, nasce na migration e é selada; EXECUTE
    só do writer): `iban_change` (prefixos `stores.iban`, `payout_accounts.`, `merchants.iban`, qualquer outcome),
    `payment_failure` (`payments.`/`refunds.` com `error`, ou `payments.failed`), `invoice_failure` (`invoices.`
    com `error`, ou `invoices.failed`), `superadmin_login` (`auth.login` com ator `admin`), `verify_failure`
    (`audit.verify_failed`); NULL = não crítico. Mudar a lista = nova alteração aprovada.
  - `audit_alerts.kind` (CHECK com a mesma lista; o guard recusa mudá-lo). `_chain_insert` grava um alerta quando o
    ator é `admin`, há `impersonator_id` ou o kind não é NULL: `event_type` `audit.critical` (com kind) ou
    `audit.superadmin_action` (kind NULL). Payload = linha já mascarada + hashes em hex; com `iban_change` sai sem
    `changes` nem `reason` (o IBAN nunca, nem mascarado; o evento na cadeia fica com o IBAN mascarado).
  - Índices da timeline em `audit.audit_events`: `(store_id, created_at)`, `(actor_id, created_at)` e
    `((changes->>'order_id'), created_at) WHERE changes ? 'order_id'` (correlação de pagamento/fatura/envio com a
    encomenda); tenant e `(target_type, target_id, created_at)` já existiam. A consulta da encomenda usa
    `(target_type = 'order' AND target_id = $1) OR (changes ? 'order_id' AND changes->>'order_id' = $1)` (o
    `changes ? 'order_id'` tem de estar na consulta para o índice parcial servir).
- **Máscara v2, iban_change e tolerância explícita (0020, alteração aprovada `0020_mask_v2`, cartão 02/03e):**
  - **Antes de aplicar a 0020 em produção: esvaziar o stream de auditoria** (o worker consome tudo e a fila morta
    fica vazia). Um evento gravado antes da 0020 e reentregue depois pode dar `PTA03` (o dedupe compara o conteúdo
    mascarado e a máscara nova pode mudar `reason`/`actor_label`).
  - Máscara (vetores partilhados com o Rust e o Go em `docs/testdata/redaction-vectors.json`, só editados por este
    cartão): chaves camelCase normalizadas (`taxId` → `tax_id`); PII de identificação antes da exceção `*_id`
    (`tax_id`, `vat_id`, `national_id`, `niss`, `dni`, `nie`, `cif`, …); `mobile`/`cell`/`whatsapp`; `nib`,
    `account_number`, `bank_account`, `numero_conta` como IBAN; pares `{key|name|field|path|label|type|k,
    value|v|val}` e tuplos `["nif", "…"]`. Por valor: IBAN em qualquer caixa com espaços/NBSP/`-`/`.` e NIB de 21
    dígitos (controlo certo) → `****` + 4 últimos; string que é só um UUID ou só uma data/hora ISO → em claro; PAN
    (13–19 dígitos entre fronteiras de palavra, Luhn) → `"[redacted]"`; NIF PT (mód. 11), DNI/NIE ES e telefone
    (E.164, PT nacional) → `"[pii]"`. `_chain_insert` é o **único** ponto de máscara (`audit_append_db` e
    `audit_row_trigger` entregam `changes` em cru).
  - `iban_change`: medido em `_chain_insert` antes da máscara (chave de classe IBAN que muda entre `before` e
    `after`, `after` não nulo; INSERT e UPDATE, DELETE não), com prioridade sobre `critical_kind`; a action não muda
    (`stores.update`) e o alerta sai sem `changes` nem `reason`. Dois IBAN com os mesmos 4 últimos contam.
  - **Tolerância (cortar e marcar em vez de `PTA02`):** `_chain_insert(p_row, p_dedupe, p_tolerant)` (a de 2
    argumentos foi apagada e sai da allowlist da `audit_seal` nesta BD); sem `pg_trigger_depth()`.
    `audit_append_db` → sempre; `audit_append_event` → nunca; `audit_append` (a app tem EXECUTE) → só se a linha 2
    do `PG_CONTEXT`, inteira, for `PL/pgSQL function audit.audit_(row_trigger|ddl_end|ddl_drop)() line N at
    assignment`. Por isso as três funções chamam `v_ev := audit.audit_append(…)` e **nunca `PERFORM`**: um
    `PERFORM` (ou EXECUTE, `query_to_xml`) corre por SPI e põe antes uma linha `SQL statement "…"` com texto
    controlável (forjável com um alias entre aspas com quebras de linha). Ninguém cria funções em `audit.*`
    (selagem) nem em `pg_temp`: `REVOKE TEMPORARY ON DATABASE` de PUBLIC, app, worker e price_writer (o migrator,
    dono da BD em dev/CI, mantém; os testes criam tabelas temporárias como superuser/migrator).
- Chamadas entre funções de `audit.*` passam argumentos com o tipo exato da assinatura (ex.: `::text`), para
  que uma sobrecarga plantada com o CREATE nunca ganhe a resolução.
- Regra: nenhuma função SECURITY DEFINER de `audit.*` lê ou escreve objetos cujo dono tenha LOGIN (o dono
  poderia pôr lá triggers que correm como `ptmarket_audit_writer`). Os alertas de admin/impersonação ficam
  em `audit.audit_alerts` (o worker só marca `published_at`), não no outbox.
- Risco residual: o superuser pode tudo (mitigação: `pgaudit.log='all'` no `postgres` e raiz diária em WORM,
  cartão 09). O dono da BD pode fazer `DROP DATABASE`: **em produção a BD tem dono `postgres` e o migrator não
  tem CREATEDB** (o CREATEDB do migrator só existe em dev/CI, para o `sqlx::test`). Com o CREATE no schema
  `audit`, o migrator pode plantar uma sobrecarga com argumentos DEFAULT que torna ambígua uma chamada interna
  (erro "is not unique" → as escritas da caixa negra falham, fechado; não forja nada). Fica no pgaudit (DDL) e a
  `audit_seal()` seguinte recusa-a. O resto fica no pgaudit.

## Criar o 1.º super_admin (migration 0024, cartão 02/20b)
Sem DDL, sem BYPASSRLS e sem desligar o FORCE RLS: uma chamada atómica a
`public.identity_create_superadmin(id uuid, email text, nome text, phc text, totp_secret_enc text, recovery_hashes bytea[])`
(DEFINER, dono `ptmarket_bootstrap`), que cria a conta ativa com TOTP ligado, o papel `super_admin` global e os 10
códigos de recuperação. Só `ptmarket_operator` tem EXECUTE. O CLI liga como migrator e faz, numa transação:
`BEGIN; SET LOCAL ROLE ptmarket_operator; SELECT public.identity_create_superadmin($1, $2, $3, $4, $5, $6); COMMIT;`
- Argumentos: email já em minúsculas e sem espaços nas pontas (3–255, com `@`); nome 1–255; PHC `$argon2id$…`;
  segredo `v1:<kid>:…`; exatamente 10 hashes HMAC de 32 bytes, distintos. Erro de validação = 22023; email
  (sem distinção de maiúsculas) ou id já existentes = 23505. As mensagens nunca ecoam os valores.
- Os eventos L1 ficam com ator `db` e `actor_label` = o login que ligou (o `SET ROLE` não o muda).
- Pré-requisito: o bootstrap da caixa negra cria `ptmarket_bootstrap` (com USAGE em `audit` e EXECUTE em
  `audit.audit_append_db`, na allowlist de grants da `audit_seal`). Num cluster existente: reaplicar o bootstrap
  (comando da secção anterior) **antes** da 0024; sem isso a 0024 recusa-se a correr.
- 0037 (revisão das verificações pelo super_admin): `ptmarket_identity` também tem EXECUTE em
  `audit.audit_append_db` (allowlist de grants da `audit_seal`; L1 do UPDATE de
  `identity_admin_verification_decide`, ator `db` + `session_user`). Num cluster existente: reaplicar o bootstrap
  **antes** da 0037; sem isso a 0037 recusa-se a correr.
- Produção: o owner pode criar um login próprio, membro de `ptmarket_operator` (`WITH INHERIT FALSE, SET TRUE`),
  depois de aplicada a 0024. Em dev, não acrescentar membros: as BDs do `sqlx::test` voltam a correr a 0024 e
  a guarda de memberships recusa-os.

## pgaudit (spec 13 §0 L3)
Imagem própria (`postgres/Dockerfile`): `postgres:18.1` + `postgresql-18-pgaudit` com versão fixada.
- Global: `pgaudit.log='ddl,role'` (inclui `ptmarket_app`/`ptmarket_worker`; o resto é a L1, triggers),
  `log_parameter=off` (parâmetros podem ter dados pessoais), `log_catalog=off`, `log_relation=on`.
- `postgres` (superuser): `pgaudit.log='all'`; `ptmarket_migrator`: `'write,ddl,role,misc'` (`init/02-pgaudit.sh`).
- Logs em JSON dentro do contentor: `$PGDATA/log/*.json` (`log_destination=jsonlog` + `logging_collector=on`);
  `docker logs` só mostra o arranque. O envio destes logs para o WORM é do épico de infra/produção.

## WORM local (spec 13 §3.4)
Serviço `worm`: **Versity Gateway** (`versity/versitygw`, versão fixada, Apache-2.0) com backend POSIX e
versionamento. Não é MinIO porque o repositório `minio/minio` está arquivado no GitHub (último push abr/2026) e deixou de ter
imagens mantidas; o Versity Gateway é mantido ativamente e suporta Object Lock (GOVERNANCE/COMPLIANCE).
O serviço `worm-init` (`amazon/aws-cli`, versão fixada) cria o bucket `ptmarket-audit-worm` com Object Lock
e retenção por omissão **COMPLIANCE de 1 dia** (só dev) e fica a correr como cliente S3 do `dev-check.sh`.
Objetos gravados não se apagam nem se encurta a retenção durante 1 dia — nem com a chave root.

Variáveis novas (`.env.example`): `WORM_ENDPOINT`, `WORM_REGION`, `WORM_BUCKET`, `WORM_ACCESS_KEY`,
`WORM_SECRET_KEY`, `WORM_RETENTION_DAYS`.

**Produção:** o WORM é externo (R2 ou S3 Object Lock, decisão do owner) e vive numa conta **diferente** da que
corre a aplicação; as credenciais da app só podem gravar (sem apagar nem alterar retenção/configuração).

## Seed DICOFRE (cartão 03/02; tabela `geo_dicofre`, migration 0027)
Carrega distritos, concelhos e freguesias (CAOP/DGT) a partir de um CSV local; idempotente, numa só transação,
nunca apaga linhas. Fonte: DGT — CAOP 2025.
- Carregar (dev ou produção; `DATABASE_URL` = ligação do **migrator**, passada por quem corre):
  `DATABASE_URL=postgres://ptmarket_migrator:…@host:5432/ptmarket infra/scripts/seed-dicofre.sh infra/data/geo/dicofre_caop2025.csv CAOP2025`
  (dev: URL do migrator acima). Imprime `inseridos=… atualizados=… retirados|em_falta=…`. Qualquer erro aborta tudo e indica a linha.
- `--retire-missing`: fecha com `valid_to = now()` os códigos em vigor que não vêm no ficheiro (mantêm a `caop_version` antiga);
  sem a opção só diz quantos faltam. Um código retirado que volte a aparecer fica de novo em vigor.
- Carga com histórico: se houver uma versão anterior a 2025, carregar primeiro a antiga e depois a mais recente com
  `--retire-missing`, para os patrocínios antigos continuarem a resolver.
- Contrato do CSV intermédio (UTF-8, cabeçalho `code,name`, vírgula): `code` com 2, 4 ou 6 caracteres (distrito, concelho,
  freguesia), regex `^[0-9]{2}([0-9]{2}([0-9A-Z]{2})?)?$` (igual ao CHECK da 0027); nome não vazio (≤160); sem duplicados;
  cada pai no ficheiro ou já na tabela. Nota: os códigos DTMNFR de 2025 podem ter letras maiúsculas na freguesia
  (ex.: `0302FA`, Barcelos); distrito e concelho são só algarismos. Linhas com `\` são recusadas.
- Regenerar o CSV (passo do supervisor, fora do script): em
  https://www.dgterritorio.gov.pt/cartografia/cartografia-tematica/caop descarregar `Areas_Freg_Mun_Dist_Pais_CAOP2025.zip`,
  extrair o zip para uma pasta e convertê-lo com `python3 -I infra/scripts/caop-to-dicofre-csv.py <pasta-dos-csv> <saida.csv>`
  com saída `infra/data/geo/dicofre_caop2025.csv`.
- Prova: `infra/scripts/tests/seed-dicofre-test.sh` (postgres:18 descartável, removido no fim). Os ficheiros
  `infra/scripts/tests/fixtures/dicofre_v*.csv` são dados **fictícios** de teste, não uma amostra oficial.

## Pesquisa de produtos (migration 0040, épico 04/03)
- O índice `products_search_idx` é de expressão sobre `public.f_unaccent(...)`, marcada IMMUTABLE mas dependente do ficheiro `unaccent.rules` da extensão. **Depois de cada upgrade do PostgreSQL ou da extensão `unaccent`**: `REINDEX INDEX CONCURRENTLY public.products_search_idx;` (senão o índice pode ficar inconsistente em silêncio).
- A função `portal_search_product_ids` é DEFINER do papel `ptmarket_search` (NOLOGIN, sem membros além do ADMIN do migrator). Não dar este papel a ninguém.
- O Rust limita o texto (200 carateres, 8 termos) e corre a chamada com `statement_timeout` de 2 s; a rota tem rate-limit por IP (cartão 04/05).

## Dados de demonstração da montra (cartão 04/13)
Só dev, nunca em staging nem em produção. `infra/scripts/dev-seed-montra.sql` cria 6 lojas, 42 produtos (40 publicados), 49 variantes, 7 patrocínios, 12 categorias, 3 entidades e o canal `demo-camara` (tudo com slug `demo-`; usa o canal nacional PT se existir, senão cria `demo-portal`). Recusa correr sem `-v confirm_dev=yes`; é idempotente.
- Seed (o host não tem psql): `docker exec -i ptmarket-dev-postgres-1 psql "postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket" -v confirm_dev=yes -f - < infra/scripts/dev-seed-montra.sql`
- Remove: o mesmo com `-v mode=remove`. Como `product_price_history` não se apaga (ON DELETE RESTRICT), as lojas `demo-` ficam desativadas e os produtos despublicados (o script avisa); as views do portal ficam sem registos `demo-` e um novo seed reativa-os.
- Host em dev: canal nacional = o `custom_domain` do tenant nacional PT (`demo-portal.localhost` se foi o seed a criá-lo); canal da Câmara = `demo-camara.localhost` (só as lojas com patrocínio `active` e vigente da Câmara: 3 lojas, 21 produtos).
- Utilizadores e papéis não são criados aqui (o `sponsor_admin` de dev cria-se pela via suportada). Os testes automáticos não dependem destes dados.

## Edge de dev (Caddy, épico 05/02)
As rotas são as da produção: `caddy/Caddyfile` + `caddy/routes.caddy` (comuns) + `caddy/sites/dev.caddy`. `/api/*` vai à API e o resto ao Next, no mesmo domínio. O `Host` passa intacto, o `CF-Connecting-IP` é sempre reescrito pelo Caddy e os `X-Internal-Token`/`X-Forwarded-Host`/`X-Forwarded-For` que vêm de fora são apagados. `/health*`, `/healthz` e `/readyz` dão 404 (só na rede interna) e um caminho com `..` dá 400. Com o upstream em baixo, depois de 15 s de tentativas, aparece a página `caddy/errors/5xx.html` com `Retry-After: 30`.
- **Subir:** `mkdir -p storage/media` (1.ª vez; o compose não cria a pasta) e `docker compose -f infra/docker-compose.dev.yml --profile edge up -d edge`. **Parar:** `... --profile edge stop edge`. O `up --wait` normal não o sobe.
- **Upstreams no host, só em 127.0.0.1:** a API com `BIND_ADDR=127.0.0.1:8080` (`DEV_API_PORT`) e o Next com `next start -H 127.0.0.1 -p 3100` (`DEV_WEB_PORT`; o 3000 é de outro projeto). O Next de dev pode voltar a HTTP: o TLS é do Caddy, o browser fala HTTPS com o edge e o cookie `__Host-` continua `Secure`.
- **Abrir:** `https://demo-camara.localhost:3101/`, `https://demo-portal.localhost:3101/`, e o painel em `https://localhost:3101/` (`DEV_EDGE_PORT`). Os browsers resolvem `*.localhost` para 127.0.0.1; no curl usa-se `--resolve demo-camara.localhost:3101:127.0.0.1`. O certificado é da CA interna do Caddy (volume `edgedata`), por isso o browser de prova precisa de `ignoreHTTPSErrors`.
- **`TRUSTED_PROXY_CIDRS` da API:** sem edge fica vazio. Com o edge fica `127.0.0.1/32`, porque no Docker Desktop (Mac) o tráfego do contentor para `host.docker.internal` chega à API com peer `127.0.0.1` (medido). A mesma regra cobre o Next, que reenvia o `CF-Connecting-IP` (cartão 03). Loopback só em dev, nunca em staging nem em produção: com ele, qualquer processo local pode forjar o IP. Nunca pôr redes largas. Em Linux o peer seria o gateway da rede `edge` (`172.31.250.1/32`), e nesse caso a API tem de escutar nesse IP.
- **IP do cliente em dev:** o Caddy vê o browser como o gateway da rede `edge` (`172.31.250.1`, NAT do Docker), e é esse o IP que a caixa negra regista em dev. Em produção vale o `CF-Connecting-IP` da Cloudflare, e só porque `EDGE_TRUSTED_PROXIES` contém apenas os CIDRs da Cloudflare (cartão 16).
- **CDN de dev:** `/media/<chave>.webp` serve a pasta `MEDIA_LOCAL_ROOT` (por omissão `storage/media` na raiz do repo, que está no `.gitignore`), montada só de leitura. É a mesma pasta que o `STORAGE_LOCAL_ROOT` da API (cartão 06; caminho absoluto). Só aceita chaves `[a-z0-9][a-z0-9/_-]*.webp`, só GET/HEAD, sem listagem e com `nosniff`. Na API: `CDN_PUBLIC_URL=https://localhost:3101/media`. Em produção `/media/*` dá 404: as imagens saem de `https://cdn.ptmarket.pt`.
- **Prova:** `infra/scripts/tests/edge-dev-test.sh` dá `OK: host ip token health 5xx media` (~50 s, dos quais 15 s são a espera do 5xx). Usa rede, ecos e edge descartáveis e não toca no edge do compose. Se mudar o `<style>` da página 5xx, atualizar o hash da CSP em `routes.caddy` (o teste falha se não coincidirem).
- **Produção (cartões 14/16):** o Next nunca é publicado no host, só o Caddy o alcança. A `TRUSTED_PROXY_CIDRS` da API contém só a rede ou o IP do Next e do Caddy. `EDGE_TRUSTED_PROXIES` contém só os CIDRs da Cloudflare, atualizados periodicamente. O deploy falha se estiver vazio: vazio não é inseguro, mas dava a todos os visitantes o IP da Cloudflare. A origem só aceita esses CIDRs (firewall na cadeia `DOCKER-USER`) e Authenticated Origin Pulls (mTLS). HSTS na página 5xx fica no site de produção.

## PostgreSQL de produção: WAL, replicação e donos (épico 05/09)
`compose/postgres.yml` (primário **ou** standby, o mesmo ficheiro) + `postgres/conf/prod.conf` (config_file) +
`postgres/conf/pg_hba.prod.conf` (modelo). Imagem: a mesma `postgres/Dockerfile`. A 5432 nunca é publicada.
- **Rede:** aplicações e migrations pela rede interna `data` (as migrations ligam direto como migrator, nunca pelo
  PgBouncer); replicação pela rede externa `replication` (ponta do túnel WireGuard, criada fora deste ficheiro).
  Encaminhamento do túnel WireGuard até à rede `replication`: secção "WireGuard e rede de replicação" (épico 05/14,
  modelo; o firewall é do cartão 16).
  `listen_addresses` = os dois IPs fixos do contentor. Variáveis no topo do compose; ficheiro de ambiente do VPS
  nunca versionado.
- **pg_hba:** superuser só pelo socket (`peer`, `docker exec -u postgres`); app/worker/migrator só `hostssl` de
  `PTM_PG_DATA_SUBNET` (scram); replicação só `hostssl replication ptmarket_replicator PTM_PG_REPLICATION_CIDR`.
  O entrypoint valida os CIDRs (IPv4, octetos ≤ 255; replicação só /24 a /32) e recusa `trust` e `0.0.0.0/0`/`::/0`.
  Clientes (épico 05/14): API e worker → PgBouncer e migrate → Postgres com `sslmode=verify-full` + `sslrootcert`
  (só o `ca.crt`, montado só de leitura); provado com sqlx e pgx (secção "Compose de produção").
- **Contentor:** `cap_drop: ALL` + só CHOWN, DAC_OVERRIDE, FOWNER, SETUID, SETGID (entrypoint oficial) e
  `no-new-privileges`. O standby não leva as passwords do init (`${VAR:-}`). Épico 05/14: rootfs só de leitura (tmpfs
  `/run/ptm-pg`, `/var/run/postgresql`, `/tmp`), `pids_limit`, `mem_limit` (`PTM_PG_MEM_LIMIT`, 2g), `shm_size`, logs
  10m × 5; passwords do init por `<NOME>` ou `<NOME>_FILE` (Docker secrets no compose de produção) e `\getenv` no
  psql (nunca no argv); recusa arrancar se a rede `replication` lhe der rota por omissão.
- **TLS:** `PTM_PG_TLS_DIR` (sem `:`) com `server.crt`, `server.key` e `ca.crt` (o mesmo nos dois nós: na promoção
  trocam de papel); copiados para o tmpfs `/run/ptm-pg`. O standby liga com `sslmode=verify-full`.
- **Logs:** jsonlog em `$PGDATA/log/postgresql-<AAAAMMDD-HHMMSS>.json`, um ficheiro novo por hora ou a cada 64 MB;
  retenção e avisos pelo host (`infra/host/ptm-host-check.sh`: aviso a partir de 1 GB, apaga só depois de 30 dias ou
  com o disco em risco; secção "Compose de produção").
- **WAL:** `wal_level=replica`, 5 senders/5 slots, `wal_keep_size=1GB`, `archive_mode=on` com
  `archive_command` dos backups e `archive_timeout=60` (secção "Backups da BD", épico 05/11; o `archive_mode` exige
  reinício, por isso já nasce ligado).
  `max_slot_wal_keep_size=8GB`: passado o teto, o slot de um standby parado é invalidado (o disco não enche) e esse
  standby volta a ser inicializado com `pg-standby-init.sh`.
- **Primário, 1.º arranque (ordem):** init (`up -d --wait`: o `postgres/init/` cria papéis, pgaudit e caixa
  negra) → `bootstrap/prod-hardening.sql` → migrations (migrator, ligação direta) → `bootstrap/event-triggers.sql`,
  todos como superuser exceto as migrations. O `bootstrap/replication.sql` corre em qualquer ponto depois do init.
  - `prod-hardening.sql` (`psql -d ptmarket`, uma transação, idempotente): cria `btree_gist` e `unaccent` em `public`
    (sem ser dono da BD o migrator não as cria; 0031 e 0040), passa a BD para o dono `postgres`, tira o CREATEDB ao
    migrator e falha se algum papel com LOGIN, além do `postgres` e do replicator, tiver SUPERUSER, BYPASSRLS,
    CREATEDB ou REPLICATION, ou CREATEROLE sem ser o `ptmarket_migrator`; e se algum papel com LOGIN, além do
    `postgres`, for membro (direto ou herdado) de `pg_execute_server_program`, `pg_read_server_files`,
    `pg_write_server_files`, `pg_read_all_data`, `pg_write_all_data`, `pg_signal_backend` ou
    `pg_create_subscription`. O migrator mantém o CREATEROLE porque as migrations 0017/0021/0024/0040 criam papéis;
    no PG 16+ não dá SUPERUSER/BYPASSRLS/REPLICATION e só administra os papéis que criou.
    `docker exec -i -u postgres <c> psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - < infra/postgres/bootstrap/prod-hardening.sql`
  - `replication.sql`: papel `ptmarket_replicator` LOGIN REPLICATION e nada mais; password **só** do ambiente
    (`PTM_PG_REPLICATOR_PASSWORD`, `\getenv`, mínimo 32 caracteres); o pgaudit regista `PASSWORD <REDACTED>`.
    `docker exec -i -u postgres -e PTM_PG_REPLICATOR_PASSWORD <c> psql -X -q -v ON_ERROR_STOP=1 -d postgres -f - < infra/postgres/bootstrap/replication.sql`
- **Standby (outro VPS):** volume vazio e `infra/scripts/pg-standby-init.sh` (variáveis no topo:
  `pg_basebackup -R -X stream -C -S <slot>`, TLS verify-full, password no `~/.pgpass` do volume, nunca no
  `primary_conninfo`), depois o mesmo `up -d --wait`. Papéis, selagem da caixa negra, event triggers e histórico
  Omnibus vêm na cópia física: nada se reaplica à mão.
- **Promoção (sem split-brain):**
  1. Vedação, obrigatória, no VPS do primário antigo: `PTM_PG_CONTAINER=<contentor> infra/scripts/pg-fence.sh`
     (tira o restart, pára o contentor e escreve `PTM_FENCED` com a data na raiz do PGDATA; com ele o compose sai
     com 64 e nem `docker compose up` nem `restart: unless-stopped` o reabrem). Cortar o túnel **não** é vedação:
     o primário antigo continuava a aceitar escritas das aplicações do seu VPS. Se o `pg-fence.sh` falhar a
     escrever o marcador, o contentor fica parado sem ele: `docker rm -f` do contentor e `docker volume rm` do volume
     antes de qualquer `compose up`. **VPS sem resposta:** antes de promover, destruí-lo no fornecedor, desanexar-lhe
     o disco ou apagar o PGDATA em modo rescue. Nunca basta desligá-lo (ao voltar, o docker reabre-o).
  2. No VPS do standby: `PTM_PG_OLD_PRIMARY_FENCED=yes PTM_PG_CONTAINER=<contentor> infra/scripts/pg-promote.sh`
     (recusa sem a confirmação; `pg_promote(true, 60)`, depois `ALTER SYSTEM RESET primary_conninfo` e
     `primary_slot_name` + reload; imprime uma linha JSON com hora, contentor, LSN e timeline para o registo).
  3. Apontar as aplicações para o novo primário. O antigo só volta como standby novo: `docker rm` do contentor
     antigo e `PTM_PG_WIPE_FENCED=yes infra/scripts/pg-standby-init.sh` com o volume dele (apaga o PGDATA vedado: as
     escritas divergentes do primário antigo perdem-se; recusa se houver qualquer contentor, em qualquer estado,
     associado ao volume). Um slot sem standby retém WAL
     (até ao teto de 8GB): apagá-lo (`SELECT pg_drop_replication_slot('<slot>')`).
- **Prova:** `infra/scripts/tests/pg-replication-test.sh` dá `OK: replica promote chain hba` (~15 s com a imagem em
  cache), com projetos compose descartáveis (`ptm-repl-test-*`) e passwords só no ambiente: compose recusa
  `10.0.0.0/8` e o 1.º arranque do primário sem passwords; `replication.sql` recusa password curta; `prod-hardening.sql` recusa LOGIN BYPASSRLS e membro
  herdado de `pg_execute_server_program` sem aplicar nada, depois passa; todas as migrations (TLS) e o
  `event-triggers.sql` com ele aplicado; linha do primário no standby; recusas do pg_hba (outro papel, sem TLS,
  ligação normal, fora do CIDR, aplicação sem TLS); `pg-promote.sh` recusa sem vedação; o primário vedado sai com
  64; promoção, promovido sem `primary_conninfo`, escrita, `audit_verify_chain` sem quebras, event triggers; o
  antigo primário volta como standby do promovido. Só o primário usa um override temporário (rede `data` não
  interna + porta em 127.0.0.1) para o `sqlx` do host.

## PgBouncer: pool à frente do primário, PAUSE/RESUME no cutover (épico 05/10)
`pgbouncer/pgbouncer.ini` (comum a dev e produção) + `compose/pgbouncer.yml` (produção) + serviço `pgbouncer` do
compose de dev (`--profile bouncer`). Imagem `ghcr.io/cloudnative-pg/pgbouncer:1.26.1` fixada por digest (1.26.1 corrige
CVE-2026-107348/49/50; Debian 13, utilizador `pgbouncer` uid 998).
- **Quem passa:** só a API (`ptmarket_app`) e o worker (`ptmarket_worker`), cada um com o SEU papel; a `[databases]`
  não fixa utilizador, por isso o servidor usa o mesmo papel e a caixa negra grava-o em `audit_events.db_user`.
  **Não passam:** migrator (migrations, `sqlx::test`, `ptmarket-admin`), replicação e backups: ligam direto à 5432.
  `postgres`, `ptmarket_migrator` e qualquer outro papel são recusados (não estão no `userlist.txt`).
- **Utilizadores:** `userlist.txt` gerado no arranque, no tmpfs `/run/pgbouncer` (0600), a partir de
  `PTM_APP_PASSWORD`/`PTM_WORKER_PASSWORD`; nunca no git. Cliente → PgBouncer em SCRAM-SHA-256; PgBouncer → Postgres
  com a mesma password (o pass-through só com o segredo SCRAM exigiria copiar `pg_authid` no deploy).
- **Modo transaction:** em modo session o PAUSE espera que os clientes desliguem (com pools persistentes, nunca).
  `max_prepared_statements = 200` (os prepared statements com nome do sqlx e do pgx funcionam no modo transaction desde
  a 1.21; medido: o worker por 6432 faz parses no cliente e repreparações no servidor).
  `track_extra_parameters = extra_float_digits,IntervalStyle` (o sqlx envia o 1.º no arranque; seguido, não ignorado).
- **Rede de segurança de sessão:** `server_reset_query_always = 1` com `server_reset_query = CLOSE ALL; SET SESSION
  AUTHORIZATION DEFAULT; RESET ALL; UNLISTEN *; SELECT pg_advisory_unlock_all(); DISCARD TEMP; DISCARD SEQUENCES`,
  depois de cada transação. É o `DISCARD ALL` sem `DEALLOCATE ALL`/`DISCARD PLANS`: medido em dev, o `DISCARD ALL`
  obrigava a repreparar no servidor cada statement a cada transação (3000 parses em 3000 tx; com este, 1). O
  `RESET ALL` sozinho não repõe o `SET ROLE` (medido), daí o `SET SESSION AUTHORIZATION DEFAULT`. Custo: ~0,04 ms por
  transação (3000 tx com statement nomeado: ~255 → ~355 ms em dev). Efeito lateral: um parâmetro de arranque que o
  Postgres não reporta (`extra_float_digits` do sqlx) volta ao valor do servidor depois da 1.ª transação; no PG ≥ 12
  qualquer valor > 0 dá o mesmo texto (o mais curto exato), por isso não muda nada. Não substitui a regra n.º 1.
  **Depois de uma migration que mude colunas ou tipos:** `RECONNECT` na consola, senão aparece
  `cached plan must not change result type` (statements partilhados entre clientes).
- **Regra n.º 1 (RLS, continua a valer):** em modo transaction a ligação ao servidor muda de cliente a cada COMMIT. Contexto só local à
  transação: `set_config(…, true)` / `SET LOCAL`. Proibido no código da app e do worker: `SET` sem `LOCAL`,
  `set_config(…, false)`, advisory locks de sessão, `LISTEN`, tabelas temporárias, cursores `WITH HOLD` e `PREPARE` em
  SQL. Inventário de 05/12: zero ocorrências em `backend-rust/src` e `workers-go` (o `SET ROLE` do `after_connect` em
  `backend-rust/tests/catalog_http.rs` é de teste e liga direto).
- **TLS:** PgBouncer → Postgres `verify-full` contra o `ca.crt` (o certificado do Postgres tem o IP do primário e o do
  standby no SAN), TLS 1.3. Cliente → PgBouncer: **TLS obrigatório** (`client_tls_sslmode = require`; API e worker com
  `sslmode=verify-full` e o `ca.crt`; o certificado do PgBouncer tem o `PTM_PGB_IP` no SAN). Porquê: a rede `data` é
  partilhada por vários contentores, o ASVS L2 pede TLS entre componentes e o Postgres já exige `hostssl`; tirar o TLS
  só no último salto deixava as passwords e os dados em claro dentro do VPS. Custo: um handshake por ligação nova
  (os pools são persistentes). Em dev não há TLS (como o Postgres de dev; só 127.0.0.1).
- **Consola de admin só local:** socket Unix no tmpfs, utilizador `pgbouncer` com o mesmo UID do processo
  (`docker exec`), sem password; `admin_users`/`stats_users` vazios, por isso nenhum login TCP entra na consola.
  `docker exec <c> psql -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c 'SHOW POOLS'`
- **Produção:** `docker compose --env-file <ficheiro> -f infra/compose/pgbouncer.yml up -d --wait` (variáveis no topo
  do ficheiro). Entra na rede `data` (externa, criada pelo compose do Postgres) com IP fixo; a 6432 nunca é publicada.
  `read_only`, `cap_drop: ALL`, `no-new-privileges`; o entrypoint recusa (64) passwords vazias, host inválido
  (ex.: com espaços, que injetariam opções na linha da base) e TLS em falta. API: `DATABASE_PRIMARY_URL` e worker:
  `WORKER_DATABASE_URL` = `postgres://<papel>@<PTM_PGB_IP>:6432/ptmarket?sslmode=verify-full&sslrootcert=<ca.crt>`.
- **Dev:** `docker compose -f infra/docker-compose.dev.yml --profile bouncer up -d --no-deps --wait pgbouncer`; parar:
  `... --profile bouncer rm -sf pgbouncer`. URLs: `postgres://ptmarket_app:dev_app@127.0.0.1:6432/ptmarket` e
  `postgres://ptmarket_worker:dev_worker@127.0.0.1:6432/ptmarket`.
- **Cutover (pausa até 30 s, aceite pelo owner 01/12):** o PAUSE retém os pedidos (não os recusa) até
  `query_wait_timeout = 60` s; uma transação parada mais de 60 s é cortada (`idle_transaction_timeout`).
  1. `PTM_PGB_CONTAINER=<c> infra/scripts/pgbouncer-pause.sh` — arranca dentro do contentor (`docker exec -d`) um
     watchdog que faz RESUME sozinho ao fim de `PTM_PGB_PAUSE_MAX` (45 s, máximo 120; sobrevive à morte do script e
     da sessão SSH; deixa `"event":"pgbouncer_pause_watchdog_resume"` nos logs do contentor). Depois espera as
     transações em curso e fecha as ligações ao primário; se não terminar em `PTM_PGB_PAUSE_TIMEOUT` (30 s) ou receber
     INT/TERM/HUP, faz RESUME e aborta. O cutover tem de acabar dentro do prazo do watchdog: se ele disparar a meio, a
     pausa acaba contra o primário antigo (vedado): erros para os clientes, nunca escritas no antigo.
  2. Confirmar que o standby apanhou o primário (`pg_last_wal_replay_lsn()` ≥ `pg_current_wal_lsn()` do primário).
  3. `pg-fence.sh` no primário antigo, `pg-promote.sh` no standby (secção anterior).
  4. `PTM_PGB_CONTAINER=<c> PTM_PGB_PRIMARY_HOST=<IP do novo> infra/scripts/pgbouncer-resume.sh` — troca o host no
     `runtime.ini` (tmpfs), RELOAD, confirma em `SHOW DATABASES` e só então RESUME. Linha JSON para o registo.
  5. Atualizar `PTM_PGB_PRIMARY_HOST` no ficheiro de ambiente do VPS (um restart volta a ler a variável; com o valor
     antigo cai no primário vedado e falha fechado, sem split-brain).
  Códigos dos dois scripts: 0 ok; 1 falhou (o pause já fez RESUME; o resume deixa a pausa ao watchdog); **4 = "RESUME
  NÃO confirmado"** (depois do RESUME o `SHOW DATABASES` ainda diz `paused`). **Recuperação manual:**
  `docker exec <c> psql -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -c 'RESUME ptmarket'` e confirmar
  `paused = 0` em `... -c 'SHOW DATABASES'`; se a consola não responder, `docker restart <c>` (arranca sem pausa, com
  o `PTM_PGB_PRIMARY_HOST` do ficheiro de ambiente).
  **Dívida (cartões 14/16):** com os nós em VPS diferentes, a rota do PgBouncer até à rede `data` do novo primário
  (o pg_hba só aceita `PTM_PG_DATA_SUBNET`) e a réplica de leitura da API (`DATABASE_REPLICA_URL`, hoje fora do PgBouncer).
- **Prova:** `infra/scripts/tests/pgbouncer-test.sh` dá `OK: isolamento db_user pause troca login` (~40 s com as
  imagens em cache), com os composes de produção e tudo descartável (`ptm-pgb-test-*`): controlo (um `SET` de sessão
  passa ao cliente seguinte e `RECONNECT` limpa-o: o teste vê a fuga); 200 ciclos A/B na mesma ligação de servidor
  (A vê as suas linhas, B a seguir lê o GUC vazio e 0 linhas); eventos com `db_user` = `ptmarket_app` e
  `ptmarket_worker`, ligações ao Postgres com TLS; PAUSE 5 s + RESUME com escritas em ciclo (ligação nova por escrita
  e ligação persistente): 0 erros, pedidos retidos ≥ 4 s, nenhuma linha perdida; troca do primário (PAUSE, vedação,
  promoção, RESUME com host novo): as escritas seguem para o novo, 0 erros; recusas de `postgres`, migrator, cliente
  sem TLS e login TCP na consola. Também: o estado de sessão de A (SET sem LOCAL, `SET ROLE`, `statement_timeout`,
  advisory lock, LISTEN) já não passa ao cliente seguinte e um statement nomeado sobrevive ao reset sem repreparar;
  um PAUSE sem RESUME volta sozinho com `PTM_PGB_PAUSE_MAX=3`; o resume.sh cancela o watchdog; passwords fora do
  ambiente do processo; `pids_limit`/`mem_limit`.

## Backups da BD: dump + WAL contínuo para a Storage Box (épico 05/11)
Não substitui o WORM da caixa negra (B2, cartão 02/09). Destino: Hetzner Storage Box (UE), só SFTP (porta 23), numa
subconta limitada à pasta dos backups. Scripts em `backup/`: `wal-archive.sh`, `backup-base.sh` e `backup-dump.sh`
DENTRO do contentor do Postgres como `postgres` (superuser pelo socket: a RLS é FORCE e nenhum papel BYPASSRLS entra
pela rede), que **não tem rede de saída** e só escreve na fila local; `ship.sh` e `prune.sh` no contentor
**backup-shipper** (o único na rede `storagebox`); `restore.sh` no host de restauro.
- **Desenho (auditoria de 05/12, Altos 1 e 2):** Postgres → cifra (chave pública do owner) → **assina** (chave do VPS)
  → fila local (volume `<projeto>_backup-spool`, fora do PGDATA) → backup-shipper → sftp. O restauro verifica todas as
  assinaturas contra o `allowed_signers` do owner ANTES de decifrar e recupera com configuração mínima.
- **Chaves (três, separadas):** (1) cifra: OpenPGP do owner, no VPS só a pública (`postgres/recipient.asc`); a privada
  offline no cofre. (2) assinatura: SSH ed25519 só deste uso, gerada no VPS
  (`ssh-keygen -t ed25519 -N '' -C ptm-backup-sign -f postgres/signing_key`, 0600, dono uid 999), montada SÓ no
  contentor do Postgres; nunca sai do VPS. (3) SSH da Storage Box (`shipper/ssh_key`, 0600, dono uid 10001), montada SÓ
  no shipper. O shipper não tem (1) nem (2); o Postgres não tem (3).
- **Assinatura:** cada ficheiro enviado (segmentos WAL, ficheiros e sentinelas do WAL-G, dumps) leva `<nome>.sig` =
  declaração de 6 linhas (`ptmarket-backup-v1`, `stream <BACKUP_SFTP_PATH>`, `path <caminho lógico>`, `size`,
  `sha256` do cifrado, `source-sha256` do segmento em claro) + `ssh-keygen -Y sign` (namespace `ptmarket-backup`,
  principal `ptm-backup`). Um ficheiro verdadeiro com outro nome, de outro stream, alterado ou um backup antigo reposto
  com nome mais recente falha. Quem controla a Storage Box pode apagar (snapshots protegem), não forjar.
- **`allowed_signers`** (linha `ptm-backup namespaces="ptmarket-backup" ssh-ed25519 AAAA…`): a cópia que conta é a do
  **owner, no cofre, junto da chave privada de cifra** (é pública: guardar também a impressão digital,
  `ssh-keygen -lf signing_key.pub`, conferida no dia da criação). Cópias de trabalho em `postgres/allowed_signers`
  (auto-verificação de cada assinatura) e `shipper/allowed_signers` (o shipper só envia o que verifica). O
  `restore.sh` exige `--allowed-signers <cópia do owner>`; nunca usar uma vinda da Storage Box.
- **Rotação da chave de assinatura:** gerar a nova no VPS; ACRESCENTAR a linha nova ao `allowed_signers` (cofre + as 2
  cópias), trocar `postgres/signing_key`, fazer logo `backup-base.sh` + `backup-dump.sh`. A linha antiga fica até
  expirarem todos os backups assinados por ela (12 meses; sem `valid-before`, que tornaria esses backups
  inverificáveis). Chave antiga comprometida: retirar já a linha dela, novo base + dump com a nova (o que só ela
  assinou deixa de ser restaurável, de propósito).
- **Ferramenta:** WAL-G v3.0.10 (estável, 17/11/2026; testado com PG 14–18), binário oficial com sha256 fixado no
  `postgres/Dockerfile` (amd64 e arm64). O armazenamento SSH do WAL-G ignora a chave do host (`InsecureIgnoreHostKey`,
  sem opção), por isso o WAL-G escreve só numa fila local (`WALG_FILE_PREFIX`) e o envio é do OpenSSH (`sftp -b`,
  `StrictHostKeyChecking=yes`, `UserKnownHostsFile` fixo, `BatchMode=yes`, `IdentitiesOnly`, `-F /dev/null`).
- **Cifra:** uma só chave OpenPGP do owner (cv25519). No VPS só a PÚBLICA (`recipient.asc`; os scripts recusam-na
  se tiver a privada ou se a impressão digital não for `BACKUP_RECIPIENT`). WAL-G (`WALG_PGP_KEY_PATH`) e gpg
  (`--recipient-file`) cifram para ela. A privada fica offline, no cofre do owner. Os metadados JSON do WAL-G
  (sentinelas, `metadata.json`: LSN, tamanhos, nomes de ficheiros do PGDATA) ficam em claro; dados nunca.
- **Configuração no VPS** (`/etc/ptmarket/backup/`, nunca no git; nomes em `env/backup.env.example`), duas subpastas,
  cada uma montada só no seu contentor: `postgres/` (`backup.env`, `recipient.asc`, `signing_key`, `allowed_signers`)
  e `shipper/` (`backup.env`, `ssh_key`, `known_hosts` com a linha `[<host>]:23 ssh-ed25519 …` conferida com as
  impressões digitais publicadas pela Hetzner — nunca aceitar às cegas —, `allowed_signers`). O `backup.env` é lido
  linha a linha, nunca executado; `BACKUP_SFTP_PATH` igual nos dois (entra na assinatura).
- **Compose (`compose/postgres.yml`):** o Postgres monta `../backup:/opt/ptm-backup:ro`,
  `${PTM_BACKUP_CONFIG_DIR}/postgres:/etc/ptmarket/backup:ro` e a fila; está só em `data` (interna) e `replication`.
  O `backup-shipper` (imagem `backup/shipper/Dockerfile`: Debian slim + openssh-client, nada do Postgres; uid 10001 +
  grupo 999 para a fila, `cap_drop: ALL`, `no-new-privileges`, rootfs só de leitura, `/tmp` tmpfs) monta
  `${PTM_BACKUP_CONFIG_DIR}/shipper` e a fila e é o ÚNICO na rede `storagebox` (`ptmarket-db_storagebox`). **Cartão
  16:** o firewall de saída (`DOCKER-USER`) limita essa rede ao IP da Storage Box, porta 23 (defesa em profundidade
  para o shipper). Nos testes, o `backup-restore-test.sh` publica a 5432 num encaminhador descartável (rede de teste +
  `data`, que continua interna); o `pg-replication-test.sh` constrói também a imagem do shipper. Em produção não há
  porta publicada. Em produção sobe com o `infra/docker-compose.prod.yml` (épico 05/14); a guarda do entrypoint do
  Postgres recusa uma rede `replication` com saída mesmo sem o wrapper. **Sozinho, subir só com o wrapper**
  `infra/scripts/pg-up.sh <ficheiro-de-ambiente> [-p projeto]`: corre
  `infra/scripts/check-pg-networks.sh` com o `PTM_PG_REPLICATION_NETWORK` do ficheiro (falha se a rede externa
  `replication` não for `--internal`; senão o Postgres voltava a ter saída) e só depois `docker compose ... up -d --wait`.
- **Fila local** (`/var/lib/ptm-backup-spool`, volume próprio), criada pelo entrypoint do Postgres: raiz e `wal/` 0750
  (o shipper, grupo 999, não cria nada lá), `.staging/` 0700 (o que ainda não está assinado), `wal/basebackups_005`,
  `wal/wal_005`, `dump/` e as pastas de cada base 0770 (sem sticky: o shipper tem de apagar as sentinelas),
  ficheiros 0640, `.ship.lock` 0660. Nas pastas
  0770 o shipper apaga o que enviou mas pode criar ficheiros/ligações: o lado do Postgres recusa ligações simbólicas
  em cada componente do caminho e só aceita "já publicado" para um ficheiro normal com `.sig` válida. Publicação: assinatura → fsync →
  `ln` (nunca substitui) da `.sig` e depois dos dados → fsync da pasta. **Limite** `BACKUP_SPOOL_MAX_MB` (omissão
  20480): o shipper avisa a 80 % (`"status":"warning","step":"spool_high"`) e dá erro a 100 %; o Postgres recusa
  escrever acima dele (`"step":"spool_full"`; o WAL fica em `pg_wal`).
- **Contínuo (PITR):** `archive_command = '/opt/ptm-backup/wal-archive.sh "%p" "%f"'`: `wal-g wal-push` para
  `.staging/` + assinatura + publicação na fila; exit 0 quando o segmento está completo e com fsync na fila (com a
  Storage Box em baixo o archive continua a dar 0 e a fila cresce). Num standby não corre.
- **Envio (`ship.sh`, ciclo do shipper):** cada envio usa `<nome>.part-<aleatório>`; o que não ficar confirmado
  por `ls -ln` com o nome normal (ex.: uma pasta plantada nesse nome) sobe como cópia de conflito; a comparação com um
  remoto existente é feita um ficheiro de cada vez. Ciclo: a cada `BACKUP_SHIP_INTERVAL` s (omissão 15; em erro espera a dobrar até
  `BACKUP_SHIP_MAX_BACKOFF`, omissão 300): verifica a assinatura de cada ficheiro da fila; envia a `.sig` e depois os
  dados com `put` para `.part` + `rename -l` (rename SFTP clássico, que falha se o destino existir; confirmado com o
  OpenSSH, **conferir na Storage Box real na 1.ª instalação**) e confirma o tamanho com `ls -ln`; só então apaga da
  fila. Um nome que já exista na Storage Box **nunca é substituído**: igual (byte a byte, ou o mesmo segmento em claro
  com assinatura válida) conta como enviado; diferente sobe como `<nome>.conflict-<sha8>` (+ `.sig`, válida para o
  nome normal), sai da fila e dá uma linha `"step":"conflict","level":"critical"` — um nome plantado na Storage Box
  nunca bloqueia a fila. Para comparar só descarrega (para o tmpfs) o remoto com o tamanho do local (≤ 48 MB). Sentinelas de um base
  por último. `docker exec <shipper> /opt/ptm-backup/ship.sh --once` para um envio manual.
- **Base semanal:** `docker exec -u postgres <c> /opt/ptm-backup/backup-base.sh` (só no primário; assina e publica na
  fila, o sentinela por último; espera até 6 h pelo arquivo do último WAL). Precisa de espaço na fila ≈ tamanho
  comprimido da BD (`BACKUP_SPOOL_MAX_MB` tem de o permitir).
- **Dump diário:** `docker exec -u postgres <c> /opt/ptm-backup/backup-dump.sh`: `pg_dump -Fc ptmarket` e
  `pg_dumpall --globals-only --no-role-passwords`, cifrados em fluxo e assinados;
  `dump/ptmarket-<AAAAMMDDTHHMMSSZ>.{dump,globals.sql}.gpg` (+ `.sig`). O shipper envia-os.
- **Retenção:** `docker exec <shipper> /opt/ptm-backup/prune.sh` (diário, depois do dump): dumps de 30 dias +
  o 1.º de cada mês nos 12 meses mais recentes; PITR 14 dias (bases dos últimos 14 dias + a âncora, o mais recente
  antes do corte, e o WAL desde o início dela; `.history` sempre; só sentinelas com assinatura válida contam). Cada
  ficheiro apagado leva a sua `.sig`; um dump com data ilegível fica (aviso); uma falha a apagar não aborta o lote
  (exit 1 no fim). Só apaga
  dentro de `BACKUP_SFTP_PATH` e só nomes com o formato exato; `BACKUP_PRUNE_DRY_RUN=1` só lista. RGPD: um dado
  apagado sai dos backups quando estes expiram (máx. 12 meses).
- **Temporizadores no VPS (épico 05/14, `infra/host/systemd/ptm-backup-{dump,base,prune}.timer`):** base semanal,
  dump diário (contentor do Postgres), prune diário (shipper); falha → `ptm-alert@` (Telegram/Discord). Falha =
  exit ≠ 0 + uma linha JSON (`{"ts","event":"backup_*","status":"error","step","detail"}`; do archive vai para o log
  do Postgres, do envio para `docker logs <shipper>`). **Alertas para o cartão 14:** qualquer `"status":"error"`
  (incl. `step` `conflict`, `verify`, `spool_full`) e `"status":"warning"` (`spool_high`); `pg_stat_archiver.failed_count`
  a subir ou `last_archived_wal` parado; ficheiros a envelhecer na fila; shipper `unhealthy` (ciclo parado >10 min);
  **disco cheio** — fila acima do limite = o Postgres deixa de arquivar e o WAL acumula em `pg_wal` (volume do PGDATA;
  fora do âmbito destes Altos, MÉDIO 4). `archive_timeout=60` (RPO ≤ 1 min, desde que o shipper esteja a enviar).
- **Checklist do owner na conta Hetzner:** subconta só SFTP, limitada à pasta, sem acesso externo além do VPS;
  **snapshots automáticos** ligados (proteção contra um VPS comprometido que apague tudo: a subconta não toca nos
  snapshots); alerta de faturação; na 1.ª instalação confirmar que `rename -l` recusa um destino existente.
- **Restauro (host de restauro, só docker + bash):**
  `infra/backup/restore.sh dump --key <privada.asc> --allowed-signers <allowed_signers do cofre> --volume <volume-vazio> [--name ptmarket-…]`
  ou `infra/backup/restore.sh pitr --key … --allowed-signers … --volume <volume-vazio> --target-time '2026-12-05 10:00:00+00'`
  (o alvo é obrigatório: para "o mais recente" dar uma hora um pouco anterior ao último commit conhecido, por
  exemplo a do último segmento na Storage Box; uma hora no futuro falha porque o alvo nunca é atingido)
  (`--config-dir` = uma pasta como `shipper/`, `--image`, `--shipper-image`, `--network`, `--timeout`; passphrase em
  `BACKUP_KEY_PASSPHRASE` ou pedida no terminal, nunca em `-e`). Fluxo: (1) contentor do shipper, com rede e sem a
  chave, descarrega cifrados + `.sig` e **verifica todas as assinaturas** (falha fechado; um dump/base mais recente
  forjado é recusado, nunca recua sozinho para um anterior: escolher `--name`/`--target-time`; um `<nome>.conflict-*`
  válido substitui um nome normal sem assinatura válida). **Anti-recuo:** sem `--name`, um dump com mais de
  `BACKUP_RESTORE_MAX_DUMP_AGE_H` (omissão 26) horas, ou um base com mais de `BACKUP_RESTORE_MAX_BASE_AGE_H` (omissão
  192 = 8 dias) horas antes do alvo, é recusado sem `--allow-old` (os mais recentes podem ter sido apagados); o nome e
  a idade escolhidos saem sempre (`"phase":"choose"`), e no PITR a timeline final (`"timeline"`; se não ficar acima
  da mais alta vista — um `.history` apagado — o restauro falha com `"step":"timeline"`, só aceite com `--allow-old`).
  Uma entrada que não é um ficheiro normal (pasta plantada num nome) é ignorada com aviso (`"step":"not_a_file"`) no
  restauro, no prune e no shipper (que a trata como nome ocupado → cópia de conflito; uma falha de envio sem nada
  no nome fica na fila e repete). Um ficheiro extra sem assinatura válida (lixo, cópia de conflito inválida, base forjado) sai da descarga com aviso
  (`"step":"ignored"`); se for preciso ao restauro (ficheiro do base escolhido) o restauro falha; um segmento rejeitado conta como inexistente (se for preciso antes do alvo, o Postgres falha); (2) contentor do
  Postgres sem rede recebe a chave e a passphrase **pelo stdin num tmpfs só do root**, volta a verificar tudo e só
  então decifra (gpg/wal-g como root; o servidor Postgres nunca tem a chave no ambiente nem a consegue ler; as
  respostas do ajudante são feitas numa pasta 0700 do root e movidas para uma pasta 0755 do root, sem chown nem
  escrita em caminhos do postgres; sem prefetch do wal-g, `WALG_DOWNLOAD_CONCURRENCY=1`). PITR: o
  `postgresql.auto.conf` do backup (e `standby.signal`/`recovery.signal`) vai para `ptm-restore/` na raiz do volume
  (fora do PGDATA, 0700 root) e fica um vazio; a recuperação usa uma config mínima própria (ssl off, sem
  `ssl_passphrase_command`/`recovery_end_command`, `archive_mode=off`, só `pgaudit`, hba/ident próprios) e um
  `restore_command` que verifica cada segmento (assinatura inválida = exit 126, a recuperação aborta). Depois: rever
  `ptm-restore/postgresql.auto.conf.from-backup` e repor à mão só o necessário; subir o compose de produção com
  `PTM_PG_VOLUME=<volume>`; num restauro de dump definir as passwords dos papéis (o dump não as leva) e correr o
  `bootstrap/replication.sql`; fazer logo um `backup-base.sh` e usar um `BACKUP_SFTP_PATH` novo (nunca misturar
  timelines de antes e depois do restauro); reaplicar os pedidos de apagamento RGPD posteriores ao ponto de restauro
  (runbook do cartão 17).
- **Prova:** `infra/scripts/tests/backup-restore-test.sh` dá
  `OK: dump pitr cifrado prune erro rede conflito assinatura renomeado autoconf ajudante recuo plantado ligacao redeext sentinela timeline pasta transitorio`
  (~3–4 min com as imagens em cache):
  Storage Box simulada (OpenSSH em chroot, só SFTP, só chave) e chaves geradas na hora numa pasta temporária
  (`TMPDIR`), tudo `ptm-bkp-test-*` e removido no fim. Prova: Postgres sem rota de saída nem acesso ao sftp/Internet,
  só o shipper chega; chave SSH errada e host desconhecido (exit 1, JSON, sem segredos); o shipper não substitui um
  remoto diferente e conta um igual como enviado; dump → restauro → contagens iguais, cadeia sem quebras; dump forjado
  (assinado por outra chave) e base forjado recusados; segmento verdadeiro renomeado recusado (restauro e
  `restore_command` 126); `postgresql.auto.conf` malicioso no base não executado; base + 3 escritas com a 2.ª durante
  uma queda da Storage Box (archive dá 0, fila só cifrada, shipper repete; WAL contíguo e assinado) → PITR para antes
  da 3.ª → só 2; nada no destino legível sem a privada; prune com datas simuladas (âncora de 14 dias, 30 + 12, nada
  fora da pasta, recusa `/` e `..`).

## Imagens Docker (épico 05, cartão 13)
Quatro imagens `ptmarket/{api,worker,web,migrate}:<tag>`, sempre `linux/amd64`, contexto = raiz do repo, sem push (o push é do cartão 15).
- Construir: `infra/scripts/build-images.sh <tag>` (ex. `local`; `IMAGES="api web"` para um subconjunto; `IMAGE_SOURCE=<url>` só no CI).
  Labels OCI: `version` = tag, `revision` = `git rev-parse HEAD`, `created` = UTC; `source` só se o CI o passar.
- Testar: `infra/scripts/tests/images-test.sh <tag>` → `OK: api worker web migrate` (não root, API sem variáveis falha com
  `erro de arranque`, sem `.env`/chaves/credenciais nas camadas nem no histórico, web sem `src/`/`e2e/`, tamanhos).
- `api` (distroless `cc`, `nonroot`): `ptmarket-api` (entrypoint), `ptmarket-admin`, `healthcheck` em `/usr/local/bin`; `HEALTHCHECK` exec
  `healthcheck` (GET `/health/live`). Sem a feature `test-support`; sem o binário `openapi`.
- `worker` (distroless `static`, `nonroot`): `worker` (entrypoint), `verify-audit`, `drain-check`; Go estático.
- `web` (distroless `nodejs24`, `nonroot`): só o `output: standalone` + `.next/static` (+ `public/` se existir); `node server.js`,
  `HOSTNAME=0.0.0.0`, `PORT=3000`. `INTERNAL_PROXY_TOKEN`, `API_INTERNAL_URL`, `CDN_PUBLIC_URL` só em runtime.
- `migrate` (debian slim, utilizador `migrate` uid 10001, sem apt): `sqlx` 0.9.1, `/app/migrations`, `/app/bootstrap/*.sql`,
  `/app/check-migration-compat.sh`. Entrypoint `sqlx`; por omissão `migrate run --source /app/migrations` (precisa de `DATABASE_URL` em runtime,
  papel migrator). Não leva `psql`: o bootstrap (superuser) aplica-se de fora.
- Mac arm64 sem Rosetta: o Rust e o sqlx-cli fazem cross-compile no builder nativo (gcc cruzado; rustc sob qemu rebenta com SIGSEGV); o Go
  também. O Next também faz o build no builder nativo (sob qemu rebenta); o único addon nativo traçado (sharp) é trocado pelo da
  plataforma alvo com `npm ci --os/--cpu/--libc` e qualquer outro addon nativo falha o build. Sem tolerância a SIGSEGV.
  Num builder amd64 nativo nada disto se aplica. Bases fixadas por tag + `@sha256:`; ao subir uma, atualizar tag e digest juntos.

## Compose de produção (épico 05, cartão 14)
`docker-compose.prod.yml`: edge (Caddy), web, api, worker, pgbouncer, postgres, backup-shipper, redis e migrate
(profile `tools`). Um VPS Debian vazio com Docker e este repo em `/opt/ptmarket` serve a plataforma; o mesmo ficheiro
serve o staging (só mudam os ficheiros de `/etc/ptmarket` e `PTM_APP_ENV=staging`).
- **PRÉ-REQUISITO DO DEPLOY — firewall do host (cartão 16, `firewall.sh`, cadeia `DOCKER-USER`):** o Docker publica a
  443 em todas as interfaces e passa à frente do ufw, e a rede `egress` não restringe destinos. Antes de expor o VPS:
  443 só dos CIDRs da Cloudflare (comentário `ptm-fw:origin`); `egress` só para os destinos conhecidos (Turnstile,
  HIBP, R2, B2, Telegram, Discord) e nunca RFC1918, `169.254.0.0/16` (metadata) nem o gateway do host
  (`ptm-fw:egress`); `storagebox` só para a Storage Box, porta 23 (`ptm-fw:storagebox`). O `ptm-host-check` avisa
  (CRÍTICO, a cada hora) enquanto faltar alguma destas regras marcadas ou a cadeia não for legível. Sem isto o deploy
  não se faz.
- **Ficheiros do VPS** (nunca no git; nomes e comentários em `env/*.env.example`): `release.env` (imagens por digest,
  `PTM_APP_ENV`, rede `edge`) e `postgres.env` (redes, IPs, TLS, volume, passwords do PgBouncer, URL do migrate) são
  `--env-file` (interpolação); `api.env`, `worker.env`, `web.env`, `edge.env` são `env_file` de cada serviço
  (`PTM_ENV_DIR`, omissão `/etc/ptmarket`); `secrets/postgres/{postgres,migrator,app,worker}_password` (Docker secrets
  do 1.º arranque, `compose/postgres.secrets.yml`); `redis.conf` (modelo `compose/redis.conf.example`, dono `999:1000`,
  0400); TLS do Postgres e do PgBouncer (`ca.crt` 0644: vai sozinho para api, worker e migrate); `certs/` do edge
  (cartão 16, legível pelo uid 65532). Tudo root 0600 salvo onde o dono tem de ser o uid do contentor.
- **Repo no VPS:** `/opt/ptmarket` com dono root e sem escrita para mais ninguém (`chown -R root:root /opt/ptmarket &&
  chmod -R go-w /opt/ptmarket`): as unidades `ptm-*` correm como root os scripts de `/opt/ptmarket/infra/host` e o
  compose monta `infra/` nos contentores; quem escrever lá ganha root.
- **Comandos:** `C="docker compose --env-file /etc/ptmarket/release.env --env-file /etc/ptmarket/postgres.env -f infra/docker-compose.prod.yml"`.
  1.º arranque: firewall (acima) → `docker network create --internal … ptmarket-replication` (secção WireGuard) →
  `$C pull` → `$C up -d --wait postgres` (init com as passwords dos secrets) → `bootstrap/prod-hardening.sql`
  (superuser, como na secção do Postgres) → `$C --profile tools run --rm migrate` → `bootstrap/event-triggers.sql`
  (+ `replication.sql`) → `$C up -d --wait`. Deploy normal: `$C pull && $C up -d --wait` (migrations antes, regra
  expand/contract do cartão 01; o encadeamento é do cartão 15).
- **Imagens:** `${PTM_REGISTRY}/ptmarket-<svc>@${<SVC>_DIGEST}` para api, worker, web, migrate; `PTM_PG_IMAGE` e
  `PTM_BACKUP_SHIPPER_IMAGE` por digest, obrigatórias (`compose/prod-required.env` faz o `config` falhar sem elas: senão
  o compose do Postgres usava as omissões locais e um `pull` ia ao Docker Hub). Terceiros só caddy, redis e o
  PgBouncer da CloudNativePG, fixados por tag + digest (o lint recusa outros). O Redis de produção é o 8.10.4 (o de dev
  continua 8.0, sem digest).
- **Composição:** `include` do `compose/postgres.yml` + `compose/postgres.secrets.yml` (lista = override); o PgBouncer
  entra por `extends` do `compose/pgbouncer.yml` (com `include` a rede `data`, externa lá, fundia-se como externa e não
  era criada; e assim ganha `depends_on: postgres`). O projeto chama-se `ptmarket`: contentores `ptmarket-<svc>-1`,
  volumes `ptmarket-pgdata` (`PTM_PG_VOLUME`), `ptmarket_backup-spool`, `ptmarket_redisdata`, rede `ptmarket_storagebox`
  (o `ptmarket-db_*` do `pg-up.sh` só vale para o compose do Postgres sozinho; cartão 16: firewall nesta).
- **Redes:** `public` (bridge, só o edge, onde o Docker publica a 443); `edge` 172.31.250.0/24 **interna** (edge, web,
  api; `PTM_EDGE_SUBNET`); `data` interna (do compose do Postgres); `egress` (api, worker); `replication` externa e
  `--internal`; `storagebox` (só o shipper). O web não tem saída nenhuma; o Postgres e o Redis só redes internas. Só o
  edge tem `ports` (443).
- **IP real do cliente:** o edge tem IP fixo na rede `edge` (`PTM_EDGE_IP`, omissão 172.31.250.10, fora do
  `PTM_EDGE_IP_RANGE` dos dinâmicos, 172.31.250.128/25), o web também (`PTM_WEB_IP`, omissão 172.31.250.11) e a
  `TRUSTED_PROXY_CIDRS` da API é só `<PTM_EDGE_IP>/32,<PTM_WEB_IP>/32`, posta pelo compose (as mesmas variáveis: não
  podem divergir; IP inválido ou fora da rede = o Docker recusa o contentor; o lint confirma). Nenhum outro contentor
  da rede `edge` (nem um dinâmico) pode mandar `CF-Connecting-IP`. O web é de confiança porque o Next reenvia o IP real
  nos pedidos SSR (cartão 03): sem isso todos os pedidos SSR contariam como um só IP nos travões (a pesquisa, 60/min por
  IP, ficaria partilhada pelo site inteiro). Risco aceite: um web comprometido forja o IP, mas já teria o
  `INTERNAL_PROXY_TOKEN` (poder maior).
- **Endurecimento (todos):** `read_only` + tmpfs onde escrevem (`/tmp`; web `/app/.next/cache`; edge `/data` e `/config`;
  Postgres `/run/ptm-pg`, `/var/run/postgresql`), `cap_drop: ALL` (só o Postgres tem `cap_add`, as 5 do entrypoint
  oficial; o edge abre a 443 como uid 65532 sem capacidades porque o Docker põe `ip_unprivileged_port_start=0` em cada
  contentor), `no-new-privileges`, utilizador não root (Postgres: root só no entrypoint, depois `postgres`),
  `pids_limit`, `mem_limit` (api 1g para o WebP; web 512m; worker 256m; redis 512m com `maxmemory` 256mb; Postgres
  2g), logs `json-file` 10 MB × 5, `restart: unless-stopped`, healthchecks e `depends_on: service_healthy` (edge → web,
  api; web → api; api → postgres, pgbouncer, redis; worker → pgbouncer, redis; pgbouncer, migrate → postgres).
- **Healthchecks:** api = binário `healthcheck`; web = `node` com `fetch` de um estático inexistente (resposta < 500,
  sem chamar a API); edge = escuta TCP na 443 (com mTLS um HTTPS sem certificado de cliente falha de propósito); redis
  = `PING` pelo utilizador `ptm-health` (só PING, sem password) E um cliente sem autenticação tem de levar `NOAUTH`
  (sem o `user default` com password no `redis.conf`, o Redis nunca fica saudável); worker = `drain-check --ping`
  (Redis + BD com as credenciais do worker).
- **API:** `APP_ENV=${PTM_APP_ENV:-production}`, `BIND_ADDR=0.0.0.0:8080` (a imagem escuta em 127.0.0.1),
  `SHUTDOWN_GRACE_SECS=25` com `stop_grace_period: 30s`, `STORAGE_DRIVER=s3`, `CDN_PUBLIC_URL` = SÓ a origem
  (`https://cdn.ptmarket.pt`, igual no web: com caminho a CSP do web falha fechado). Worker: `stop_grace_period: 60s`.
- **Clientes Postgres com TLS verificado:** `DATABASE_PRIMARY_URL`/`WORKER_DATABASE_URL` =
  `postgres://<papel>:<pw>@<PTM_PGB_IP>:6432/ptmarket?sslmode=verify-full&sslrootcert=/etc/ptmarket/pg-ca.crt` e o do
  migrate direto ao `PTM_PG_DATA_IP:5432`. Medido (06/12): sqlx (API e sqlx-cli) e pgx (worker) aceitam `sslrootcert`
  no URL e verificam o IP no SAN (TLS 1.3 no `SHOW CLIENTS`); um nome fora do SAN é recusado (sqlx: `certificate not
  valid for name`; pgx: `BD inacessível`). Passwords em hex (`openssl rand -hex 32`): entram nos URLs sem escapes.
- **Passwords do init:** `init/01-roles.sh` lê `<NOME>_FILE` ou `<NOME>` (as duas = recusado; vazia ou com mudança de
  linha = recusado) e passa-as ao psql pelo ambiente + `\getenv` (antes iam no argv, visível no `ps` do host). No
  compose de produção são Docker secrets (ficheiros root 0600); o entrypoint, como root, copia-os para o tmpfs (postgres
  0400) só no 1.º arranque e o `01-roles.sh` apaga as cópias; o ambiente do contentor fica só com os caminhos. Dev e
  testes continuam pelo ambiente. **Logs:** o `CREATE ROLE … PASSWORD` chega ao servidor em claro; a sessão do
  `01-roles.sh` (e o `replication.sql`, à volta do CREATE/ALTER ROLE) desliga antes `pgaudit.log`, `log_statement`,
  `log_min_duration_statement` e põe `log_min_error_statement = panic`, por isso nada fica em `$PGDATA/log` nem no
  `docker logs` (provado: 0 ocorrências das passwords). Quem definir passwords à mão (ex.: depois de um restauro de
  dump) faz o mesmo na sessão, como superuser: `SET pgaudit.log = 'none'; SET log_statement = 'none';
  SET log_min_error_statement = panic;` antes do `ALTER ROLE … PASSWORD`.
- **Redis:** `appendonly yes`, `appendfsync everysec`, `maxmemory-policy noeviction` e `maxmemory` na linha de comando
  (ganham ao `redis.conf`). Arranca sem o entrypoint da imagem (no Redis 8 juntava os módulos search/json/bloom/
  timeseries). ACL no `redis.conf`: sem `requirepass`; a aplicação é o utilizador `default` (o Asynq ignora o
  utilizador do URL) com password (só o sha256 no ficheiro), `-@dangerous` (FLUSHALL, KEYS, CONFIG, SHUTDOWN,
  REPLICAOF, MIGRATE, INFO, CLIENT KILL, ACL, MODULE, …) e `-@scripting` exceto EVAL/EVALSHA (+ SCRIPT LOAD/EXISTS):
  sem FUNCTION LOAD. Provado no stack: API, worker (Asynq com Lua), `drain-check` e o PING do healthcheck com o
  `ACL LOG` vazio. `REDIS_URL` = `redis://:<password>@redis:6379/0`. Sem Redis a API dá 503 (falha fechado).
  Descartável numa migração planeada só depois do `drain-check` = 0 (cartão 12).
- **Edge:** `EDGE_ENV=prod` → `caddy/sites/prod.caddy` (cartão 16: Origin Certificate em `PTM_EDGE_CERT_DIR` + mTLS;
  até lá o edge de produção não arranca). Sem volume de dados (`/data` em tmpfs): o certificado é um ficheiro, sem ACME.
- **Logs do Postgres (prova do pgaudit; não vão para o WORM):** `prod.conf` abre um ficheiro novo por hora ou a cada
  64 MB, com a hora ao segundo no nome (nunca reabre um antigo). O `ptm-host-check.timer` (5 min):
  - a partir de `PTM_PG_LOG_ALERT_MB` (1024) no total: aviso CRÍTICO e **não apaga nada** (uma inundação de ligações
    não empurra provas para fora);
  - por idade: só apaga os de mais de `PTM_PG_LOG_MIN_DAYS` (30) dias;
  - por espaço: só quando o volume do PGDATA fica com menos de `PTM_PG_LOG_DISK_MIN_FREE_PCT` (10 %) livre, apaga os
    mais antigos até voltar ao limiar, com aviso CRÍTICO antes e depois (para o Postgres não parar por disco cheio);
  - nunca o ficheiro em escrita (nem o irmão `.log` da mesma hora).
  Consumo normal estimado ~20–50 MB/dia (ligações + DDL/papéis): 30 dias ≈ 0,6–1,5 GB, por isso o aviso dos 1024 MB
  pode disparar perto do fim do mês com tráfego normal; ajustar `PTM_PG_LOG_ALERT_MB` ao disco do VPS e ao uso medido.
  **Risco residual:** uma inundação longa pode encher o disco; aí ganham os dados (apagam-se os logs mais antigos, com
  avisos CRÍTICOS e registo no journal do que foi apagado) e esses dias de pgaudit perdem-se. Mitigação: o aviso de
  volume chega muito antes (1 GB vs. o disco), o travão de ligações/Hosts da API e o firewall do cartão 16; guardar
  fora do VPS (ex.: copiar os logs para a Storage Box) fica como evolução se o owner o pedir.
- **Vigia do host e alertas (`infra/host/`):** `ptm-alert.sh <chave> <mensagem>` envia pelos canais do worker (lê só os
  `ALERT_TELEGRAM_*`/`ALERT_DISCORD_WEBHOOK_URL` do `worker.env`, linha a linha, nunca executado; token e webhook
  nunca no argv do curl; mensagem sem caracteres de controlo; um aviso por chave por hora; mensagens só com nomes de
  unidades, percentagens e MB). `ptm-host-check.sh` (timer de 5 min): disco do host (`PTM_DISK_PATHS`, ≥ 85 %), volume
  do PGDATA (≥ 80 %), `pg_wal` (≥ 6144 MB: archive parado ou slot atrasado; Médio 4 do cartão 11), archive a falhar ou
  parado > 15 min, backup-shipper não `healthy`, fila com ficheiros > 60 min, logs do Postgres (acima) e regras
  marcadas da firewall. Limiares por variável (`systemctl edit ptm-host-check.service` → `Environment=PTM_…=…`).
  Backups: `ptm-backup-dump.timer` (03:15), `ptm-backup-base.timer` (domingo 04:00), `ptm-backup-prune.timer` (05:30);
  qualquer unidade que falhe chama `ptm-alert@<unidade>`. Instalar: `cp infra/host/systemd/* /etc/systemd/system/ &&
  systemctl daemon-reload && systemctl enable --now ptm-host-check.timer ptm-backup-dump.timer ptm-backup-base.timer
  ptm-backup-prune.timer` (repo noutro caminho ou outro nome de projeto: `systemctl edit`).
- **`docker compose up` direto (dívida 5 do cartão 11):** fechada no próprio Postgres: o entrypoint corre o
  `postgres/no-egress-guard.sh` e recusa arrancar (exit 64, em ciclo pelo `restart`) se a rota por omissão do contentor
  sair pela interface da rede `replication` (rede externa sem `--internal`); uma rede em falta faz o `up` falhar
  (`external`). O compose não verifica o `internal` de uma rede externa (medido), daí a guarda. O `pg-up.sh` continua a
  verificar antes.
- **Prova:** `infra/scripts/tests/compose-prod-lint.sh` → `OK: portas imagens segredos endurecimento redis redes cdn`
  (sem Docker daemon nem imagens: `docker compose config` com valores fictícios gerados numa pasta temporária; corre
  também a guarda de saída contra tabelas de rotas fictícias); `--self-test` corre ainda 33 casos maus (cada um tem de
  chumbar na verificação certa). Stack local (imagens `:local` do cartão 13, `-p ptm-prodtest`, override só de teste
  com a 443 em 127.0.0.1:8443, site Caddy de teste com certificado autoassinado, `STORAGE_DRIVER=none`): `up --wait`
  com tudo saudável (incluindo o worker), migrate (profile tools) aplicou as 40 migrations com verify-full,
  `/health/ready` → 200, `https://lojaportugal.pt:8443/` → 200 pelo edge, `/health/ready` pelo edge → 404, Postgres
  com rede de replicação sem `--internal` → exit 64.
- **Dívida do 14:** (1) O `pg_hba.prod.conf` não deixa o PgBouncer do VPS novo entrar no primário antigo pelo túnel
  (secção WireGuard; cartão 17). (2) Encaminhamento WireGuard e regras `DOCKER-USER` só em modelo (não provados;
  cartão 16, que tem de usar os comentários `ptm-fw:*`). (3) IP de SSR nos travões por IP (acima; cartão 17). (4)
  Unidades systemd não provadas num host real (sintaxe verificada com `systemd-analyze verify`). (5) Logs do pgaudit só
  no VPS (risco residual acima).

## WireGuard e rede de replicação (épico 05, cartão 14; modelo)
Modelo em `wireguard/wg-ptm.conf.example` (sem chaves nem IPs reais). Não sobe em dev nem nos testes.
- **Endereços:** a rede Docker `ptmarket-replication` é a MESMA /16 nos dois VPS (ex.: `10.88.0.0/16`), `--internal`,
  com a ponte `br-ptmrepl` e cada VPS com a sua /24 de IPs (`--ip-range`: A `10.88.1.0/24`, B `10.88.2.0/24`). Postgres
  `10.88.1.10` / `10.88.2.10` (`PTM_PG_REPLICATION_IP`, no SAN dos certificados); `PTM_PG_REPLICATION_CIDR` de cada
  um = o **/32** do Postgres do outro (A: `10.88.2.10/32`; B: `10.88.1.10/32`).
- **Como a ponta do túnel chega à rede:** para os contentores a /16 inteira está "ligada", por isso o pacote para um IP
  do outro VPS sai pela ponte; com `proxy_arp` na `br-ptmrepl` o host responde por ARP por esses `10.88.x.y` (os que
  têm rota pela `wg-ptm`, ou seja os /32 do `AllowedIPs`, criados pelo `wg-quick`) e encaminha pelo túnel. Os IPs
  chegam intactos (sem NAT), por isso o `pg_hba` do outro lado vê o IP real. O Docker descarta, **por interface**, o
  que entra ou sai da ponte de uma rede `--internal` para outra interface: sem as regras ACCEPT da `DOCKER-USER`
  (avaliadas antes) nada passa. Nenhum contentor ganha rota por omissão. `AllowedIPs` só /32: o túnel do outro, o
  Postgres do outro e, só no VPS do primário antigo e só durante o cutover, o PgBouncer do VPS novo. Ordem no
  arranque: rede Docker → `wg-quick@wg-ptm` → compose.
- **Firewall mínima (cartão 16, `firewall.sh`):** `INPUT`: UDP 51820 só do IP público do outro VPS, o resto da 51820
  descartado. `DOCKER-USER` (antes das regras do Docker): aceitar
  `-i br-ptmrepl -o wg-ptm -p tcp -s <Postgres local>/32 -d <Postgres do outro>/32 --dport 5432` (e, no VPS novo
  durante o cutover, `-s <PgBouncer local>/32`), `-i wg-ptm -o br-ptmrepl -p tcp -s <Postgres do outro>/32
  -d <Postgres local>/32 --dport 5432` (e, no primário antigo durante o cutover, `-s <PgBouncer do VPS novo>/32`),
  `ESTABLISHED,RELATED` nos dois sentidos; tudo o resto de/para `wg-ptm` descartado. Nunca `AllowedIPs = 0.0.0.0/0`.
- **Cutover (PgBouncer do VPS novo → primário antigo):** o PgBouncer de B entra também na rede de replicação de B
  (`docker network connect --ip 10.88.2.20 ptmarket-replication ptmarket-pgbouncer-1`) e liga ao primário antigo
  pelo IP de replicação dele (`PTM_PGB_PRIMARY_HOST=10.88.1.10`, no SAN; verify-full). No cutover:
  `pgbouncer-pause.sh` (em B) → `pg-fence.sh` (A) → `pg-promote.sh` (B) →
  `PTM_PGB_PRIMARY_HOST=<PTM_PG_DATA_IP de B> pgbouncer-resume.sh` (o resume troca o destino para o novo primário
  local) → atualizar o `postgres.env` de B → tirar o PgBouncer da rede de replicação, o `10.88.2.20/32` do `AllowedIPs`
  de A e as regras dele. **Falta (cartão 17):** o `pg_hba.prod.conf` só aceita `ptmarket_app`/`ptmarket_worker` da
  `PTM_PG_DATA_SUBNET`; o primário antigo precisa, só durante o cutover, de
  `hostssl ptmarket ptmarket_app,ptmarket_worker <IP do PgBouncer de B>/32 scram-sha-256`.
