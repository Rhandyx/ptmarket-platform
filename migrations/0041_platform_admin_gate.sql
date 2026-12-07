-- 0041 — Dívida do 08b, pontos (1) e (2) (achado G1): a exceção do admin ao âmbito por loja passa a ser confirmada na
--   BD (porta da 0026) e store_sponsorships.decided_by passa a ser verificado pela RLS.
-- Rollback mental (só em dev):
--   (superuser; objetos selados) ALTER POLICY store_scope_read ON audit.audit_events com o USING da 0038 (texto da
--     alteração '0038_critical_kinds_commission' em infra/postgres/init/03-audit-bootstrap.sh) e o COMMENT da 0038;
--     DELETE FROM audit_admin.sealed_changes_applied WHERE name = '0041_platform_admin_gate';
--   (superuser) ALTER FUNCTION public.app_is_platform_admin() OWNER TO ptmarket_migrator; CREATE OR REPLACE com o
--     corpo, LANGUAGE sql, SECURITY INVOKER e o COMMENT da 0035 (o ACL mantém-se: EXECUTE só da app);
--   ALTER POLICY store_scope_update ON public.store_sponsorships WITH CHECK com o texto da 0035 e COMMENT da 0035.
--   (Os eventos ddl.* gravados ficam: a caixa negra é só de acréscimo.)
--
-- Regras:
--   * public.app_is_platform_admin() (mesma assinatura, STABLE, search_path = pg_catalog, pg_temp, relações com
--     public.) passa a SECURITY DEFINER, dono ptmarket_identity (NOLOGIN; padrão das 0025/0026/0037), e devolve true
--     só se a porta da 0026 (identity_admin_read_events) passar: app.actor_type = 'admin'; sem app.impersonator_id;
--     app.actor_id com super_admin global (tenant e loja NULL), conta ativa com totp_enabled; app.session_id =
--     sessão desse utilizador, subject_type 'user', da plataforma (tenant_id NULL), com mfa_verified_at, não
--     revogada, não expirada e sem impersonação. GUCs vazios ou que não sejam uuid → false (nunca erro: corre em
--     todas as policies RESTRICTIVE da 0035/0039 e não pode partir a leitura de um lojista). Não verifica
--     session_user (como a porta da 0026; a da 0037 sim): a exceção só abre as policies TO ptmarket_app.
--     Lê só public (users, user_roles, sessions: colunas e policies identity_lookup das 0018/0019/0025); não chama
--     audit.*. ACL igual à da 0035 (EXECUTE só ptmarket_app; CREATE OR REPLACE mantém-no).
--   * Dono: a mudança de dono é feita pela alteração selada (superuser, dentro do audit_upgrade), não aqui: o
--     ALTER … OWNER pelo migrator exigiria CREATE temporário de ptmarket_identity em public (padrão da 0037) e o
--     REVOKE desse CREATE é "contract" para o check-migration-compat (migrations > 0040 só aditivas). A alteração
--     selada confere antes o corpo (sha256 do prosrc), a linguagem, STABLE, DEFINER e o search_path desta função:
--     o texto aprovado pelas duas pessoas fixa também o corpo que ptmarket_identity passa a executar.
--   * Alteração selada '0041_platform_admin_gate' (texto exato no bootstrap; exige '0038_critical_kinds_commission'):
--     dono da função → ptmarket_identity; policy store_scope_read em audit.audit_events (0038) passa a chamar
--     public.app_is_platform_admin() em vez de duplicar a expressão do GUC (a audit_seal aceita: o dono da função
--     deixa de ter LOGIN). A parte da loja continua inline (app_store_id() é do migrator, com LOGIN).
--   * store_sponsorships.decided_by (auditoria 08b): o WITH CHECK da policy RESTRICTIVE store_scope_update (0035)
--     passa a exigir também decided_by IS NULL OR decided_by = app.actor_id (o mesmo NULLIF(…)::uuid das policies de
--     0018/0019). Quem decide grava sempre o próprio id (sponsors/admin.rs: aprovar, rejeitar, revogar); a entidade
--     ou o admin nunca gravam outro utilizador. O USING e o resto do WITH CHECK ficam como na 0035.
--   * LIÇÃO L2: nada de SET ROLE. No fim, a guarda B da 0022 para ptmarket_identity.
-- Na BD de dev: reaplicar o bootstrap (como superuser) ANTES desta migration (infra/README.md, "Caixa negra").

DO $$
DECLARE
    v_oid oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'ptmarket_identity');
BEGIN
    IF to_regprocedure('audit_admin.audit_upgrade(text,text)') IS NULL
       OR NOT has_function_privilege(to_regprocedure('audit_admin.audit_upgrade(text,text)'), 'EXECUTE') THEN
        RAISE EXCEPTION '0041: falta audit_admin.audit_upgrade (reaplicar infra/postgres/init/03-audit-bootstrap.sh como superuser)';
    END IF;
    IF to_regprocedure('public.app_is_platform_admin()') IS NULL THEN
        RAISE EXCEPTION '0041: falta public.app_is_platform_admin (aplicar a 0035 primeiro)';
    END IF;
    IF v_oid IS NULL THEN
        RAISE EXCEPTION '0041: o papel ptmarket_identity não existe (aplicar a 0017 primeiro); recusado.';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles
               WHERE oid = v_oid AND (rolsuper OR rolbypassrls OR rolcanlogin)) THEN
        RAISE EXCEPTION '0041: ptmarket_identity tem SUPERUSER, BYPASSRLS ou LOGIN; recusado.';
    END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- A. Exceção do admin confirmada na BD (porta da 0026). O dono muda na alteração selada (C).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.app_is_platform_admin()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
