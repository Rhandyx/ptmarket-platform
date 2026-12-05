//! Rotas públicas read-only do catálogo (cartão 04/05): `GET /api/v1/catalog/*`.
//!
//! Todas anónimas, pelo canal do `Host` (`ResolvedTenant`: Host desconhecido ou de plataforma →
//! 404), classe `AuditClass::ReadAsync` (posta em `http::api`: leitura anónima não grava na caixa
//! negra), na réplica e SÓ por `tenancy::portal` (`begin_portal_read_tx` + `finish()`): este
//! módulo não escreve SQL. Sem `Set-Cookie`; só `categories` leva `Cache-Control` (curta).
//! Imagens: URLs absolutos `CDN_PUBLIC_URL` + `/` + chave (`AppState::cdn_public_url`; ver
//! `dto::images`).
//!
//! Input: query com `deny_unknown_fields` (forma inválida, campo desconhecido, `limit` fora de
//! 1..=48 ou cursor inválido → 422); slugs (`category`, `store`, `entity`, `{slug}`) com mais de 64
//! caracteres ou fora de `[a-z0-9-]` → 400; cursor acima do máximo → 400; `id` que não é UUID →
//! 404. Nunca 500 por input.
//!
//! Pesquisa (`q`): travão por IP (IPv6 pelo /64) com o `identity::throttle`, com chaves
//! (`catalog-search:`) e limites próprios (`SEARCH_LIMITS`: 60 pedidos por minuto) → 429 +
//! `Retry-After`. Redis em baixo → 503 (falha fechada, decisão do owner para os travões).
//!
//! Consultas à BD por rota (além de BEGIN, `SET TRANSACTION READ ONLY`, contexto e ROLLBACK):
//! - `categories`: 1.
//! - `products`: 4 (produtos, resumo das variantes, lojas, selos); +1 com `category`
//!   (`categories`); +2 com `store` (`store_by_slug`: loja + selos). Máximo 7 (os dois filtros).
//! - `products?q=`: 1 `SET LOCAL statement_timeout` + 1 (ids) + 4 (cartões).
//! - `products/{id}`: 4 (produto, variantes, loja, selos) + 1 com categoria = 5.
//! - `stores`: 1 `SET LOCAL statement_timeout` + 2 (lojas, selos).
//! - `stores/{slug}`: 2 (ficha, selos).

use std::{collections::HashSet, future::Future, time::Duration};

