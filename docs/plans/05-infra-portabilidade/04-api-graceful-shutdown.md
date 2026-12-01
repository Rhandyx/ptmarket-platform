# 04 — API: paragem graciosa no SIGTERM (épico: 05-infra-portabilidade)

**Agente:** rust-core · **Modelo:** sonnet · **Depende de:** — · **Paralelo com:** 01, 02, 09, 12; **fila única Rust** (nunca ao mesmo tempo que outro cartão Rust, deste épico ou do 04)

## Objetivo
`docker stop`/`up -d` deixam de cortar pedidos a meio: a API pára de aceitar ligações, acaba os pedidos em curso e sai. Fecha a dívida "API sem graceful shutdown no SIGTERM".

## Pode alterar
- `backend-rust/src/main.rs` (editar) · `backend-rust/src/http/shutdown.rs` (criar) · `backend-rust/src/http/mod.rs` (editar: só `pub mod shutdown;`)
- `backend-rust/src/config.rs` (editar: uma variável) · `backend-rust/tests/shutdown.rs` (criar)

## Não tocar
- `backend-rust/src/catalog/**`, `tenancy/**`, `identity/**`, `openapi.json` — épico 04.
- `workers-go/**` — o worker já trata SIGTERM.

## Contexto exato (não ler specs)
```
Hoje (main.rs): axum::serve(...).with_graceful_shutdown(async { ctrl_c().await }) → só SIGINT; o Docker manda
SIGTERM e mata ao fim de 10 s.
Novo:
- Sinal = SIGTERM ou SIGINT (tokio::signal::unix), o primeiro que chegar. Erro a registar o sinal → erro de
  arranque (nunca .unwrap()).
- Ao receber: marcar `draining` (AtomicBool partilhado, público em http::shutdown; o cartão 05 lê-o para dar 503
  no /health/ready), deixar de aceitar ligações novas, esperar os pedidos em curso.
- Limite: SHUTDOWN_GRACE_SECS (inteiro 1–120, omissão 25; o compose usa stop_grace_period 30s). Passado o limite,
  sair com log `warn` e o n.º de pedidos abandonados; código de saída 0. Um 2.º sinal → sair de imediato.
- Fechar as pools (Postgres, Redis) depois de os pedidos acabarem. Logs `a parar`/`parado`, sem dados de pedidos.
A lógica fica em http::shutdown e recebe o "sinal" como Future, para o teste o disparar sem matar o processo.
```

## Feito quando
- [ ] SIGTERM e SIGINT têm o mesmo efeito; `SHUTDOWN_GRACE_SECS` inválido (0, 121, texto) → erro de arranque com o nome da variável.
- [ ] Teste novo: `shutdown::in_flight_completes` (pedido lento iniciado antes do sinal termina com 200; ligação nova depois do sinal é recusada) e `shutdown::grace_expires` (pedido mais lento que o limite: o servidor sai dentro do limite + 1 s).

## Prova (um comando)
`cd backend-rust && DATABASE_URL=postgres://ptmarket_migrator:dev_migrator@127.0.0.1:5432/ptmarket cargo test -p ptmarket-api shutdown` → esperado: verde.

## Re-provar (funcionalidades já aprovadas que partilham este código)
- Arranque da API — `cargo test -p ptmarket-api config` e a suite completa antes do commit (regra de entrega do índice).
