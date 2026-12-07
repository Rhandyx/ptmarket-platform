//! Rotas públicas do catálogo (cartão 04/05) contra o Postgres e o Redis reais, pelo router
//! completo (sessões, caixa negra e layers de entrada).
//!
//! `sqlx::test` cria uma BD nova por teste: os dados são todos do teste. O IP do cliente é um /64
//! aleatório por teste (o travão da pesquisa conta por IP no Redis partilhado).
//!
//! Mundo (todas as lojas no nacional PT): `s1` Câmara A (canal CA) + Junta J (sem domínio) · `s2`
//! Câmara B (canal CB) · `s3` sem patrocínio, isenta pelo art. 53.º. Categorias `t-raiz` ←
//! `t-meio` ← `t-folha` (p1, s1); `t-outra` (p2, s2); `t-vazia` sem produtos.

#[path = "support/real_admin.rs"]
mod real_admin;
use std::{
    collections::HashSet,
    net::{IpAddr, Ipv6Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};

use axum::{
    Router,
    body::Body,
    extract::ConnectInfo,
    http::{HeaderMap, Request, StatusCode, header::HOST},
};
use deadpool_redis::{Runtime, redis};
use http_body_util::BodyExt;
use ptmarket_api::{
    audit::{ActorType, AuditCtx},
    http::{api, audit_layer::AuditLayerState, client_ip::TrustedProxies, with_edge_layers},
    identity::{
        Sessions,
        rbac::{SponsorScope, StoreScope},
    },
    state::AppState,
    storage::NullStorage,
    tenancy::{
        HostResolver, TenantId, begin_tenant_tx,
        db::{begin_sponsor_tx, begin_store_tx},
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

const ADMIN_HOST: &str = "admin.ptmarket.invalid";
const TOKEN: &str = "token-interno-de-teste-com-mais-de-32-bytes";
const CSRF_KEY: &str = "chave-csrf-de-teste-com-mais-de-32-bytes";
const IBAN: &str = "PT50000201231234567890154";
const SKU: &str = "SKU-SEGREDO-0405";
const NP: &str = "nacional-pt.ptmarket.invalid";
const CA: &str = "canal-a.ptmarket.invalid";
const CB: &str = "canal-b.ptmarket.invalid";
/// `CDN_PUBLIC_URL` do teste (já normalizado): as imagens saem como `CDN/<chave>`.
const CDN: &str = "https://cdn.ptmarket.invalid";

/// Chaves que nunca podem aparecer (em qualquer nível) no JSON das rotas.
const FORBIDDEN_KEYS: [&str; 11] = [
    "stock_qty",
    "sku",
    "compare_at",
    "iban",
    "payout",
    "commission",
    "kyc",
    "tenant_id",
    "catalog_item_id",
    "storefront_dicofre",
    "sponsor_entity_id",
];

async fn app_pool(opts: &PoolOptions<Postgres>, conn: &PgConnectOptions) -> sqlx::Result<PgPool> {
    opts.clone()
        .max_connections(4)
        .after_connect(|c, _meta| {
            Box::pin(async move {
                sqlx::query("SET ROLE ptmarket_app").execute(c).await?;
                Ok(())
            })
        })
        .connect_with(conn.clone())
        .await
}

fn redis_url() -> String {
    std::env::var("REDIS_URL").unwrap_or_else(|_| "redis://127.0.0.1:6379".to_owned())
}

fn redis_at(url: &str) -> anyhow::Result<deadpool_redis::Pool> {
    Ok(deadpool_redis::Config::from_url(url).create_pool(Some(Runtime::Tokio1))?)
}

fn redis() -> anyhow::Result<deadpool_redis::Pool> {
    redis_at(&redis_url())
}

/// Router completo (com sessões, como o binário) e prefixo Redis próprio da caixa negra.
fn router(app: &PgPool, ns: &str, redis_url: &str) -> anyhow::Result<Router> {
    let redis = || redis_at(redis_url);
    let st = AppState {
        db_primary: app.clone(),
        db_replica: app.clone(),
        redis: redis()?,
        storage: Arc::new(NullStorage),
        hosts: Arc::new(HostResolver::new(
            app.clone(),
            Some(ADMIN_HOST.to_owned()),
            Some(TOKEN.to_owned().into()),
        )),
        cdn_public_url: Some(Arc::from(CDN)),
    };
    let sessions = Sessions::for_tests(app.clone(), redis()?, CSRF_KEY.to_owned().into(), ns, None);
    let audit = AuditLayerState::for_tests(
        app.clone(),
        redis()?,
        TrustedProxies::none(),
        ns,
        Duration::from_secs(60),
    );
    Ok(with_edge_layers(
        api(st.clone(), audit, Some(sessions)).with_state(st),
    ))
}

fn merchant() -> AuditCtx {
    AuditCtx::for_tests(ActorType::Merchant, Some(Uuid::now_v7()), None, None)
}

async fn seed_tenant(owner: &PgPool, slug: &str, tenant_type: &str) -> sqlx::Result<Uuid> {
    let id = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO tenants (id, slug, custom_domain, name, tenant_type, country_code)
         VALUES ($1, $2, $3, $2, $4, 'PT')",
    )
    .bind(id)
    .bind(slug)
    .bind(format!("{slug}.ptmarket.invalid"))
    .bind(tenant_type)
    .execute(owner)
    .await?;
    Ok(id)
}

async fn seed_entity(
    owner: &PgPool,
    kind: &str,
    slug: &str,
    area: &str,
    channel: Option<Uuid>,
) -> sqlx::Result<Uuid> {
    let id = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO sponsor_entities (id, kind, country_code, name, slug, area_code,
                                       channel_tenant_id)
         VALUES ($1, $2, 'PT', $3, $3, $4, $5)",
    )
    .bind(id)
    .bind(kind)
    .bind(slug)
    .bind(area)
    .bind(channel)
    .execute(owner)
    .await?;
    Ok(id)
}

async fn seed_category(
    owner: &PgPool,
    slug: &str,
    parent: Option<Uuid>,
    sort_order: i32,
) -> sqlx::Result<Uuid> {
    let id = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO categories (id, parent_id, slug, name, sort_order) VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(id)
    .bind(parent)
    .bind(slug)
    .bind(json!({"pt": format!("Categoria {slug}"), "es": format!("Categoría {slug}")}))
    .bind(sort_order)
    .execute(owner)
    .await?;
    Ok(id)
}

/// Loja (com IBAN, comissão própria e KYC, para provar que não saem).
async fn seed_store(
    app: &PgPool,
    owner: &PgPool,
    np: Uuid,
    slug: &str,
    name: &str,
    art53: bool,
) -> anyhow::Result<StoreScope> {
    let scope = StoreScope::for_tests(TenantId::for_tests(np), Uuid::now_v7());
    let mut tx = begin_store_tx(app, &scope, &merchant()).await?;
    sqlx::query(
        "INSERT INTO stores (id, tenant_id, name, slug, legal_name, nif, iban, email,
                             vat_exempt_art53, business_hours)
         VALUES ($1, $2, $3, $4, $3, '500000000', $5, 'loja@test.invalid', $6, $7)",
    )
    .bind(scope.store_id())
    .bind(np)
    .bind(name)
    .bind(slug)
    .bind(IBAN)
    .bind(art53)
    .bind(json!({"seg": "9-18"}))
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    // Colunas que a app não escreve (0029): o dono, com o RLS suspenso só nesta transação.
    let mut tx = owner.begin().await?;
    sqlx::query("ALTER TABLE stores NO FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    let r = sqlx::query(
        "UPDATE stores SET custom_commission_bps = 777, kyc_verified = true, is_vacation_mode = $2,
                address_json = $3, storefront_address = $4
         WHERE id = $1",
    )
    .bind(scope.store_id())
    .bind(art53)
    .bind(json!({"street": "deprecada"}))
    .bind(json!({"street": "Rua da Loja 1", "city": "Águeda"}))
    .execute(&mut *tx)
    .await?;
    sqlx::query("ALTER TABLE stores FORCE ROW LEVEL SECURITY")
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    anyhow::ensure!(r.rows_affected() == 1, "loja não atualizada pelo dono");
    Ok(scope)
}

