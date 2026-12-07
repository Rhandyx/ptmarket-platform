-- Teste da 0041 (dívida do 08b, achado G1): a exceção do admin ao âmbito por loja é confirmada na BD (porta da
-- 0026) em stores, products, store_sponsorships e audit.audit_events; store_sponsorships.decided_by só NULL ou
-- app.actor_id. Tenants, entidades e identidades pelo migrator (FORCE RLS desligado só no seed); lojas, produtos,
-- patrocínios e asserções com SET ROLE ptmarket_app. Tudo com ROLLBACK.
--   NP = nacional PT · EC = Câmara · L1, L2 = lojas no NP (P1, P2 publicados) · SC = pedido de L1 à Câmara.
--   Utilizadores: SA super_admin com TOTP · SN super_admin sem TOTP · SI super_admin inativo · EU sponsor_admin de EC
--     · OU outro utilizador (sem papéis).
--   Sessões (plataforma, salvo indicação): 4101 SA com MFA · 4102 SA sem MFA · 4103 SA revogada · 4104 SA expirada
--     · 4105 SA de tenant (com MFA) · 4106 SA com impersonação · 4107 SN com MFA · 4108 SI com MFA
--     · 4109 OU com MFA (não é super_admin).

BEGIN;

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

CREATE FUNCTION pg_temp.expect_count(p_sql text, p_expected bigint, p_label text)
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

