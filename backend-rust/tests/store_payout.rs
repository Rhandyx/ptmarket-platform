//! Destino do pagamento da loja (achado M1, migration 0042): `PUT /api/v1/stores/{store_id}/payout`
//! contra Postgres e Redis reais, pela API real (`http::api`) com sessões no `PLATFORM_ADMIN_HOST`.
//!
//! Mundo: canal nacional PT; lojas L1 e L2 pela app; split eupago e conta Stripe postos pelo dono
//! (das integrações). As colunas `payout_*` só existem com a 0042 (BDs temporárias do
//! `sqlx::test`), por isso as leituras delas são `query_as` com SQL estático.

mod common;

use std::{
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};

use async_trait::async_trait;
use axum::{
    Router,
    body::Body,
    extract::ConnectInfo,
    http::{HeaderName, Method, Request, StatusCode, header},
};
use common::{PlatformReader, app_login_pool, count, is};
use deadpool_redis::{Runtime, redis};
use http_body_util::BodyExt;
use ptmarket_api::{
    audit::{ActorType, AuditCtx},
    http::{api, audit_layer::AuditLayerState, client_ip::TrustedProxies},
    identity::{
        AccountKey, BreachChecker, CaptchaVerifier, Login, Password, Registration, Sessions,
        password, rbac::StoreScope,
    },
    payments::payout_mac::{PayoutDestination, PayoutMacError, PayoutMacKey},
    state::AppState,
    storage::NullStorage,
    tenancy::{
        HostResolver, TenantId,
        db::{begin_platform_tx, begin_store_tx},
    },
};
use serde_json::{Value, json};
use sqlx::{
    PgPool, Postgres,
    pool::PoolOptions,
    postgres::{PgConnectOptions, PgPoolOptions},
};
use tower::ServiceExt;
use uuid::Uuid;

type TestResult = anyhow::Result<()>;
/// iban, eupago_split_key, stripe_account_id, payout_mac, payout_mac_kid, payout_updated_at não NULL,
/// payout_version.
type PayoutRow = (
    String,
    Option<String>,
    Option<String>,
    Option<Vec<u8>>,
    Option<String>,
    bool,
    i64,
);

const CSRF_KEY: &str = "chave-csrf-de-teste-com-mais-de-32-bytes";
const INTERNAL_TOKEN: &str = "token-interno-de-teste-com-mais-de-32-bytes";
const ACCOUNT_KEY: &str = "chave-de-conta-de-teste-com-mais-de-32-bytes";
const PLATFORM: &str = "admin.ptmarket.invalid";
const STAFF_LOGIN: &str = "/api/v1/staff/auth/login";
const PW: &str = "uma-frase-longa-e-boa";
const IBAN: &str = "PT50000201231234567890154";
const IBAN_2: &str = "PT48003506510000000000000";
const SPLIT: &str = "split_key-1";
const STRIPE: &str = "acct_1Teste";
/// SQLSTATE `insufficient_privilege`.
const DENIED: &str = "42501";

struct FakeCaptcha;

#[async_trait]
impl CaptchaVerifier for FakeCaptcha {
    async fn verify(&self, _token: &str, _ip: Option<IpAddr>, _expected_host: &str) -> bool {
        false
    }
}

struct NoBreach;

#[async_trait]
impl BreachChecker for NoBreach {
    async fn is_breached(&self, _p: &Password) -> bool {
        false
    }
}

// ---------------------------------------------------------------------------------------------
// Infra
// ---------------------------------------------------------------------------------------------

fn mac_key() -> anyhow::Result<PayoutMacKey> {
    PayoutMacKey::from_hex(&"5a".repeat(32).into()).map_err(|e| anyhow::anyhow!(e))
}

fn redis() -> anyhow::Result<deadpool_redis::Pool> {
    let url = std::env::var("REDIS_URL").unwrap_or_else(|_| "redis://127.0.0.1:6379".to_owned());
    Ok(deadpool_redis::Config::from_url(url).create_pool(Some(Runtime::Tokio1))?)
}

async fn cleanup(ns: &str) -> TestResult {
    let mut conn = redis()?.get().await?;
    let keys: Vec<String> = redis::cmd("KEYS")
        .arg(format!("{ns}*"))
        .query_async(&mut conn)
        .await?;
    if !keys.is_empty() {
        redis::cmd("DEL")
            .arg(keys)
            .query_async::<i64>(&mut conn)
            .await?;
    }
    Ok(())
}

