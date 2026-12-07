-- run.sh: superuser
-- Teste da 0042 (achado M1): colunas de pagamento das lojas só por public.store_set_payout (2FA recente + MAC).
--   Contract (app sem UPDATE de iban/eupago_split_key/stripe_account_id nem INSERT das duas últimas; sem escrita nas
--   3 colunas novas), porta (session_user, actor_type, impersonação, GUCs inválidos, staff, outra loja, outro
--   tenant, conta inativa, sessão sem MFA / MFA velha / revogada / expirada / de tenant / de outro utilizador /
--   impersonada / de cliente) → 42501, validação → 22023, sucesso (linha + L1 com IBAN mascarado e alerta
--   iban_change sem IBAN), anti-replay (p_version = payout_version + 1, senão 42501), CHECK tudo-ou-nada,
--   policy identity_payout, catálogo e nenhuma view com as colunas novas.
-- Superuser só para semear (ignora RLS) e ler catálogos/audit.*; as chamadas fazem SET SESSION AUTHORIZATION
-- ptmarket_app (session_user real). Tudo numa transação com ROLLBACK. now() é constante na transação.
--   T1 = nacional PT (lojas S1, S2), T2 = nacional ES (loja S3).

BEGIN;
SET LOCAL event_triggers = off; -- L2 (0013) desligada só nesta transação: este teste não é sobre DDL

