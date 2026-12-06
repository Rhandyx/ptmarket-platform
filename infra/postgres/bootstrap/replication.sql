-- Papel de replicação física (épico 05/09). Corre como SUPERUSER, no primário, numa BD qualquer (papéis são do
-- cluster). Idempotente: cria ou corrige ptmarket_replicator (LOGIN REPLICATION, sem mais nada: sem outros
-- atributos, sem memberships) e (re)define a password. Num standby não corre: vem por replicação.
-- Password: SÓ do ambiente (PTM_PG_REPLICATOR_PASSWORD, lida com \getenv), nunca neste ficheiro, na linha de
-- comandos nem no histórico. Vai num CREATE/ALTER ROLE literal, com o pgaudit desligado só nessa instrução (não
-- pôr a password dentro de DO/SELECT, que o pgaudit regista por extenso para o postgres).
--   docker exec -i -u postgres -e PTM_PG_REPLICATOR_PASSWORD <contentor> \
--     psql -X -q -v ON_ERROR_STOP=1 -d postgres -f - < infra/postgres/bootstrap/replication.sql
\set ON_ERROR_STOP on
-- A password chega ao servidor em claro no CREATE/ALTER ROLE: um erro numa instrução não a escreve no log e, só à
-- volta dessa instrução, nem o pgaudit nem o log de instruções/duração a registam (épico 05/14).
SET log_min_error_statement = panic;
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET password_encryption = 'scram-sha-256';

DO $$
BEGIN
    IF NOT COALESCE((SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user), false) THEN
        RAISE EXCEPTION 'replication.sql: correr como superuser';
    END IF;
END
$$;

\getenv repl_password PTM_PG_REPLICATOR_PASSWORD
\if :{?repl_password}
\else
    \warn 'replication.sql: PTM_PG_REPLICATOR_PASSWORD em falta no ambiente'
    DO $$ BEGIN RAISE EXCEPTION 'replication.sql: PTM_PG_REPLICATOR_PASSWORD em falta no ambiente'; END $$;
\endif
-- Comprimento medido no cliente (a shell do psql lê o ambiente; a password não vai ao servidor nem a um argv).
\set ptm_repl_len_ok `[ "${#PTM_PG_REPLICATOR_PASSWORD}" -ge 32 ] && echo true || echo false`
\if :ptm_repl_len_ok
\else
    DO $$ BEGIN RAISE EXCEPTION 'replication.sql: PTM_PG_REPLICATOR_PASSWORD com menos de 32 caracteres'; END $$;
\endif

SELECT to_regrole('ptmarket_replicator') IS NULL AS ptm_repl_missing \gset
SET pgaudit.log = 'none';
\if :ptm_repl_missing
CREATE ROLE ptmarket_replicator WITH LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS NOINHERIT
    PASSWORD :'repl_password';
\else
ALTER ROLE ptmarket_replicator WITH LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS NOINHERIT
    PASSWORD :'repl_password';
\endif
\unset repl_password
RESET pgaudit.log;

DO $$
DECLARE
    m record;
BEGIN
    -- Sem memberships em nenhum sentido (nem membro de nada, nem com membros).
    FOR m IN
        SELECT pg_catalog.pg_get_userbyid(a.roleid) AS role, pg_catalog.pg_get_userbyid(a.member) AS member,
               pg_catalog.pg_get_userbyid(a.grantor) AS grantor
        FROM pg_catalog.pg_auth_members a
        WHERE a.member = 'ptmarket_replicator'::regrole OR a.roleid = 'ptmarket_replicator'::regrole
    LOOP
        EXECUTE format('REVOKE %I FROM %I GRANTED BY %I CASCADE', m.role, m.member, m.grantor);
    END LOOP;
    -- Sem defaults por papel (ALTER ROLE … SET), globais ou por BD.
    ALTER ROLE ptmarket_replicator RESET ALL;
    FOR m IN
        SELECT d.datname AS role, NULL AS member, NULL AS grantor
        FROM pg_catalog.pg_db_role_setting s
        JOIN pg_catalog.pg_database d ON d.oid = s.setdatabase
        WHERE s.setrole = 'ptmarket_replicator'::regrole
    LOOP
        EXECUTE format('ALTER ROLE ptmarket_replicator IN DATABASE %I RESET ALL', m.role);
    END LOOP;

    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_authid
                   WHERE rolname = 'ptmarket_replicator'
                     AND rolcanlogin AND rolreplication
                     AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolbypassrls OR rolinherit)
                     AND rolpassword LIKE 'SCRAM-SHA-256$%') THEN
        RAISE EXCEPTION 'replication.sql: ptmarket_replicator sem LOGIN REPLICATION, com outros atributos ou sem password SCRAM (password vazia?)';
    END IF;
END
$$;