use axum::{
    Json,
    extract::{
        Path, Query, State,
        rejection::{PathRejection, QueryRejection},
    },
    http::{
        HeaderValue, StatusCode,
        header::{CACHE_CONTROL, VARY},
    },
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::{
    audit::AuditCtx,
    catalog::{
        cursor::{self, CursorError},
        dto::{
            Category, Lang, Product, ProductCard, ProductList, StoreCard, StoreList, StoreProfile,
        },
    },
    error::{AppError, FieldError},
    http::client_ip::ip_bucket,
    identity::throttle::{self, Gate, Keys, Limits, Snapshot},
    state::AppState,
    tenancy::{
        PortalCategory, PortalReadTx, ProductFilter, ResolvedTenant, begin_portal_read_tx,
        portal::MAX_PAGE_LIMIT,
    },
};

/// `limit` por omissão.
pub const DEFAULT_LIMIT: i64 = 24;

/// Máximo de caracteres de um slug recebido.
pub const MAX_SLUG_CHARS: usize = 64;

/// `Cache-Control` de `categories` (teto de 2000 linhas: cache curta).
const CATEGORIES_CACHE: &str = "public, max-age=60";

/// Prefixo das chaves Redis do travão da pesquisa (separadas das do login).
const SEARCH_THROTTLE_NS: &str = "catalog-search:";

/// Limites do travão da pesquisa: 60 pedidos por minuto por IP (/64 em IPv6). Só o volume conta:
/// os campos de falhas/captcha/espera ficam como no login mas nunca são usados (a pesquisa nunca
/// chama `throttle::failed`, por isso nunca há espera armada).
pub const SEARCH_LIMITS: Limits = Limits {
    fail_ttl: Duration::from_secs(15 * 60),
    captcha_after: 3,
    backoff_from: 5,
    backoff_unit: Duration::from_secs(1),
    backoff_cap: Duration::from_secs(900),
    ip_max: 60,
    ip_window: Duration::from_secs(60),
    email_max: u64::MAX,
    email_window: Duration::from_secs(60),
};

/// Recusa das rotas do catálogo: um `AppError` ou um 400 (slug ou cursor demasiado grande).
#[derive(Debug)]
pub enum CatalogError {
    App(AppError),
    BadRequest(&'static str, &'static str),
}

impl From<AppError> for CatalogError {
    fn from(e: AppError) -> Self {
        Self::App(e)
    }
}

impl IntoResponse for CatalogError {
    fn into_response(self) -> Response {
        match self {
            Self::App(e) => e.into_response(),
            Self::BadRequest(field, message) => {
                let body = json!({ "error": {
                    "code": "bad_request",
                    "message": "Parâmetros inválidos.",
                    "fields": [{ "field": field, "message": message }],
                }});
                (StatusCode::BAD_REQUEST, Json(body)).into_response()
            }
        }
    }
}

type Reply = Result<Response, CatalogError>;

fn invalid(field: &str, message: &str) -> CatalogError {
    CatalogError::App(AppError::Validation(vec![FieldError {
        field: field.to_owned(),
        message: message.to_owned(),
    }]))
}

/// Query com forma inválida ou campo desconhecido → 422 (sem ecoar o texto do erro).
fn query<T>(q: Result<Query<T>, QueryRejection>) -> Result<T, CatalogError> {
    q.map(|Query(v)| v)
        .map_err(|_| invalid("query", "parâmetro inválido ou desconhecido"))
}

/// Slug de query/path: 1..=64 caracteres em `[a-z0-9-]`, senão 400.
fn slug(field: &'static str, s: &str) -> Result<(), CatalogError> {
    let ok = !s.is_empty()
        && s.len() <= MAX_SLUG_CHARS
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    if ok {
        Ok(())
    } else {
        Err(CatalogError::BadRequest(
            field,
            "até 64 caracteres em [a-z0-9-]",
        ))
    }
}

fn opt_slug(field: &'static str, s: Option<&str>) -> Result<(), CatalogError> {
    s.map_or(Ok(()), |s| slug(field, s))
}

/// `limit`: 1..=48, por omissão 24; fora disso → 422.
fn limit(l: Option<i64>) -> Result<i64, CatalogError> {
    match l {
        None => Ok(DEFAULT_LIMIT),
        Some(l) if (1..=MAX_PAGE_LIMIT).contains(&l) => Ok(l),
        Some(_) => Err(invalid("limit", "entre 1 e 48")),
    }
}

fn cursor_error(e: CursorError) -> CatalogError {
    match e {
        CursorError::TooLong => CatalogError::BadRequest("cursor", "cursor demasiado longo"),
        CursorError::Invalid => invalid("cursor", "cursor inválido"),
    }
}

/// Abre a transação de leitura do canal, corre `f` e fecha-a (também quando `f` falha).
async fn read<T, F>(
    s: &AppState,
    tenant: &ResolvedTenant,
    ctx: &AuditCtx,
    f: F,
) -> Result<T, CatalogError>
where
    F: AsyncFnOnce(&mut PortalReadTx) -> Result<T, CatalogError>,
{
    let mut tx = begin_portal_read_tx(&s.db_replica, tenant, ctx).await?;
    let out = f(&mut tx).await;
    tx.finish().await?;
    out
}

/// Decisão do travão da pesquisa: sem contadores (Redis em baixo) → 503 (falha fechada); acima
/// do limite → 429 + `Retry-After`; senão segue (o captcha não se aplica).
pub fn search_gate(snap: Option<Snapshot>, limits: &Limits) -> Result<(), AppError> {
    if snap.is_none() {
        return Err(AppError::ServiceUnavailable);
    }
    match throttle::decide(snap, limits) {
        Gate::TooMany { retry_after_s } => Err(AppError::TooManyRequests { retry_after_s }),
        Gate::Proceed { .. } => Ok(()),
    }
}

/// Travão da pesquisa por IP (/64 em IPv6), com `SEARCH_LIMITS` (ver `search_gate`).
///
/// Sem IP do cliente (`ip_bucket` = `"none"`) todos os pedidos partilham um só contador: falha
/// fechada (429 partilhado), nunca aberta. Em produção o peer TCP existe sempre (o binário serve
/// com `ConnectInfo`); só pedidos sem `ConnectInfo` (testes) caem aqui.
fn throttle_gate(s: &AppState, ctx: &AuditCtx) -> impl Future<Output = Result<(), AppError>> {
    let ip = ctx.ip();
    let account: String = Sha256::digest(ip_bucket(ip).as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let keys = Keys::new(SEARCH_THROTTLE_NS, &account, ip);
    let redis = s.redis.clone();
    async move {
        // Os contadores de falhas destas chaves expiram sozinhos e nunca armam espera.
        search_gate(
            throttle::begin(&redis, &keys, &SEARCH_LIMITS).await,
            &SEARCH_LIMITS,
        )
    }
}

fn product_page(items: Vec<ProductCard>, next: Option<Uuid>) -> Result<Response, CatalogError> {
    Ok(Json(ProductList {
        items,
        next_cursor: next.map(cursor::encode_product),
    })
    .into_response())
}

/// A categoria `slug` e as descendentes (em largura); `None` se o slug não existir ou se a
/// categoria não tiver produtos NESTE canal (`has_products`, já com as descendentes): para o canal
/// é desconhecida (404).
fn category_ids(cats: &[PortalCategory], slug: &str) -> Option<Vec<Uuid>> {
    let root = cats.iter().find(|c| c.slug == slug && c.has_products)?.id;
    let mut ids = vec![root];
    let mut seen: HashSet<Uuid> = HashSet::from([root]);
    let mut i = 0;
    while let Some(&parent) = ids.get(i) {
        for c in cats {
            if c.parent_id == Some(parent) && seen.insert(c.id) {
                ids.push(c.id);
            }
        }
        i += 1;
    }
    Some(ids)
}

// ---------------------------------------------------------------------------------------------
// Rotas
// ---------------------------------------------------------------------------------------------

/// Categorias do catálogo (árvore plana, por `sort_order`), com `has_products` neste canal.
#[utoipa::path(
    get,
    path = "/api/v1/catalog/categories",
    tag = "catalog",
    responses(
        (status = 200, description = "Categorias", body = Vec<Category>,
            headers(
                ("Cache-Control" = String, description = "public, max-age=60"),
                ("Vary" = String, description = "Host (a resposta depende do canal)")
            )),
        (status = 404, description = "Host desconhecido ou tenant inativo"),
        (status = 429, description = "Demasiados hosts desconhecidos deste cliente"),
        (status = 503, description = "Serviço temporariamente indisponível")
    )
)]
pub async fn categories(
    State(s): State<AppState>,
    tenant: ResolvedTenant,
    ctx: AuditCtx,
    q: Result<Query<NoQuery>, QueryRejection>,
) -> Reply {
    query(q)?;
    let lang = Lang::of(tenant.country_code());
    let cats = read(&s, &tenant, &ctx, async |tx| Ok(tx.categories().await?)).await?;
    let out: Vec<Category> = cats.iter().map(|c| Category::new(c, lang)).collect();
    let mut resp = Json(out).into_response();
    // `has_products` depende do canal (`Host`): uma cache partilhada nunca mistura canais.
    let h = resp.headers_mut();
    h.insert(CACHE_CONTROL, HeaderValue::from_static(CATEGORIES_CACHE));
    h.insert(VARY, HeaderValue::from_static("Host"));
    Ok(resp)
}

