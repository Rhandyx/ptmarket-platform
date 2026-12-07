-- contract: UPDATE (iban, eupago_split_key, stripe_account_id) e INSERT (eupago_split_key, stripe_account_id) de stores para ptmarket_app, CREATE temporário de ptmarket_identity em public; expandido em 0029; sem uso desde 6bff489
-- 0042 — Colunas de pagamento das lojas só por função com 2FA recente + MAC da app (achado M1 da auditoria de 06/12;
--   cartão docs/plans/seguranca/M1-colunas-pagamento-lojas.md, parte A; ASVS L3).
-- Rollback mental (só em dev):
--   DROP FUNCTION public.store_set_payout(uuid, text, text, text, bytea, text, bigint);
--   DROP POLICY identity_payout ON public.stores;
--   REVOKE UPDATE (iban, eupago_split_key, stripe_account_id, payout_mac, payout_mac_kid, payout_updated_at,
--     payout_version), SELECT (payout_version) ON public.stores FROM ptmarket_identity;
--   ALTER TABLE public.stores DROP CONSTRAINT stores_payout_mac_all_or_none, DROP COLUMN payout_mac,
--     DROP COLUMN payout_mac_kid, DROP COLUMN payout_updated_at, DROP COLUMN payout_version;  (os CHECK de coluna
--     caem com elas)
--   GRANT UPDATE (iban, eupago_split_key, stripe_account_id) ON public.stores TO ptmarket_app;
--   GRANT INSERT (eupago_split_key, stripe_account_id) ON public.stores TO ptmarket_app;  (estado da 0029)
--   (Os eventos stores.update gravados ficam: a caixa negra é só de acréscimo.)
--
-- Regras:
--   * Contract (release posterior ao expand da 0029): ptmarket_app perde UPDATE em iban, eupago_split_key e
--     stripe_account_id e INSERT nas duas últimas. Nenhum código escreve estas colunas desde 6bff489 (só testes
--     inserem iban na criação da loja). O INSERT de iban fica (NOT NULL, criação da loja), mas uma loja sem MAC
--     não é pagável.
--   * Colunas novas (sem INSERT/UPDATE para a app nem para o portal; nenhuma view as expõe — as do portal/montra
--     enumeram colunas): payout_mac bytea (32 bytes, HMAC-SHA256 da app sobre tenant, loja, versão, iban, split e
--     stripe; a BD não o verifica: não tem a chave), payout_mac_kid text (8 hex minúsculos: 4 bytes do sha256 da
--     chave, convenção de identity::crypto), payout_updated_at timestamptz. Tudo-ou-nada. NULL = loja não pagável
--     (o pagamento recusa). Colunas novas, todas NULL: o CHECK na mesma instrução só percorre linhas NULL (stores é
--     pequena), sem NOT VALID.
--   * payout_version bigint NOT NULL DEFAULT 0 (CHECK >= 0; default constante = sem reescrita da tabela): contador
--     monotónico do destino, dentro do MAC. Anti-replay: um (iban, MAC, versão) antigo e legítimo não volta a ser
--     aceite pela função (exige a versão atual + 1, lida com FOR UPDATE) e um destino antigo reposto à mão sem a
--     versão dele deixa de passar no verify. Sem INSERT/UPDATE para a app; ptmarket_identity tem UPDATE e SELECT
--     só desta coluna (a função lê-a).
--   * public.store_set_payout(p_store_id uuid, p_iban text, p_eupago_split_key text, p_stripe_account_id text,
--     p_mac bytea, p_kid text, p_version bigint) RETURNS void: SECURITY DEFINER, VOLATILE, dono ptmarket_identity
--     (padrão das 0025/0026/0037), search_path = pg_catalog, pg_temp, relações com public., REVOKE ALL FROM PUBLIC, EXECUTE só
--     para ptmarket_app. Não chama audit.*.
--   * Porta (42501, mensagem fixa 'store_set_payout: acesso recusado'), antes de validar os argumentos; nenhum
--     cast antes de o formato do GUC estar provado (GUC vazio/não uuid → 42501, nunca outro erro):
--     session_user = ptmarket_app (o SET ROLE não o muda); app.actor_type = 'merchant' (AuditCtx do lojista); sem
--     app.impersonator_id; app.actor_id = utilizador ativo com user_roles merchant_owner de p_store_id no tenant
--     app.current_tenant_id; app.store_id = p_store_id; app.session_id = sessão desse utilizador, subject_type
--     'user', da plataforma (tenant_id NULL: o painel único só aceita sessões user no admin, como o
--     RequireStoreOwner), mfa_verified_at >= now() - 15 minutos (step-up recente), não revogada, não expirada e
--     sem impersonação.
--   * Validação (22023): p_iban já normalizado (maiúsculas, sem espaços: a BD guarda exatamente o que a app
--     assinou) ^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$, mod-97 = 1 (um carácter de cada vez, nunca um número grande),
--     PT ⇒ 25 caracteres; p_eupago_split_key NULL ou ^[A-Za-z0-9_-]{1,255}$; p_stripe_account_id NULL ou
--     ^acct_[A-Za-z0-9]{1,250}$; p_mac com 32 bytes; p_kid ^[0-9a-f]{8}$.
--   * Anti-replay (42501, mesma mensagem): SELECT payout_version … FOR UPDATE da loja no tenant do contexto;
--     p_version tem de ser a atual + 1 (NULL, < 1, outra ou loja ausente → 42501).
--   * UPDATE das 7 colunas (payout_updated_at = now(), payout_version = p_version) WHERE id = p_store_id AND
--     tenant_id = app.current_tenant_id; ≠ 1 linha → 42501 (mesma mensagem). O UPDATE passa pela L1 (INVOKER) como ptmarket_identity →
--     audit.audit_append_db (ator 'db' + session_user ptmarket_app; EXECUTE pela allowlist de grants da audit_seal
--     desde a 0037): stores.update com iban mascarado (****NNNN) e split_key [redacted]; IBAN novo = alerta
--     iban_change sem changes (0020). Sem alteração selada nem mudança no bootstrap.
--   * ptmarket_identity, mínimo: UPDATE só nas 7 colunas e SELECT (payout_version); SELECT (id, tenant_id) já vem da 0037 com a policy
--     identity_lookup FOR SELECT (true) (cobre o WHERE). Policy nova identity_payout FOR UPDATE TO
--     ptmarket_identity: USING (true) (a porta está na função), WITH CHECK com o MAC presente.
--   * LIÇÃO L2: nada de SET ROLE. Dono por ALTER FUNCTION … OWNER TO (o migrator tem SET em ptmarket_identity);
--     CREATE no schema public só durante o ALTER (por isso o REVOKE do cabeçalho). No fim, verificações e a
--     guarda B da 0022.

