---
paths:
  - "migrations/**"
---
# SQL (migrations) — specs: 02 §4 com as alterações da 11 §2

- Migrations sequenciais e **imutáveis** depois de aplicadas em staging; corrigir = nova migration.
- PostgreSQL 18. PK `UUID DEFAULT uuidv7()` (valor normalmente gerado em Rust, v7); dinheiro `BIGINT` cêntimos; percentagens `INT` bps; nunca `REAL`/`FLOAT`/`NUMERIC` para dinheiro.
- Caixa negra (spec 13): TODAS as tabelas têm o trigger genérico de auditoria (exceto `audit_events`/`outbox_events`); o teste das migrations chumba uma tabela sem ele. Mutação de app/worker sem `app.actor_type` = RAISE. Nenhum papel tem UPDATE/DELETE em `audit_events`.
- Aplicar a 11 §2: `product_variants`, `stock_reservations`, `outbox_events`, `customers`, `catalog_item_id`, `currency`.
- RLS ativo em todas as tabelas com `tenant_id`; índices compostos começam por `tenant_id`.
- `CHECK` para invariantes (preços ≥ 0, qty > 0, estados em lista fechada).
- Toda a FK tem índice. `ON DELETE` explícito.
- Testar: `sqlx migrate run` numa BD limpa + rollback mental documentado no topo da migration.
- Expand & contract (épico 05/01): migrations > 0040 só aditivas; DROP/RENAME/SET NOT NULL/ALTER TYPE/REVOKE exigem na 1.ª linha `-- contract: <o que sai>; expandido em <NNNN>; sem uso desde <commit>`, numa release posterior ao expand; nunca em `product_price_history`. Runbook `docs/runbooks/migrations-expand-contract.md`; verificar com `infra/scripts/check-migration-compat.sh migrations`.
- Extensões (épico 05/09): em produção o migrator não é dono da BD e não tem CREATEDB, por isso não consegue criar extensões. Uma extensão nova entra em `infra/postgres/bootstrap/prod-hardening.sql` (`CREATE EXTENSION IF NOT EXISTS`, criada pelo superuser) e a migration usa também `IF NOT EXISTS`. Uma migration nunca muda o dono da BD nem atributos de papéis.
