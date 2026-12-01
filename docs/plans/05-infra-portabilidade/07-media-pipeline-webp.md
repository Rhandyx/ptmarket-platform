# 07 — Media: pipeline de imagem para WebP (sem rota HTTP) (épico: 05-infra-portabilidade)

**Agente:** rust-core · **Modelo:** opus · **Depende de:** 06, 18 · **Paralelo com:** infra/BD; **fila única Rust**

## Objetivo
Uma função recebe os bytes de uma fotografia, grava as três variantes WebP no storage e devolve as três **chaves relativas** a guardar na BD (a API transforma-as no URL da CDN, cartão 18). A rota de upload é do épico de backoffice.

## Pode alterar
- `backend-rust/src/media/{mod,process,keys}.rs` (criar) · `src/lib.rs` (editar: `pub mod media;`) · `backend-rust/tests/media.rs` + `tests/fixtures/media/*` (criar) · `Cargo.toml` (só dependências aprovadas)

## Não tocar
- `backend-rust/src/catalog/**`, `http/**`, `openapi.json` — sem rotas novas; sem escrita na BD.
- `migrations/**` — `products.images` (JSONB) não muda de forma.

## Contexto exato (documento do owner §2, decisão de 01/12, spec 12 §3 Uploads; não ler specs)
```
Entrada: bytes em memória (nunca /tmp), ≤ 10 MB. Formato pelo conteúdo (magic bytes), nunca pela extensão nem pelo Content-Type: JPEG, PNG ou WebP estático. Tudo o resto (SVG, GIF, animados, HEIC, PDF, poliglotas) → recusado.
Antes de descodificar: ler só o cabeçalho; largura e altura ≤ 8000 e ≤ 40 MP (bomba de descompressão).
Descodificar → aplicar a orientação EXIF → deitar fora TODOS os metadados (EXIF, GPS, ICC, XMP) → reencodar.
Variantes (decisão do owner: mantêm-se as 3; largura máxima, sem ampliar, proporção mantida): thumb 300, card 800, full 1600. WebP com perdas; `full` ≤ ~130 KB (baixar a qualidade de 80 até 50; se não chegar, fica a 50). O original nunca é gravado.
CPU: em `spawn_blocking`, no máximo 2 em simultâneo (semáforo); espera > 2 s → erro "ocupado" (o chamador dá 503).
Chave: p/<store_id>/<product_id>/<uuid_v7>-<thumb|card|full>.webp (nome gerado, único e imutável: a CDN guarda-o 1 ano; o nome original nunca é usado; formato das chaves = cartão 06).
Saída: { thumb, card, full: "<chave relativa>", width, height (da full) } — sem "/media/", sem domínio, sem URL. É a forma que o `catalog::dto` passa a aceitar (cartão 18); width/height servem o `<img width height>` (WCAG/CLS).
Gravação: 3 `put`; se algum falhar, apagar os já gravados e devolver erro (nunca um conjunto incompleto).
A confirmar na documentação atual (Context7): se a crate `image` codifica WebP COM perdas; se só sem perdas, propor ao supervisor UMA crate de encoder (manutenção, licença, código nativo) antes de `cargo add`. AVIF fica de fora.
```

## Feito quando
- [ ] `media::process_and_store(storage, store_id, product_id, bytes)` devolve as 3 chaves; cada uma passa a validação de chave do cartão 06 e é aceite pelo `catalog::dto` do cartão 18; nenhum erro inclui bytes do ficheiro nem o nome original.
- [ ] Teste novo: `media::jpeg_with_gps_is_stripped`, `media::orientation_applied`, `media::no_upscale`, `media::rejects` (SVG, GIF animado, PNG de 20000×20000 só no cabeçalho, ficheiro truncado, 11 MB, HTML com extensão .jpg), `media::partial_put_rolls_back` (storage falso que falha no 3.º put: ficam 0 objetos).

## Prova (um comando)
`cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api media` → esperado: verde.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Catálogo público (04/05 + 18) — `cargo test -p ptmarket-api catalog`.