/// Patrocínio `active` desde ontem: a loja pede e a entidade aceita.
async fn sponsor(app: &PgPool, scope: &StoreScope, entity: Uuid) -> anyhow::Result<()> {
    let id = Uuid::now_v7();
    let mut tx = begin_store_tx(app, scope, &merchant()).await?;
    sqlx::query(
        "INSERT INTO store_sponsorships (id, tenant_id, store_id, sponsor_entity_id)
         VALUES ($1, $2, $3, $4)",
    )
    .bind(id)
    .bind(scope.tenant().as_uuid())
    .bind(scope.store_id())
    .bind(entity)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    let decider = AuditCtx::for_tests(ActorType::Municipal, Some(Uuid::now_v7()), None, None);
    let mut tx = begin_sponsor_tx(
        app,
        scope.tenant(),
        &SponsorScope::for_tests(entity),
        &decider,
    )
    .await?;
    sqlx::query(
        "UPDATE store_sponsorships SET status = 'active', valid_from = now() - interval '1 day'
         WHERE id = $1",
    )
    .bind(id)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(())
}

/// Produto com uma variante (SKU e `compare_at` preenchidos, para provar que não saem):
/// (produto, variante).
async fn seed_product(
    app: &PgPool,
    scope: &StoreScope,
    title: Value,
    category: Option<Uuid>,
    published: bool,
    price: i64,
    images: Value,
) -> anyhow::Result<(Uuid, Uuid)> {
    let mut tx = begin_store_tx(app, scope, &merchant()).await?;
    let id = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO products (id, tenant_id, store_id, category_id, title, description, images,
                               vat_rate_bps, is_published)
         VALUES ($1, $2, $3, $4, $5, $6, $7, 2300, $8)",
    )
    .bind(id)
    .bind(scope.tenant().as_uuid())
    .bind(scope.store_id())
    .bind(category)
    .bind(&title)
    .bind(json!({"pt": "d".repeat(25_000)}))
    .bind(images)
    .bind(published)
    .execute(&mut *tx)
    .await?;
    let vid = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO product_variants (id, tenant_id, product_id, sku, price_cents,
                                       compare_at_price_cents, stock_qty, is_active)
         VALUES ($1, $2, $3, $4, $5, 99999, 7, true)",
    )
    .bind(vid)
    .bind(scope.tenant().as_uuid())
    .bind(id)
    .bind(SKU)
    .bind(price)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok((id, vid))
}