DO $$
DECLARE
    v_oid oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'ptmarket_identity');
BEGIN
    IF to_regclass('public.stores') IS NULL
       OR (SELECT count(*) FROM information_schema.columns
           WHERE table_schema = 'public' AND table_name = 'stores'
             AND column_name IN ('iban', 'eupago_split_key', 'stripe_account_id')) <> 3 THEN
        RAISE EXCEPTION '0042: colunas de pagamento de public.stores em falta';
    END IF;
    IF v_oid IS NULL THEN
        RAISE EXCEPTION '0042: o papel ptmarket_identity não existe (aplicar a 0017 primeiro); recusado.';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles
               WHERE oid = v_oid AND (rolsuper OR rolbypassrls OR rolcanlogin)) THEN
        RAISE EXCEPTION '0042: ptmarket_identity tem SUPERUSER, BYPASSRLS ou LOGIN; recusado.';
    END IF;
    IF NOT has_schema_privilege('ptmarket_identity', 'audit', 'USAGE')
       OR NOT has_function_privilege('ptmarket_identity',
                                     'audit.audit_append_db(text,text,text,jsonb,uuid,uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION '0042: ptmarket_identity sem USAGE em audit/EXECUTE em audit_append_db: reaplicar infra/postgres/init/03-audit-bootstrap.sh (superuser) antes desta migration.';
    END IF;
    IF NOT has_column_privilege('ptmarket_identity', 'public.stores', 'id', 'SELECT')
       OR NOT has_column_privilege('ptmarket_identity', 'public.stores', 'tenant_id', 'SELECT')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policy p
                      WHERE p.polrelid = 'public.stores'::regclass AND p.polname = 'identity_lookup'
                        AND p.polcmd = 'r' AND p.polroles = ARRAY[v_oid]) THEN
        RAISE EXCEPTION '0042: falta SELECT (id, tenant_id) / policy identity_lookup de stores para ptmarket_identity (0037)';
    END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- A. Contract: a app deixa de escrever o destino do dinheiro.
-- ---------------------------------------------------------------------------
REVOKE UPDATE (iban, eupago_split_key, stripe_account_id) ON public.stores FROM ptmarket_app;
REVOKE INSERT (eupago_split_key, stripe_account_id) ON public.stores FROM ptmarket_app;