CREATE FUNCTION pg_temp.expect_error(p_sql text, p_state text, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_state text;
    v_msg   text;
BEGIN
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
        IF v_state = p_state THEN
            RAISE NOTICE 'OK: %', p_label;
            RETURN;
        END IF;
        RAISE EXCEPTION 'FALHOU: % (esperado %, obtido %: %)', p_label, p_state, v_state, v_msg;
    END;
    RAISE EXCEPTION 'FALHOU: % (esperado erro %, mas passou)', p_label, p_state;
END
$$;

CREATE FUNCTION pg_temp.expect_value(p_sql text, p_expected bigint, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_n bigint;
BEGIN
    EXECUTE p_sql INTO v_n;
    IF v_n IS DISTINCT FROM p_expected THEN
        RAISE EXCEPTION 'FALHOU: % (esperado %, obtido %)', p_label, p_expected, v_n;
    END IF;
    RAISE NOTICE 'OK: %', p_label;
END
$$;

-- Contexto do pedido (como o TenantTx/AuditCtx com begin_store_tx: local à transação).
CREATE FUNCTION pg_temp.ctx(p_type text, p_actor text, p_session text, p_store text, p_tenant text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('app.actor_type', COALESCE(p_type, ''), true);
    PERFORM set_config('app.actor_id', COALESCE(p_actor, ''), true);
    PERFORM set_config('app.session_id', COALESCE(p_session, ''), true);
    PERFORM set_config('app.store_id', COALESCE(p_store, ''), true);
    PERFORM set_config('app.current_tenant_id', COALESCE(p_tenant, ''), true);
    PERFORM set_config('app.impersonator_id', '', true);
    PERFORM set_config('app.actor_label', 'test', true);
END
$$;

-- Contexto válido do dono O de S1 (sessão 5201: MFA há 14 min).
CREATE FUNCTION pg_temp.owner_ctx()
RETURNS void LANGUAGE sql AS $$
    SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                       '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
$$;

-- Chamada com argumentos válidos (IBAN PT com mod-97 certo, MAC de 32 bytes) para S1 (ou p_store).
CREATE FUNCTION pg_temp.call_ok_sql(p_store text DEFAULT '00000000-0000-7000-8000-0000000042b1')
RETURNS text LANGUAGE sql AS $$
    SELECT format($f$SELECT public.store_set_payout(%L::uuid, 'PT50000201231234567890154', 'split_ok-1',
                  'acct_1AbC', sha256('m1'::bytea), '0a1b2c3d', 1)$f$, p_store);
$$;

CREATE FUNCTION pg_temp.expect_denied(p_label text, p_store text DEFAULT '00000000-0000-7000-8000-0000000042b1')
RETURNS void LANGUAGE sql AS $$
    SELECT pg_temp.expect_error(pg_temp.call_ok_sql(p_store), '42501', p_label || ' → 42501');
$$;

-- ---------------------------------------------------------------------------
-- 0. Sementes (superuser).
--    Utilizadores: O merchant_owner de S1 · ST merchant_staff de S1 · O2 merchant_owner de S2 · OI merchant_owner
--      de S1 inativo · O3 merchant_owner de S3 (T2).
--    Sessões (plataforma, salvo 5207): 5201 O MFA -14 min · 5202 O sem MFA · 5203 O MFA -16 min · 5204 O revogada
--      · 5205 O expirada · 5206 O impersonada (por O2) · 5207 O de tenant T1 · 5208 ST · 5209 O2 · 5210 OI
--      · 5211 cliente com o id de O.
-- ---------------------------------------------------------------------------
SELECT set_config('app.actor_type', 'system', true), set_config('app.actor_label', 'test', true);

INSERT INTO public.tenants (id, slug, custom_domain, name, tenant_type, country_code) VALUES
    ('00000000-0000-7000-8000-0000000042a1', 'spg-npt', 'spg-npt.teste.invalid', 'Nacional PT 42',
     'national_portal', 'PT'),
    ('00000000-0000-7000-8000-0000000042a2', 'spg-nes', 'spg-nes.teste.invalid', 'Nacional ES 42',
     'national_portal', 'ES');
INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email) VALUES
    ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1',
     'Loja P1', 'spg-s1', 'P1 Lda', '500004201', 'PT50000000000000000004201', 'p1@teste.invalid'),
    ('00000000-0000-7000-8000-0000000042b2', '00000000-0000-7000-8000-0000000042a1',
     'Loja P2', 'spg-s2', 'P2 Lda', '500004202', 'PT50000000000000000004202', 'p2@teste.invalid'),
    ('00000000-0000-7000-8000-0000000042b3', '00000000-0000-7000-8000-0000000042a2',
     'Loja P3', 'spg-s3', 'P3 SL', '500004203', 'ES9121000418450200051332', 'p3@teste.invalid');

INSERT INTO public.users (id, email, full_name, totp_secret_enc, totp_enabled, is_active) VALUES
    ('00000000-0000-7000-8000-000000420001', 'o@ptm42.test', 'O', 'v1:o', true, true),
    ('00000000-0000-7000-8000-000000420002', 'st@ptm42.test', 'ST', 'v1:s', true, true),
    ('00000000-0000-7000-8000-000000420003', 'o2@ptm42.test', 'O2', 'v1:o2', true, true),
    ('00000000-0000-7000-8000-000000420004', 'oi@ptm42.test', 'OI', 'v1:oi', true, false),
    ('00000000-0000-7000-8000-000000420005', 'o3@ptm42.test', 'O3', 'v1:o3', true, true);
INSERT INTO public.user_roles (user_id, role, tenant_id, store_id) VALUES
    ('00000000-0000-7000-8000-000000420001', 'merchant_owner', '00000000-0000-7000-8000-0000000042a1',
     '00000000-0000-7000-8000-0000000042b1'),
    ('00000000-0000-7000-8000-000000420002', 'merchant_staff', '00000000-0000-7000-8000-0000000042a1',
     '00000000-0000-7000-8000-0000000042b1'),
    ('00000000-0000-7000-8000-000000420003', 'merchant_owner', '00000000-0000-7000-8000-0000000042a1',
     '00000000-0000-7000-8000-0000000042b2'),
    ('00000000-0000-7000-8000-000000420004', 'merchant_owner', '00000000-0000-7000-8000-0000000042a1',
     '00000000-0000-7000-8000-0000000042b1'),
    ('00000000-0000-7000-8000-000000420005', 'merchant_owner', '00000000-0000-7000-8000-0000000042a2',
     '00000000-0000-7000-8000-0000000042b3');
INSERT INTO public.sessions (id, subject_type, subject_id, token_hash, tenant_id, mfa_verified_at, created_at,
                             expires_at, revoked_at, impersonator_user_id) VALUES
    ('00000000-0000-7000-8000-000000425201', 'user', '00000000-0000-7000-8000-000000420001', sha256('42a'::bytea),
     NULL, now() - interval '14 minutes', now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425202', 'user', '00000000-0000-7000-8000-000000420001', sha256('42b'::bytea),
     NULL, NULL, now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425203', 'user', '00000000-0000-7000-8000-000000420001', sha256('42c'::bytea),
     NULL, now() - interval '16 minutes', now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425204', 'user', '00000000-0000-7000-8000-000000420001', sha256('42d'::bytea),
     NULL, now(), now(), now() + interval '8 hours', now(), NULL),
    ('00000000-0000-7000-8000-000000425205', 'user', '00000000-0000-7000-8000-000000420001', sha256('42e'::bytea),
     NULL, now(), now() - interval '2 hours', now() - interval '1 hour', NULL, NULL),
    ('00000000-0000-7000-8000-000000425206', 'user', '00000000-0000-7000-8000-000000420001', sha256('42f'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, '00000000-0000-7000-8000-000000420003'),
    ('00000000-0000-7000-8000-000000425207', 'user', '00000000-0000-7000-8000-000000420001', sha256('42g'::bytea),
     '00000000-0000-7000-8000-0000000042a1', now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425208', 'user', '00000000-0000-7000-8000-000000420002', sha256('42h'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425209', 'user', '00000000-0000-7000-8000-000000420003', sha256('42i'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425210', 'user', '00000000-0000-7000-8000-000000420004', sha256('42j'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000425211', 'customer', '00000000-0000-7000-8000-000000420001', sha256('42k'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL);

-- ---------------------------------------------------------------------------
-- 1. Contract: a app não escreve o destino do dinheiro (catálogo e na prática).
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['iban', 'eupago_split_key', 'stripe_account_id', 'payout_mac',
                                         'payout_mac_kid', 'payout_updated_at', 'payout_version']) AS c(col)
       WHERE has_column_privilege('ptmarket_app', 'public.stores', c.col, 'UPDATE')$q$,
    0, 'app: sem UPDATE em iban, eupago_split_key, stripe_account_id e nas 4 colunas novas');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['eupago_split_key', 'stripe_account_id', 'payout_mac', 'payout_mac_kid',
                                         'payout_updated_at', 'payout_version']) AS c(col)
       WHERE has_column_privilege('ptmarket_app', 'public.stores', c.col, 'INSERT')$q$,
    0, 'app: sem INSERT em eupago_split_key, stripe_account_id e nas 4 colunas novas');
