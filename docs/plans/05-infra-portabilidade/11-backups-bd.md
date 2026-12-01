# 11 — Backups da BD: dump encriptado + WAL contínuo para a Storage Box, com restauro provado (épico: 05-infra-portabilidade)

**Agente:** db-architect · **Modelo:** opus · **Depende de:** 09 · **Paralelo com:** 10, Rust, 12

## Objetivo
Se o VPS desaparecer, a BD recupera-se até ao minuto a partir de uma Hetzner Storage Box. É uma coisa **diferente** do WORM da caixa negra e nunca o substitui.

## Pode alterar
- `infra/backup/{backup-dump.sh,backup-base.sh,wal-archive.sh,prune.sh,restore.sh}`, `infra/scripts/tests/backup-restore-test.sh`, `infra/env/backup.env.example` (criar; só nomes) · `infra/postgres/Dockerfile` (editar: ferramenta de WAL com versão fixada) · `infra/postgres/conf/prod.conf` (editar: só `archive_command`) · `infra/README.md` · `docs/CUSTOS.md`

## Não tocar
- Bucket, credenciais e código do WORM (`WORM_*`, `workers-go/internal/audit/worm.go`) — decisão do owner de 26/11: B2 Object Lock GOVERNANCE, só raízes diárias e eventos críticos.
- `infra/postgres/init/**`, `migrations/**`.

## Contexto exato (decisões do owner de 01/12, spec 08 §3.1, spec 12 §3; não ler specs)
```
Destino: Hetzner Storage Box (UE), independente da Cloudflare e do B2 do WORM. NÃO é S3: acesso por SSH/SFTP. Variáveis: BACKUP_SFTP_HOST, _PORT, _USER, _PATH. Autenticação por chave SSH própria deste uso (ficheiro em /etc/ptmarket, 0600, nunca no git), numa subconta limitada à pasta dos backups; `known_hosts` fixado (nunca StrictHostKeyChecking=no).
 A. Diário: pg_dump -Fc + pg_dumpall --globals-only --no-role-passwords, corrido dentro do contentor do Postgres (a RLS é FORCE: um papel normal não vê tudo; nenhum papel BYPASSRLS novo com LOGIN por rede). Encriptado em fluxo para a chave PÚBLICA do owner (BACKUP_RECIPIENT); nada em claro no disco.
 B. Contínuo (PITR): backup base semanal + archive_command a enviar cada segmento WAL, encriptado com chave pública. Ferramenta: WAL-G (spec 08); confirmar na documentação atual o armazenamento por SSH e a encriptação por chave pública; se não servir, propor a alternativa ao supervisor antes de a instalar.
Chave PRIVADA de restauro: offline, no cofre pessoal do owner. Nunca no repo, nunca no VPS, nunca na conversa.
Retenção (decisão do owner): PITR 14 dias · dumps diários 30 dias · 1 dump mensal durante 12 meses. A Storage Box não tem regras de ciclo de vida: `prune.sh` apaga o que passou do prazo (e só dentro de BACKUP_SFTP_PATH). Proteção contra um VPS comprometido que apague tudo: snapshots automáticos da Storage Box, ligados pelo owner na conta (checklist no README).
RGPD: dados na UE; um dado apagado sai dos backups quando estes expiram (máx. 12 meses); depois de um restauro reaplicam-se os pedidos de apagamento posteriores ao ponto de restauro (vai para o runbook do cartão 17).
O pgaudit NÃO vai para o WORM nem para este backup (decisão do owner): rotação local.
Nunca vão para a Storage Box: ficheiros .env, chaves, certificados. Falha de um backup ou do prune: código de saída ≠ 0 + linha de log estruturada; o alerta é ligado no cartão 14.
```

## Feito quando
- [ ] `restore.sh` repõe num Postgres vazio (a) o último dump e (b) um ponto no tempo; recebe a chave privada por caminho na linha de comandos e nunca a copia. `docs/CUSTOS.md`: linha "Hetzner Storage Box" com o valor do dia e a data.
- [ ] Teste novo `backup-restore-test.sh` (servidor SFTP descartável em contentor, par de chaves de teste gerado na hora; tudo removido no fim): dump → restauro → contagens iguais e `audit.audit_verify_chain` sem quebras; base + 3 escritas + PITR para antes da 3.ª → só 2; o ficheiro no destino não é legível sem a chave; `prune.sh` com datas simuladas mantém 14 d de WAL, 30 diários e 12 mensais e não toca fora da pasta; chave SSH errada ou host desconhecido → erro sem imprimir segredos.

## Prova (um comando)
`infra/scripts/tests/backup-restore-test.sh` → esperado: `OK: dump pitr cifrado prune erro`.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Imagem do Postgres — `infra/scripts/dev-check.sh` depois do rebuild (sem `down -v`). Replicação (09) — `pg-replication-test.sh`.