/// Muda o preço (uma transação: o Omnibus da BD regista a mudança).
async fn set_price(app: &PgPool, scope: &StoreScope, variant: Uuid, price: i64) -> TestResult {
    let mut tx = begin_store_tx(app, scope, &merchant()).await?;
    sqlx::query("UPDATE product_variants SET price_cents = $2 WHERE id = $1")
        .bind(variant)
        .bind(price)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(())
}

struct World {
    app: PgPool,
    router: Router,
    ns: String,
    /// IP do cliente (um /64 só deste teste).
    ip: IpAddr,
    np: Uuid,
    ca: Uuid,
    s: [StoreScope; 3],
    /// p1 (s1, t-folha) · p2 (s2, t-outra) · p3 (s3, sem categoria, art. 53.º) · rascunho (s1).
    p: [Uuid; 4],
}

fn random_ip() -> IpAddr {
    let r = Uuid::now_v7().as_u128() ^ Uuid::new_v4().as_u128();
    let net = (0x2001_0db8_u128 << 96) | ((r & 0xffff_ffff) << 64);
    IpAddr::V6(Ipv6Addr::from(net | 1))
}

async fn world(opts: &PoolOptions<Postgres>, conn: &PgConnectOptions) -> anyhow::Result<World> {
    let owner = opts
        .clone()
        .max_connections(1)
        .connect_with(conn.clone())
        .await?;
    sqlx::query(
        "INSERT INTO geo_dicofre (code, level, parent_code, name, caop_version) VALUES
            ('93', 'district', NULL, 'Distrito Teste', 'T'),
            ('9301', 'municipality', '93', 'Concelho A', 'T'),
            ('9302', 'municipality', '93', 'Concelho B', 'T'),
            ('930101', 'parish', '9301', 'Freguesia J', 'T')",
    )
    .execute(&owner)
    .await?;
    let np = seed_tenant(&owner, "nacional-pt", "national_portal").await?;
    let ca = seed_tenant(&owner, "canal-a", "municipal").await?;
    let cb = seed_tenant(&owner, "canal-b", "municipal").await?;
    let camara_a = seed_entity(&owner, "municipality", "camara-a", "9301", Some(ca)).await?;
    let camara_b = seed_entity(&owner, "municipality", "camara-b", "9302", Some(cb)).await?;
    let junta_j = seed_entity(&owner, "parish", "junta-j", "930101", None).await?;
    let raiz = seed_category(&owner, "t-raiz", None, -3).await?;
    let meio = seed_category(&owner, "t-meio", Some(raiz), -2).await?;
    let folha = seed_category(&owner, "t-folha", Some(meio), -1).await?;
    let outra = seed_category(&owner, "t-outra", None, -1).await?;
    seed_category(&owner, "t-vazia", Some(raiz), -1).await?;

    let app = app_pool(opts, conn).await?;
    let s1 = seed_store(&app, &owner, np, "s1", "Loja Igual", false).await?;
    let s2 = seed_store(&app, &owner, np, "s2", "Loja Igual", false).await?;
    let s3 = seed_store(&app, &owner, np, "s3", "Apicultor", true).await?;
    sponsor(&app, &s1, camara_a).await?;
    sponsor(&app, &s1, junta_j).await?;
    sponsor(&app, &s2, camara_b).await?;
    let images = json!([
        {"thumb": "https://evil.invalid/t.webp", "card": "p/x/c.webp", "full": "p/x/f.webp"},
        {"thumb": "javascript:alert(1)", "card": "p/x/c.webp", "full": "p/x/f.webp"},
        {"thumb": "/media/p1/t.webp", "card": "/media/p1/c.webp", "full": "/media/p1/f.webp"},
        {"thumb": "//evil.invalid/t.webp", "card": "p/x/c.webp", "full": "p/x/f.webp"},
        {"thumb": "p/p1/t.webp", "card": "p/p1/c.webp", "full": "p/p1/f.webp"},
        {"thumb": "p/p1/t2.webp", "card": "javascript:alert(1)", "full": "p/p1/f2.webp"}
    ]);
    let (p1, v1) = seed_product(
        &app,
        &s1,
        json!({"pt": "Pão caseiro", "es": "Pan casero"}),
        Some(folha),
        true,
        1000,
        images,
    )
    .await?;
    set_price(&app, &s1, v1, 800).await?;
    let (p2, _) = seed_product(
        &app,
        &s2,
        json!({"es": "Queso de la sierra"}),
        Some(outra),
        true,
        500,
        json!([{"thumb": "https://evil.invalid/t.webp", "card": "https://evil.invalid/c.webp", "full": "https://evil.invalid/f.webp"}]),
    )
    .await?;
    let (p3, _) = seed_product(
        &app,
        &s3,
        json!({"pt": "Mel 'raro' \"puro\" 100%"}),
        None,
        true,
        700,
        json!([]),
    )
    .await?;
    let (draft, _) = seed_product(
        &app,
        &s1,
        json!({"pt": "Pão rascunho"}),
        Some(folha),
        false,
        100,
        json!([]),
    )
    .await?;
    let ns = format!("test:{}:", Uuid::now_v7());
    let router = router(&app, &ns, &redis_url())?;
    Ok(World {
        app,
        router,
        ns,
        ip: random_ip(),
        np,
        ca,
        s: [s1, s2, s3],
        p: [p1, p2, p3, draft],
    })
}

struct Reply {
    status: StatusCode,
    headers: HeaderMap,
    json: Value,
}