SELECT pg_temp.expect_value(
    $q$SELECT has_column_privilege('ptmarket_app', 'public.stores', 'iban', 'INSERT')::int$q$,
    1, 'app: INSERT de iban mantém-se (NOT NULL, criação da loja)');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['ptmarket_worker', 'ptmarket_price_writer', 'ptmarket_portal',
                                         'ptmarket_operator']) AS r(rol),
                            unnest(ARRAY['iban', 'eupago_split_key', 'stripe_account_id', 'payout_mac',
                                         'payout_mac_kid', 'payout_updated_at', 'payout_version']) AS c(col),
                            unnest(ARRAY['INSERT', 'UPDATE']) AS p(priv)
       WHERE to_regrole(r.rol) IS NOT NULL AND has_column_privilege(r.rol, 'public.stores', c.col, p.priv)$q$,
    0, 'worker, price_writer, portal e operator: sem INSERT/UPDATE nas colunas de pagamento');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['payout_mac', 'payout_mac_kid', 'payout_updated_at', 'payout_version'])
                            AS c(col)
       WHERE has_column_privilege('ptmarket_portal', 'public.stores', c.col, 'SELECT')$q$,
    0, 'portal: não lê as colunas novas');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM pg_depend d
       JOIN pg_rewrite rw ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
       JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
       WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = 'public.stores'::regclass
         AND a.attname IN ('payout_mac', 'payout_mac_kid', 'payout_updated_at', 'payout_version', 'iban',
                           'eupago_split_key', 'stripe_account_id')$q$,
    0, 'nenhuma view (portal/montra ou outra) usa as colunas de pagamento');

SET SESSION AUTHORIZATION ptmarket_app;
SELECT pg_temp.owner_ctx();
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET iban = 'PT50000201231234567890154' WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '42501', 'app: UPDATE direto de iban → 42501');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET eupago_split_key = 'x' WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '42501', 'app: UPDATE direto de eupago_split_key → 42501');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET stripe_account_id = 'acct_x' WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '42501', 'app: UPDATE direto de stripe_account_id → 42501');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = sha256('x'::bytea), payout_mac_kid = '0a1b2c3d', payout_updated_at = now()
       WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '42501', 'app: UPDATE direto de payout_mac/kid/updated_at → 42501');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_version = payout_version + 1 WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '42501', 'app: UPDATE direto de payout_version → 42501');
SELECT pg_temp.expect_error(
    $q$INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email, eupago_split_key)
       VALUES ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1', 'x', 'spg-x', 'x',
               '500004209', 'PT50000201231234567890154', 'x@teste.invalid', 'split')$q$,
    '42501', 'app: INSERT com eupago_split_key → 42501');