-- ---------------------------------------------------------------------------
-- B. Integridade: MAC da app, tudo-ou-nada. Sem GRANT de INSERT/UPDATE a ninguém além de ptmarket_identity (C).
-- ---------------------------------------------------------------------------
ALTER TABLE public.stores
    ADD COLUMN payout_mac        bytea       CONSTRAINT stores_payout_mac_len CHECK (octet_length(payout_mac) = 32),
    ADD COLUMN payout_mac_kid    text        CONSTRAINT stores_payout_mac_kid_format
                                                 CHECK (payout_mac_kid ~ '^[0-9a-f]{8}$'),
    ADD COLUMN payout_updated_at timestamptz,
    ADD COLUMN payout_version    bigint      NOT NULL DEFAULT 0
                                             CONSTRAINT stores_payout_version_nonneg CHECK (payout_version >= 0),
    ADD CONSTRAINT stores_payout_mac_all_or_none CHECK (
        (payout_mac IS NULL) = (payout_mac_kid IS NULL)
        AND (payout_mac IS NULL) = (payout_updated_at IS NULL)
    );

COMMENT ON COLUMN public.stores.payout_mac IS
    'HMAC-SHA256 (32 B) da app sobre tenant, loja, payout_version, iban, eupago_split_key e stripe_account_id (mensagem canónica '
    'payments::payout_mac v1); NULL = loja não pagável. Escrito só por public.store_set_payout; a BD não o verifica';
COMMENT ON COLUMN public.stores.payout_mac_kid IS
    'Identificador da chave do MAC: 8 hex minúsculos (4 bytes do sha256 da chave)';
COMMENT ON COLUMN public.stores.payout_updated_at IS
    'Última mudança do destino do pagamento (public.store_set_payout)';
COMMENT ON COLUMN public.stores.payout_version IS
    'Versão do destino do pagamento (anti-replay, dentro do MAC): public.store_set_payout só aceita a atual + 1';

-- ---------------------------------------------------------------------------
-- C. Grants e policy mínimos para o dono da DEFINER.
-- ---------------------------------------------------------------------------
GRANT UPDATE (iban, eupago_split_key, stripe_account_id, payout_mac, payout_mac_kid, payout_updated_at,
               payout_version)
    ON public.stores TO ptmarket_identity;
-- A função lê a versão atual (FOR UPDATE) para exigir a seguinte.
GRANT SELECT (payout_version) ON public.stores TO ptmarket_identity;
CREATE POLICY identity_payout ON public.stores
    AS PERMISSIVE
    FOR UPDATE TO ptmarket_identity
    USING (true)
    WITH CHECK (payout_mac IS NOT NULL AND payout_mac_kid IS NOT NULL AND payout_updated_at IS NOT NULL);

COMMENT ON POLICY identity_payout ON public.stores IS
    'Escrita do destino do pagamento pela DEFINER public.store_set_payout (0042; a porta está na função): o MAC fica '
    'sempre presente';

-- ---------------------------------------------------------------------------
-- D. Função (criada pelo migrator; dono muda no fim).
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.store_set_payout(p_store_id uuid, p_iban text, p_eupago_split_key text,
    p_stripe_account_id text, p_mac bytea, p_kid text, p_version bigint)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
DECLARE
    c_uuid      constant text := '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$';
    v_actor_t   text := NULLIF(current_setting('app.actor_id', true), '');
    v_session_t text := NULLIF(current_setting('app.session_id', true), '');
    v_store_t   text := NULLIF(current_setting('app.store_id', true), '');
    v_tenant_t  text := NULLIF(current_setting('app.current_tenant_id', true), '');
    v_actor     uuid;
    v_session   uuid;
    v_tenant    uuid;
    v_rearr     text;
    v_code      integer;
    v_rem       integer := 0;
    v_n         bigint;
    v_cur       bigint;
