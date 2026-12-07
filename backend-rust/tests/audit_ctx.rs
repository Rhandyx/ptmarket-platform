//! `AuditCtx` obrigatório (spec 13 §3.1–3.2) contra o Postgres real: o ator chega ao L1 (trigger),
//! morre com a transação, `audit::record` grava na mesma transação (máscara, rollback, anti-IDOR)
//! e a cadeia continua contígua quando duas transações REPEATABLE READ competem pela cabeça.
//!
//! As pools da app fazem `SET ROLE ptmarket_app` em cada ligação nova. As leituras de eventos são
//! feitas como app dentro de uma `TenantTx` (política `tenant_read`) e, desde a 0038, como admin
//! sem impersonação (`store_scope_read` é fail-closed por loja).
//!
//! Leituras de `audit.*` sem `query!`: a verificação em compilação (EXPLAIN) corre como o migrator,
//! que a selagem deixou sem privilégios em `audit.*`. SQL estático, tudo por parâmetro.

#[path = "support/real_admin.rs"]
mod real_admin;
use std::net::IpAddr;

use ptmarket_api::{
    audit::{ActorType, AuditCtx, AuditEvent, Outcome, record},
    error::AppError,
    identity::rbac::StoreScope,
    tenancy::{
        TenantId, TenantTx, begin_tenant_tx,
        db::{begin_platform_tx, begin_store_tx},
    },
};
use sqlx::{
    PgConnection, PgPool, Postgres,
    pool::PoolOptions,
    postgres::{PgConnectOptions, PgPoolOptions},
};
use uuid::Uuid;

type TestResult = anyhow::Result<()>;
/// actor_type, actor_id, request_id, host(ip), tenant_id
type L1Row = (
    String,
    Option<Uuid>,
    Option<Uuid>,
    Option<String>,
    Option<Uuid>,
);
/// actor_type, actor_id, request_id, outcome, changes, tenant_id
type RecordRow = (
    String,
    Option<Uuid>,
    Option<Uuid>,
    String,
    Option<serde_json::Value>,
    Option<Uuid>,
);

/// Mutação da app sem `app.actor_type` (0010).
const NO_ACTOR: &str = "PTA01";
/// Falha de serialização (REPEATABLE READ / SERIALIZABLE): o chamador repete a transação.
const SERIALIZATION_FAILURE: &str = "40001";

async fn app_pool(
    opts: &PoolOptions<Postgres>,
    conn: &PgConnectOptions,
    max: u32,
) -> sqlx::Result<PgPool> {
    opts.clone()
        .max_connections(max)
        .after_connect(|c, _meta| {
            Box::pin(async move {
                sqlx::query!("SET ROLE ptmarket_app").execute(c).await?;
                Ok(())
            })
        })
        .connect_with(conn.clone())
        .await
}

/// Como `app_pool`, mas todas as transações em REPEATABLE READ.
async fn app_pool_repeatable_read(
    opts: &PoolOptions<Postgres>,
    conn: &PgConnectOptions,
    max: u32,
) -> sqlx::Result<PgPool> {
    opts.clone()
        .max_connections(max)
        .after_connect(|c, _meta| {
            Box::pin(async move {
                sqlx::query!("SET ROLE ptmarket_app")
                    .execute(&mut *c)
                    .await?;
                sqlx::query!("SET default_transaction_isolation = 'repeatable read'")
                    .execute(&mut *c)
                    .await?;
                Ok(())
            })
        })
        .connect_with(conn.clone())
        .await
}

async fn owner_pool(opts: &PoolOptions<Postgres>, conn: &PgConnectOptions) -> sqlx::Result<PgPool> {
    opts.clone()
        .max_connections(1)
        .connect_with(conn.clone())
        .await
}

/// Tenant do canal nacional do país `country` (as lojas dos testes nascem lá: cartão 03/13; um só
/// por país, 0035: A é o PT e B o ES).
async fn seed_tenant(owner: &PgPool, slug: &str, country: &str) -> sqlx::Result<TenantId> {
    let id = Uuid::now_v7();
    let domain = format!("{slug}.test.invalid");
    sqlx::query!(
        "INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code)
         VALUES ($1, $2, $3, $4, 'national_portal', $5)",
        id,
        slug,
        domain,
        slug,
        country
    )
    .execute(owner)
    .await?;
    Ok(TenantId::for_tests(id))
}