SELECT pg_temp.expect_error(
    $q$INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email, stripe_account_id)
       VALUES ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1', 'x', 'spg-x', 'x',
               '500004209', 'PT50000201231234567890154', 'x@teste.invalid', 'acct_x')$q$,
    '42501', 'app: INSERT com stripe_account_id → 42501');
SELECT pg_temp.expect_error(
    $q$INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email, payout_mac, payout_mac_kid,
                                  payout_updated_at)
       VALUES ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1', 'x', 'spg-x', 'x',
               '500004209', 'PT50000201231234567890154', 'x@teste.invalid', sha256('x'::bytea), '0a1b2c3d', now())$q$,
    '42501', 'app: INSERT com payout_mac/kid/updated_at → 42501');
SELECT pg_temp.expect_error(
    $q$INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email, payout_version)
       VALUES ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1', 'x', 'spg-x', 'x',
               '500004209', 'PT50000201231234567890154', 'x@teste.invalid', 7)$q$,
    '42501', 'app: INSERT com payout_version → 42501');
-- Criação da loja como hoje (com iban): continua a passar e nasce sem MAC (não pagável).
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b4', '00000000-0000-7000-8000-0000000042a1');
INSERT INTO public.stores (id, tenant_id, name, slug, legal_name, nif, iban, email) VALUES
    ('00000000-0000-7000-8000-0000000042b4', '00000000-0000-7000-8000-0000000042a1', 'Loja P4', 'spg-s4', 'P4 Lda',
     '500004204', 'PT50000201231234567890154', 'p4@teste.invalid');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b4'
         AND payout_mac IS NULL AND payout_mac_kid IS NULL AND payout_updated_at IS NULL AND payout_version = 0$q$,
    1, 'app: INSERT com iban continua a passar; a loja nasce sem MAC (não pagável) e com payout_version 0');

-- ---------------------------------------------------------------------------
-- 2. Porta: session_user ≠ ptmarket_app (superuser ou migrator com SET ROLE ptmarket_app) → 42501.
-- ---------------------------------------------------------------------------
SELECT pg_temp.owner_ctx();
SET ROLE ptmarket_app;
SELECT pg_temp.expect_denied('SET ROLE ptmarket_app com session_user postgres');
RESET ROLE;
SET SESSION AUTHORIZATION ptmarket_migrator;
SET ROLE ptmarket_app;
SELECT pg_temp.expect_denied('migrator com SET ROLE ptmarket_app');
RESET ROLE;
RESET SESSION AUTHORIZATION;

-- ---------------------------------------------------------------------------
-- 3. Porta como ptmarket_app (session_user): cada contexto inválido → 42501.
-- ---------------------------------------------------------------------------
SET SESSION AUTHORIZATION ptmarket_app;

-- Tipo de ator.
SELECT pg_temp.ctx('admin', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('actor_type admin');
SELECT pg_temp.ctx('municipal', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('actor_type municipal');
SELECT pg_temp.ctx('customer', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('actor_type customer');
SELECT pg_temp.ctx(NULL, '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('sem actor_type');

-- Impersonação no contexto.
SELECT pg_temp.owner_ctx(), set_config('app.impersonator_id', '00000000-0000-7000-8000-000000420003', true);
SELECT pg_temp.expect_denied('app.impersonator_id presente');

-- GUCs vazios ou que não são uuid (nunca outro erro).
SELECT pg_temp.owner_ctx(), set_config('app.actor_id', '', true);
SELECT pg_temp.expect_denied('app.actor_id vazio');
SELECT pg_temp.owner_ctx(), set_config('app.actor_id', 'nao-e-uuid', true);
SELECT pg_temp.expect_denied('app.actor_id não uuid');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '', true);
SELECT pg_temp.expect_denied('app.session_id vazio');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '{00000000-0000-7000-8000-000000425201}', true);
SELECT pg_temp.expect_denied('app.session_id com chavetas');
SELECT pg_temp.owner_ctx(), set_config('app.store_id', '', true);
SELECT pg_temp.expect_denied('app.store_id vazio');
SELECT pg_temp.owner_ctx(), set_config('app.store_id', 'x', true);
SELECT pg_temp.expect_denied('app.store_id não uuid');
SELECT pg_temp.owner_ctx(), set_config('app.current_tenant_id', '', true);
SELECT pg_temp.expect_denied('app.current_tenant_id vazio');
SELECT pg_temp.owner_ctx(), set_config('app.current_tenant_id', '00000000-0000-7000-8000-0000000042a1x', true);
SELECT pg_temp.expect_denied('app.current_tenant_id não uuid');
SELECT pg_temp.owner_ctx();
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout(NULL, 'PT50000201231234567890154', NULL, NULL, sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '42501', 'p_store_id NULL → 42501');

-- Papel e âmbito.
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420002', '00000000-0000-7000-8000-000000425208',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('merchant_staff da loja (sessão com MFA)');
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b2', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('dono de S1 sobre outra loja (S2) do mesmo tenant',
                             '00000000-0000-7000-8000-0000000042b2');
SELECT pg_temp.owner_ctx();
SELECT pg_temp.expect_denied('app.store_id = S1 mas p_store_id = S2', '00000000-0000-7000-8000-0000000042b2');
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a2');
SELECT pg_temp.expect_denied('dono de S1 com o tenant T2 no contexto');
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420001', '00000000-0000-7000-8000-000000425201',
                   '00000000-0000-7000-8000-0000000042b3', '00000000-0000-7000-8000-0000000042a2');
