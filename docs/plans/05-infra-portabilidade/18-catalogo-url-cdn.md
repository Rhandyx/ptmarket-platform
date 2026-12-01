# 18 — Catálogo: chave relativa na BD → URL da CDN (`CDN_PUBLIC_URL`) (épico: 05-infra-portabilidade)

**Agente:** rust-core · **Modelo:** opus · **Depende de:** 06 · **Paralelo com:** infra/BD; **fila única Rust** (06 → 18 → 07)

## Objetivo
A API do catálogo deixa de exigir `/media/…`: lê da BD a chave relativa de cada imagem e devolve o URL público montado com `CDN_PUBLIC_URL` (decisão do owner de 01/12: `cdn.ptmarket.pt` direto).

## Pode alterar
- `backend-rust/src/catalog/{dto,http}.rs`, `src/config.rs`, `src/state.rs` (editar) · `backend-rust/tests/catalog_http.rs` (editar) · `backend-rust/openapi.json` (regenerar: só descrições dos campos de imagem)

## Não tocar
- `backend-rust/src/tenancy/portal/**`, `migrations/**`, as views do portal — a coluna `products.images` e a leitura não mudam.
- `frontend-web/**` (agy; a CSP é o cartão 19) e `infra/scripts/dev-seed-montra.sql` (se tiver valores `/media/…`, reportar; não editar).

## Contexto exato (decisão do owner de 01/12 + estado atual do código; não ler specs)
```
Hoje (catalog/dto.rs): `media_path` só aceita valores que começam por "/media/", sem "..", "\", espaços nem controlo, ≤ 512; uma entrada de `images` só conta se tiver `thumb`, `card` e `full` válidos; o resto é ignorado.
Novo:
- Valor na BD = chave relativa: ^[a-z0-9][a-z0-9/_-]{0,200}\.webp$, sem "//" nem ".." (a mesma regra do storage, cartão 06; reutilizar a função, não copiar a regex). Qualquer outra forma (URL absoluto, "/media/…", "//host", "javascript:", esquema, espaços) → entrada ignorada, como hoje.
- Resposta: thumb/card/full = CDN_PUBLIC_URL + "/" + chave (concatenação simples: a chave validada não precisa de escape). Os nomes dos campos do contrato não mudam; passam a ser URLs absolutos https.
- CDN_PUBLIC_URL (Config, validado no arranque): só https; host obrigatório; sem utilizador/password, query nem fragmento; caminho opcional sem "..", "//" nem barra final (normalizar); ≤ 200 caracteres. Inválido → erro de arranque com o nome da variável. Obrigatório em staging/production. Em development/test pode faltar: sem ele a lista de imagens sai vazia (a montra mostra o marcador tipográfico).
  Produção: https://cdn.ptmarket.pt · dev: https://localhost:<porta do edge>/media (cartão 02).
- Nunca devolver um URL para outro host que não o de CDN_PUBLIC_URL (a CSP do cartão 19 só autoriza esse).
- As três variantes continuam obrigatórias (thumb, card, full).
```

## Feito quando
- [ ] `Config`: `http://`, `https://u:p@cdn…`, `https://cdn…/a/../b`, `https://cdn…?x=1`, vazio em production → erro de arranque; `https://cdn.ptmarket.pt/` normaliza para sem barra final.
- [ ] Teste novo/atualizado em `dto`: chave válida → `https://cdn.ptmarket.pt/p/…-thumb.webp`; `/media/a/t.webp`, `https://x.invalid/t.webp`, `javascript:alert(1)`, `p/../etc.webp`, `//x.invalid/t.webp`, entrada sem `full` → ignoradas; sem `CDN_PUBLIC_URL` → lista vazia. `catalog_http` prova o URL numa resposta real e que um produto de outro canal continua 404 (anti-IDOR intacto).

## Prova (um comando)
`cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api catalog` → esperado: verde.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Rotas `/api/v1/catalog/*` (04/05) — `cargo test -p ptmarket-api --test catalog_http`; contrato — o `openapi.json` só muda nas descrições (o supervisor corre `npm run gen:api` com o agy parado).