async fn insert_store(conn: &mut PgConnection, tenant: TenantId, slug: &str) -> sqlx::Result<Uuid> {
    insert_store_with_id(conn, tenant, Uuid::now_v7(), slug).await
}

async fn insert_store_with_id(
    conn: &mut PgConnection,
    tenant: TenantId,
    id: Uuid,
    slug: &str,
) -> sqlx::Result<Uuid> {
    sqlx::query!(
        "INSERT INTO stores (id, tenant_id, name, slug, legal_name, nif, iban, email)
         VALUES ($1, $2, $3, $4, $5, '500000000', 'PT50000000000000000000000', 'loja@test.invalid')",
        id,
        tenant.as_uuid(),
        slug,
        slug,
        slug
    )
    .execute(conn)
    .await?;
    Ok(id)
}

fn merchant(ip: Option<IpAddr>) -> AuditCtx {
    AuditCtx::for_tests(ActorType::Merchant, Some(Uuid::now_v7()), None, ip)
}

fn sqlstate(e: &sqlx::Error) -> Option<String> {
    e.as_database_error()
        .and_then(|d| d.code())
        .map(|c| c.into_owned())
}

fn app_error_sqlstate(e: &AppError) -> Option<String> {
    match e {
        AppError::Internal(inner) => inner.downcast_ref::<sqlx::Error>().and_then(sqlstate),
        _ => None,
    }
}

fn event(action: &'static str, changes: Option<serde_json::Value>) -> AuditEvent {
    AuditEvent {
        action,
        target_type: Some("store"),
        target_id: Some(Uuid::now_v7().to_string()),
        outcome: Outcome::Success,
        reason: None,
        changes,
        store_id: None,
    }
}

/// Valores antigos de `app.actor_type`, `app.impersonator_id`, `app.actor_id` e `app.session_id`.
type ViewGucs = (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
);

/// Leitura na MESMA transação que escreveu com outro ator: vista do admin real `adm` (0041: super_admin
/// com sessão da plataforma com MFA) só para a leitura. Devolve os GUCs antigos para `restore_view`.
// 0038/0041: a auditoria é fail-closed por loja; ler como admin real sem impersonação.
async fn admin_view(tx: &mut TenantTx, adm: &AuditCtx) -> sqlx::Result<ViewGucs> {
    let old: ViewGucs = sqlx::query_as(
        "SELECT current_setting('app.actor_type', true), current_setting('app.impersonator_id', true),
                current_setting('app.actor_id', true), current_setting('app.session_id', true)",
    )
    .fetch_one(&mut **tx)
    .await?;
    sqlx::query(
        "SELECT set_config('app.actor_type', 'admin', true), set_config('app.impersonator_id', '', true),
                set_config('app.actor_id', $1::text, true), set_config('app.session_id', $2::text, true)",
    )
    .bind(adm.actor_id().map(|u| u.to_string()))
    .bind(adm.session_id().map(|u| u.to_string()))
    .execute(&mut **tx)
    .await?;
    Ok(old)
}