/// Query das rotas sem parâmetros: qualquer campo → 422.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoQuery {}

/// Query de `GET /api/v1/catalog/products`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProductsQuery {
    pub category: Option<String>,
    pub store: Option<String>,
    pub entity: Option<String>,
    pub q: Option<String>,
    pub cursor: Option<String>,
    pub limit: Option<i64>,
}

/// Produtos visíveis neste canal, mais recentes primeiro. Com `q`: pesquisa pelo título (sem
/// acentos), sem outros filtros (v1).
#[utoipa::path(
    get,
    path = "/api/v1/catalog/products",
    tag = "catalog",
    params(
        ("category" = Option<String>, Query, description = "Slug da categoria (inclui as descendentes); [a-z0-9-], até 64"),
        ("store" = Option<String>, Query, description = "Slug da loja; [a-z0-9-], até 64"),
        ("entity" = Option<String>, Query, description = "Slug da entidade patrocinadora; [a-z0-9-], até 64"),
        ("q" = Option<String>, Query, description = "Pesquisa (1 a 200 caracteres); não se combina com os filtros"),
        ("cursor" = Option<String>, Query, description = "`next_cursor` da página anterior"),
        ("limit" = Option<i64>, Query, description = "1..48 (por omissão 24)")
    ),
    responses(
        (status = 200, description = "Página de produtos", body = ProductList),
        (status = 400, description = "Slug ou cursor com formato inválido"),
        (status = 404, description = "Host desconhecido, ou categoria/loja inexistente ou sem produtos neste canal"),
        (status = 422, description = "Parâmetro desconhecido, limit, cursor ou q inválidos, ou q com filtros"),
        (status = 429, description = "Demasiadas pesquisas (60 por minuto); repetir depois de `Retry-After` segundos",
            headers(("Retry-After" = u64, description = "Segundos até poder repetir"))),
        (status = 503, description = "Serviço temporariamente indisponível (também o travão da pesquisa sem Redis)")
    )
)]
pub async fn products(
    State(s): State<AppState>,
    tenant: ResolvedTenant,
    ctx: AuditCtx,
    q: Result<Query<ProductsQuery>, QueryRejection>,
) -> Reply {
    let q = query(q)?;
    let limit = limit(q.limit)?;
    opt_slug("category", q.category.as_deref())?;
    opt_slug("store", q.store.as_deref())?;
    opt_slug("entity", q.entity.as_deref())?;
    let after = q
        .cursor
        .as_deref()
        .map(cursor::decode_product)
        .transpose()
        .map_err(cursor_error)?;
    let lang = Lang::of(tenant.country_code());

    if let Some(text) = q.q {
        if q.category.is_some() || q.store.is_some() || q.entity.is_some() {
            return Err(invalid("q", "a pesquisa não se combina com filtros"));
        }
        throttle_gate(&s, &ctx).await?;
        let page = read(&s, &tenant, &ctx, async |tx| {
            Ok(tx.search_products(&text, after, limit).await?)
        })
        .await?;
        let items = page
            .items
            .iter()
            .map(|c| ProductCard::new(c, lang, s.cdn_public_url.as_deref()))
            .collect();
        return product_page(items, page.next);
    }

    let page = read(&s, &tenant, &ctx, async |tx| {
        let category_ids = match q.category.as_deref() {
            None => None,
            Some(c) => {
                let cats = tx.categories().await?;
                Some(category_ids(&cats, c).ok_or(AppError::NotFound)?)
            }
        };
        let store_id = match q.store.as_deref() {
            None => None,
            Some(st) => Some(tx.store_by_slug(st).await?.ok_or(AppError::NotFound)?.id),
        };
        let filter = ProductFilter {
            category_ids,
            store_id,
            entity_slug: q.entity.clone(),
        };
        Ok(tx.products_page(&filter, after, limit).await?)
    })
    .await?;
    let items = page
        .items
        .iter()
        .map(|c| ProductCard::new(c, lang, s.cdn_public_url.as_deref()))
        .collect();
    product_page(items, page.next)
}