BEGIN
    -- 1. Porta, só sobre texto: nenhum cast antes de o formato estar provado.
    IF session_user IS DISTINCT FROM 'ptmarket_app'
       OR current_setting('app.actor_type', true) IS DISTINCT FROM 'merchant'
       OR NULLIF(current_setting('app.impersonator_id', true), '') IS NOT NULL
       OR p_store_id IS NULL
       OR v_actor_t IS NULL OR v_actor_t !~ c_uuid
       OR v_session_t IS NULL OR v_session_t !~ c_uuid
       OR v_store_t IS NULL OR v_store_t !~ c_uuid
       OR v_tenant_t IS NULL OR v_tenant_t !~ c_uuid THEN
        RAISE EXCEPTION 'store_set_payout: acesso recusado' USING ERRCODE = 'insufficient_privilege';
    END IF;
    v_actor   := v_actor_t::uuid;
    v_session := v_session_t::uuid;
    v_tenant  := v_tenant_t::uuid;

    -- 2. Porta na BD: dono da loja no tenant do contexto, sessão de plataforma com 2FA recente.
    IF v_store_t::uuid IS DISTINCT FROM p_store_id
       OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_actor AND u.is_active)
       OR NOT EXISTS (SELECT 1 FROM public.user_roles r
                      WHERE r.user_id = v_actor AND r.role = 'merchant_owner'
                        AND r.store_id = p_store_id AND r.tenant_id = v_tenant)
       OR NOT EXISTS (SELECT 1 FROM public.sessions s
                      WHERE s.id = v_session
                        AND s.subject_type = 'user' AND s.subject_id = v_actor
                        AND s.tenant_id IS NULL
                        AND s.mfa_verified_at >= now() - interval '15 minutes'
                        AND s.revoked_at IS NULL
                        AND s.expires_at > now()
                        AND s.impersonator_user_id IS NULL) THEN
        RAISE EXCEPTION 'store_set_payout: acesso recusado' USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- 3. Validação. A BD guarda exatamente o que a app assinou: o IBAN tem de vir já normalizado.
    IF p_iban IS NULL OR p_iban !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$' THEN
        RAISE EXCEPTION 'store_set_payout: IBAN com formato inválido' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF left(p_iban, 2) = 'PT' AND char_length(p_iban) <> 25 THEN
        RAISE EXCEPTION 'store_set_payout: IBAN PT tem 25 caracteres' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- ISO 13616 mod-97: país e dígitos de controlo para o fim, letras A..Z = 10..35, resto acumulado carácter a
    -- carácter (nunca um número de 30+ algarismos).
    v_rearr := substr(p_iban, 5) || left(p_iban, 4);
    FOR i IN 1 .. char_length(v_rearr) LOOP
        v_code := ascii(substr(v_rearr, i, 1));
        IF v_code BETWEEN 48 AND 57 THEN
            v_rem := (v_rem * 10 + (v_code - 48)) % 97;
        ELSE
            v_rem := (v_rem * 100 + (v_code - 55)) % 97;
        END IF;
    END LOOP;
    IF v_rem <> 1 THEN
        RAISE EXCEPTION 'store_set_payout: IBAN com dígitos de controlo errados'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_eupago_split_key IS NOT NULL AND p_eupago_split_key !~ '^[A-Za-z0-9_-]{1,255}$' THEN
        RAISE EXCEPTION 'store_set_payout: chave de split eupago inválida' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_stripe_account_id IS NOT NULL AND p_stripe_account_id !~ '^acct_[A-Za-z0-9]{1,250}$' THEN
        RAISE EXCEPTION 'store_set_payout: conta Stripe inválida' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_mac IS NULL OR octet_length(p_mac) <> 32 THEN
        RAISE EXCEPTION 'store_set_payout: MAC tem de ter 32 bytes' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_kid IS NULL OR p_kid !~ '^[0-9a-f]{8}$' THEN
        RAISE EXCEPTION 'store_set_payout: kid inválido' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- 4. Anti-replay: só a versão atual + 1 (linha bloqueada até ao COMMIT). Sem a loja no tenant → 42501.
    SELECT s.payout_version INTO v_cur
    FROM public.stores s
    WHERE s.id = p_store_id AND s.tenant_id = v_tenant
    FOR UPDATE;
    IF NOT FOUND OR p_version IS NULL OR p_version < 1 OR p_version - 1 <> v_cur THEN
        RAISE EXCEPTION 'store_set_payout: acesso recusado' USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- 5. Escrita (L1 como ptmarket_identity → audit_append_db).
    UPDATE public.stores
    SET iban              = p_iban,
        eupago_split_key  = p_eupago_split_key,
        stripe_account_id = p_stripe_account_id,
        payout_mac        = p_mac,
        payout_mac_kid    = p_kid,
        payout_updated_at = now(),
        payout_version    = p_version
    WHERE id = p_store_id AND tenant_id = v_tenant;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
        RAISE EXCEPTION 'store_set_payout: acesso recusado' USING ERRCODE = 'insufficient_privilege';
    END IF;
END
$body$;