fn router(pool: &PgPool, ns: &str) -> anyhow::Result<Router> {
    let st = AppState {
        db_primary: pool.clone(),
        db_replica: pool.clone(),
        redis: redis()?,
        storage: Arc::new(NullStorage),
        hosts: Arc::new(HostResolver::new(
            pool.clone(),
            Some(PLATFORM.to_owned()),
            Some(INTERNAL_TOKEN.to_owned().into()),
        )),
        cdn_public_url: None,
    };
    let key = || AccountKey::new(ACCOUNT_KEY.to_owned().into());
    let registration = Registration::new(Arc::new(FakeCaptcha), Arc::new(NoBreach), key())
        .with_min_response_for_tests(Duration::ZERO);
    let sessions =
        Sessions::for_tests(pool.clone(), redis()?, CSRF_KEY.to_owned().into(), ns, None)
            .with_internal_token(Some(INTERNAL_TOKEN.to_owned().into()))
            .with_registration(registration)
            .with_login(Login::new(Arc::new(FakeCaptcha), key()))
            .with_payout_mac(mac_key()?);
    let audit = AuditLayerState::for_tests(
        pool.clone(),
        redis()?,
        TrustedProxies::none(),
        ns,
        Duration::from_secs(1),
    );
    Ok(api(st.clone(), audit, Some(sessions)).with_state(st))
}

struct Reply {
    status: StatusCode,
    body: String,
    set_cookie: Option<String>,
    cache_control: Option<String>,
}

impl Reply {
    fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap_or_default()
    }

    fn cookie(&self) -> anyhow::Result<String> {
        self.set_cookie
            .as_deref()
            .and_then(|c| c.split(';').next())
            .map(|p| p.trim().to_owned())
            .ok_or_else(|| anyhow::anyhow!("sem Set-Cookie ({}): {}", self.status, self.body))
    }
}

async fn send(
    app: &Router,
    method: Method,
    uri: &str,
    headers: &[(HeaderName, &str)],
    body: &str,
) -> anyhow::Result<Reply> {
    let mut req = Request::builder()
        .method(method)
        .uri(uri)
        .body(Body::from(body.to_owned()))?;
    for (k, v) in headers {
        req.headers_mut().append(k.clone(), v.parse()?);
    }
    req.extensions_mut().insert(ConnectInfo(SocketAddr::new(
        IpAddr::from([203, 0, 113, 7]),
        40_000,
    )));
    let res = app.clone().oneshot(req).await?;
    let status = res.status();
    let get = |h: header::HeaderName| {
        res.headers()
            .get(h)
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned)
    };
    let (set_cookie, cache_control) = (get(header::SET_COOKIE), get(header::CACHE_CONTROL));
    let bytes = res.into_body().collect().await?.to_bytes();
    Ok(Reply {
        status,
        body: String::from_utf8_lossy(&bytes).into_owned(),
        set_cookie,
        cache_control,
    })
}

async fn csrf_token(app: &Router, cookie: &str) -> anyhow::Result<String> {
    let s = send(
        app,
        Method::GET,
        "/api/v1/auth/session",
        &[(header::HOST, PLATFORM), (header::COOKIE, cookie)],
        "",
    )
    .await?;
    s.json()["csrf_token"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| anyhow::anyhow!("sem csrf_token: {}", s.body))
}

/// PUT do IBAN com sessão, `Origin` do host e (se `csrf`) o token CSRF da sessão.
async fn put_body(
    app: &Router,
    cookie: &str,
    store: Uuid,
    body: &str,
    csrf: bool,
) -> anyhow::Result<Reply> {
    let token = csrf_token(app, cookie).await?;
    let origin = format!("https://{PLATFORM}");
    let mut headers = vec![
        (header::HOST, PLATFORM),
        (header::COOKIE, cookie),
        (header::ORIGIN, origin.as_str()),
        (header::CONTENT_TYPE, "application/json"),
    ];
    if csrf {
        headers.push((HeaderName::from_static("x-csrf-token"), token.as_str()));
    }
    send(
        app,
        Method::PUT,
        &format!("/api/v1/stores/{store}/payout"),
        &headers,
        body,
    )
    .await
}