/// Página de produto. Inexistente, não publicado ou de loja invisível neste canal: o mesmo 404.
#[utoipa::path(
    get,
    path = "/api/v1/catalog/products/{id}",
    tag = "catalog",
    params(("id" = String, Path, format = "uuid", description = "Id do produto")),
    responses(
        (status = 200, description = "Produto", body = Product),
        (status = 404, description = "Produto não encontrado neste canal (ou Host desconhecido)"),
        (status = 503, description = "Serviço temporariamente indisponível")
    )
)]
pub async fn product(
    State(s): State<AppState>,
    tenant: ResolvedTenant,
    ctx: AuditCtx,
    id: Result<Path<Uuid>, PathRejection>,
    q: Result<Query<NoQuery>, QueryRejection>,
) -> Reply {
    let Ok(Path(id)) = id else {
        return Err(AppError::NotFound.into());
    };
    query(q)?;
    let lang = Lang::of(tenant.country_code());
    let out = read(&s, &tenant, &ctx, async |tx| {
        let Some(p) = tx.product_by_id(id).await? else {
            return Err(AppError::NotFound.into());
        };
        let cats = match p.category_id {
            Some(_) => tx.categories().await?,
            None => Vec::new(),
        };
        Ok(Product::new(&p, &cats, lang, s.cdn_public_url.as_deref()))
    })
    .await?;
    Ok(Json(out).into_response())
}

