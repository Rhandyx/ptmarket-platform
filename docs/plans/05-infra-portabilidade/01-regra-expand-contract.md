# 01 — Regra "expand & contract" das migrations + verificador (épico: 05-infra-portabilidade)

**Agente:** db-architect · **Modelo:** sonnet · **Depende de:** — · **Paralelo com:** todos (pastas próprias)

## Objetivo
Fica escrita a regra que todos os cartões de BD futuros seguem (o código da release N corre com o schema N e N+1) e um script que chumba uma migration destrutiva sem marca de "contract".

## Pode alterar
- `docs/runbooks/migrations-expand-contract.md`, `infra/scripts/check-migration-compat.sh`, `infra/scripts/tests/check-migration-compat-test.sh` (criar)

## Não tocar
- `migrations/**` — imutáveis; este cartão não cria nem altera migrations.
- `.claude/rules/**` — é o supervisor que acrescenta a linha à regra de SQL.

## Contexto exato (colado do índice; não ler specs)
```
Porquê: o deploy aplica as migrations ANTES de trocar os contentores (pull && up -d) e o rollback volta ao
código antigo SEM desfazer o schema. No cutover de VPS as duas versões podem coexistir.
EXPAND (release N, só aditivo): CREATE TABLE/VIEW/FUNCTION/INDEX; ADD COLUMN nullable ou com DEFAULT constante;
  CHECK/FK novos como NOT VALID + VALIDATE noutro passo; alargar uma lista de CHECK; GRANT novo. Lembrar: `stores`
  tem grants por coluna; tabela nova com store_id = 4 policies store_scope_*; `audit` só por audit_upgrade + audit_seal.
MIGRATE: backfill em lotes por job do worker, nunca dentro da migration em tabelas grandes; escrita dupla no código.
CONTRACT (release N+1 ou posterior, nunca na mesma do expand): DROP COLUMN/TABLE/VIEW/FUNCTION/CONSTRAINT, RENAME,
  SET NOT NULL, ALTER COLUMN … TYPE, REVOKE, estreitar CHECK, mudar argumentos de uma função. Cabeçalho obrigatório
  na 1.ª linha: `-- contract: <o que sai>; expandido em <NNNN>; sem uso desde <commit>`.
Nunca RENAME direto: coluna nova + escrita dupla + contract. Função: assinatura nova em vez de mudar a antiga.
View: CREATE OR REPLACE só acrescenta colunas no fim. Nunca contract em `product_price_history` (Omnibus) nem em
dados fiscais. Linha de base: migrations ≤ 0040 ficam fora da verificação.
```

## Feito quando
- [ ] O documento tem a regra acima, um exemplo completo (renomear uma coluna em 3 releases) e a lista do que o verificador apanha.
- [ ] O script percorre `migrations/NNNN_*.sql` com NNNN > 0040 (linha de base num ficheiro ao lado) e sai com 1 se encontrar um padrão de contract sem o cabeçalho; ignora comentários e o corpo `$$…$$` de funções criadas na mesma migration.
- [ ] Teste novo: `check-migration-compat-test.sh` cobre aditiva (passa), `DROP COLUMN` sem cabeçalho (chumba), com cabeçalho (passa), `RENAME` dentro de comentário (passa) e pasta vazia (passa).

## Prova (um comando)
`infra/scripts/tests/check-migration-compat-test.sh && infra/scripts/check-migration-compat.sh migrations` → esperado: `OK` nos dois.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- —
