# Migrations: regra "expand & contract"

## Porquê
O deploy aplica as migrations ANTES de trocar os contentores (`pull && up -d`) e o rollback volta ao código
antigo SEM desfazer o schema. No cutover de VPS as duas versões podem coexistir.
Regra: o código da release N corre com o schema N e com o N+1.

## Fases
**EXPAND (release N, só aditivo):** CREATE TABLE/VIEW/FUNCTION/INDEX; ADD COLUMN nullable ou com DEFAULT
constante; CHECK/FK novos como `NOT VALID` + `VALIDATE` noutro passo; alargar uma lista de CHECK; GRANT novo.
Lembrar: `stores` tem grants por coluna; tabela nova com `store_id` = 4 policies `store_scope_*`; `audit` só
por `audit_upgrade` + `audit_seal`.

**MIGRATE:** backfill em lotes por job do worker, nunca dentro da migration em tabelas grandes; escrita dupla
no código.

**CONTRACT (release N+1 ou posterior, nunca na mesma do expand):** DROP COLUMN/TABLE/VIEW/FUNCTION/CONSTRAINT,
RENAME, SET NOT NULL, ALTER COLUMN ... TYPE, REVOKE, estreitar CHECK, mudar argumentos de uma função.
Cabeçalho obrigatório na 1.ª linha:

    -- contract: <o que sai>; expandido em <NNNN>; sem uso desde <commit>

Regras fixas:
- Nunca RENAME direto: coluna nova + escrita dupla + contract.
- Função: assinatura nova em vez de mudar a antiga.
- View: `CREATE OR REPLACE` só acrescenta colunas no fim.
- Nunca contract em `product_price_history` (Omnibus) nem em dados fiscais.
- Linha de base: migrations <= 0040 ficam fora da verificação.

## Exemplo: renomear `stores.nome` para `stores.display_name` em 3 releases
1. **Release N (expand), `0050_stores_display_name.sql`:** `ALTER TABLE stores ADD COLUMN display_name text;`
   (+ GRANT por coluna). Código N lê `COALESCE(display_name, nome)` e escreve nas duas colunas.
2. **Release N (migrate):** job do worker preenche `display_name` em lotes onde é NULL. Quando acabar, o
   código N+1 passa a ler só `display_name` (continua a escrever nas duas).
3. **Release N+2 (contract), `0057_stores_drop_nome.sql`**, 1.ª linha:
   `-- contract: stores.nome; expandido em 0050; sem uso desde a1b2c3d`
   seguida de `ALTER TABLE stores DROP COLUMN nome;`. Só entra quando nenhum código em produção nem rollback
   possível usa `nome`.

## O que o verificador apanha
`infra/scripts/check-migration-compat.sh [pasta]` (prova: `infra/scripts/tests/check-migration-compat-test.sh`).
Percorre `NNNN_*.sql` com NNNN > 40 (variável `MIGRATION_BASELINE` altera a linha de base). Ignora comentários
(`--`, `/* */`), literais `'...'` e o corpo `$$...$$` de `CREATE [OR REPLACE] FUNCTION/PROCEDURE`.
Chumba (exit 1) se a migration tiver, sem o cabeçalho acima na 1.ª linha:
- `DROP` de TABLE, VIEW, MATERIALIZED VIEW, FUNCTION, PROCEDURE, TYPE, SCHEMA, COLUMN ou CONSTRAINT;
- `RENAME` (tabela, coluna, constraint...);
- `SET NOT NULL`;
- `ALTER COLUMN ... [SET DATA] TYPE`;
- `REVOKE`.
Chumba sempre, mesmo com cabeçalho: contract que toque em `product_price_history`; cabeçalho cujo
`expandido em` não seja uma migration anterior.

**Não apanha (revisão humana):** estreitar CHECK sem DROP CONSTRAINT, mudar argumentos de função com
`CREATE OR REPLACE`, remover colunas de uma view, dados fiscais, `DROP INDEX/TRIGGER/POLICY` (permitidos),
e se o expand e o contract estão em releases diferentes. Um `DROP CONSTRAINT` + `ADD CONSTRAINT` para alargar um
CHECK também chumba: usar o cabeçalho a explicar que alarga.