impl Reply {
    fn request_id(&self) -> Option<Uuid> {
        self.headers
            .get("x-request-id")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| Uuid::parse_str(s).ok())
    }
}

async fn get_from(router: &Router, host: &str, uri: &str, ip: IpAddr) -> anyhow::Result<Reply> {
    let mut req = Request::get(uri).header(HOST, host).body(Body::empty())?;
    req.extensions_mut()
        .insert(ConnectInfo(SocketAddr::new(ip, 40_000)));
    let res = router.clone().oneshot(req).await?;
    let status = res.status();
    let headers = res.headers().clone();
    let bytes = res.into_body().collect().await?.to_bytes();
    let json = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    Ok(Reply {
        status,
        headers,
        json,
    })
}

impl World {
    async fn get(&self, host: &str, uri: &str) -> anyhow::Result<Reply> {
        get_from(&self.router, host, uri, self.ip).await
    }

    /// GET que tem de dar 200; devolve o JSON.
    async fn ok(&self, host: &str, uri: &str) -> anyhow::Result<Value> {
        let r = self.get(host, uri).await?;
        anyhow::ensure!(
            r.status == StatusCode::OK,
            "{uri} em {host}: {} {}",
            r.status,
            r.json
        );
        Ok(r.json)
    }

    async fn status(&self, host: &str, uri: &str) -> anyhow::Result<StatusCode> {
        Ok(self.get(host, uri).await?.status)
    }
}