COMMENT ON FUNCTION public.store_set_payout(uuid, text, text, text, bytea, text, bigint) IS
    'Único caminho de escrita do destino do pagamento (iban, eupago_split_key, stripe_account_id + MAC da app): '
    'merchant_owner da loja, sessão de plataforma com 2FA há <= 15 min, sem impersonação, p_version = atual + 1 '
    '(42501); validação 22023; '
    'a BD não verifica o MAC (não tem a chave). DEFINER, dono ptmarket_identity (0042)';

REVOKE ALL ON FUNCTION public.store_set_payout(uuid, text, text, text, bytea, text, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.store_set_payout(uuid, text, text, text, bytea, text, bigint) TO ptmarket_app;

-- Dono = ptmarket_identity (depois dos GRANT: quem migra deixa de ter EXECUTE). CREATE no schema só durante o ALTER.
GRANT CREATE ON SCHEMA public TO ptmarket_identity;
ALTER FUNCTION public.store_set_payout(uuid, text, text, text, bytea, text, bigint) OWNER TO ptmarket_identity;
REVOKE CREATE ON SCHEMA public FROM ptmarket_identity;

-- ---------------------------------------------------------------------------
-- E. Verificações finais e guarda B da 0022.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_fn  oid := to_regprocedure('public.store_set_payout(uuid, text, text, text, bytea, text, bigint)');
    v_oid oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'ptmarket_identity');
    v_me  oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
    c_pay constant text[] := ARRAY['iban', 'eupago_split_key', 'stripe_account_id', 'payout_mac', 'payout_mac_kid',
                                   'payout_updated_at', 'payout_version'];
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                   WHERE p.oid = v_fn AND p.proowner = v_oid AND p.prosecdef AND p.provolatile = 'v'
                     AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']) THEN
        RAISE EXCEPTION '0042: store_set_payout não ficou DEFINER, VOLATILE, dona ptmarket_identity com search_path fixo';
    END IF;
    IF NOT has_function_privilege('ptmarket_app', v_fn, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a
                  WHERE p.oid = v_fn AND a.grantee NOT IN (v_oid, 'ptmarket_app'::regrole)) THEN
        RAISE EXCEPTION '0042: EXECUTE de store_set_payout tem de ser só da app (e do dono)';
    END IF;
    IF has_schema_privilege('ptmarket_identity', 'public', 'CREATE') THEN
        RAISE EXCEPTION '0042: ptmarket_identity ficou com CREATE em public';
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(c_pay) AS c(col)
               WHERE has_column_privilege('ptmarket_app', 'public.stores', c.col, 'UPDATE')
                  OR (c.col <> 'iban' AND has_column_privilege('ptmarket_app', 'public.stores', c.col, 'INSERT'))) THEN
        RAISE EXCEPTION '0042: ptmarket_app ainda escreve colunas de pagamento de stores';
    END IF;
    IF (SELECT count(*) FROM information_schema.column_privileges
        WHERE table_schema = 'public' AND table_name = 'stores' AND grantee = 'ptmarket_identity'
          AND privilege_type = 'UPDATE') <> 7
       OR EXISTS (SELECT 1 FROM information_schema.column_privileges
                  WHERE table_schema = 'public' AND table_name = 'stores' AND grantee = 'ptmarket_identity'
                    AND privilege_type = 'UPDATE' AND NOT (column_name = ANY (c_pay)))
       OR has_any_column_privilege('ptmarket_identity', 'public.stores', 'INSERT')
       OR NOT has_column_privilege('ptmarket_identity', 'public.stores', 'payout_version', 'SELECT')
       OR EXISTS (SELECT 1 FROM unnest(c_pay) AS c(col)
                  WHERE c.col <> 'payout_version'
                    AND has_column_privilege('ptmarket_identity', 'public.stores', c.col, 'SELECT')) THEN
        RAISE EXCEPTION '0042: ptmarket_identity tem de ter UPDATE só nas 7 colunas de pagamento de stores e SELECT só de payout_version';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members m WHERE m.member = v_oid) THEN
        RAISE EXCEPTION '0042: ptmarket_identity é membro de outro papel (herdaria os privilégios dele); recusado.';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_auth_members m
        LEFT JOIN pg_catalog.pg_roles g ON g.oid = m.grantor
        WHERE m.roleid = v_oid
          AND NOT (m.member = v_me
                   AND NOT m.inherit_option
                   AND ((m.admin_option AND COALESCE(g.rolsuper, false))
                        OR (m.set_option AND NOT m.admin_option)))
    ) THEN
        RAISE EXCEPTION '0042: ptmarket_identity tem membros além do migrator (só ADMIN do bootstrap ou SET sem INHERIT); recusado.';
    END IF;
END
$$;