async fn put_iban(app: &Router, cookie: &str, store: Uuid, iban: &str) -> anyhow::Result<Reply> {
    put_body(
        app,
        cookie,
        store,
        &json!({ "iban": iban }).to_string(),
        true,
    )
    .await
}

async fn login(app: &Router, email: &str) -> anyhow::Result<String> {
    let origin = format!("https://{PLATFORM}");
    let body = json!({"email": email, "password": PW});
    send(
        app,
        Method::POST,
        STAFF_LOGIN,
        &[
            (header::HOST, PLATFORM),
            (header::CONTENT_TYPE, "application/json"),
            (header::ORIGIN, &origin),
        ],
        &body.to_string(),
    )
    .await?
    .cookie()
}

// ---------------------------------------------------------------------------------------------
// Seed
// ---------------------------------------------------------------------------------------------

struct World {
    owner: PgPool,
    app: PgPool,
    tenant: TenantId,
}

async fn world(opts: &PgPoolOptions, conn: &PgConnectOptions) -> anyhow::Result<World> {
    let owner: PgPool = PoolOptions::<Postgres>::clone(opts)
        .max_connections(1)
        .connect_with(conn.clone())
        .await?;
    let app = app_login_pool(opts, conn).await?;
    let tenant = Uuid::now_v7();
    sqlx::query!(
        "INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code)
         VALUES ($1, 'nacional', 'nacional.ptmarket.invalid', 'Nacional', 'national_portal', 'PT')",
        tenant
    )
    .execute(&owner)
    .await?;
    Ok(World {
        owner,
        app,
        tenant: TenantId::for_tests(tenant),
    })
}

