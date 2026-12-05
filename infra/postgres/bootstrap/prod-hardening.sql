-- Endurecimento de produção (épico 05/09). Corre como SUPERUSER, no primário, LIGADO À BD ptmarket.
-- Ordem num cluster novo: init (postgres/init/) → este ficheiro → migrations (migrator) → event-triggers.sql.
-- O init/01-roles.sh deixa a BD com dono ptmarket_migrator e o migrator com CREATEDB (só o dev/CI os usa, para o
-- sqlx::test). Idempotente; tudo numa transação: se a verificação final falhar, nada fica aplicado.
--   docker exec -i -u postgres <contentor> psql -X -q -v ON_ERROR_STOP=1 -d ptmarket -f - \
--     < infra/postgres/bootstrap/prod-hardening.sql
-- Num standby não corre: extensões, donos e atributos vêm por replicação.
\set ON_ERROR_STOP on
BEGIN;

DO $$
BEGIN
    IF NOT COALESCE((SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user), false) THEN
        RAISE EXCEPTION 'prod-hardening.sql: correr como superuser';
    END IF;
    IF current_database() <> 'ptmarket' THEN
        RAISE EXCEPTION 'prod-hardening.sql: correr ligado à BD ptmarket (psql -d ptmarket), não a %', current_database();
    END IF;
END
$$;

-- Extensões das migrations, criadas aqui porque sem ser dono da BD o migrator não tem CREATE nela (e o
-- CREATE EXTENSION de uma extensão trusted exige-o): btree_gist (0031, sem schema → public) e unaccent (0040,
-- WITH SCHEMA public). Com elas já criadas, o IF NOT EXISTS das migrations não pede nada.
CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;
CREATE EXTENSION IF NOT EXISTS unaccent WITH SCHEMA public;

ALTER DATABASE ptmarket OWNER TO postgres;
ALTER ROLE ptmarket_migrator NOCREATEDB;

DO $$
DECLARE
    v_bad     text;
    v_members text;
BEGIN
    -- CREATEROLE só no ptmarket_migrator: as migrations 0017/0021/0024/0040 criam papéis (e as aplicadas não se
    -- editam). No PG 16+ um papel com CREATEROLE não dá SUPERUSER/BYPASSRLS/REPLICATION e só administra os papéis
    -- que criou (ADMIN implícito), por isso não sobe acima de si próprio.
    SELECT string_agg(format('%s(%s)', r.rolname, concat_ws(',',
               CASE WHEN r.rolsuper THEN 'SUPERUSER' END,
               CASE WHEN r.rolbypassrls THEN 'BYPASSRLS' END,
               CASE WHEN r.rolcreaterole AND r.rolname <> 'ptmarket_migrator' THEN 'CREATEROLE' END,
               CASE WHEN r.rolcreatedb THEN 'CREATEDB' END,
               CASE WHEN r.rolreplication THEN 'REPLICATION' END)), ', ' ORDER BY r.rolname)
      INTO v_bad
      FROM pg_catalog.pg_roles r
     WHERE r.rolcanlogin
       AND r.rolname NOT IN ('postgres', 'ptmarket_replicator')
       AND (r.rolsuper OR r.rolbypassrls OR r.rolcreatedb OR r.rolreplication
            OR (r.rolcreaterole AND r.rolname <> 'ptmarket_migrator'));
    -- Papéis predefinidos que contornam a RLS/os GRANTs ou executam código/ficheiros no servidor: nenhum papel com
    -- LOGIN além do postgres é membro (direto ou por outro papel; pg_has_role MEMBER segue a cadeia toda).
    SELECT string_agg(format('%s(%s)', r.rolname, p.rolname), ', ' ORDER BY r.rolname, p.rolname)
      INTO v_members
      FROM pg_catalog.pg_roles r
      JOIN pg_catalog.pg_roles p
        ON p.rolname IN ('pg_execute_server_program', 'pg_read_server_files', 'pg_write_server_files',
                         'pg_read_all_data', 'pg_write_all_data', 'pg_signal_backend', 'pg_create_subscription')
     WHERE r.rolcanlogin
       AND r.rolname <> 'postgres'
       AND pg_catalog.pg_has_role(r.oid, p.oid, 'MEMBER');
    IF v_bad IS NOT NULL OR v_members IS NOT NULL THEN
        RAISE EXCEPTION 'prod-hardening.sql: papéis com LOGIN e atributos proibidos: %; membros de papéis predefinidos proibidos: %',
            COALESCE(v_bad, '-'), COALESCE(v_members, '-');
    END IF;
    -- O replicator (se já existir) só pode ter LOGIN REPLICATION (replication.sql).
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles
               WHERE rolname = 'ptmarket_replicator'
                 AND (rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb)) THEN
        RAISE EXCEPTION 'prod-hardening.sql: ptmarket_replicator com SUPERUSER, BYPASSRLS, CREATEROLE ou CREATEDB';
    END IF;
END
$$;

COMMIT;