/// Query de `GET /api/v1/catalog/stores`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StoresQuery {
    pub entity: Option<String>,
    pub cursor: Option<String>,
    pub limit: Option<i64>,
}

/// Lojas visíveis neste canal, por nome.
#[utoipa::path(
    get,
    path = "/api/v1/catalog/stores",
    tag = "catalog",
    params(
        ("entity" = Option<String>, Query, description = "Só lojas com selo desta entidade; [a-z0-9-], até 64"),
        ("cursor" = Option<String>, Query, description = "`next_cursor` da página anterior"),
        ("limit" = Option<i64>, Query, description = "1..48 (por omissão 24)")
    ),
    responses(
        (status = 200, description = "Página de lojas", body = StoreList),
        (status = 400, description = "Slug ou cursor com formato inválido"),
        (status = 404, description = "Host desconhecido ou tenant inativo"),
        (status = 422, description = "Parâmetro desconhecido, limit ou cursor inválidos"),
        (status = 503, description = "Serviço temporariamente indisponível")
    )
)]
pub async fn stores(
    State(s): State<AppState>,
    tenant: ResolvedTenant,
    ctx: AuditCtx,
    q: Result<Query<StoresQuery>, QueryRejection>,
) -> Reply {
    let q = query(q)?;
    let limit = limit(q.limit)?;
    opt_slug("entity", q.entity.as_deref())?;
    let after = q
        .cursor
        .as_deref()
        .map(cursor::decode_store)
        .transpose()
        .map_err(cursor_error)?;
    let page = read(&s, &tenant, &ctx, async |tx| {
        Ok(tx.stores_page(q.entity.as_deref(), after, limit).await?)
    })
    .await?;
    Ok(Json(StoreList {
        items: page.items.iter().map(StoreCard::from).collect(),
        next_cursor: page.next.map(|(name, id)| cursor::encode_store(&name, id)),
    })
    .into_response())
}

