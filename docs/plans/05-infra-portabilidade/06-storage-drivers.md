# 06 — Storage: drivers `local` e `s3` atrás do trait (épico: 05-infra-portabilidade)

**Agente:** rust-core · **Modelo:** opus · **Depende de:** 05 · **Paralelo com:** infra/BD; **fila única Rust**

## Objetivo
O `StorageBackend` ganha duas implementações escolhidas por variável de ambiente: `s3` (R2 em produção, zero estado no VPS) e `local` (só dev, servido pelo edge de dev). Nada fica preso ao fornecedor.

## Pode alterar
- `backend-rust/src/storage.rs` → `src/storage/{mod,local,s3}.rs` (mover/criar) · `config.rs`, `state.rs` (editar) · `backend-rust/tests/storage.rs` (criar) · `Cargo.toml` (uma dependência, só depois de aprovada)

## Não tocar
- `backend-rust/src/catalog/**` — a passagem de `/media/…` para o URL da CDN é o cartão 18.
- Ficheiros de `store_verifications` — armazenamento privado próprio (outro bucket e outra credencial); não usar este driver para eles.

## Contexto exato (documento do owner §2, decisão do owner de 01/12; não ler specs)
```
Trait atual: put(key, bytes) / get(key) / delete(key) / ping() (do cartão 05). Sem tipos do fornecedor na API pública.
STORAGE_DRIVER = none (NullStorage, omissão) | local | s3
 local (só development/test): STORAGE_LOCAL_ROOT (pasta absoluta). Escrita atómica (temporário + rename), sem seguir symlinks. É a pasta que o edge de dev serve em /media/* (cartão 02).
 s3: S3_ENDPOINT, S3_REGION (R2 = "auto"), S3_BUCKET, S3_ACCESS_KEY, S3_SECRET_KEY (SecretString). Qualquer S3 compatível (R2, B2, Versity em dev); path-style; timeout 10 s; sem seguir redirects. O put grava Content-Type pela extensão (image/webp) e Cache-Control "public, max-age=31536000, immutable" (o bucket é servido por https://cdn.ptmarket.pt).
 Em staging/production: só `s3`, endpoint só https; `local` e `none` com uploads ativos → erro de arranque.
Chave (validada nos dois drivers antes de qualquer E/S): ^[a-z0-9][a-z0-9/_-]{0,200}\.webp$, sem "//" nem "..".
A BD guarda SÓ a chave relativa (ex.: p/<loja>/<produto>/<uuid>-thumb.webp): nunca um URL, nunca o fornecedor. O URL público monta-se na API com CDN_PUBLIC_URL (cartão 18).
Erros: nunca incluem endpoint, bucket, chave de acesso nem o corpo da resposta do fornecedor.
4 destinos que NUNCA partilham bucket nem credencial: media pública (este, R2), documentos privados, WORM da caixa negra (B2 Object Lock) e backups da BD (Hetzner Storage Box).
Dependência: UM cliente S3. Antes de `cargo add`, propor ao supervisor (nome, manutenção, licença, rustls, peso); ver a documentação atual (Context7); correr `cargo audit`.
Integração contra o S3 de dev (127.0.0.1:7070), bucket `ptmarket-media-dev`, criado uma vez com:
docker compose -f infra/docker-compose.dev.yml exec worm-init aws s3api create-bucket --bucket ptmarket-media-dev
Variáveis S3_TEST_* passadas por quem corre; sem elas o teste de integração é ignorado (não falha).
```

## Feito quando
- [ ] `STORAGE_DRIVER` desconhecido, `s3` com variável em falta, endpoint `http://` ou `local` em production → erro de arranque com o nome da variável e sem valores; o `Debug` de `Config` não mostra `S3_SECRET_KEY`.
- [ ] Teste novo: `storage::roundtrip_local` e `storage::roundtrip_s3` (put → get → delete → get falha → ping ok); `storage::rejects_bad_keys` (`../x.webp`, `/abs.webp`, `a//b.webp`, `A.webp`, `x.svg`, 300 caracteres) nos dois drivers; `storage::errors_do_not_leak` (credencial errada: o erro não contém a chave nem o endpoint).

## Prova (um comando)
`cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api storage` → esperado: verde (com `S3_TEST_*`, inclui o S3 de dev).

## Re-provar (funcionalidades já aprovadas que partilham este código)
- `/health/ready` (05) — `cargo test -p ptmarket-api health` (storage `ok` com `local`, `skipped` com `none`).