DECLARE
    c_uuid    constant text := '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$';
    v_actor   text := NULLIF(current_setting('app.actor_id', true), '');
    v_session text := NULLIF(current_setting('app.session_id', true), '');
BEGIN
    -- Porta da 0026 (identity_admin_read_events), sem RAISE: false fecha a exceção. Impersonação nunca a herda.
    IF current_setting('app.actor_type', true) IS DISTINCT FROM 'admin'
       OR NULLIF(current_setting('app.impersonator_id', true), '') IS NOT NULL
       OR v_actor IS NULL OR v_actor !~ c_uuid
       OR v_session IS NULL OR v_session !~ c_uuid THEN
        RETURN false;
    END IF;
    RETURN EXISTS (SELECT 1 FROM public.users u
                   WHERE u.id = v_actor::uuid AND u.is_active AND u.totp_enabled)
       AND EXISTS (SELECT 1 FROM public.user_roles r
                   WHERE r.user_id = v_actor::uuid AND r.role = 'super_admin'
                     AND r.tenant_id IS NULL AND r.store_id IS NULL)
       AND EXISTS (SELECT 1 FROM public.sessions s
                   WHERE s.id = v_session::uuid
                     AND s.subject_type = 'user' AND s.subject_id = v_actor::uuid
                     AND s.tenant_id IS NULL
                     AND s.mfa_verified_at IS NOT NULL
                     AND s.revoked_at IS NULL
                     AND s.expires_at > now()
                     AND s.impersonator_user_id IS NULL);
END
$body$;

COMMENT ON FUNCTION public.app_is_platform_admin() IS
    'Exceção única ao âmbito por loja (0035/0039, audit_events 0038): true só para app.actor_type = admin sem '
    'app.impersonator_id, com app.actor_id super_admin global ativo com TOTP e app.session_id sessão da plataforma '
    'desse utilizador com MFA, não revogada nem expirada (porta da 0026, confirmada na BD). DEFINER, dono '
    'ptmarket_identity (0041); GUCs inválidos = false';

-- ---------------------------------------------------------------------------
-- B. store_sponsorships: quem decide grava o próprio id.
-- ---------------------------------------------------------------------------
ALTER POLICY store_scope_update ON public.store_sponsorships
    WITH CHECK (
        (sponsor_entity_id = (SELECT app_sponsor_entity_id()) OR (SELECT app_is_platform_admin()))
        AND (decided_by IS NULL
             OR decided_by = (SELECT NULLIF(current_setting('app.actor_id', true), '')::uuid))
    );

COMMENT ON POLICY store_scope_update ON public.store_sponsorships IS
    'Âmbito por loja/entidade (0035): RESTRICTIVE para ptmarket_app (app.sponsor_entity_id ou ator admin). '
    'decided_by só NULL ou app.actor_id (0041). Defesa em profundidade contra um handler sem filtro, não contra uma '
    'app comprometida (GUCs postos pela app, como app.current_tenant_id; a exceção do admin é confirmada na BD)';

-- ---------------------------------------------------------------------------
-- C. Alteração selada: dono da função → ptmarket_identity; store_scope_read de audit_events chama a função.
-- ---------------------------------------------------------------------------
SELECT audit_admin.audit_upgrade(
    '0041_platform_admin_gate'::text,
    '73a8c259100f87c54f945961fd4bd9bd2d68f285028baf2c59f23a0029b7088d'::text);

SELECT audit_admin.audit_seal();

-- ---------------------------------------------------------------------------
-- D. Verificações finais e guarda B da 0022.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_fn  oid := to_regprocedure('public.app_is_platform_admin()');
    v_oid oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'ptmarket_identity');
    v_me  oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                   WHERE p.oid = v_fn AND p.proowner = v_oid AND p.prosecdef AND p.provolatile = 's'
                     AND p.proconfig = ARRAY['search_path=pg_catalog, pg_temp']) THEN
        RAISE EXCEPTION '0041: app_is_platform_admin não ficou DEFINER, STABLE, dona ptmarket_identity';
    END IF;
    IF NOT has_function_privilege('ptmarket_app', v_fn, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a
                  WHERE p.oid = v_fn AND a.grantee NOT IN (v_oid, 'ptmarket_app'::regrole)) THEN
        RAISE EXCEPTION '0041: EXECUTE de app_is_platform_admin tem de ser só da app (e do dono)';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members m WHERE m.member = v_oid) THEN
        RAISE EXCEPTION '0041: ptmarket_identity é membro de outro papel (herdaria os privilégios dele); recusado.';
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
        RAISE EXCEPTION '0041: ptmarket_identity tem membros além do migrator (só ADMIN do bootstrap ou SET sem INHERIT); recusado.';
    END IF;
END
$$;