SELECT pg_temp.expect_denied('dono de S1 sobre a loja S3 de outro tenant', '00000000-0000-7000-8000-0000000042b3');
SELECT pg_temp.ctx('merchant', '00000000-0000-7000-8000-000000420004', '00000000-0000-7000-8000-000000425210',
                   '00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042a1');
SELECT pg_temp.expect_denied('dono inativo (is_active false)');

-- Sessão.
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425202', true);
SELECT pg_temp.expect_denied('sessão sem MFA');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425203', true);
SELECT pg_temp.expect_denied('sessão com MFA há 16 min (> 15)');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425204', true);
SELECT pg_temp.expect_denied('sessão revogada');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425205', true);
SELECT pg_temp.expect_denied('sessão expirada');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425206', true);
SELECT pg_temp.expect_denied('sessão impersonada');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425207', true);
SELECT pg_temp.expect_denied('sessão de tenant (não da plataforma)');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425209', true);
SELECT pg_temp.expect_denied('sessão de outro utilizador (O2)');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425211', true);
SELECT pg_temp.expect_denied('sessão de cliente com o mesmo id');
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-0000004252ff', true);
SELECT pg_temp.expect_denied('sessão inexistente');

-- A porta vem antes da validação: contexto inválido + argumentos inválidos = 42501.
SELECT pg_temp.owner_ctx(), set_config('app.session_id', '00000000-0000-7000-8000-000000425202', true);
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'lixo', 'a b', 'x', '\x00'::bytea, 'X', 1)$q$,
    '42501', 'porta antes da validação (sem MFA + argumentos inválidos) → 42501');

-- ---------------------------------------------------------------------------
-- 4. Validação (contexto válido) → 22023.
-- ---------------------------------------------------------------------------
SELECT pg_temp.owner_ctx();
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890155', NULL, NULL,
                                      sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'IBAN com checksum errado → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT11000201231234567890', NULL, NULL,
                                      sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'IBAN PT com mod-97 certo mas 22 caracteres → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'pt50000201231234567890154', NULL, NULL,
                                      sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'IBAN em minúsculas (não normalizado) → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50 0002 0123 1234 5678 9015 4', NULL,
                                      NULL, sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'IBAN com espaços (não normalizado) → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', NULL, NULL, NULL,
                                      sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'IBAN NULL → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL,
                                      'acc_1AbC', sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'stripe_account_id sem acct_ → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL,
                                      'acct_1Ab-C', sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'stripe_account_id com carácter fora de [A-Za-z0-9] → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', 'a b',
                                      NULL, sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'eupago_split_key com espaço → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', '',
                                      NULL, sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '22023', 'eupago_split_key vazia → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      substring(sha256('m1'::bytea) FROM 1 FOR 31), '0a1b2c3d', 1)$q$,
    '22023', 'MAC com 31 bytes → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      NULL, '0a1b2c3d', 1)$q$,
    '22023', 'MAC NULL → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m1'::bytea), '0A1B2C3D', 1)$q$,
    '22023', 'kid em maiúsculas → 22023');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m1'::bytea), NULL, 1)$q$,
    '22023', 'kid NULL → 22023');
RESET SESSION AUTHORIZATION;

SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id IN ('00000000-0000-7000-8000-0000000042b1', '00000000-0000-7000-8000-0000000042b2',
                    '00000000-0000-7000-8000-0000000042b3')
         AND (payout_mac IS NOT NULL OR eupago_split_key IS NOT NULL OR stripe_account_id IS NOT NULL
              OR iban NOT IN ('PT50000000000000000004201', 'PT50000000000000000004202', 'ES9121000418450200051332'))$q$,
    0, 'recusas e erros de validação não escreveram nada');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM audit.audit_events
       WHERE action = 'stores.update' AND target_id IN ('00000000-0000-7000-8000-0000000042b1',
                                                        '00000000-0000-7000-8000-0000000042b2',
                                                        '00000000-0000-7000-8000-0000000042b3')$q$,
    0, 'recusas e erros de validação não gravaram eventos stores.update');

-- ---------------------------------------------------------------------------
-- 5. Sucesso: dono de S1, sessão de plataforma com MFA há 14 min.
-- ---------------------------------------------------------------------------
-- Base dos alertas aqui: as sementes e o INSERT da S4 (com iban) já geraram os seus alertas iban_change.
CREATE TEMP TABLE alert_base AS SELECT id FROM audit.audit_alerts;
SET SESSION AUTHORIZATION ptmarket_app;
SELECT pg_temp.owner_ctx();
SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', 'split_ok-1',
                               'acct_1AbC', sha256('m1'::bytea), '0a1b2c3d', 1);
RESET SESSION AUTHORIZATION;

SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b1' AND tenant_id = '00000000-0000-7000-8000-0000000042a1'
         AND iban = 'PT50000201231234567890154' AND eupago_split_key = 'split_ok-1'
         AND stripe_account_id = 'acct_1AbC' AND payout_mac = sha256('m1'::bytea)
         AND payout_mac_kid = '0a1b2c3d' AND payout_updated_at = now() AND payout_version = 1$q$,
    1, 'sucesso: iban, split, stripe, MAC, kid, payout_updated_at = now() e payout_version 1 gravados');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b2' AND payout_mac IS NULL
         AND iban = 'PT50000000000000000004202'$q$,
    1, 'sucesso: a outra loja ficou igual');

-- L1: stores.update com ator 'db' e session_user ptmarket_app; IBAN mascarado; split [redacted].
SELECT id AS ev1 FROM audit.audit_events
WHERE action = 'stores.update' AND target_id = '00000000-0000-7000-8000-0000000042b1' \gset
SELECT pg_temp.expect_value(
    format($q$SELECT count(*) FROM audit.audit_events e
       WHERE e.id = %L AND e.actor_type = 'db' AND e.actor_label = 'ptmarket_app' AND e.db_user = 'ptmarket_app'
         AND e.tenant_id = '00000000-0000-7000-8000-0000000042a1'
         AND e.store_id = '00000000-0000-7000-8000-0000000042b1'
         AND e.changes -> 'after' ->> 'iban' = '****0154'
         AND e.changes -> 'before' ->> 'iban' = '****4201'
         AND e.changes -> 'after' ->> 'eupago_split_key' = '[redacted]'
         AND e.changes -> 'after' ? 'payout_mac' AND e.changes -> 'after' ? 'payout_mac_kid'$q$, :'ev1'),
    1, 'L1: stores.update (ator db, ptmarket_app), IBAN só com os 4 últimos, split_key [redacted]');
SELECT pg_temp.expect_value(
    format($q$SELECT count(*) FROM audit.audit_events e
       WHERE e.id = %L AND e.changes::text ~ '(0201231234567890154|0000000000004201|split_ok)'$q$, :'ev1'),
    0, 'L1: IBAN completo e split_key nunca em claro');
SELECT pg_temp.expect_value(
    format($q$SELECT count(*) FROM audit.audit_alerts a
       WHERE a.id = %L AND a.kind = 'iban_change' AND a.event_type = 'audit.critical'
         AND NOT a.payload ? 'changes' AND NOT a.payload ? 'reason'
         AND strpos(a.payload::text, '****') = 0 AND strpos(a.payload::text, 'PT50') = 0$q$, :'ev1'),
    1, 'alerta iban_change do evento, sem IBAN (nem mascarado)');

