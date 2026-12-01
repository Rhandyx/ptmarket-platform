# 11 — Backups da BD: dump encriptado + WAL contínuo, com restauro provado (épico: 05-infra-portabilidade)

**Agente:** db-architect · **Modelo:** opus · **Depende de:** 09 · **Paralelo com:** 10, Rust, 12

## Objetivo
Se o VPS desaparecer, a BD recupera-se até ao minuto a partir de um bucket externo. É uma coisa **diferente** do WORM da caixa negra e nunca o substitui.

## Pode alterar
- `infra/backup/{backup-dump.sh,backup-base.sh,wal-archive.sh,restore.sh}`, `infra/scripts/tests/backup-restore-test.sh`, `infra/env/backup.env.example` (criar; só nomes) · `infra/postgres/Dockerfile` (editar: ferramenta de WAL com versão fixada) · `infra/postgres/conf/prod.conf` (editar: só `archive_command`) · `infra/README.md` · `docs/CUSTOS.md`

## Não tocar
- Bucket, credenciais e código do WORM (`WORM_*`, `workers-go/internal/audit/worm.go`) — decisão do owner de 26/11: B2 Object Lock GOVERNANCE, só raízes diárias e eventos críticos.
- `infra/postgres/init/**`, `migrations/**`.

## Contexto exato (documento do owner §3, spec 08 §3.1, spec 12 §3, CUSTOS; não ler specs)
```
Duas camadas, para o mesmo destino S3 compatível (BACKUP_S3_ENDPOINT/_REGION/_BUCKET/_ACCESS_KEY/_SECRET_KEY/_PREFIX), fornecedor à escolha do owner:
 A. Diário: pg_dump -Fc + pg_dumpall --globals-only --no-role-passwords, corrido dentro do contentor do Postgres (a RLS é FORCE: um papel normal não vê tudo; nenhum papel BYPASSRLS novo com LOGIN por rede). Encriptado em fluxo para a chave PÚBLICA do owner (BACKUP_RECIPIENT); nada em claro no disco.
 B. Contínuo (PITR): backup base semanal + archive_command a enviar cada segmento WAL, encriptado com chave pública. Ferramenta: WAL-G (spec 08); confirmar encriptação por chave pública e sintaxe na documentação atual.
A chave PRIVADA nunca está no servidor: fica com o owner (sem ela não há restauro).
Separação: bucket e credencial próprios; nunca o bucket do WORM, o da media nem o dos documentos. Credencial sem apagar, se o fornecedor permitir; a expiração é regra de ciclo de vida do bucket, posta pelo owner na conta.
Retenção por omissão (pergunta ao owner): WAL/PITR 14 dias, dumps diários 30 dias, 1 dump mensal 12 meses.
RGPD: bucket na UE; um dado apagado sai dos backups quando estes expiram; depois de um restauro reaplicam-se os pedidos de apagamento posteriores ao ponto de restauro (vai para o runbook do cartão 17).
O pgaudit NÃO vai para o WORM nem para este backup (decisão do owner): rotação local.
Nunca vão para o bucket: ficheiros .env, chaves, certificados. Falha de um backup: código de saída ≠ 0 + linha de log estruturada; o alerta é ligado no cartão 14.
```

## Feito quando
- [ ] `restore.sh` repõe num Postgres vazio (a) o último dump e (b) um ponto no tempo; recebe a chave privada por caminho na linha de comandos e nunca a copia. `docs/CUSTOS.md` com a estimativa mensal para B2, R2 e Storage Box, datada e marcada "por decidir".
- [ ] Teste novo `backup-restore-test.sh` (S3 de dev, bucket `ptmarket-backup-dev`, par de chaves de teste gerado na hora; tudo removido no fim): dump → restauro → contagens iguais e `audit.audit_verify_chain` sem quebras; base + 3 escritas + PITR para antes da 3.ª → só 2; o objeto no bucket não é legível sem a chave; credencial errada → erro sem imprimir segredos.

## Prova (um comando)
`infra/scripts/tests/backup-restore-test.sh` → esperado: `OK: dump pitr cifrado erro`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Imagem do Postgres — `infra/scripts/dev-check.sh` depois do rebuild (sem `down -v`). Replicação (09) — `pg-replication-test.sh`.