-- Linhas afetadas por um UPDATE (sem RETURNING).
CREATE FUNCTION pg_temp.expect_rows(p_sql text, p_expected bigint, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_n bigint;
BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n IS DISTINCT FROM p_expected THEN
        RAISE EXCEPTION 'FALHOU: % (esperado % linhas, obtido %)', p_label, p_expected, v_n;
    END IF;
    RAISE NOTICE 'OK: %', p_label;
END
$$;

-- Contexto completo (locais à transação, como o TenantTx): ator, id, sessão, impersonador, loja e entidade.
CREATE FUNCTION pg_temp.ctx(p_actor text, p_actor_id text, p_session text, p_imp text, p_store text, p_entity text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('app.actor_type', p_actor, true);
    PERFORM set_config('app.actor_id', p_actor_id, true);
    PERFORM set_config('app.session_id', p_session, true);
    PERFORM set_config('app.impersonator_id', p_imp, true);
    PERFORM set_config('app.store_id', p_store, true);
    PERFORM set_config('app.sponsor_entity_id', p_entity, true);
END
$$;

-- Admin com a sessão p_session do utilizador p_user, sem loja nem entidade.
CREATE FUNCTION pg_temp.admin(p_user text, p_session text, p_imp text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.ctx('admin', p_user, p_session, p_imp, '', '');
END
$$;

SELECT set_config('app.actor_label', 'test', true);

-- ---------------------------------------------------------------------------
-- 0. Estrutura.
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_count(
    $q$SELECT count(*) FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
       WHERE p.oid = 'public.app_is_platform_admin()'::regprocedure
         AND p.prosecdef AND p.provolatile = 's' AND l.lanname = 'plpgsql'
         AND p.proowner = 'ptmarket_identity'::regrole
         AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']
         AND has_function_privilege('ptmarket_app', p.oid, 'EXECUTE')
         AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) a
                         WHERE a.grantee NOT IN ('ptmarket_identity'::regrole, 'ptmarket_app'::regrole))
         AND NOT has_function_privilege('ptmarket_worker', p.oid, 'EXECUTE')
         AND NOT has_function_privilege('ptmarket_portal', p.oid, 'EXECUTE')$q$,
    1, 'app_is_platform_admin: DEFINER plpgsql STABLE, dona ptmarket_identity, search_path fixo, EXECUTE só da app');
SELECT pg_temp.expect_count(
    $q$SELECT count(*) FROM pg_roles
       WHERE rolname = 'ptmarket_identity' AND NOT (rolcanlogin OR rolsuper OR rolbypassrls)$q$,
    1, 'ptmarket_identity: NOLOGIN, sem SUPERUSER nem BYPASSRLS');
SELECT pg_temp.expect_count(
    $q$SELECT count(*) FROM pg_policy p
       JOIN pg_depend d ON d.classid = 'pg_policy'::regclass AND d.objid = p.oid
       WHERE p.polrelid = 'audit.audit_events'::regclass AND p.polname = 'store_scope_read'
         AND d.refclassid = 'pg_proc'::regclass AND d.refobjid = 'public.app_is_platform_admin()'::regprocedure$q$,
    1, 'store_scope_read (audit_events) chama public.app_is_platform_admin()');
SELECT pg_temp.expect_count(
    $q$SELECT count(*) FROM pg_policy p
       WHERE p.polrelid = 'public.store_sponsorships'::regclass AND p.polname = 'store_scope_update'
         AND NOT p.polpermissive AND p.polroles = ARRAY['ptmarket_app'::regrole::oid]
         AND pg_get_expr(p.polwithcheck, p.polrelid) LIKE '%decided_by IS NULL%'
         AND pg_get_expr(p.polwithcheck, p.polrelid) LIKE '%app.actor_id%'
         AND pg_get_expr(p.polwithcheck, p.polrelid) LIKE '%app_sponsor_entity_id()%'
         AND pg_get_expr(p.polqual, p.polrelid) LIKE '%app_sponsor_entity_id()%'$q$,
    1, 'store_sponsorships.store_scope_update: RESTRICTIVE só da app, WITH CHECK com decided_by = app.actor_id');
-- Estado atual: o migrator não muda o corpo diretamente (não é dono, não herda o dono, sem CREATE em public). Não
-- prova impossibilidade: como membro ADMIN/SET de ptmarket_identity, uma migration podia dar-se INHERIT (risco
-- residual aceite na auditoria G1; ver o bootstrap, alteração 0041).
SELECT pg_temp.expect_count(
    $q$SELECT count(*) FROM pg_proc
       WHERE oid = 'public.app_is_platform_admin()'::regprocedure AND pg_has_role(proowner, 'USAGE')$q$,
    0, 'quem migra não herda o dono de app_is_platform_admin (sem INHERIT em ptmarket_identity)');
SELECT pg_temp.expect_count(
    $q$SELECT count(*) WHERE has_schema_privilege('ptmarket_identity', 'public', 'CREATE')$q$,
    0, 'ptmarket_identity sem CREATE em public');
SELECT pg_temp.expect_error(
    $q$CREATE OR REPLACE FUNCTION public.app_is_platform_admin() RETURNS boolean LANGUAGE sql STABLE AS 'SELECT true'$q$,
    '42501', 'migrator: CREATE OR REPLACE de app_is_platform_admin → 42501');

-- ---------------------------------------------------------------------------
-- 1. Preparação (migrator): tenant, entidade e identidades.
-- ---------------------------------------------------------------------------
INSERT INTO geo_dicofre (code, level, parent_code, name, caop_version) VALUES
    ('95', 'district', NULL, 'Distrito Teste 41', 'T'),
    ('9501', 'municipality', '95', 'Concelho Teste 41', 'T');
INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code) VALUES
    ('00000000-0000-7000-8000-0000000041a0', 'pag-npt', 'pag-npt.teste.invalid', 'Nacional PT 41', 'national_portal', 'PT');
INSERT INTO sponsor_entities (id, kind, country_code, name, slug, area_code) VALUES
    ('00000000-0000-7000-8000-0000000041e1', 'municipality', 'PT', 'Câmara 41', 'pag-camara', '9501');

ALTER TABLE public.users NO FORCE ROW LEVEL SECURITY;
ALTER TABLE public.user_roles NO FORCE ROW LEVEL SECURITY;
ALTER TABLE public.sessions NO FORCE ROW LEVEL SECURITY;
INSERT INTO public.users (id, email, full_name, totp_secret_enc, totp_enabled, is_active) VALUES
    ('00000000-0000-7000-8000-000000410001', 'sa@ptm41.test', 'SA', 'v1:a', true, true),
    ('00000000-0000-7000-8000-000000410002', 'sn@ptm41.test', 'SN', NULL, false, true),
    ('00000000-0000-7000-8000-000000410003', 'si@ptm41.test', 'SI', 'v1:i', true, false),
    ('00000000-0000-7000-8000-000000410004', 'eu@ptm41.test', 'EU', 'v1:e', true, true),
    ('00000000-0000-7000-8000-000000410005', 'ou@ptm41.test', 'OU', 'v1:o', true, true);