-- Segunda chamada: mesmo IBAN, split e stripe a NULL → evento sem alerta iban_change.
SET SESSION AUTHORIZATION ptmarket_app;
SELECT pg_temp.owner_ctx();
SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                               sha256('m2'::bytea), '0a1b2c3d', 2);
RESET SESSION AUTHORIZATION;
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b1' AND eupago_split_key IS NULL AND stripe_account_id IS NULL
         AND payout_mac = sha256('m2'::bytea) AND payout_version = 2$q$,
    1, '2.ª chamada: split e stripe a NULL, MAC novo, versão 2');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM audit.audit_events
       WHERE action = 'stores.update' AND target_id = '00000000-0000-7000-8000-0000000042b1'
         AND actor_type = 'db' AND db_user = 'ptmarket_app'$q$,
    2, 'L1: 2 chamadas → 2 eventos stores.update');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM audit.audit_alerts WHERE id NOT IN (SELECT id FROM alert_base)$q$,
    1, 'só a 1.ª chamada (IBAN novo) gerou alerta');

-- Anti-replay: só a versão atual (2) + 1. Repetir a 1.ª chamada (iban, MAC, versão 1) legítima, a mesma versão,
-- saltar uma, NULL, 0 ou negativa → 42501 (porta e argumentos válidos); a linha não muda.
SET SESSION AUTHORIZATION ptmarket_app;
SELECT pg_temp.owner_ctx();
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', 'split_ok-1',
                                      'acct_1AbC', sha256('m1'::bytea), '0a1b2c3d', 1)$q$,
    '42501', 'replay da 1.ª chamada (versão 1 < atual 2) → 42501');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m2'::bytea), '0a1b2c3d', 2)$q$,
    '42501', 'replay da 2.ª chamada (versão = atual) → 42501');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m9'::bytea), '0a1b2c3d', 4)$q$,
    '42501', 'versão a saltar (atual + 2) → 42501');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m9'::bytea), '0a1b2c3d', NULL)$q$,
    '42501', 'versão NULL → 42501');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m9'::bytea), '0a1b2c3d', -9223372036854775808)$q$,
    '42501', 'versão mínima de bigint (sem overflow) → 42501');
SELECT pg_temp.expect_error(
    $q$SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'PT50000201231234567890154', NULL, NULL,
                                      sha256('m9'::bytea), '0a1b2c3d', 0)$q$,
    '42501', 'versão 0 → 42501');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b1' AND payout_mac = sha256('m2'::bytea) AND payout_version = 2
         AND eupago_split_key IS NULL$q$,
    1, 'replays recusados não mudaram a linha');

-- IBAN não PT com letras no BBAN.
SET SESSION AUTHORIZATION ptmarket_app;
SELECT pg_temp.owner_ctx();
SELECT public.store_set_payout('00000000-0000-7000-8000-0000000042b1', 'GB82WEST12345698765432', NULL, NULL,
                               sha256('m3'::bytea), 'ffffffff', 3);
RESET SESSION AUTHORIZATION;
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM public.stores
       WHERE id = '00000000-0000-7000-8000-0000000042b1' AND iban = 'GB82WEST12345698765432'
         AND payout_mac_kid = 'ffffffff' AND payout_version = 3$q$,
    1, 'IBAN GB com letras e mod-97 certo passa');

-- ---------------------------------------------------------------------------
-- 6. CHECK tudo-ou-nada e formatos (superuser: só as restrições da tabela).
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = sha256('x'::bytea) WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23514', 'CHECK: só payout_mac → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = sha256('x'::bytea), payout_mac_kid = '0a1b2c3d'
       WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23514', 'CHECK: MAC e kid sem payout_updated_at → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_updated_at = NULL WHERE id = '00000000-0000-7000-8000-0000000042b1'$q$,
    '23514', 'CHECK: tirar só payout_updated_at → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = substring(sha256('x'::bytea) FROM 1 FOR 31), payout_mac_kid = '0a1b2c3d',
              payout_updated_at = now() WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23514', 'CHECK: MAC de 31 bytes → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = sha256('x'::bytea), payout_mac_kid = '0A1B2C3D', payout_updated_at = now()
       WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23514', 'CHECK: kid em maiúsculas → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_version = -1 WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23514', 'CHECK: payout_version negativa → 23514');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_version = NULL WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '23502', 'payout_version NULL → 23502');
SELECT pg_temp.expect_value(
    $q$WITH u AS (UPDATE public.stores SET payout_mac = NULL, payout_mac_kid = NULL, payout_updated_at = NULL
                  WHERE id = '00000000-0000-7000-8000-0000000042b1' RETURNING 1)
       SELECT count(*) FROM u$q$,
    1, 'CHECK: as três a NULL juntas passam (loja volta a não pagável)');

