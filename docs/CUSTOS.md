# Custos recorrentes e manutenção

> Fonte única dos custos fixos da plataforma. Sempre que um cartão traz um serviço pago novo, acrescenta aqui uma linha.
> Valores em estimativa. Confirmar o preço no dia em que se abre cada conta e registar a data.

## Custos mensais

| Serviço | Para quê | Origem | Estimativa/mês | Estado |
|---|---|---|---|---|
| **VPS LigaHosting** (UE, Debian + Docker), 1 | a stack inteira do `infra/docker-compose.prod.yml` (edge, web, api, worker, PgBouncer, Postgres, Redis); descartável (backups na Storage Box, imagens no registo, media no R2) | épico 05 cartões 14/16 (decisão do owner, 01/12/2026) | a confirmar no dia da contratação (registar plano, RAM/disco e preço) | por contratar |
| **2.º VPS temporário** (mesmo fornecedor) | só durante um cutover: standby pelo túnel WireGuard, depois passa a ser o primário e o antigo é apagado | épico 05 cartões 14/17 | preço de 1 VPS × dias de sobreposição (horas a poucos dias por cutover) | quando houver cutover |
| **Cloudflare R2** (bucket da media + domínio `cdn.ptmarket.pt`) | imagens WebP dos produtos, servidas pela CDN (a origem dá 404 a `/media/*`) | épico 05 cartões 06/16/18 | 0 € até 10 GB e 1 M de escritas/mês (depois ≈ 0,015 $/GB/mês; saída para a Internet grátis); confirmar no dia | conta Cloudflare |
| **Registo de imagens** (ghcr.io privado) | imagens api/worker/web/migrate/postgres/backup-shipper por digest | épico 05 cartões 13/15 | 0 € dentro dos limites gratuitos do plano GitHub (armazenamento e transferência); apagar versões antigas | — |
| **Hetzner Storage Box** BX11 (1 TB, UE, SFTP, subcontas, 10 snapshots automáticos) | backups da BD: dump diário + WAL contínuo (PITR), cifrados com a chave pública do owner; independente da Cloudflare e do B2 do WORM | épico 05 cartão 11 (decisão do owner, 01/12/2026) | 3,20 € sem IVA (preço de 05/12/2026 em hetzner.com) | por contratar antes de produção |
| Cloudflare for SaaS | domínios das Câmaras | spec 12 | 0 € até 100 hostnames; depois 0,10 $ por hostname | conta Cloudflare |
| **Backblaze B2 com Object Lock (GOVERNANCE)**, um só bucket da plataforma, com prefixo por tenant | caixa negra: raiz diária e eventos críticos (o pgaudit não vai) | spec 13, épico 02 cartões 09/09a (decisão do owner, 26/11/2026) | 0 € (cabe nos 10 GB gratuitos do B2 durante anos) | por contratar antes de produção |
| Telegram e Discord | alertas imediatos de eventos críticos | épico 02 cartão 09 | 0 € | — |

### WORM: como se chega ao valor (decisão do owner, 26/11/2026)
- **Fornecedor:** Backblaze B2 (compatível com S3, Object Lock em modo GOVERNANCE, nunca COMPLIANCE). É o mesmo fornecedor previsto para os backups (spec 08), mas num bucket e com chaves separadas.
- **Preço:** ≈ 6 $/TB/mês (0,006 $/GB) e os primeiros 10 GB são gratuitos.
- **Volume:**
  - raízes diárias: alguns KB por dia, guardadas 10 anos;
  - eventos críticos e ações de superadmin: poucos por dia, guardados 2 anos;
  - o pgaudit não vai para o WORM: fica no servidor, com rotação.
- **Total:** bem abaixo de 1 GB em vários anos, ou seja 0 € dentro do plano gratuito.
- **Quem paga:** a plataforma. Não há contas de armazenamento para as Câmaras. Um bucket externo por tenant fica como opção futura, desligada por defeito.
- **GOVERNANCE vs COMPLIANCE:** em GOVERNANCE, um administrador da conta B2 com a permissão de bypass consegue apagar antes do prazo. A chave da app nunca tem essa permissão, e a chave mestra da conta B2 fica só com o owner, fora do servidor. Aceite pelo owner em troca de menos responsabilidade e menos atrito.

## Manutenção recorrente

| Tarefa | Frequência | Quem |
|---|---|---|
| Alerta de faturação no Backblaze (ex.: > 5 $/mês) e na Cloudflare | configurar uma vez; rever por mês | owner (contas) |
| Rodar a chave de aplicação do B2 WORM (só leitura e escrita naquele bucket, sem delete nem bypass de governance) | a cada 90 dias | supervisor prepara, owner aplica |
| Confirmar que a raiz diária chegou ao WORM e que o `verify-audit` passa | diário (automático, com alerta se falhar) | worker (cartão 09) |
| Testar a reposição de um backup da BD | por trimestre | supervisor |
| Renovação dos domínios próprios | anual | owner |
| Rever os avisos do host (`ptm-host-check`: disco, pg_wal, backups, teto dos logs do Postgres) e apagar versões antigas de imagens do registo | mensal | supervisor |