INSERT INTO public.user_roles (user_id, role, tenant_id, store_id, sponsor_entity_id) VALUES
    ('00000000-0000-7000-8000-000000410001', 'super_admin', NULL, NULL, NULL),
    ('00000000-0000-7000-8000-000000410002', 'super_admin', NULL, NULL, NULL),
    ('00000000-0000-7000-8000-000000410003', 'super_admin', NULL, NULL, NULL),
    ('00000000-0000-7000-8000-000000410004', 'sponsor_admin', NULL, NULL, '00000000-0000-7000-8000-0000000041e1');
INSERT INTO public.sessions (id, subject_type, subject_id, token_hash, tenant_id, mfa_verified_at, created_at,
                             expires_at, revoked_at, impersonator_user_id) VALUES
    ('00000000-0000-7000-8000-000000414101', 'user', '00000000-0000-7000-8000-000000410001', sha256('41a'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000414102', 'user', '00000000-0000-7000-8000-000000410001', sha256('41b'::bytea),
     NULL, NULL, now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000414103', 'user', '00000000-0000-7000-8000-000000410001', sha256('41c'::bytea),
     NULL, now(), now(), now() + interval '8 hours', now(), NULL),
    ('00000000-0000-7000-8000-000000414104', 'user', '00000000-0000-7000-8000-000000410001', sha256('41d'::bytea),
     NULL, now() - interval '9 hours', now() - interval '9 hours', now() - interval '1 hour', NULL, NULL),
    ('00000000-0000-7000-8000-000000414105', 'user', '00000000-0000-7000-8000-000000410001', sha256('41e'::bytea),
     '00000000-0000-7000-8000-0000000041a0', now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000414106', 'user', '00000000-0000-7000-8000-000000410001', sha256('41f'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, '00000000-0000-7000-8000-000000410005'),
    ('00000000-0000-7000-8000-000000414107', 'user', '00000000-0000-7000-8000-000000410002', sha256('41g'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000414108', 'user', '00000000-0000-7000-8000-000000410003', sha256('41h'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL),
    ('00000000-0000-7000-8000-000000414109', 'user', '00000000-0000-7000-8000-000000410005', sha256('41i'::bytea),
     NULL, now(), now(), now() + interval '8 hours', NULL, NULL);
ALTER TABLE public.users FORCE ROW LEVEL SECURITY;
ALTER TABLE public.user_roles FORCE ROW LEVEL SECURITY;
ALTER TABLE public.sessions FORCE ROW LEVEL SECURITY;

-- Casos (tabelas e funções temporárias pelo migrator: a app não tem TEMP).
CREATE TEMP TABLE gate_cases (label text, actor text, actor_id text, session text, imp text, expected boolean);
INSERT INTO gate_cases VALUES
    ('SA com sessão da plataforma com MFA', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414101', '', true),
    ('só o GUC admin (sem actor_id nem sessão)', 'admin', '', '', '', false),
    ('GUC admin com actor_id sem linha na BD', 'admin', '00000000-0000-7000-8000-0000004100ff',
     '00000000-0000-7000-8000-000000414101', '', false),
    ('GUC admin com sessão inexistente', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-0000004141ff', '', false),
    ('SA sem app.session_id', 'admin', '00000000-0000-7000-8000-000000410001', '', '', false),
    ('SA com app.impersonator_id', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414101', '00000000-0000-7000-8000-000000410005', false),
    ('SA com sessão sem MFA', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414102', '', false),
    ('SA com sessão revogada', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414103', '', false),
    ('SA com sessão expirada', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414104', '', false),
    ('SA com sessão de tenant', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414105', '', false),
    ('SA com sessão de impersonação', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414106', '', false),
    ('SA com a sessão de outro utilizador', 'admin', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414109', '', false),
    ('super_admin sem TOTP', 'admin', '00000000-0000-7000-8000-000000410002',
     '00000000-0000-7000-8000-000000414107', '', false),
    ('super_admin inativo', 'admin', '00000000-0000-7000-8000-000000410003',
     '00000000-0000-7000-8000-000000414108', '', false),
    ('utilizador sem super_admin com sessão válida', 'admin', '00000000-0000-7000-8000-000000410005',
     '00000000-0000-7000-8000-000000414109', '', false),
    ('SA real com ator merchant', 'merchant', '00000000-0000-7000-8000-000000410001',
     '00000000-0000-7000-8000-000000414101', '', false),
    ('actor_id que não é uuid', 'admin', 'nao-e-uuid', '00000000-0000-7000-8000-000000414101', '', false),
    ('session_id que não é uuid', 'admin', '00000000-0000-7000-8000-000000410001', 'nao-e-uuid', '', false);

CREATE FUNCTION pg_temp.gate_mismatches()
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    c     record;
    v_bad text := '';
BEGIN
    FOR c IN SELECT * FROM gate_cases LOOP
        PERFORM pg_temp.ctx(c.actor, c.actor_id, c.session, c.imp, '', '');
        IF public.app_is_platform_admin() IS DISTINCT FROM c.expected THEN
            v_bad := v_bad || c.label || '; ';
        END IF;
    END LOOP;
    RETURN v_bad;
END
$$;

CREATE TEMP TABLE bypass_cases (label text, actor_id text, session text, imp text, bypass boolean);
INSERT INTO bypass_cases VALUES
    ('admin real', '00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101', '', true),
    ('GUC admin sem linha na BD', '00000000-0000-7000-8000-0000004100ff', '00000000-0000-7000-8000-0000004141ff',
     '', false),
    ('GUC admin sem actor_id nem sessão', '', '', '', false),
    ('admin a impersonar', '00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101',
     '00000000-0000-7000-8000-000000410005', false),
    ('admin com sessão revogada', '00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414103',
     '', false),
    ('admin com sessão sem MFA', '00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414102',
     '', false),
    ('super_admin sem TOTP', '00000000-0000-7000-8000-000000410002', '00000000-0000-7000-8000-000000414107',
     '', false);

-- Leituras: real → 2 lojas, 2 produtos, 1 patrocínio, eventos do tenant; senão 0 em tudo.
CREATE FUNCTION pg_temp.bypass_mismatches()
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    c      record;
    v_bad  text := '';
    v_st   bigint;
    v_pr   bigint;
    v_sp   bigint;
    v_au   bigint;
BEGIN
    FOR c IN SELECT * FROM bypass_cases LOOP
        PERFORM pg_temp.admin(c.actor_id, c.session, c.imp);
        SELECT count(*) INTO v_st FROM stores;
        SELECT count(*) INTO v_pr FROM products;
        SELECT count(*) INTO v_sp FROM store_sponsorships;
        SELECT count(*) INTO v_au FROM audit.audit_events;
        IF (c.bypass AND NOT (v_st = 2 AND v_pr = 2 AND v_sp = 1 AND v_au > 0))
           OR (NOT c.bypass AND (v_st, v_pr, v_sp, v_au) IS DISTINCT FROM (0::bigint, 0::bigint, 0::bigint, 0::bigint))
        THEN
            v_bad := v_bad || format('%s (stores %s, products %s, sponsorships %s, audit %s); ',
                                     c.label, v_st, v_pr, v_sp, v_au);
        END IF;
    END LOOP;
    RETURN v_bad;
END
$$;
GRANT SELECT ON gate_cases, bypass_cases TO ptmarket_app;

-- ---------------------------------------------------------------------------
-- 2. A porta: app_is_platform_admin() como ptmarket_app, caso a caso.
-- ---------------------------------------------------------------------------
SET ROLE ptmarket_app;
SELECT set_config('app.current_tenant_id', '00000000-0000-7000-8000-0000000041a0', true);

SELECT pg_temp.expect_count($q$SELECT count(*) FROM gate_cases$q$, 18, '18 casos da porta');
SELECT pg_temp.expect_count($q$SELECT count(*) WHERE pg_temp.gate_mismatches() = ''$q$, 1,
    'app_is_platform_admin() = esperado em todos os casos (só SA + sessão da plataforma com MFA passa)');
-- Sem app.* nenhum (RESET): false, nunca erro.
RESET app.actor_type;
RESET app.actor_id;
RESET app.session_id;
RESET app.impersonator_id;
SELECT pg_temp.expect_count($q$SELECT count(*) WHERE NOT public.app_is_platform_admin()$q$, 1,
    'sem GUCs: false');

-- ---------------------------------------------------------------------------
-- 3. Seed pelo admin real (a exceção abre a escrita em várias lojas do tenant).
-- ---------------------------------------------------------------------------
SELECT pg_temp.admin('00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101', '');
INSERT INTO stores (id, tenant_id, name, slug, legal_name, nif, iban, email) VALUES
    ('00000000-0000-7000-8000-0000000041b1', '00000000-0000-7000-8000-0000000041a0',
     'Loja L1', 'pag-l1', 'L1 Lda', '500004101', 'PT50000000000000000004101', 'l1@teste.invalid'),
    ('00000000-0000-7000-8000-0000000041b2', '00000000-0000-7000-8000-0000000041a0',
     'Loja L2', 'pag-l2', 'L2 Lda', '500004102', 'PT50000000000000000004102', 'l2@teste.invalid');
INSERT INTO products (id, tenant_id, store_id, title, vat_rate_bps, is_published) VALUES
    ('00000000-0000-7000-8000-0000000041f1', '00000000-0000-7000-8000-0000000041a0',
     '00000000-0000-7000-8000-0000000041b1', '{"pt":"P1"}', 2300, true),
    ('00000000-0000-7000-8000-0000000041f2', '00000000-0000-7000-8000-0000000041a0',
     '00000000-0000-7000-8000-0000000041b2', '{"pt":"P2"}', 2300, true);

-- L1 pede o patrocínio da Câmara (a loja só pede).
SELECT pg_temp.ctx('merchant', '', '', '', '00000000-0000-7000-8000-0000000041b1', '');
INSERT INTO store_sponsorships (id, tenant_id, store_id, sponsor_entity_id) VALUES
    ('00000000-0000-7000-8000-000000041501', '00000000-0000-7000-8000-0000000041a0',
     '00000000-0000-7000-8000-0000000041b1', '00000000-0000-7000-8000-0000000041e1');

-- ---------------------------------------------------------------------------
-- 4. Bypass só com o admin real: stores, products, store_sponsorships e audit_events.
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_count($q$SELECT count(*) WHERE pg_temp.bypass_mismatches() = ''$q$, 1,
    'leitura de stores/products/store_sponsorships/audit_events: só o admin real tem a exceção');

-- Escritas com o GUC admin sem linha na BD: INSERT → 42501; UPDATE → 0 linhas.
SELECT pg_temp.admin('00000000-0000-7000-8000-0000004100ff', '00000000-0000-7000-8000-0000004141ff', '');
SELECT pg_temp.expect_error(
    $q$INSERT INTO stores (tenant_id, name, slug, legal_name, nif, iban, email) VALUES
       ('00000000-0000-7000-8000-0000000041a0', 'Loja X', 'pag-x', 'X Lda', '500004109',
        'PT50000000000000000004109', 'x@teste.invalid')$q$,
    '42501', 'GUC admin sem linha na BD: INSERT em stores → 42501');
SELECT pg_temp.expect_error(
    $q$INSERT INTO products (tenant_id, store_id, title, vat_rate_bps) VALUES
       ('00000000-0000-7000-8000-0000000041a0', '00000000-0000-7000-8000-0000000041b2', '{"pt":"X"}', 2300)$q$,
    '42501', 'GUC admin sem linha na BD: INSERT em products de L2 → 42501');
SELECT pg_temp.expect_rows(
    $q$UPDATE stores SET vacation_message = 'x'$q$, 0, 'GUC admin sem linha na BD: UPDATE em stores → 0 linhas');
SELECT pg_temp.expect_rows(
    $q$UPDATE products SET attributes = '{"x": true}'$q$, 0,
    'GUC admin sem linha na BD: UPDATE em products → 0 linhas');
SELECT pg_temp.expect_rows(
    $q$UPDATE store_sponsorships SET status = 'rejected', decided_by = NULL, decided_at = now()$q$, 0,
    'GUC admin sem linha na BD: UPDATE em store_sponsorships → 0 linhas');

-- Impersonação e sessão revogada: também não escrevem.
SELECT pg_temp.admin('00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101',
                     '00000000-0000-7000-8000-000000410005');
SELECT pg_temp.expect_rows(
    $q$UPDATE stores SET vacation_message = 'imp'$q$, 0, 'admin a impersonar: UPDATE em stores → 0 linhas');
SELECT pg_temp.admin('00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414103', '');
SELECT pg_temp.expect_rows(
    $q$UPDATE products SET attributes = '{"rev": true}'$q$, 0,
    'admin com sessão revogada: UPDATE em products → 0 linhas');

-- Admin real escreve nas duas lojas.
SELECT pg_temp.admin('00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101', '');
SELECT pg_temp.expect_rows(
    $q$UPDATE stores SET vacation_message = 'admin'$q$, 2, 'admin real: UPDATE nas duas lojas');
SELECT pg_temp.expect_rows(
    $q$UPDATE products SET attributes = '{"admin": true}'$q$, 2, 'admin real: UPDATE nos produtos das duas lojas');

-- ---------------------------------------------------------------------------
-- 5. decided_by: só NULL ou o próprio app.actor_id.
-- ---------------------------------------------------------------------------
-- Entidade (sponsor_admin EU, app.sponsor_entity_id = EC).
SELECT pg_temp.ctx('municipal', '00000000-0000-7000-8000-000000410004', '', '', '',
                   '00000000-0000-7000-8000-0000000041e1');
SELECT pg_temp.expect_error(
    $q$UPDATE store_sponsorships SET status = 'active', valid_from = now(), decided_at = now(),
              decided_by = '00000000-0000-7000-8000-000000410005'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    '42501', 'entidade: decided_by de outro utilizador → 42501');
SELECT pg_temp.expect_error(
    $q$UPDATE store_sponsorships SET status = 'active', valid_from = now(), decided_at = now(),
              decided_by = '00000000-0000-7000-8000-000000410001'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    '42501', 'entidade: decided_by de um super_admin → 42501');
-- Sem app.actor_id, só decided_by NULL passa.
SELECT set_config('app.actor_id', '', true);
SELECT pg_temp.expect_error(
    $q$UPDATE store_sponsorships SET decided_by = '00000000-0000-7000-8000-000000410004'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    '42501', 'entidade sem app.actor_id: decided_by preenchido → 42501');
SELECT set_config('app.actor_id', '00000000-0000-7000-8000-000000410004', true);
SELECT pg_temp.expect_rows(
    $q$UPDATE store_sponsorships SET status = 'active', valid_from = now(), decided_at = now(),
              decided_by = '00000000-0000-7000-8000-000000410004'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    1, 'entidade: aprova com decided_by = app.actor_id');

-- Admin real: também só grava o próprio id.
SELECT pg_temp.admin('00000000-0000-7000-8000-000000410001', '00000000-0000-7000-8000-000000414101', '');
SELECT pg_temp.expect_error(
    $q$UPDATE store_sponsorships SET status = 'revoked', decided_at = now(), decision_reason = 'teste',
              decided_by = '00000000-0000-7000-8000-000000410004'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    '42501', 'admin real: decided_by de outro utilizador → 42501');
-- Linha decidida por outro (EU) sem mudar decided_by: o WITH CHECK recusa (quem atualiza tem de se gravar).
SELECT pg_temp.expect_error(
    $q$UPDATE store_sponsorships SET decision_reason = 'nota'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    '42501', 'admin real: UPDATE que mantém o decided_by de outro → 42501');
SELECT pg_temp.expect_rows(
    $q$UPDATE store_sponsorships SET status = 'revoked', decided_at = now(), decision_reason = 'teste',
              decided_by = '00000000-0000-7000-8000-000000410001'
       WHERE id = '00000000-0000-7000-8000-000000041501'$q$,
    1, 'admin real: revoga com decided_by = app.actor_id');

SELECT pg_temp.ctx('', '', '', '', '', '');
RESET ROLE;

ROLLBACK;
