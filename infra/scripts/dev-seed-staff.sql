-- Contas de staff de DEV para as provas do painel (épico 04: cartões 08 e 09). Só dev, nunca produção.
-- Não há API para criar `sponsor_admin` (convites: épico de backoffice). Este script segue o padrão dos testes
-- Rust (`tests/sponsorships_admin.rs::seed_user`): o dono das tabelas (migrator) tira o FORCE RLS de `users` e
-- `user_roles` só dentro da transação, insere e volta a pô-lo. O DDL fica na caixa negra (pgaudit + audit_ddl).
-- Requer o seed da montra (`dev-seed-montra.sql`) por causa das entidades `demo-*`.
--   docker exec -i ptmarket-dev-postgres-1 psql "postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket" \
--     -v confirm_dev=yes -v phc="$DEV_STAFF_PHC" -f - < infra/scripts/dev-seed-staff.sql
-- `phc` = hash Argon2id ($argon2id$v=19$m=19456,t=2,p=1$…) de uma password de dev que fica fora do repo.
-- Contas (todas sem 2FA; `ON CONFLICT DO NOTHING`, idempotente; uma conta que já ativou o TOTP fica como está):
--   sponsor.camara.dev@ptmarket.pt  → sponsor_admin de demo-camara-municipio
--   sponsor.junta.dev@ptmarket.pt   → sponsor_admin de demo-junta-freguesia (2.ª entidade: teste de IDOR)
--   enroll1..4.dev@ptmarket.pt → sponsor_admin de demo-associacao-comerciantes
--     (gastam-se na ativação do TOTP: 1 e 2 no e2e, E2E_ENROLL_*/E2E_ENROLL2_*; 3 e 4 na prova manual)
\set ON_ERROR_STOP on
\if :{?confirm_dev}
\else
  \set confirm_dev no
\endif
\if :{?phc}
\else
  \set phc ''
\endif
SELECT set_config('demo.confirm', :'confirm_dev', false), set_config('demo.phc', :'phc', false);

BEGIN;
DO $$
BEGIN
    IF current_setting('demo.confirm') <> 'yes' THEN
        RAISE EXCEPTION 'dev-seed-staff: recusado. Só dev; passa -v confirm_dev=yes';
    END IF;
    IF current_setting('demo.phc') NOT LIKE '$argon2id$v=19$m=19456,t=2,p=1$%' THEN
        RAISE EXCEPTION 'dev-seed-staff: -v phc tem de ser um PHC Argon2id com os parâmetros atuais';
    END IF;
    IF (SELECT count(*) FROM sponsor_entities WHERE slug IN
        ('demo-camara-municipio', 'demo-junta-freguesia', 'demo-associacao-comerciantes')) <> 3 THEN
        RAISE EXCEPTION 'dev-seed-staff: corre primeiro infra/scripts/dev-seed-montra.sql';
    END IF;
END $$;

ALTER TABLE users NO FORCE ROW LEVEL SECURITY;
ALTER TABLE user_roles NO FORCE ROW LEVEL SECURITY;

WITH c(email, nome, entidade) AS (VALUES
    ('sponsor.camara.dev@ptmarket.pt', 'Gestora Câmara (dev)',   'demo-camara-municipio'),
    ('sponsor.junta.dev@ptmarket.pt',  'Gestor Junta (dev)',     'demo-junta-freguesia'),
    ('enroll1.dev@ptmarket.pt',        'Ativação TOTP 1 (dev)',  'demo-associacao-comerciantes'),
    ('enroll2.dev@ptmarket.pt',        'Ativação TOTP 2 (dev)',  'demo-associacao-comerciantes'),
    ('enroll3.dev@ptmarket.pt',        'Ativação TOTP 3 (dev)',  'demo-associacao-comerciantes'),
    ('enroll4.dev@ptmarket.pt',        'Ativação TOTP 4 (dev)',  'demo-associacao-comerciantes')
), u AS (
    INSERT INTO users (id, email, password_hash, full_name, is_active)
    SELECT md5('dev-staff-' || c.email)::uuid, c.email, current_setting('demo.phc'), c.nome, true FROM c
    ON CONFLICT DO NOTHING
    RETURNING id
)
INSERT INTO user_roles (id, user_id, role, sponsor_entity_id)
SELECT md5('dev-staff-role-' || c.email)::uuid, md5('dev-staff-' || c.email)::uuid, 'sponsor_admin', e.id
FROM c JOIN sponsor_entities e ON e.slug = c.entidade
ON CONFLICT DO NOTHING;

SELECT u.email, r.role, e.slug AS entidade, u.totp_enabled
FROM users u JOIN user_roles r ON r.user_id = u.id JOIN sponsor_entities e ON e.id = r.sponsor_entity_id
WHERE u.email LIKE '%.dev@ptmarket.pt' AND r.role = 'sponsor_admin'
ORDER BY u.email;
ALTER TABLE users FORCE ROW LEVEL SECURITY;
ALTER TABLE user_roles FORCE ROW LEVEL SECURITY;

COMMIT;
