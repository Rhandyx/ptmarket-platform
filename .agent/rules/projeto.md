# Alinhamento entre Agentes — PT Market & Loja Portugal

Complementa `CLAUDE.md`, `.agent/rules/00-architecture-core.md`, `.agent/rules/01-financial-legal-pt-es.md`, `.agent/rules/02-frontend-whitelabel.md` e `.claude/rules/frontend.md`.

## 1. Fonte Única de Verdade
- Antes de planear ou executar qualquer tarefa, ler obrigatoriamente `docs/ESTADO.md` e `docs/INFRA_PORTABILIDADE.md` (bem como `CLAUDE.md` e o cartão do épico aplicável em `docs/plans/`).
- Nunca inventar endpoints, campos de base de dados, estados ou rotas que não existam no código atual.
- Consumir a API Rust exclusivamente através do cliente e dos tipos gerados a partir do `openapi.json` (`frontend-web/src/lib/api/schema.d.ts`).

## 2. Papel do Agy (Frontend & Design)
- Foco exclusivo em `frontend-web/`: Next.js, UI/UX, design system (**CSS Modules + `tokens.css`** em `src/styles/tokens.css`), layout responsivo, acessibilidade (**WCAG 2.1 AA / WCAG 2.2 AA**, incluindo `prefers-reduced-motion`, sem `alert()`/`confirm()`/`prompt()`) e ligação aos endpoints existentes da API Rust.
- **Não alterar** backend Rust (`backend-rust/`), workers Go (`workers-go/`), migrações SQL (`migrations/`), `openapi.json`, `docker-compose.yml` nem configurações de infraestrutura (`infra/`) — essa área é gerida pelo **Claude Code**.
- Se for necessário um novo campo, rota ou endpoint na API, parar e listar exatamente o **contrato JSON** necessário (método HTTP, caminho, payload/query, resposta e códigos de erro) para passar ao Claude Code.

## 3. Imagens e Multi-domínio no Frontend
- Nunca fazer *hardcode* de URLs de CDN; construir URLs de imagens combinando `NEXT_PUBLIC_CDN_URL` com o caminho relativo devolvido pela API (ex.: `lojas/42/prod-991.webp`), respeitando a política de CSP (`cdn.ptmarket.pt`).
- Respeitar o suporte multi-domínio (`ptmarket.pt`, `lojaportugal.pt`, domínios próprios de entidades patrocinadoras e `admin.ptmarket.pt`), resolvendo o canal/tenant dinamicamente pelo cabeçalho `Host`.

## 4. Regra de Fecho
- Validar alterações no frontend (`cd frontend-web && npm run typecheck && npm run lint`, e `npm run verify` quando aplicável).
- Sempre que concluir uma página ou componente relevante, atualizar **apenas a secção de Frontend** do `docs/ESTADO.md` com os ficheiros criados/alterados (sem alterar secções de backend/infra geridas pelo Claude Code).