/// Repõe o ator da transação depois de `admin_view`.
async fn restore_view(tx: &mut TenantTx, old: ViewGucs) -> sqlx::Result<()> {
    sqlx::query(
        "SELECT set_config('app.actor_type', coalesce($1, ''), true),
                set_config('app.impersonator_id', coalesce($2, ''), true),
                set_config('app.actor_id', coalesce($3, ''), true),
                set_config('app.session_id', coalesce($4, ''), true)",
    )
    .bind(old.0)
    .bind(old.1)
    .bind(old.2)
    .bind(old.3)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

async fn count_event(tx: &mut TenantTx, id: Uuid) -> sqlx::Result<i64> {
    sqlx::query_scalar("SELECT count(*) FROM audit.audit_events WHERE id = $1")
        .bind(id)
        .fetch_one(&mut **tx)
        .await
}

async fn backend_pid(conn: &mut PgConnection) -> sqlx::Result<i32> {
    sqlx::query_scalar!(r#"SELECT pg_backend_pid() AS "pid!""#)
        .fetch_one(conn)
        .await
}

/// Transação de uma loja nova (`app.store_id` = o id gerado aqui, 0035): (tx, id da loja).
async fn store_tx(
    app: &PgPool,
    tenant: TenantId,
    ctx: &AuditCtx,
) -> anyhow::Result<(TenantTx, Uuid)> {
    let id = Uuid::now_v7();
    let tx = begin_store_tx(app, &StoreScope::for_tests(tenant, id), ctx).await?;
    Ok((tx, id))
}

/// Na mesma ligação, uma transação crua só com o tenant e a loja (sem ator): o INSERT tem de falhar
/// com PTA01 (a loja vai no contexto para a RLS da 0035 não recusar antes do trigger L1).
async fn insert_without_actor_fails(app: &PgPool, tenant: TenantId, slug: &str) -> TestResult {
    let mut tx = app.begin().await?;
    let t = tenant.as_uuid().to_string();
    let id = Uuid::now_v7();
    let store = id.to_string();
    sqlx::query!(
        "SELECT set_config('app.current_tenant_id', $1, true) AS tenant_id,
                set_config('app.store_id', $2, true) AS store_id",
        t,
        store
    )
    .fetch_one(&mut *tx)
    .await?;
    let actor = sqlx::query_scalar!("SELECT current_setting('app.actor_type', true)")
        .fetch_one(&mut *tx)
        .await?;
    assert!(actor.unwrap_or_default().is_empty(), "o ator sobreviveu");
    let res = insert_store_with_id(&mut tx, tenant, id, slug).await;
    assert_eq!(
        res.as_ref().err().and_then(sqlstate).as_deref(),
        Some(NO_ACTOR),
        "esperado PTA01, obtido {res:?}"
    );
    tx.rollback().await?;
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn l1_event_carries_ctx_and_actor_dies_with_tx(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let owner = owner_pool(&opts, &conn).await?;
    let a = seed_tenant(&owner, "nacional-a", "PT").await?;
    // Uma só ligação: depois da transação, a query seguinte reutiliza-a.
    let app = app_pool(&opts, &conn, 1).await?;
    let pid_before = backend_pid(&mut *app.acquire().await?).await?;

    let ip: IpAddr = "203.0.113.7".parse()?;
    let ctx = merchant(Some(ip));
    let (mut tx, store_id) = store_tx(&app, a, &ctx).await?;
    insert_store_with_id(&mut tx, a, store_id, "a1").await?;
    let target = store_id.to_string();
    let (actor_type, actor_id, request_id, ev_ip, tenant_id): L1Row = sqlx::query_as(
        "SELECT actor_type::text, actor_id, request_id, host(ip), tenant_id
         FROM audit.audit_events WHERE action = 'stores.insert' AND target_id = $1",
    )
    .bind(target)
    .fetch_one(&mut *tx)
    .await?;
    assert_eq!(actor_type, "merchant");
    assert_eq!(actor_id, ctx.actor_id());
    assert_eq!(request_id, Some(ctx.request_id()));
    assert_eq!(ev_ip.as_deref(), Some("203.0.113.7"));
    assert_eq!(tenant_id, Some(a.as_uuid()));
    tx.commit().await?;

    // Depois do COMMIT: mesma ligação, sem ator.
    assert_eq!(backend_pid(&mut *app.acquire().await?).await?, pid_before);
    insert_without_actor_fails(&app, a, "sem-ator-1").await?;

    // Depois do ROLLBACK: idem.
    let (mut tx, a2) = store_tx(&app, a, &ctx).await?;
    insert_store_with_id(&mut tx, a, a2, "a2").await?;
    tx.rollback().await?;
    assert_eq!(backend_pid(&mut *app.acquire().await?).await?, pid_before);
    insert_without_actor_fails(&app, a, "sem-ator-2").await?;

    // E fora de qualquer transação explícita também.
    let mut c = app.acquire().await?;
    let res = insert_store(&mut c, a, "sem-ator-3").await;
    assert!(res.is_err(), "INSERT sem ator passou: {res:?}");
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn record_writes_masked_event_in_same_tx_and_respects_tenant(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let owner = owner_pool(&opts, &conn).await?;
    let a = seed_tenant(&owner, "nacional-a", "PT").await?;
    let b = seed_tenant(&owner, "nacional-b", "ES").await?;
    let app = app_pool(&opts, &conn, 2).await?;
    let adm = real_admin::real_admin(&app).await?;

    // Evento semântico com segredos: sai mascarado.
    let ctx = merchant(None);
    let changes = serde_json::json!({
        "password": "hunter2-secreta",
        "iban": "PT50000201231234567890154",
        "nested": { "note": "conta PT50 0002 0123 1234 5678 9015 4", "plan": "pro" }
    });
    let mut tx = begin_tenant_tx(&app, a, &ctx).await?;
    assert!(!ctx.is_recorded());
    let id = record(&mut tx, event("store.settings_changed", Some(changes))).await?;
    assert!(!ctx.is_recorded(), "a marca só vale depois do COMMIT");
    let old = admin_view(&mut tx, &adm).await?;
    let (actor_type, actor_id, request_id, outcome, changes, tenant_id): RecordRow =
        sqlx::query_as(
            "SELECT actor_type::text, actor_id, request_id, outcome::text, changes, tenant_id
             FROM audit.audit_events WHERE id = $1",
        )
        .bind(id)
        .fetch_one(&mut *tx)
        .await?;
    restore_view(&mut tx, old).await?;
    tx.commit().await?;
    assert!(ctx.is_recorded(), "COMMIT tem de marcar o AuditCtx");
    assert_eq!(actor_type, "merchant");
    assert_eq!(actor_id, ctx.actor_id());
    assert_eq!(request_id, Some(ctx.request_id()));
    assert_eq!(outcome, "success");
    assert_eq!(tenant_id, Some(a.as_uuid()));
    let stored = changes.unwrap_or_default();
    let text = stored.to_string();
    assert!(!text.contains("hunter2"), "password por mascarar: {text}");
    assert!(
        !text.contains("PT50000201231234567890154") && !text.contains("9015 4"),
        "IBAN por mascarar: {text}"
    );
    assert_eq!(stored["nested"]["plan"], "pro", "o resto fica intacto");

    // Rollback não deixa evento.
    let ctx_rb = merchant(None);
    let mut tx = begin_tenant_tx(&app, a, &ctx_rb).await?;
    let rb_id = record(&mut tx, event("store.settings_changed", None)).await?;
    let old = admin_view(&mut tx, &adm).await?;
    assert_eq!(count_event(&mut tx, rb_id).await?, 1);
    restore_view(&mut tx, old).await?;
    tx.rollback().await?;
    assert!(!ctx_rb.is_recorded(), "rollback não pode marcar");
    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    assert_eq!(
        count_event(&mut tx, rb_id).await?,
        0,
        "rollback deixou evento"
    );
    assert_eq!(count_event(&mut tx, id).await?, 1);
    tx.rollback().await?;

    // Anti-IDOR: o tenant B não lê o evento de A.
    let mut tx = begin_tenant_tx(&app, b, &adm).await?;
    assert_eq!(count_event(&mut tx, id).await?, 0, "B leu o evento de A");
    tx.rollback().await?;

    // Plataforma (sem tenant): job de sistema grava; nenhum tenant o lê.
    // `AuditCtx::system` é `pub(crate)` (07b): aqui um ator `system` de teste.
    let sys = AuditCtx::for_tests(ActorType::System, None, None, None);
    let mut ptx = begin_platform_tx(&app, &sys).await?;
    let pid = record(&mut ptx, event("platform.job_ran", None)).await?;
    ptx.commit().await?;
    assert!(sys.is_recorded());
    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    assert_eq!(count_event(&mut tx, pid).await?, 0);
    tx.rollback().await?;
    Ok(())
}

/// Uma tentativa: abre, grava, confirma. O erro volta tal e qual (o chamador decide se repete).
async fn record_once(app: &PgPool, tenant: TenantId, ctx: &AuditCtx) -> Result<Uuid, AppError> {
    let mut tx = begin_tenant_tx(app, tenant, ctx).await?;
    let id = record(&mut tx, event("store.ping", None)).await?;
    tx.commit().await?;
    Ok(id)
}

/// Repete a transação inteira só em 40001 (máx. 5 tentativas).
async fn record_with_retry(
    app: &PgPool,
    tenant: TenantId,
    ctx: &AuditCtx,
) -> Result<(Uuid, u32), AppError> {
    let mut attempt = 1;
    loop {
        match record_once(app, tenant, ctx).await {
            Ok(id) => return Ok((id, attempt)),
            Err(e)
                if attempt < 5
                    && app_error_sqlstate(&e).as_deref() == Some(SERIALIZATION_FAILURE) =>
            {
                attempt += 1;
            }
            Err(e) => return Err(e),
        }
    }
}

#[sqlx::test(migrations = "../migrations")]
async fn chain_race_in_repeatable_read_retries_and_stays_contiguous(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let owner = owner_pool(&opts, &conn).await?;
    let a = seed_tenant(&owner, "nacional-a", "PT").await?;
    let app = app_pool_repeatable_read(&opts, &conn, 2).await?;
    let adm = real_admin::real_admin(&app).await?;

    // Cadeia já iniciada (cabeça existe).
    record_once(&app, a, &merchant(None)).await?;

    // T1 e T2 tiram o snapshot antes de qualquer escrita na cadeia.
    let ctx1 = merchant(None);
    let ctx2 = merchant(None);
    let mut t1 = begin_tenant_tx(&app, a, &ctx1).await?;
    let mut t2 = begin_tenant_tx(&app, a, &ctx2).await?;
    record(&mut t1, event("store.ping", None)).await?;
    // T2 bloqueia na cabeça (FOR UPDATE) até T1 confirmar; depois recebe 40001.
    let racer = tokio::spawn(async move {
        let res = record(&mut t2, event("store.ping", None)).await;
        (t2, res)
    });
    t1.commit().await?;
    let (t2, res) = racer.await?;
    assert_eq!(
        res.as_ref().err().and_then(app_error_sqlstate).as_deref(),
        Some(SERIALIZATION_FAILURE),
        "esperado 40001, obtido {res:?}"
    );
    assert!(!ctx2.is_recorded(), "falhou: não pode ficar marcado");
    t2.rollback().await?;

    // O chamador repete a transação inteira: passa.
    let (_, attempts) = record_with_retry(&app, a, &ctx2).await?;
    assert_eq!(attempts, 1);
    assert!(ctx2.is_recorded());

    // Mais corridas em paralelo, todas com repetição.
    let mut jobs = Vec::new();
    for _ in 0..4 {
        let app = app.clone();
        jobs.push(tokio::spawn(async move {
            record_with_retry(&app, a, &merchant(None)).await
        }));
    }
    for j in jobs {
        j.await??;
    }

    // Cadeia contígua e sem repetidos: tenants.insert (L1, 'db' do seed) + inicial + T1 + T2 repetida + 4.
    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    let a_uuid = a.as_uuid();
    let seqs: Vec<i64> = sqlx::query_scalar(
        "SELECT chain_seq FROM audit.audit_events
         WHERE chain_key = $1 AND retention_class = 'standard'
         ORDER BY chain_seq",
    )
    .bind(a_uuid)
    .fetch_all(&mut *tx)
    .await?;
    tx.rollback().await?;
    let expected: Vec<i64> = (1..=i64::try_from(seqs.len())?).collect();
    assert_eq!(seqs, expected, "cadeia com buracos ou repetidos");
    assert_eq!(seqs.len(), 8);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn record_rejects_oversized_event_without_truncating(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let owner = owner_pool(&opts, &conn).await?;
    let a = seed_tenant(&owner, "nacional-a", "PT").await?;
    let app = app_pool(&opts, &conn, 1).await?;
    let adm = real_admin::real_admin(&app).await?;
    let ctx = merchant(None);
    let mut tx = begin_tenant_tx(&app, a, &ctx).await?;

    // changes > 64 KiB → Validation (nada gravado; a transação continua utilizável).
    let big = serde_json::json!({ "blob": "x".repeat(64 * 1024) });
    let res = record(&mut tx, event("store.settings_changed", Some(big))).await;
    assert!(
        matches!(&res, Err(AppError::Validation(f)) if f.iter().any(|e| e.field == "audit.changes")),
        "{res:?}"
    );
    let mut long_reason = event("store.ping", None);
    long_reason.reason = Some("r".repeat(1025));
    assert!(matches!(
        record(&mut tx, long_reason).await,
        Err(AppError::Validation(_))
    ));
    let mut long_target = event("store.ping", None);
    long_target.target_id = Some("t".repeat(257));
    assert!(matches!(
        record(&mut tx, long_target).await,
        Err(AppError::Validation(_))
    ));

    // NUL em qualquer texto → U+FFFD; o evento fica gravado.
    let mut nul = event(
        "store.ping",
        Some(serde_json::json!({ "note": "a\u{0}b", "k\u{0}": 1 })),
    );
    nul.reason = Some("r\u{0}".to_owned());
    nul.target_id = Some("\u{0}id".to_owned());
    let id = record(&mut tx, nul).await?;
    tx.commit().await?;
    assert!(ctx.is_recorded());
    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    let (target_id, reason, changes): (Option<String>, Option<String>, Option<serde_json::Value>) =
        sqlx::query_as("SELECT target_id, reason, changes FROM audit.audit_events WHERE id = $1")
            .bind(id)
            .fetch_one(&mut *tx)
            .await?;
    tx.rollback().await?;
    assert_eq!(target_id.as_deref(), Some("\u{FFFD}id"));
    assert_eq!(reason.as_deref(), Some("r\u{FFFD}"));
    let changes = changes.unwrap_or_default();
    assert_eq!(changes["note"], "a\u{FFFD}b");
    assert_eq!(changes["k\u{FFFD}"], 1);
    Ok(())
}

/// 0038 (`store_scope_read`): com `begin_store_tx` da loja L1, a app lê os eventos de L1 e não lê
/// os de L2 do mesmo tenant nem os sem `store_id`; o admin sem impersonação lê os três.
#[sqlx::test(migrations = "../migrations")]
async fn store_tx_reads_only_its_own_store_events(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let owner = owner_pool(&opts, &conn).await?;
    let a = seed_tenant(&owner, "nacional-a", "PT").await?;
    let app = app_pool(&opts, &conn, 1).await?;
    let adm = real_admin::real_admin(&app).await?;
    let (l1, l2) = (Uuid::now_v7(), Uuid::now_v7());

    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    let mut ev = event("store.ping", None);
    ev.store_id = Some(l1);
    let e1 = record(&mut tx, ev).await?;
    let mut ev = event("store.ping", None);
    ev.store_id = Some(l2);
    let e2 = record(&mut tx, ev).await?;
    let e0 = record(&mut tx, event("store.ping", None)).await?;
    tx.commit().await?;

    let mut tx = begin_store_tx(&app, &StoreScope::for_tests(a, l1), &merchant(None)).await?;
    assert_eq!(
        count_event(&mut tx, e1).await?,
        1,
        "L1 não leu o próprio evento"
    );
    assert_eq!(count_event(&mut tx, e2).await?, 0, "L1 leu o evento de L2");
    assert_eq!(
        count_event(&mut tx, e0).await?,
        0,
        "L1 leu um evento sem loja"
    );
    tx.rollback().await?;

    // Controlo: os três existem (o 0 acima é da policy, não da falta de linhas).
    let mut tx = begin_tenant_tx(&app, a, &adm).await?;
    for id in [e1, e2, e0] {
        assert_eq!(count_event(&mut tx, id).await?, 1);
    }
    tx.rollback().await?;
    Ok(())
}