fn item_ids(v: &Value) -> Vec<String> {
    v["items"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|i| i["id"].as_str().or(i["slug"].as_str()).map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

fn s(id: Uuid) -> String {
    id.to_string()
}

/// Todas as chaves (em qualquer nível) e todos os números do JSON.
fn walk(v: &Value, keys: &mut Vec<String>, numbers: &mut Vec<serde_json::Number>) {
    match v {
        Value::Object(o) => {
            for (k, x) in o {
                keys.push(k.clone());
                walk(x, keys, numbers);
            }
        }
        Value::Array(a) => a.iter().for_each(|x| walk(x, keys, numbers)),
        Value::Number(n) => numbers.push(n.clone()),
        _ => {}
    }
}

/// Nenhuma chave proibida, nenhum valor secreto, todos os números inteiros.
fn assert_clean(label: &str, v: &Value) {
    let (mut keys, mut numbers) = (Vec::new(), Vec::new());
    walk(v, &mut keys, &mut numbers);
    for k in &keys {
        for f in FORBIDDEN_KEYS {
            assert!(!k.contains(f), "{label}: chave {k}");
        }
    }
    for n in &numbers {
        assert!(n.is_i64() || n.is_u64(), "{label}: número não inteiro {n}");
    }
    let text = v.to_string();
    // `compare_at_price_cents` (99999), `custom_commission_bps` (777) e `stock_qty` (7) nunca saem.
    for n in &numbers {
        assert!(
            ![99_999, 777, 7].contains(&n.as_i64().unwrap_or(0)),
            "{label}: valor secreto {n}"
        );
    }
    for secret in [IBAN, SKU, "javascript:", "evil.invalid", "/media/"] {
        assert!(!text.contains(secret), "{label}: {secret}");
    }
    // Os únicos URLs absolutos são os das imagens, no host da CDN.
    let cdn = format!("{CDN}/");
    for (i, _) in text.match_indices("https://") {
        assert!(text[i..].starts_with(&cdn), "{label}: URL fora da CDN");
    }
}

#[sqlx::test(migrations = "../migrations")]
async fn channels_are_isolated_and_national_sees_all(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let [p1, p2, p3, draft] = w.p;

    // Canal A: só a s1 (Câmara A) e os produtos dela.
    let v = w.ok(CA, "/api/v1/catalog/products").await?;
    assert_eq!(item_ids(&v), [s(p1)]);
    assert_eq!(v["next_cursor"], Value::Null);
    let v = w.ok(CA, "/api/v1/catalog/stores").await?;
    assert_eq!(item_ids(&v), ["s1"]);
    for uri in [
        format!("/api/v1/catalog/products/{p2}"),
        format!("/api/v1/catalog/products/{p3}"),
        format!("/api/v1/catalog/products/{draft}"),
        format!("/api/v1/catalog/products/{}", Uuid::now_v7()),
        "/api/v1/catalog/products/nao-e-uuid".to_owned(),
        "/api/v1/catalog/stores/s2".to_owned(),
        "/api/v1/catalog/stores/s3".to_owned(),
        "/api/v1/catalog/stores/nao-existe".to_owned(),
        "/api/v1/catalog/products?store=s2".to_owned(),
        "/api/v1/catalog/products?category=t-outra".to_owned(),
        "/api/v1/catalog/products?category=t-vazia".to_owned(),
        "/api/v1/catalog/products?category=nao-existe".to_owned(),
    ] {
        assert_eq!(w.status(CA, &uri).await?, StatusCode::NOT_FOUND, "{uri}");
    }
    // 404 igual para produto de outro canal e inexistente (sem distinguir).
    let other = w.get(CA, &format!("/api/v1/catalog/products/{p2}")).await?;
    let none = w
        .get(CA, &format!("/api/v1/catalog/products/{}", Uuid::now_v7()))
        .await?;
    assert_eq!(other.json, none.json);
    // Pesquisa no canal A não vê o queijo da s2 nem o mel da s3.
    for q in ["queijo", "queso", "mel"] {
        let v = w.ok(CA, &format!("/api/v1/catalog/products?q={q}")).await?;
        assert!(item_ids(&v).is_empty(), "{q}: {v}");
    }
    let v = w.ok(CA, "/api/v1/catalog/products?q=pao").await?;
    assert_eq!(item_ids(&v), [s(p1)]);
    // Categoria pela raiz (inclui as descendentes); `has_products` do canal.
    let v = w.ok(CA, "/api/v1/catalog/products?category=t-raiz").await?;
    assert_eq!(item_ids(&v), [s(p1)]);
    let cats = w.ok(CA, "/api/v1/catalog/categories").await?;
    let has = |slug: &str| {
        cats.as_array()
            .and_then(|a| a.iter().find(|c| c["slug"] == slug))
            .map(|c| c["has_products"].clone())
    };
    assert_eq!(has("t-raiz"), Some(json!(true)));
    assert_eq!(has("t-folha"), Some(json!(true)));
    assert_eq!(has("t-outra"), Some(json!(false)));
    assert_eq!(has("t-vazia"), Some(json!(false)));
    // Loja visível com filtro: os produtos dela.
    let v = w.ok(CA, "/api/v1/catalog/products?store=s1").await?;
    assert_eq!(item_ids(&v), [s(p1)]);

    // Canal B: só a s2.
    let v = w.ok(CB, "/api/v1/catalog/products").await?;
    assert_eq!(item_ids(&v), [s(p2)]);
    assert_eq!(
        w.status(CB, &format!("/api/v1/catalog/products/{p1}"))
            .await?,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        w.status(CB, "/api/v1/catalog/stores/s1").await?,
        StatusCode::NOT_FOUND
    );
    let v = w.ok(CB, "/api/v1/catalog/products?q=pao").await?;
    assert!(item_ids(&v).is_empty());

    // Nacional: tudo (menos o rascunho), mais recentes primeiro.
    let v = w.ok(NP, "/api/v1/catalog/products").await?;
    assert_eq!(item_ids(&v), [s(p3), s(p2), s(p1)]);
    let v = w.ok(NP, "/api/v1/catalog/stores").await?;
    // Por (nome, id): "Apicultor", depois as duas "Loja Igual" por id.
    assert_eq!(item_ids(&v), ["s3", "s1", "s2"]);
    for p in [p1, p2, p3] {
        w.ok(NP, &format!("/api/v1/catalog/products/{p}")).await?;
    }
    for st in ["s1", "s2", "s3"] {
        w.ok(NP, &format!("/api/v1/catalog/stores/{st}")).await?;
    }
    assert_eq!(
        w.status(NP, &format!("/api/v1/catalog/products/{draft}"))
            .await?,
        StatusCode::NOT_FOUND
    );
    // Entidade sem domínio (Junta J): só a s1.
    let v = w.ok(NP, "/api/v1/catalog/products?entity=junta-j").await?;
    assert_eq!(item_ids(&v), [s(p1)]);
    let v = w.ok(NP, "/api/v1/catalog/stores?entity=junta-j").await?;
    assert_eq!(item_ids(&v), ["s1"]);

    // Host desconhecido e host de plataforma → 404 em todas as rotas.
    for host in ["nada.ptmarket.invalid", ADMIN_HOST] {
        for uri in [
            "/api/v1/catalog/categories".to_owned(),
            "/api/v1/catalog/products".to_owned(),
            format!("/api/v1/catalog/products/{p1}"),
            "/api/v1/catalog/stores".to_owned(),
            "/api/v1/catalog/stores/s1".to_owned(),
        ] {
            assert_eq!(
                w.status(host, &uri).await?,
                StatusCode::NOT_FOUND,
                "{host}{uri}"
            );
        }
    }
    let _ = (&w.app, w.np, w.ca, &w.s);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn json_has_no_secrets_integer_money_omnibus_and_art53(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let [p1, _p2, p3, _] = w.p;
    let uris = [
        "/api/v1/catalog/categories".to_owned(),
        "/api/v1/catalog/products".to_owned(),
        "/api/v1/catalog/products?q=pao".to_owned(),
        "/api/v1/catalog/products?category=t-raiz".to_owned(),
        "/api/v1/catalog/products?store=s1".to_owned(),
        format!("/api/v1/catalog/products/{p1}"),
        format!("/api/v1/catalog/products/{p3}"),
        "/api/v1/catalog/stores".to_owned(),
        "/api/v1/catalog/stores/s1".to_owned(),
        "/api/v1/catalog/stores/s3".to_owned(),
    ];
    for uri in &uris {
        let v = w.ok(NP, uri).await?;
        assert_clean(uri, &v);
    }

    // Cartão: Omnibus (1000 → 800), IVA normal, imagem só a local, título em PT.
    let list = w.ok(NP, "/api/v1/catalog/products").await?;
    let card = |id: Uuid| {
        list["items"]
            .as_array()
            .and_then(|a| a.iter().find(|c| c["id"] == s(id)).cloned())
            .unwrap_or(Value::Null)
    };
    let c1 = card(p1);
    assert_eq!(c1["title"], "Pão caseiro");
    assert_eq!(c1["price_from_cents"], 800);
    assert_eq!(c1["previous_lowest_cents"], 1000);
    assert_eq!(c1["vat_rate_bps"], 2300);
    assert_eq!(c1["vat_exempt_art53"], false);
    assert_eq!(c1["variants_count"], 1);
    assert_eq!(c1["in_stock"], true);
    assert_eq!(
        c1["image"],
        json!({"thumb": format!("{CDN}/p/p1/t.webp"), "card": format!("{CDN}/p/p1/c.webp")})
    );
    let mut keys: Vec<&str> = c1
        .as_object()
        .map(|o| o.keys().map(String::as_str).collect())
        .unwrap_or_default();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "id",
            "image",
            "in_stock",
            "previous_lowest_cents",
            "price_from_cents",
            "store",
            "title",
            "variants_count",
            "vat_exempt_art53",
            "vat_rate_bps"
        ]
    );
    // Selos na ordem fixa (municipality → parish), sem ids.
    assert_eq!(c1["store"]["slug"], "s1");
    let kinds: Vec<&Value> = c1["store"]["badges"]
        .as_array()
        .map(|a| a.iter().map(|b| &b["kind"]).collect())
        .unwrap_or_default();
    assert_eq!(kinds, [&json!("municipality"), &json!("parish")]);
    // Só imagens externas → sem imagem; título só em ES → ES (o PT falta).
    let c2 = card(w.p[1]);
    assert_eq!(c2["image"], Value::Null);
    assert_eq!(c2["title"], "Queso de la sierra");
    assert_eq!(c2["previous_lowest_cents"], Value::Null);
    // Art. 53.º: IVA 0 e isenção marcada; aspas e % passam intactos.
    let c3 = card(p3);
    assert_eq!(c3["vat_rate_bps"], 0);
    assert_eq!(c3["vat_exempt_art53"], true);
    assert_eq!(c3["title"], "Mel 'raro' \"puro\" 100%");

    // Página de produto: imagens filtradas, descrição truncada, breadcrumb, variantes.
    let p = w.ok(NP, &format!("/api/v1/catalog/products/{p1}")).await?;
    assert_eq!(
        p["images"],
        json!([{
            "thumb": format!("{CDN}/p/p1/t.webp"),
            "card": format!("{CDN}/p/p1/c.webp"),
            "full": format!("{CDN}/p/p1/f.webp"),
        }])
    );
    assert_eq!(
        p["image"],
        json!({"thumb": format!("{CDN}/p/p1/t.webp"), "card": format!("{CDN}/p/p1/c.webp")})
    );
    // O mesmo produto pedido noutro canal continua 404 (anti-IDOR intacto com a CDN).
    assert_eq!(
        w.status(CB, &format!("/api/v1/catalog/products/{p1}"))
            .await?,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        p["description"].as_str().map(|d| d.chars().count()),
        Some(20_000)
    );
    assert_eq!(
        p["category"],
        json!({"slug": "t-folha", "name": "Categoria t-folha"})
    );
    let crumbs: Vec<&Value> = p["breadcrumb"]
        .as_array()
        .map(|a| a.iter().map(|c| &c["slug"]).collect())
        .unwrap_or_default();
    assert_eq!(
        crumbs,
        [&json!("t-raiz"), &json!("t-meio"), &json!("t-folha")]
    );
    assert_eq!(p["variants"][0]["price_cents"], 800);
    assert_eq!(p["variants"][0]["previous_lowest_cents"], 1000);
    assert_eq!(p["variants"][0]["in_stock"], true);
    assert_eq!(p["previous_lowest_cents"], 1000);
    assert_eq!(p["store"]["shipping_scope"], "national");
    let p = w.ok(NP, &format!("/api/v1/catalog/products/{p3}")).await?;
    assert_eq!(p["vat_rate_bps"], 0);
    assert_eq!(p["vat_exempt_art53"], true);
    assert_eq!(p["category"], Value::Null);
    assert_eq!(p["breadcrumb"], json!([]));

    // Ficha da loja isenta (art. 53.º).
    let st = w.ok(NP, "/api/v1/catalog/stores/s3").await?;
    assert_eq!(st["vat_exempt_art53"], true);
    assert_eq!(st["legal_name"], "Apicultor");
    assert_eq!(st["nif"], "500000000");
    // Morada pública = `storefront_address` (spec 14 §5), nunca a `address_json` deprecada.
    assert_eq!(
        st["address"],
        json!({"street": "Rua da Loja 1", "city": "Águeda"})
    );
    assert_eq!(st["is_vacation_mode"], true);
    // `is_vacation_mode` também no StoreCard (listas e página de produto).
    let list = w.ok(NP, "/api/v1/catalog/stores").await?;
    let vac: Vec<(Value, Value)> = list["items"]
        .as_array()
        .map(|a| {
            a.iter()
                .map(|c| (c["slug"].clone(), c["is_vacation_mode"].clone()))
                .collect()
        })
        .unwrap_or_default();
    assert_eq!(
        vac,
        [
            (json!("s3"), json!(true)),
            (json!("s1"), json!(false)),
            (json!("s2"), json!(false))
        ]
    );
    let p = w.ok(NP, &format!("/api/v1/catalog/products/{p3}")).await?;
    assert_eq!(p["store"]["is_vacation_mode"], true);
    let p = w.ok(NP, &format!("/api/v1/catalog/products/{p1}")).await?;
    assert_eq!(p["store"]["is_vacation_mode"], false);
    assert_eq!(st["business_hours"], json!({"seg": "9-18"}));
    let _ = (&w.app, w.np, w.ca, &w.s);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn cursor_pagination_and_input_limits(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    // Mais produtos na s3 (nacional): 3 do mundo + 7.
    let mut all: HashSet<String> = w.p[..3].iter().map(|p| s(*p)).collect();
    for i in 0..7 {
        let (id, _) = seed_product(
            &w.app,
            &w.s[2],
            json!({"pt": format!("Pão extra {i}")}),
            None,
            true,
            100 + i,
            json!([]),
        )
        .await?;
        all.insert(s(id));
    }
    let page_all = |base: &'static str| {
        let w = &w;
        async move {
            let mut seen = Vec::new();
            let mut cursor: Option<String> = None;
            for _ in 0..20 {
                let uri = match &cursor {
                    None => format!("{base}limit=3"),
                    Some(c) => format!("{base}limit=3&cursor={c}"),
                };
                let v = w.ok(NP, &uri).await?;
                seen.extend(item_ids(&v));
                match v["next_cursor"].as_str() {
                    Some(c) => cursor = Some(c.to_owned()),
                    None => return anyhow::Ok(seen),
                }
            }
            anyhow::bail!("paginação sem fim")
        }
    };
    let seen = page_all("/api/v1/catalog/products?").await?;
    assert_eq!(seen.len(), all.len(), "{seen:?}");
    assert_eq!(seen.iter().cloned().collect::<HashSet<_>>(), all);
    // Pesquisa paginada: os 8 "pão" (p1 + 7), sem repetidos.
    let seen = page_all("/api/v1/catalog/products?q=pao&").await?;
    assert_eq!(seen.len(), 8);
    assert_eq!(seen.iter().collect::<HashSet<_>>().len(), 8);
    // Lojas por (nome, id): duas "Loja Igual" com limit=1, sem perder nem repetir.
    let mut stores = Vec::new();
    let mut cursor: Option<String> = None;
    for _ in 0..5 {
        let uri = match &cursor {
            None => "/api/v1/catalog/stores?limit=1".to_owned(),
            Some(c) => format!("/api/v1/catalog/stores?limit=1&cursor={c}"),
        };
        let v = w.ok(NP, &uri).await?;
        stores.extend(item_ids(&v));
        match v["next_cursor"].as_str() {
            Some(c) => cursor = Some(c.to_owned()),
            None => break,
        }
    }
    let mut sorted = stores.clone();
    sorted.sort_unstable();
    assert_eq!(sorted, ["s1", "s2", "s3"], "{stores:?}");
    assert_eq!(stores[0], "s3", "Apicultor primeiro");

    let long_q = "a".repeat(201);
    let unprocessable = [
        "/api/v1/catalog/products?limit=1000".to_owned(),
        "/api/v1/catalog/products?limit=0".to_owned(),
        "/api/v1/catalog/products?limit=abc".to_owned(),
        "/api/v1/catalog/products?cursor=lixo".to_owned(),
        "/api/v1/catalog/products?cursor=%21%21".to_owned(),
        "/api/v1/catalog/products?campo=1".to_owned(),
        "/api/v1/catalog/products?limit=1&limit=2".to_owned(),
        format!("/api/v1/catalog/products?q={long_q}"),
        "/api/v1/catalog/products?q=".to_owned(),
        "/api/v1/catalog/products?q=pao&category=t-raiz".to_owned(),
        "/api/v1/catalog/products?q=pao&store=s1".to_owned(),
        "/api/v1/catalog/products?q=pao&entity=junta-j".to_owned(),
        "/api/v1/catalog/stores?limit=1000".to_owned(),
        "/api/v1/catalog/stores?cursor=lixo".to_owned(),
        "/api/v1/catalog/stores?campo=1".to_owned(),
        "/api/v1/catalog/categories?campo=1".to_owned(),
        "/api/v1/catalog/stores/s1?campo=1".to_owned(),
    ];
    for uri in &unprocessable {
        let r = w.get(NP, uri).await?;
        assert_eq!(
            r.status,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{uri}: {}",
            r.json
        );
        assert_eq!(r.json["error"]["code"], "validation", "{uri}");
    }
    let long_slug = "a".repeat(65);
    let bad_requests = [
        format!("/api/v1/catalog/products?category={long_slug}"),
        "/api/v1/catalog/products?store=S1".to_owned(),
        "/api/v1/catalog/products?entity=junta_j".to_owned(),
        "/api/v1/catalog/products?category=p%C3%A3o".to_owned(),
        format!("/api/v1/catalog/products?cursor={}", "A".repeat(129)),
        format!("/api/v1/catalog/stores?entity={long_slug}"),
        format!("/api/v1/catalog/stores?cursor={}", "A".repeat(1383)),
        format!("/api/v1/catalog/stores/{long_slug}"),
        "/api/v1/catalog/stores/Loja".to_owned(),
    ];
    for uri in &bad_requests {
        let r = w.get(NP, uri).await?;
        assert_eq!(r.status, StatusCode::BAD_REQUEST, "{uri}: {}", r.json);
    }
    // Aspas, apóstrofo e % na pesquisa são só texto.
    for q in [
        "%27",
        "%22",
        "%25",
        "mel%20%27raro%27",
        "%22puro%22",
        "100%25",
        "%27%22%25",
    ] {
        let uri = format!("/api/v1/catalog/products?q={q}");
        assert_eq!(w.status(NP, &uri).await?, StatusCode::OK, "{uri}");
    }
    // Cursor de lojas não serve para produtos (e vice-versa).
    let v = w.ok(NP, "/api/v1/catalog/stores?limit=1").await?;
    let sc = v["next_cursor"].as_str().unwrap_or_default().to_owned();
    assert_eq!(
        w.status(NP, &format!("/api/v1/catalog/products?cursor={sc}"))
            .await?,
        StatusCode::UNPROCESSABLE_ENTITY
    );
    let _ = (w.np, w.ca, &w.ns);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn search_is_rate_limited_per_ip(opts: PgPoolOptions, conn: PgConnectOptions) -> TestResult {
    let w = world(&opts, &conn).await?;
    let ip = random_ip();
    let mut limited = None;
    for i in 0..65 {
        let r = get_from(&w.router, NP, "/api/v1/catalog/products?q=pao", ip).await?;
        if r.status == StatusCode::TOO_MANY_REQUESTS {
            limited = Some((i, r));
            break;
        }
        assert_eq!(r.status, StatusCode::OK);
    }
    let (i, r) = limited.ok_or_else(|| anyhow::anyhow!("pesquisa sem travão"))?;
    assert_eq!(i, 60, "as 60 primeiras passam");
    let retry: u64 = r
        .headers
        .get("retry-after")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    assert!((1..=60).contains(&retry), "{retry}");
    // Outro /64 e as listas sem `q` não são travados.
    let other = get_from(&w.router, NP, "/api/v1/catalog/products?q=pao", random_ip()).await?;
    assert_eq!(other.status, StatusCode::OK);
    let list = get_from(&w.router, NP, "/api/v1/catalog/products", ip).await?;
    assert_eq!(list.status, StatusCode::OK);
    let _ = (w.np, w.ca, &w.ns);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn search_fails_closed_without_redis(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    // Porta fechada: o Redis não responde (sem Redis falso).
    let down = router(&w.app, &w.ns, "redis://127.0.0.1:1")?;
    let r = get_from(&down, NP, "/api/v1/catalog/products?q=pao", w.ip).await?;
    assert_eq!(r.status, StatusCode::SERVICE_UNAVAILABLE, "{}", r.json);
    assert_eq!(r.json["error"]["code"], "service_unavailable");
    assert!(
        r.json["items"].is_null(),
        "sem resultados com o travão em baixo"
    );
    // As listas sem `q` não dependem do travão.
    let r = get_from(&down, NP, "/api/v1/catalog/products", w.ip).await?;
    assert_eq!(r.status, StatusCode::OK);
    Ok(())
}

#[sqlx::test(migrations = "../migrations")]
async fn anonymous_reads_leave_no_audit_event_nor_session(
    opts: PgPoolOptions,
    conn: PgConnectOptions,
) -> TestResult {
    let w = world(&opts, &conn).await?;
    let p1 = w.p[0];
    let uris = [
        "/api/v1/catalog/categories".to_owned(),
        "/api/v1/catalog/products".to_owned(),
        "/api/v1/catalog/products?q=pao".to_owned(),
        format!("/api/v1/catalog/products/{p1}"),
        "/api/v1/catalog/stores".to_owned(),
        "/api/v1/catalog/stores/s1".to_owned(),
    ];
    let mut by_tenant: Vec<(Uuid, Vec<Uuid>)> = vec![(w.np, Vec::new()), (w.ca, Vec::new())];
    for (tenant, host) in [(0, NP), (1, CA)] {
        for uri in &uris {
            let r = w.get(host, uri).await?;
            assert_eq!(r.status, StatusCode::OK, "{host}{uri}");
            assert!(r.headers.get("set-cookie").is_none(), "{uri}: Set-Cookie");
            // Só as categorias vão para cache; o resto leva o `no-store` por defeito das layers.
            let cache = r.headers.get("cache-control").and_then(|v| v.to_str().ok());
            let want = if uri.ends_with("/categories") {
                "public, max-age=60"
            } else {
                "no-store"
            };
            assert_eq!(cache, Some(want), "{uri}: Cache-Control");
            if uri.ends_with("/categories") {
                assert_eq!(
                    r.headers.get("vary").and_then(|v| v.to_str().ok()),
                    Some("Host"),
                    "{uri}: Vary"
                );
            }
            let rid = r
                .request_id()
                .ok_or_else(|| anyhow::anyhow!("sem x-request-id"))?;
            by_tenant[tenant].1.push(rid);
        }
    }
    // Nada na BD (lido como admin dentro de cada tenant) …
    for (tenant, rids) in &by_tenant {
        let reader = real_admin::real_admin(&w.app).await?;
        let mut tx = begin_tenant_tx(&w.app, TenantId::for_tests(*tenant), &reader).await?;
        let n: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM audit.audit_events WHERE request_id = ANY($1)",
        )
        .bind(rids)
        .fetch_one(&mut *tx)
        .await?;
        tx.rollback().await?;
        assert_eq!(n, 0, "eventos de leitura anónima");
    }
    // … nem no Stream da caixa negra deste teste.
    let redis = redis()?;
    let mut c = redis.get().await?;
    let len: i64 = redis::cmd("XLEN")
        .arg(format!("{}audit:stream", w.ns))
        .query_async(&mut c)
        .await?;
    assert_eq!(len, 0);
    Ok(())
}
