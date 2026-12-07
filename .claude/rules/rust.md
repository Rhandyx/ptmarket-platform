---
paths:
  - "backend-rust/**"
---
# Rust (backend-rust) — specs: 02, 11, 12

- Monólito modular: `identity`, `catalog`, `orders`, `payments`, `fulfillment`, `tenancy`, `admin`. Um módulo nunca lê tabelas de outro; chama a API pública dele.
- Zero `.unwrap()`/`.expect()`/`panic!` fora de testes; devolver `Result<T, AppError>`.
- Dinheiro: `i64` cêntimos ou `rust_decimal::Decimal`; IVA e comissões em bps (`i32`). Arredondamento só no módulo `money`.
- PK = UUIDv7 gerado em Rust (`Uuid::now_v7()`).
- `state.db_replica` para leituras públicas; `state.db_primary` para escritas, checkout, stock, admin.
- SQL só com `sqlx::query!`/`query_as!`. JSONB: passar `serde_json::Value`, nunca string + `::jsonb`.
  Exceções (o migrator não tem EXECUTE/SELECT para o EXPLAIN da macro): chamadas a `audit.*` (schema selado), as views do portal (`portal_stores`, 0021; `portal_products`, `portal_product_variants` e `portal_categories`, 0039; todas de dona `ptmarket_portal`) a função `portal_search_product_ids` (dono `ptmarket_search`, 0040) e as funções `identity_*` (dono `ptmarket_identity`: `session::lookup`, `identity_customer_credentials`) e a `store_set_payout` (dona `ptmarket_identity`, 0042; `payments/payout.rs`, aprovado 07/12) usam `query_scalar`/`query_as` com SQL estático, binds e cast de tipo exato em cada argumento/coluna. Também o `SELECT 1` literal das sondas de saúde (`http/health.rs`, aprovado 05/12). Nenhuma outra sem aprovação do supervisor.
- Stock: desconto atómico `WHERE stock_qty >= $n` + linha em `stock_reservations` na mesma transação (spec 11 D2). `.sqlx/` no git (`cargo sqlx prepare`). Eventos: escrever em `outbox_events` na mesma transação; nunca publicar no Redis a partir de um handler. Caixa negra (spec 13): toda a mutação e toda a recusa 401/403/IDOR grava `audit_events` na mesma transação via `AuditCtx` obrigatório; todo o pedido de utilizador autenticado (incluindo leituras) gera audit_event pelo middleware (leituras via Redis Stream, exceto admin/superadmin e dados pessoais = síncrono).
- Todo o handler com ID verifica dono/tenant (além de RLS) e tem teste anti-IDOR.
- DTOs: `#[serde(deny_unknown_fields)]` + validação; limites de tamanho.
- `StorageBackend` e `SearchBackend` são traits; nada de código preso a um fornecedor.
- Endpoints documentados com `utoipa`; o `openapi.json` é o contrato com o frontend.
- Antes de terminar: só os testes do módulo tocado (`cargo test -p <crate> <módulo>`); o hook já corre `cargo fmt` + `cargo check`.
