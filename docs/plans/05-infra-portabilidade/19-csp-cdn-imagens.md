# 19 — CSP: imagens da CDN em todos os domínios (épico: 05-infra-portabilidade)

**Agente:** agy (Antigravity) — **executor: agy; auditoria e prova: Claude Code** (`security-auditor` + `ux-reviewer`) · **Modelo:** — · **Depende de:** 18 · **Paralelo com:** Rust, BD, infra

## Objetivo
O browser passa a poder carregar as imagens de `https://cdn.ptmarket.pt` em todos os canais, incluindo os domínios white-label das Câmaras, sem abrir mais nada na CSP.

## Pode alterar
- `frontend-web/src/proxy.ts` (editar: só `img-src`) e o teste de `buildCsp` (criar ou editar)

## Não tocar
- As outras diretivas da CSP, HSTS e restantes cabeçalhos — ficam exatamente como estão.
- `backend-rust/**`, `infra/**` — outros cartões (Claude Code).

## Contexto exato (decisão do owner de 01/12; não ler specs)
```
Hoje (proxy.ts, buildCsp): "img-src 'self' blob: data:".
Novo: "img-src 'self' <origem da CDN> blob: data:".
- Origem da CDN = esquema + host de CDN_PUBLIC_URL (variável de servidor, a mesma da API; nunca NEXT_PUBLIC_). Produção: https://cdn.ptmarket.pt. Dev: https://localhost:<porta do edge> (cartão 02).
- Validar antes de usar: só https, só `esquema://host[:porta]`, sem caminho, espaços, ";" ou "," (um valor mal formado nunca pode injetar diretivas). Inválido ou ausente → fica só 'self' (falha fechado: sem imagens, nunca uma CSP aberta).
- Vale para TODOS os Hosts (portal, admin e domínios das Câmaras): a mesma origem, sem lista por tenant.
- Nada de curingas ("*", "https:"), nada em script-src/style-src/connect-src/font-src. `default-src 'self'` mantém-se.
- A API (cartão 18) já devolve os URLs absolutos: usar o valor tal como vem em `<img src>`/`srcset`, com `width` e `height`, `loading="lazy"` fora da primeira dobra e `alt` vindo do produto (WCAG 2.2). Não montar URLs no frontend.
- Sem imagem (lista vazia) continua o marcador tipográfico.
RGPD: as imagens passam a ser pedidas a um domínio da plataforma servido pela Cloudflare também nos sites das Câmaras; sem cookies (`crossorigin` não é preciso; não enviar credenciais).
```

## Feito quando
- [ ] `buildCsp` inclui a origem válida e só essa; o resto da CSP é byte a byte igual ao atual.
- [ ] Teste novo: origem válida presente; `http://cdn…`, `https://cdn.ptmarket.pt/x`, `https://a.pt; script-src *`, valor com espaço e variável ausente → só `'self' blob: data:`.
- [ ] Prova em browser (Claude Code), 375 e 1440 px, em `localhost` e em `demo-camara.localhost` pelo edge: as imagens carregam, 0 erros de CSP na consola, uma imagem de outro domínio é bloqueada.

## Prova (um comando)
`cd frontend-web && npm run verify` → esperado: verde, com os casos novos.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Painel (04/07–09): login de staff e Turnstile continuam a funcionar com a CSP nova. Montra (04/10–12), se já existir: página com e sem imagens.