/// Ficha pública da loja (identificação e contacto do comerciante).
#[utoipa::path(
    get,
    path = "/api/v1/catalog/stores/{slug}",
    tag = "catalog",
    params(("slug" = String, Path, description = "Slug da loja; [a-z0-9-], até 64")),
    responses(
        (status = 200, description = "Ficha da loja", body = StoreProfile),
        (status = 400, description = "Slug com formato inválido"),
        (status = 404, description = "Loja não encontrada neste canal (ou Host desconhecido)"),
        (status = 503, description = "Serviço temporariamente indisponível")
    )
)]
pub async fn store(
    State(s): State<AppState>,
    tenant: ResolvedTenant,
    ctx: AuditCtx,
    path: Result<Path<String>, PathRejection>,
    q: Result<Query<NoQuery>, QueryRejection>,
) -> Reply {
    let Ok(Path(store_slug)) = path else {
        return Err(AppError::NotFound.into());
    };
    query(q)?;
    slug("slug", &store_slug)?;
    let out = read(&s, &tenant, &ctx, async |tx| {
        let p = tx.store_profile_by_slug(&store_slug).await?;
        p.as_ref()
            .map(StoreProfile::from)
            .ok_or(AppError::NotFound.into())
    })
    .await?;
    Ok(Json(out).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tenancy::PortalCategory;
    use serde_json::json;

    #[test]
    fn slugs_are_short_lowercase_ascii() {
        assert!(slug("s", "padaria-do-ze-2").is_ok());
        for bad in [
            "",
            "Padaria",
            "pão",
            "a_b",
            "a b",
            "a'b",
            "../x",
            &"a".repeat(65),
        ] {
            assert!(matches!(
                slug("s", bad),
                Err(CatalogError::BadRequest("s", _))
            ));
        }
        assert!(slug("s", &"a".repeat(64)).is_ok());
    }

    #[test]
    fn search_gate_fails_closed_and_allows_sixty_per_minute() {
        let snap = |n: u64| Snapshot {
            ip_attempts: n,
            ip_window_left_ms: 1_500,
            email_attempts: n,
            acct_failures: n,
            ip_failures: n,
            ip_lock_left_ms: 0,
        };
        assert!(matches!(
            search_gate(None, &SEARCH_LIMITS),
            Err(AppError::ServiceUnavailable)
        ));
        assert!(search_gate(Some(snap(1)), &SEARCH_LIMITS).is_ok());
        // Contadores de falhas altos (nunca descontados) não travam nem pedem nada.
        assert!(search_gate(Some(snap(60)), &SEARCH_LIMITS).is_ok());
        assert!(matches!(
            search_gate(Some(snap(61)), &SEARCH_LIMITS),
            Err(AppError::TooManyRequests { retry_after_s: 2 })
        ));
    }

    #[test]
    fn limit_is_one_to_forty_eight() {
        assert_eq!(limit(None).ok(), Some(24));
        assert_eq!(limit(Some(1)).ok(), Some(1));
        assert_eq!(limit(Some(48)).ok(), Some(48));
        for bad in [0, -1, 49, 1000, i64::MAX] {
            assert!(limit(Some(bad)).is_err());
        }
    }

    fn cat(id: Uuid, parent: Option<Uuid>, slug: &str) -> PortalCategory {
        PortalCategory {
            id,
            parent_id: parent,
            slug: slug.to_owned(),
            name: json!({"pt": slug}),
            is_featured: false,
            sort_order: 0,
            has_products: true,
        }
    }

    #[test]
    fn category_includes_descendants_and_survives_cycles() {
        let (a, b, c, d) = (
            Uuid::now_v7(),
            Uuid::now_v7(),
            Uuid::now_v7(),
            Uuid::now_v7(),
        );
        let cats = [
            cat(a, None, "a"),
            cat(b, Some(a), "b"),
            cat(c, Some(b), "c"),
            cat(d, None, "d"),
        ];
        assert_eq!(category_ids(&cats, "a"), Some(vec![a, b, c]));
        assert_eq!(category_ids(&cats, "c"), Some(vec![c]));
        assert_eq!(category_ids(&cats, "x"), None);
        let mut empty = cat(d, None, "vazia");
        empty.has_products = false;
        assert_eq!(category_ids(&[empty], "vazia"), None);
        let cyc = [cat(a, Some(b), "a"), cat(b, Some(a), "b")];
        assert_eq!(category_ids(&cyc, "a"), Some(vec![a, b]));
    }
}
