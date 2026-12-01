# 08 — REMOVIDO (decisão do owner, 01/12/2026) (épico: 05-infra-portabilidade)

O proxy `/media/*` no próprio domínio não se faz. O owner decidiu servir as imagens diretamente de `https://cdn.ptmarket.pt` (bucket R2), com a CSP alargada em todos os domínios.

O que substitui este cartão:
- **06** — drivers de storage (`s3` em produção; `local` só em dev).
- **18** — API do catálogo: chave relativa na BD → URL da CDN a partir de `CDN_PUBLIC_URL`.
- **19** — CSP `img-src 'self' https://cdn.ptmarket.pt` (executor: agy).
- **02** — em dev, o edge serve a pasta do driver local em `/media/*` (faz de CDN de dev).

Não executar. O número 08 não é reutilizado.