-- ---------------------------------------------------------------------------
-- 7. ptmarket_identity: UPDATE só nas 7 colunas e SELECT de payout_version; policy identity_payout exige o MAC.
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM information_schema.column_privileges
       WHERE table_schema = 'public' AND table_name = 'stores' AND grantee = 'ptmarket_identity'
         AND privilege_type = 'UPDATE'
         AND column_name IN ('iban', 'eupago_split_key', 'stripe_account_id', 'payout_mac', 'payout_mac_kid',
                             'payout_updated_at', 'payout_version')$q$,
    7, 'identity: UPDATE nas 7 colunas de pagamento');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM information_schema.column_privileges
       WHERE table_schema = 'public' AND table_name = 'stores' AND grantee = 'ptmarket_identity'
         AND privilege_type = 'SELECT'
         AND column_name IN ('iban', 'eupago_split_key', 'stripe_account_id', 'payout_mac', 'payout_mac_kid',
                             'payout_updated_at', 'payout_version')$q$,
    1, 'identity: das colunas de pagamento só lê payout_version (nunca o IBAN)');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM information_schema.column_privileges
       WHERE table_schema = 'public' AND table_name = 'stores' AND grantee = 'ptmarket_identity'$q$,
    13, 'identity: em stores só SELECT (id, tenant_id, name, legal_name, nif, payout_version) e UPDATE das 7');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['INSERT', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) AS p(priv)
       WHERE has_table_privilege('ptmarket_identity', 'public.stores', p.priv)
          OR (p.priv = 'INSERT' AND has_any_column_privilege('ptmarket_identity', 'public.stores', 'INSERT'))$q$,
    0, 'identity: sem INSERT/DELETE/TRUNCATE/REFERENCES/TRIGGER em stores');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM pg_policy p
       WHERE p.polrelid = 'public.stores'::regclass AND p.polname = 'identity_payout' AND p.polcmd = 'w'
         AND p.polpermissive AND p.polroles = ARRAY['ptmarket_identity'::regrole::oid]$q$,
    1, 'policy identity_payout FOR UPDATE TO ptmarket_identity');
SET ROLE ptmarket_identity;
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET payout_mac = NULL, payout_mac_kid = NULL, payout_updated_at = NULL
       WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '42501', 'identity: WITH CHECK da policy recusa linha sem MAC (válida para os CHECK da tabela)');
SELECT pg_temp.expect_error(
    $q$UPDATE public.stores SET name = 'x' WHERE id = '00000000-0000-7000-8000-0000000042b2'$q$,
    '42501', 'identity: sem UPDATE em name');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 8. Catálogo: DEFINER, dono ptmarket_identity, search_path fixo, EXECUTE só ptmarket_app.
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM pg_proc p
       WHERE p.oid = 'public.store_set_payout(uuid, text, text, text, bytea, text, bigint)'::regprocedure
         AND p.prosecdef AND p.proowner = 'ptmarket_identity'::regrole AND p.provolatile = 'v'
         AND p.prorettype = 'void'::regtype
         AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']$q$,
    1, 'store_set_payout: DEFINER, VOLATILE, void, dono ptmarket_identity, search_path = pg_catalog, pg_temp');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM pg_proc p
       CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
       WHERE p.oid = 'public.store_set_payout(uuid, text, text, text, bytea, text, bigint)'::regprocedure
         AND a.grantee <> p.proowner
         AND NOT (a.grantee = 'ptmarket_app'::regrole AND a.privilege_type = 'EXECUTE')$q$,
    0, 'proacl: além do dono, só EXECUTE de ptmarket_app (nem PUBLIC)');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM unnest(ARRAY['ptmarket_migrator', 'ptmarket_worker', 'ptmarket_price_writer',
                                         'ptmarket_portal']) AS r(rol)
       WHERE has_function_privilege(r.rol, 'public.store_set_payout(uuid, text, text, text, bytea, text, bigint)', 'EXECUTE')$q$,
    0, 'migrator, worker, price_writer e portal não executam store_set_payout');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) FROM pg_namespace
       WHERE nspname = 'public' AND has_schema_privilege('ptmarket_identity', oid, 'CREATE')$q$,
    0, 'ptmarket_identity sem CREATE no schema public');
SELECT pg_temp.expect_value(
    $q$SELECT count(*) WHERE pg_has_role('ptmarket_migrator', 'ptmarket_identity', 'USAGE')$q$,
    0, 'migrator sem INHERIT em ptmarket_identity');

ROLLBACK;
