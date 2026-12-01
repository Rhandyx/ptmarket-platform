# Infraestrutura, Portabilidade e Migração Zero-Downtime

## 1. Estratégia de Servidores (Curto/Médio Prazo)
- **Zero fidelização / Zero dedicados por agora:** devido à inflação atual de hardware/RAM, usar VPS mensais (ex.: Ryzen 9 9950X de baixo custo) tratados como máquinas **100% descartáveis**.
- **Sistema Operativo:** Debian + Docker Compose (sem painéis gráficos de gestão de proxy).
- **Multi-domínio na mesma stack:** `ptmarket.pt` e `lojaportugal.pt` servidos pela mesma instância, com resolução de marca/tenant pelo cabeçalho `Host`.

## 2. Imagens e Ficheiros (Zero Estado Local no VPS)
- **Storage:** Object Storage compatível com S3 (**Cloudflare R2** no arranque).
- **Pipeline obrigatório no Backend Rust:**
  1. Receber upload em memória ou `/tmp`.
  2. Converter para **WebP** em 2 tamanhos (thumbnail + principal ~130 KB).
  3. Apagar imediatamente o ficheiro original.
  4. Enviar via API S3 usando variáveis de ambiente (`S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `CDN_PUBLIC_URL`).
- **Base de dados agnóstica:** guardar **apenas o caminho relativo** (ex.: `lojas/42/prod-991.webp`), nunca o URL completo.
- **Cache Edge:** servir via subdomínio Cloudflare (`cdn.ptmarket.pt`) com `Cache-Control: public, max-age=31536000, immutable` e nomes com hash/UUID.

## 3. Requisitos de Código para Migração Zero-Downtime
- **Imagens Docker pré-compiladas:** build fora do VPS (local ou GitHub Actions) e push para `ghcr.io`. Deploy no VPS = `docker compose pull && docker compose up -d`.
- **Proxy em código:** `Caddyfile` ou `nginx.conf` versionado no Git + **Cloudflare Origin Certificates** (troca de IP via Proxy Cloudflare em segundos).
- **Redis 100% descartável:** apenas cache e rate-limiting. Sessões persistentes (refresh tokens), carrinhos e encomendas vivem no PostgreSQL.
- **Backend Rust (Axum):** implementar `SIGTERM` *graceful shutdown* + endpoints `/health/live` e `/health/ready` (valida Postgres, Redis e S3).
- **PostgreSQL:** `wal_level = replica`, **PgBouncer** no `docker-compose.yml` (para `PAUSE` no cutover), migrações SQL retrocompatíveis (*expand & contract*) e backups automáticos externos (`pg_dump` / WAL para R2 ou Storage Box).