/// Loja pela app (âmbito da própria loja); split e Stripe postos pelo dono (vêm das integrações).
async fn seed_store(w: &World, slug: &str) -> anyhow::Result<Uuid> {
    let scope = StoreScope::for_tests(w.tenant, Uuid::now_v7());
    let ctx = AuditCtx::for_tests(ActorType::Merchant, Some(Uuid::now_v7()), None, None);
    let mut tx = begin_store_tx(&w.app, &scope, &ctx).await?;
    sqlx::query!(
        "INSERT INTO stores (id, tenant_id, name, slug, legal_name, nif, iban, email)
         VALUES ($1, $2, $3, $3, $3, '500000000', 'PT50000000000000000000000', 'loja@test.invalid')",
        scope.store_id(),
        w.tenant.as_uuid(),
        slug
    )
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    let mut tx = w.owner.begin().await?;
    sqlx::query!("ALTER TABLE stores NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    sqlx::query!(
        "UPDATE stores SET eupago_split_key = $2, stripe_account_id = $3 WHERE id = $1",
        scope.store_id(),
        SPLIT,
        STRIPE
    )
    .execute(&mut *tx)
    .await?;
    sqlx::query!("ALTER TABLE stores FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(scope.store_id())
}

/// Conta de backoffice com os papéis dados (`(papel, loja)`; loja `None` = papel do tenant).
async fn seed_user(w: &World, email: &str, roles: &[(&str, Option<Uuid>)]) -> anyhow::Result<Uuid> {
    let id = Uuid::now_v7();
    let phc = password::hash(&Password::parse(PW)?).await?;
    let mut tx = w.owner.begin().await?;
    sqlx::query!("ALTER TABLE users NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    sqlx::query!("ALTER TABLE user_roles NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    sqlx::query!(
        "INSERT INTO users (id, email, password_hash, full_name, is_active)
         VALUES ($1, $2, $3, 'Pessoa de Teste', true)",
        id,
        email,
        phc
    )
    .execute(&mut *tx)
    .await?;
    for (role, store) in roles {
        sqlx::query!(
            "INSERT INTO user_roles (id, user_id, role, tenant_id, store_id)
             VALUES ($1, $2, $3, $4, $5)",
            Uuid::now_v7(),
            id,
            role,
            w.tenant.as_uuid(),
            *store
        )
        .execute(&mut *tx)
        .await?;
    }
    sqlx::query!("ALTER TABLE users FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    sqlx::query!("ALTER TABLE user_roles FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(id)
}

/// Marca o 2FA nas sessões ativas do utilizador há `mins_ago` minutos, com o próprio como ator.
async fn elevate(w: &World, user: Uuid, mins_ago: i32) -> TestResult {
    let ctx = AuditCtx::for_tests(ActorType::Merchant, Some(user), None, None);
    let mut tx = begin_platform_tx(&w.app, &ctx).await?;
    let r = sqlx::query!(
        "UPDATE sessions SET mfa_verified_at = now() - make_interval(mins => $2)
         WHERE subject_type = 'user' AND subject_id = $1 AND revoked_at IS NULL",
        user,
        mins_ago
    )
    .execute(&mut *tx)
    .await?;
    anyhow::ensure!(r.rows_affected() >= 1, "nenhuma sessão elevada");
    tx.commit().await?;
    Ok(())
}

/// Destino gravado (pelo dono da tabela, que vê tudo).
async fn payout_row(w: &World, store: Uuid) -> anyhow::Result<PayoutRow> {
    let mut tx = w.owner.begin().await?;
    sqlx::query!("ALTER TABLE stores NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    let row: PayoutRow = sqlx::query_as(
        "SELECT iban::text, eupago_split_key::text, stripe_account_id::text, payout_mac::bytea,
                payout_mac_kid::text, (payout_updated_at IS NOT NULL)::bool, payout_version::bigint
         FROM stores WHERE id = $1::uuid",
    )
    .bind(store)
    .fetch_one(&mut *tx)
    .await?;
    tx.rollback().await?;
    Ok(row)
}

fn verify(w: &World, store: Uuid, row: &PayoutRow) -> anyhow::Result<Result<(), PayoutMacError>> {
    let dest = PayoutDestination {
        tenant_id: w.tenant.as_uuid(),
        store_id: store,
        payout_version: u64::try_from(row.6)?,
        iban: &row.0,
        eupago_split_key: row.1.as_deref(),
        stripe_account_id: row.2.as_deref(),
    };
    Ok(mac_key()?.verify(&dest, row.3.as_deref(), row.4.as_deref()))
}

/// Escreve colunas de `stores` como dono da tabela (o "superuser" do modelo de ameaça: sem a chave).
async fn owner_write(
    w: &World,
    sql: &'static str,
    store: Uuid,
    row: Option<&PayoutRow>,
) -> TestResult {
    let mut tx = w.owner.begin().await?;
    sqlx::query("ALTER TABLE stores NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    let mut q = sqlx::query(sql).bind(store);
    if let Some(r) = row {
        q = q
            .bind(r.0.clone())
            .bind(r.1.clone())
            .bind(r.2.clone())
            .bind(r.3.clone())
            .bind(r.4.clone());
    }
    q.execute(&mut *tx).await?;
    sqlx::query("ALTER TABLE stores FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(())
}

/// Integração (eupago/Stripe) a ligar a loja como deve: split e Stripe com o MAC da chave sobre o
/// estado atual (mesma versão). Simulado pelo dono da tabela com a chave de teste.
async fn link_integrations_signed(w: &World, store: Uuid) -> TestResult {
    let mut row = payout_row(w, store).await?;
    row.1 = Some(SPLIT.to_owned());
    row.2 = Some(STRIPE.to_owned());
    let key = mac_key()?;
    let mac = key.sign(&PayoutDestination {
        tenant_id: w.tenant.as_uuid(),
        store_id: store,
        payout_version: u64::try_from(row.6)?,
        iban: &row.0,
        eupago_split_key: Some(SPLIT),
        stripe_account_id: Some(STRIPE),
    })?;
    row.3 = Some(mac.to_vec());
    row.4 = Some(key.kid().to_owned());
    owner_write(
        w,
        "UPDATE stores SET iban = $2, eupago_split_key = $3, stripe_account_id = $4, payout_mac = $5,
                payout_mac_kid = $6, payout_updated_at = now()
         WHERE id = $1::uuid",
        store,
        Some(&row),
    )
    .await
}

/// Sessão ativa mais recente do utilizador (para chamar a função diretamente como a app).
async fn session_of(w: &World, user: Uuid) -> anyhow::Result<Uuid> {
    let ctx = AuditCtx::for_tests(ActorType::Merchant, Some(user), None, None);
    let mut tx = begin_platform_tx(&w.app, &ctx).await?;
    let id: Uuid = sqlx::query_scalar(
        "SELECT id FROM sessions WHERE subject_type = 'user' AND subject_id = $1::uuid
           AND revoked_at IS NULL ORDER BY created_at DESC LIMIT 1",
    )
    .bind(user)
    .fetch_one(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(id)
}

/// `store_set_payout` chamada diretamente como `ptmarket_app` com o contexto válido do dono (o que
/// um atacante com acesso à ligação da app, mas sem a chave, consegue fazer). `Some(SQLSTATE)` se a
/// função recusar.
async fn app_set_payout(
    w: &World,
    store: Uuid,
    owner: Uuid,
    session: Uuid,
    row: &PayoutRow,
    version: i64,
) -> anyhow::Result<Option<String>> {
    let scope = StoreScope::for_tests(w.tenant, store);
    let ctx = AuditCtx::for_tests(ActorType::Merchant, Some(owner), None, None)
        .with_session_for_tests(session);
    let mut tx = begin_store_tx(&w.app, &scope, &ctx).await?;
    let r = sqlx::query(
        "SELECT public.store_set_payout($1::uuid, $2::text, $3::text, $4::text, $5::bytea, $6::text,
                                        $7::bigint)",
    )
    .bind(store)
    .bind(&row.0)
    .bind(row.1.as_deref())
    .bind(row.2.as_deref())
    .bind(row.3.as_deref())
    .bind(row.4.as_deref())
    .bind(version)
    .execute(&mut *tx)
    .await;
    if let Err(e) = r {
        return Ok(Some(code(&e).unwrap_or_default()));
    }
    tx.commit().await?;
    Ok(None)
}

fn code(e: &sqlx::Error) -> Option<String> {
    e.as_database_error()
        .and_then(|d| d.code())
        .map(|c| c.into_owned())
}

// ---------------------------------------------------------------------------------------------
// Testes
// ---------------------------------------------------------------------------------------------

/// Dono com 2FA recente → 200 só com os 4 últimos; a linha fica normalizada e assinada (split e
/// Stripe atuais incluídos) e o `verify` passa. Sem 2FA / 2FA velho → 403; sem CSRF → 403; corpo
/// com campos a mais → 400; IBAN inválido → 422; outra loja → 404; staff → 403; dono que é também
/// `tenant_admin` (ator `municipal`) → 403. Nada disso muda a linha.
#[sqlx::test(migrations = "../migrations")]
async fn owner_sets_signed_payout_and_refusals(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let reader = PlatformReader::new(&w.owner, &w.app).await?;
    let l1 = seed_store(&w, "loja-1").await?;
    let l2 = seed_store(&w, "loja-2").await?;
    let dona = seed_user(&w, "dona@x.pt", &[("merchant_owner", Some(l1))]).await?;
    let staff = seed_user(&w, "staff@x.pt", &[("merchant_staff", Some(l1))]).await?;
    let dupla = seed_user(
        &w,
        "dupla@x.pt",
        &[("merchant_owner", Some(l1)), ("tenant_admin", None)],
    )
    .await?;
    let ns = format!("test:payout:{}:", Uuid::now_v7());
    let app = router(&w.app, &ns)?;
    let untouched = payout_row(&w, l1).await?;
    assert_eq!(untouched.3, None, "loja nova não é pagável");
    assert_eq!(verify(&w, l1, &untouched)?, Err(PayoutMacError::Missing));

    // Sem 2FA → 403 mfa_required.
    let c = login(&app, "dona@x.pt").await?;
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::FORBIDDEN, "{}", r.body);
    // 2FA há 20 minutos (a porta pede ≤ 15) → 403.
    elevate(&w, dona, 20).await?;
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::FORBIDDEN, "{}", r.body);
    assert_eq!(payout_row(&w, l1).await?, untouched);

    elevate(&w, dona, 0).await?;
    // Sem o token CSRF → 403 (nada gravado).
    let body = json!({ "iban": IBAN }).to_string();
    let r = put_body(&app, &c, l1, &body, false).await?;
    assert_eq!(r.status, StatusCode::FORBIDDEN, "{}", r.body);
    // Campos a mais (o split/Stripe nunca vêm do lojista) ou sem JSON → 400.
    for bad in [
        json!({ "iban": IBAN, "eupago_split_key": "x" }).to_string(),
        json!({ "iban": IBAN, "stripe_account_id": "acct_x" }).to_string(),
        json!({}).to_string(),
        "não é json".to_owned(),
    ] {
        let r = put_body(&app, &c, l1, &bad, true).await?;
        assert_eq!(r.status, StatusCode::BAD_REQUEST, "{bad}: {}", r.body);
    }
    // IBAN inválido → 422 no campo iban (sem ecoar o valor).
    for bad in [
        "PT50000201231234567890155",
        "PT5000020123123456789015",
        "XX",
        "",
    ] {
        let r = put_iban(&app, &c, l1, bad).await?;
        assert_eq!(
            r.status,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{bad}: {}",
            r.body
        );
        assert!(bad.is_empty() || !r.body.contains(bad), "{}", r.body);
    }
    // Outra loja (sem papel nela) → 404.
    let r = put_iban(&app, &c, l2, IBAN).await?;
    assert_eq!(r.status, StatusCode::NOT_FOUND, "{}", r.body);
    assert_eq!(payout_row(&w, l1).await?, untouched);
    assert_eq!(payout_row(&w, l2).await?.3, None);

    // Sucesso: com espaços e minúsculas → gravado normalizado, só os 4 últimos na resposta.
    let r = put_iban(&app, &c, l1, " pt50 0002 0123 1234 5678 9015 4").await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    assert_eq!(r.json(), json!({ "iban_last4": "0154" }));
    assert_eq!(r.cache_control.as_deref(), Some("no-store"));
    let row = payout_row(&w, l1).await?;
    assert_eq!(row.0, IBAN);
    // O split/Stripe semeados sem MAC (estado não assinado) não são assinados: vão a NULL.
    assert_eq!((row.1.as_deref(), row.2.as_deref()), (None, None));
    assert_eq!(row.4.as_deref(), Some(mac_key()?.kid()));
    assert!(row.5);
    assert_eq!(row.6, 1, "versão 0 → 1");
    assert_eq!(verify(&w, l1, &row)?, Ok(()));
    // Mudar outra vez → novo MAC, continua válido.
    let r = put_iban(&app, &c, l1, IBAN_2).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let row2 = payout_row(&w, l1).await?;
    assert_eq!(row2.0, IBAN_2);
    assert_ne!(row2.3, row.3);
    assert_eq!(row2.6, 2);
    assert_eq!(verify(&w, l1, &row2)?, Ok(()));

    // merchant_staff da loja → 403 (rbac), mesmo com 2FA.
    let cs = login(&app, "staff@x.pt").await?;
    elevate(&w, staff, 0).await?;
    let r = put_iban(&app, &cs, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::FORBIDDEN, "{}", r.body);
    // Dono que é também tenant_admin: o ator é `municipal` e a porta da BD recusaria → 403 já na app.
    let cd = login(&app, "dupla@x.pt").await?;
    elevate(&w, dupla, 0).await?;
    let r = put_iban(&app, &cd, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::FORBIDDEN, "{}", r.body);
    assert_eq!(payout_row(&w, l1).await?, row2);

    // Caixa negra: um `store.payout_set` por gravação, com o ator lojista; as recusas com o motivo.
    let evs = reader.events(&w.app, Some(dona)).await?;
    let set = |e: &Value| is(e, "action", "store.payout_set") && is(e, "outcome", "success");
    assert_eq!(count(&evs, set), 2, "{evs:?}");
    assert_eq!(
        count(&evs, |e| set(e) && is(e, "actor_type", "merchant")),
        2
    );
    assert!(
        count(&evs, |e| is(e, "reason", "mfa_required")) >= 2,
        "{evs:?}"
    );
    assert!(count(&evs, |e| is(e, "reason", "csrf")) >= 1, "{evs:?}");
    assert!(count(&evs, |e| is(e, "reason", "idor")) >= 1, "{evs:?}");
    for (who, reason) in [(staff, "rbac"), (dupla, "rbac")] {
        let evs = reader.events(&w.app, Some(who)).await?;
        assert!(count(&evs, |e| is(e, "reason", reason)) >= 1, "{evs:?}");
        assert_eq!(count(&evs, set), 0, "{evs:?}");
    }
    cleanup(&ns).await
}

/// A app não escreve as colunas de pagamento à mão (42501, nem na própria loja) e uma linha
/// adulterada pelo dono da tabela (sem a chave) deixa de passar no `verify`.
#[sqlx::test(migrations = "../migrations")]
async fn direct_writes_refused_and_tampering_detected(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let l1 = seed_store(&w, "loja-1").await?;
    let dona = seed_user(&w, "dona@x.pt", &[("merchant_owner", Some(l1))]).await?;
    let ns = format!("test:payout:{}:", Uuid::now_v7());
    let app = router(&w.app, &ns)?;
    let c = login(&app, "dona@x.pt").await?;
    elevate(&w, dona, 0).await?;
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let signed = payout_row(&w, l1).await?;
    assert_eq!(verify(&w, l1, &signed)?, Ok(()));

    // UPDATE direto como ptmarket_app, no âmbito da própria loja → 42501 (cada coluna).
    let scope = StoreScope::for_tests(w.tenant, l1);
    let ctx = AuditCtx::for_tests(ActorType::Merchant, Some(dona), None, None);
    for sql in [
        "UPDATE stores SET iban = 'PT48003506510000000000000' WHERE id = $1::uuid",
        "UPDATE stores SET eupago_split_key = 'x' WHERE id = $1::uuid",
        "UPDATE stores SET stripe_account_id = 'acct_x' WHERE id = $1::uuid",
        "UPDATE stores SET payout_mac = NULL WHERE id = $1::uuid",
        "UPDATE stores SET payout_mac_kid = NULL WHERE id = $1::uuid",
        "UPDATE stores SET payout_updated_at = NULL WHERE id = $1::uuid",
        "UPDATE stores SET payout_version = payout_version + 1 WHERE id = $1::uuid",
    ] {
        let mut tx = begin_store_tx(&w.app, &scope, &ctx).await?;
        let err = sqlx::query(sql)
            .bind(l1)
            .execute(&mut *tx)
            .await
            .err()
            .ok_or_else(|| anyhow::anyhow!("a app escreveu: {sql}"))?;
        assert_eq!(code(&err).as_deref(), Some(DENIED), "{sql}");
        drop(tx);
    }
    assert_eq!(payout_row(&w, l1).await?, signed);

    // Adulteração pelo dono da tabela (sem a chave): o MAC antigo já não confere.
    for sql in [
        "UPDATE stores SET iban = 'PT48003506510000000000000' WHERE id = $1::uuid",
        // Plantar um split (o estado assinado não tem nenhum: o do seed não estava assinado).
        "UPDATE stores SET iban = 'PT50000201231234567890154', eupago_split_key = 'split_atacante'
         WHERE id = $1::uuid",
    ] {
        let mut tx = w.owner.begin().await?;
        sqlx::query("ALTER TABLE stores NO FORCE ROW LEVEL SECURITY")
            .execute(&mut *tx)
            .await?;
        sqlx::query(sql).bind(l1).execute(&mut *tx).await?;
        sqlx::query("ALTER TABLE stores FORCE ROW LEVEL SECURITY")
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        let row = payout_row(&w, l1).await?;
        assert_eq!(row.3, signed.3, "o MAC ficou o mesmo");
        assert_eq!(
            verify(&w, l1, &row)?,
            Err(PayoutMacError::Mismatch),
            "{sql}"
        );
    }
    cleanup(&ns).await
}

/// Achado HIGH da auditoria (lavagem do MAC): um split/Stripe plantado pela ligação da app (sem a
/// chave, MAC falso) NÃO é assinado no próximo save do dono — vão a NULL e o `verify` passa sobre o
/// estado limpo. Um split/Stripe assinado como deve ser mantém-se.
#[sqlx::test(migrations = "../migrations")]
async fn planted_integrations_reset_and_signed_ones_kept(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let l1 = seed_store(&w, "loja-1").await?;
    let dona = seed_user(&w, "dona@x.pt", &[("merchant_owner", Some(l1))]).await?;
    let ns = format!("test:payout:{}:", Uuid::now_v7());
    let app = router(&w.app, &ns)?;
    let c = login(&app, "dona@x.pt").await?;
    elevate(&w, dona, 0).await?;
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let signed = payout_row(&w, l1).await?;
    assert_eq!(verify(&w, l1, &signed)?, Ok(()));

    // Atacante com a ligação da app e o contexto da dona, sem a chave: planta split/Stripe com
    // um MAC falso (a BD aceita: não tem a chave), na versão seguinte.
    let session = session_of(&w, dona).await?;
    let mut planted = signed.clone();
    planted.1 = Some("split_atacante".to_owned());
    planted.2 = Some("acct_Atacante".to_owned());
    planted.3 = Some(vec![0x42; 32]);
    assert_eq!(
        app_set_payout(&w, l1, dona, session, &planted, signed.6 + 1).await?,
        None
    );
    let row = payout_row(&w, l1).await?;
    assert_eq!(row.1.as_deref(), Some("split_atacante"));
    assert_eq!(verify(&w, l1, &row)?, Err(PayoutMacError::Mismatch));

    // Save seguinte da dona: o estado anterior não passa no verify → split/Stripe a NULL.
    let r = put_iban(&app, &c, l1, IBAN_2).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let row = payout_row(&w, l1).await?;
    assert_eq!(row.0, IBAN_2);
    assert_eq!((row.1.as_deref(), row.2.as_deref()), (None, None));
    assert_eq!(row.6, signed.6 + 2);
    assert_eq!(verify(&w, l1, &row)?, Ok(()));

    // Integrações ligadas com o MAC certo → o save seguinte mantém-nas (e assina-as de novo).
    link_integrations_signed(&w, l1).await?;
    assert_eq!(verify(&w, l1, &payout_row(&w, l1).await?)?, Ok(()));
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let row = payout_row(&w, l1).await?;
    assert_eq!(row.0, IBAN);
    assert_eq!(
        (row.1.as_deref(), row.2.as_deref()),
        (Some(SPLIT), Some(STRIPE))
    );
    assert_eq!(row.6, signed.6 + 3);
    assert_eq!(verify(&w, l1, &row)?, Ok(()));
    cleanup(&ns).await
}

/// Anti-replay (achado LOW): um (iban, MAC, versão) antigo e legítimo é recusado pela função; o
/// mesmo par com a versão seguinte passa na BD mas não no `verify` (a versão está no MAC); e um
/// destino antigo reposto pelo dono da tabela sem a versão dele deixa de passar no `verify`.
#[sqlx::test(migrations = "../migrations")]
async fn old_signed_destination_replay_refused(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let l1 = seed_store(&w, "loja-1").await?;
    let dona = seed_user(&w, "dona@x.pt", &[("merchant_owner", Some(l1))]).await?;
    let ns = format!("test:payout:{}:", Uuid::now_v7());
    let app = router(&w.app, &ns)?;
    let c = login(&app, "dona@x.pt").await?;
    elevate(&w, dona, 0).await?;
    let r = put_iban(&app, &c, l1, IBAN).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let old = payout_row(&w, l1).await?;
    let r = put_iban(&app, &c, l1, IBAN_2).await?;
    assert_eq!(r.status, StatusCode::OK, "{}", r.body);
    let cur = payout_row(&w, l1).await?;
    assert_eq!((old.6, cur.6), (1, 2));
    let session = session_of(&w, dona).await?;

    // Replay pela função: versão antiga ou a atual → 42501; nada muda.
    for v in [old.6, cur.6, cur.6 + 2] {
        let err = app_set_payout(&w, l1, dona, session, &old, v).await?;
        assert_eq!(err.as_deref(), Some(DENIED), "versão {v}");
    }
    assert_eq!(payout_row(&w, l1).await?, cur);

    // Destino antigo reposto pelo dono da tabela (iban, split, stripe, MAC, kid), versão atual → falha.
    owner_write(
        &w,
        "UPDATE stores SET iban = $2, eupago_split_key = $3, stripe_account_id = $4, payout_mac = $5,
                payout_mac_kid = $6
         WHERE id = $1::uuid",
        l1,
        Some(&old),
    )
    .await?;
    let restored = payout_row(&w, l1).await?;
    assert_eq!((restored.0.as_str(), restored.6), (IBAN, 2));
    assert_eq!(verify(&w, l1, &restored)?, Err(PayoutMacError::Mismatch));

    // O par antigo com a versão seguinte passa na BD (sem a chave não verifica)… mas não no verify.
    assert_eq!(
        app_set_payout(&w, l1, dona, session, &old, restored.6 + 1).await?,
        None
    );
    let row = payout_row(&w, l1).await?;
    assert_eq!((row.3.as_ref(), row.6), (old.3.as_ref(), 3));
    assert_eq!(verify(&w, l1, &row)?, Err(PayoutMacError::Mismatch));
    cleanup(&ns).await
}
