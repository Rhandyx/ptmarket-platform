//! Camada HTTP: router, middleware e endpoints de saúde.

pub mod audit_layer;
pub mod client_ip;
pub mod health;
pub mod openapi;
pub mod shutdown;
pub mod telemetry;

use std::time::Duration;

use axum::{
    Extension, Router,
    body::Body,
    http::{
        HeaderName, HeaderValue, Request, StatusCode,
        header::{
            CACHE_CONTROL, CONTENT_SECURITY_POLICY, REFERRER_POLICY, X_CONTENT_TYPE_OPTIONS,
            X_FRAME_OPTIONS,
        },
    },
    routing::{any, delete, get, post, put},
};
use tower::ServiceBuilder;
use tower_http::{
    limit::RequestBodyLimitLayer,
    request_id::{PropagateRequestIdLayer, RequestId, SetRequestIdLayer},
    set_header::SetResponseHeaderLayer,
    timeout::TimeoutLayer,
    trace::TraceLayer,
};
use tracing::Span;

use crate::{
    admin,
    audit::AuditClass,
    catalog,
    http::{
        audit_layer::{AuditLayerState, MakeRequestUuidV7, audited, take_client_request_id},
        client_ip::TrustedProxies,
    },
    identity::{
        self, Sessions,
        http::{with_csrf, with_request_host, with_sessions},
    },
    payments, sponsors,
    state::AppState,
    tenancy,
};

pub const MAX_BODY_BYTES: usize = 1024 * 1024;
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// A API só devolve JSON: nada se carrega, executa ou enquadra a partir de uma resposta dela.
pub const API_CSP: &str =
    "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";

/// Router sem proxies de confiança (`CF-Connecting-IP` nunca conta) e sem sessões.
pub fn router(state: AppState) -> Router {
    router_with(state, TrustedProxies::none())
}

/// Router completo SEM sessões (todos os pedidos são anónimos; sem `/api/v1/auth/*`). As rotas da
/// API entram em `api` e passam todas pela caixa negra (`audit_layer`); `/healthz` e `/readyz`
/// ficam fora (sem utilizador). Para o IP do cliente, servir com
/// `into_make_service_with_connect_info::<SocketAddr>()`.
pub fn router_with(state: AppState, trusted: TrustedProxies) -> Router {
    build(state, trusted, None)
}

/// Router completo COM sessões (cookie `__Host-`, CSRF e `/api/v1/auth/*`): o do binário.
pub fn router_with_sessions(
    state: AppState,
    trusted: TrustedProxies,
    sessions: Sessions,
) -> Router {
    build(state, trusted, Some(sessions))
}

fn build(state: AppState, trusted: TrustedProxies, sessions: Option<Sessions>) -> Router {
    let audit = AuditLayerState::new(state.db_primary.clone(), state.redis.clone(), trusted);
    let app = Router::new()
        .route("/healthz", get(health::healthz))
        .route("/readyz", get(health::readyz))
        .route("/health/live", get(health::health_live))
        .route("/health/ready", get(health::health_ready))
        .merge(api(state.clone(), audit, sessions))
        .with_state(state);
    with_edge_layers(app)
}

/// Rotas da API, de fora para dentro: `capture_host` (host efetivo para o CSRF; só com
/// `sessions`) → `resolve_host` (tenant pelo `Host`; nunca recusa) →
/// `authenticate` (sessão → `Actor`; só com `sessions`) → `AuditClass` → caixa negra →
/// `csrf_guard` (mutações com sessão) → handler (os extractores `ResolvedTenant`/`PlatformHost`
/// recusam com 404 por dentro da caixa negra).
pub fn api(
    state: AppState,
    audit: AuditLayerState,
    sessions: Option<Sessions>,
) -> Router<AppState> {
    let read_async = Router::new()
        .route("/api/v1/tenant", get(tenancy::http::tenant_info))
        // Geografia e entidades elegíveis (cartão 03/17): públicas, qualquer Host conhecido.
        .route("/api/v1/geo/districts", get(sponsors::http::districts))
        .route(
            "/api/v1/geo/municipalities",
            get(sponsors::http::municipalities),
        )
        .route("/api/v1/geo/parishes", get(sponsors::http::parishes))
        .route("/api/v1/sponsors/eligible", get(sponsors::http::eligible))
        // Âncora de comissão do formulário de registo (cartão 03/18): pública, sem sessão.
        .route(
            "/api/v1/signup/commission-preview",
            get(sponsors::http::commission_preview),
        )
        // Montra pública (cartão 04/05): catálogo por canal, anónimo, só leitura.
        .route("/api/v1/catalog/categories", get(catalog::http::categories))
        .route("/api/v1/catalog/products", get(catalog::http::products))
        .route("/api/v1/catalog/products/{id}", get(catalog::http::product))
        .route("/api/v1/catalog/stores", get(catalog::http::stores))
        .route("/api/v1/catalog/stores/{slug}", get(catalog::http::store));
    let Some(sessions) = sessions else {
        return with_host_resolution(
            Router::new().merge(audited(read_async, audit).layer(Extension(AuditClass::ReadAsync))),
            state,
        );
    };
    // Dados pessoais e sessões: leituras síncronas na caixa negra.
    let read_sync = Router::new()
        .route("/api/v1/auth/session", get(identity::http::session_status))
        .route("/api/v1/auth/logout", post(identity::http::logout))
        .route("/api/v1/auth/register", post(identity::customers::register))
        .route(
            "/api/v1/auth/register/form",
            get(identity::customers::register_form),
        )
        .route("/api/v1/auth/login", post(identity::login::login))
        .route(
            "/api/v1/me",
            get(identity::customers::get_me).patch(identity::customers::patch_me),
        )
        // Backoffice (cartão 02/19): login de staff e dados do próprio.
        .route("/api/v1/staff/auth/login", post(identity::staff::login))
        .route("/api/v1/staff/me", get(identity::staff::me))
        // 2FA TOTP (cartão 02/20): antes do 2FA (`RequireStaffPreMfa`) + CSRF.
        .route(
            "/api/v1/staff/mfa/totp/enroll",
            post(identity::totp::enroll),
        )
        .route(
            "/api/v1/staff/mfa/totp/confirm",
            post(identity::totp::confirm),
        )
        .route("/api/v1/staff/mfa/verify", post(identity::totp::verify))
        // Passkeys (cartão 02/21): gestão com sessão (`RequireStaff` + CSRF) e login anónimo
        // (`Origin` obrigatória: `ANONYMOUS_ORIGIN_PATHS`).
        .route(
            "/api/v1/staff/passkeys/register/start",
            post(identity::passkey::register_start),
        )
        .route(
            "/api/v1/staff/passkeys/register/finish",
            post(identity::passkey::register_finish),
        )
        .route("/api/v1/staff/passkeys", get(identity::passkey::list))
        .route(
            "/api/v1/staff/passkeys/{id}",
            delete(identity::passkey::remove),
        )
        .route(
            "/api/v1/staff/auth/passkey/start",
            post(identity::passkey::login_start),
        )
        .route(
            "/api/v1/staff/auth/passkey/finish",
            post(identity::passkey::login_finish),
        )
        // Patrocínios do lojista (cartão 03/19): pedir (dono + 2FA) e consultar (papel na loja).
        .route(
            "/api/v1/stores/{store_id}/sponsorships",
            get(sponsors::http::list_sponsorships).post(sponsors::http::request_sponsorship),
        )
        .route(
            "/api/v1/stores/{store_id}/sponsors/eligible",
            get(sponsors::http::eligible_for_store),
        )
        // Destino do pagamento (achado M1): dono + 2FA há ≤ 15 min + CSRF; só por `store_set_payout`.
        .route(
            "/api/v1/stores/{store_id}/payout",
            put(payments::payout::set_payout),
        )
        // Patrocínios da entidade (cartão 03/20): `sponsor_admin` + 2FA; a lista é leitura de
        // admin (síncrona na caixa negra, por isso neste grupo).
        // Entidades do `sponsor_admin` em sessão (cartão 04/06): leitura de admin (síncrona).
        .route("/api/v1/sponsors/mine", get(sponsors::http::my_sponsors))
        .route(
            "/api/v1/sponsors/{entity_id}/sponsorships",
            get(sponsors::http::entity_sponsorships),
        )
        .route(
            "/api/v1/sponsors/{entity_id}/sponsorships/{id}/approve",
            post(sponsors::http::approve_sponsorship),
        )
        .route(
            "/api/v1/sponsors/{entity_id}/sponsorships/{id}/reject",
            post(sponsors::http::reject_sponsorship),
        )
        .route(
            "/api/v1/sponsors/{entity_id}/sponsorships/{id}/revoke",
            post(sponsors::http::revoke_sponsorship),
        );
    // Consola de plataforma: o gate (`RequireSuperAdmin`) vale para o grupo INTEIRO (`.layer`),
    // incluindo os caminhos desconhecidos: qualquer caminho sob `/api/v1/superadmin` dá o mesmo 404
    // + `superadmin_gate`, exista ou não. O "fallback" é uma rota catch-all (e não `.fallback`):
    // as layers de fora (host, sessão, caixa negra, CSRF) são `route_layer` e só cobrem rotas.
    let superadmin = Router::new()
        .route("/whoami", get(identity::rbac::superadmin_whoami))
        // Timeline da caixa negra (cartão 02/23).
        .route("/audit/events", get(admin::audit_timeline::list_events))
        .route("/", any(identity::rbac::superadmin_not_found))
        .route("/{*rest}", any(identity::rbac::superadmin_not_found))
        .layer(axum::middleware::from_fn(identity::rbac::superadmin_gate));
    let read_sync = read_sync.nest("/api/v1/superadmin", superadmin);
    // Rotas de prova dos extractores de RBAC: só existem com a feature `test-support` (testes).
    #[cfg(feature = "test-support")]
    let read_sync = read_sync
        .route(
            "/api/v1/_test/stores/{store_id}",
            get(identity::rbac::test_store),
        )
        .route(
            "/api/v1/_test/stores/{store_id}/name",
            axum::routing::put(identity::rbac::test_store_name),
        )
        .route(
            "/api/v1/_test/stores/{store_id}/owner",
            get(identity::rbac::test_store_owner),
        )
        .route(
            "/api/v1/_test/sponsors/{entity_id}",
            get(identity::rbac::test_sponsor),
        )
        .route(
            "/api/v1/_test/tenants/{tenant_id}/admin",
            get(identity::rbac::test_tenant_admin),
        );
    let read_async = with_csrf(read_async, sessions.clone());
    let read_sync = with_csrf(read_sync, sessions.clone());
    let routes = Router::new()
        .merge(audited(read_async, audit.clone()).layer(Extension(AuditClass::ReadAsync)))
        .merge(audited(read_sync, audit).layer(Extension(AuditClass::ReadSync)));
    let routes = with_host_resolution(with_sessions(routes, sessions.clone()), state);
    with_request_host(routes, sessions)
}

/// Aplica a resolução do tenant pelo `Host` (por fora da caixa negra) às rotas de `router`.
pub fn with_host_resolution(router: Router<AppState>, state: AppState) -> Router<AppState> {
    router.route_layer(axum::middleware::from_fn_with_state(
        state,
        tenancy::http::resolve_host,
    ))
}

/// Layers de entrada (por esta ordem, de fora para dentro): o `x-request-id` do cliente sai do
/// pedido para `ClientRequestId`; a `SetRequestIdLayer` gera SEMPRE um UUIDv7; o span `request`
/// dos logs leva esse id; a resposta (também o 408 do timeout) leva-o no `x-request-id`; timeout;
/// limite do corpo. A caixa negra usa o mesmo id como `request_id`.
///
/// Por fora de todas, os cabeçalhos de segurança de cada resposta (também 408/413/erros): impostos
/// `nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, CORP `same-origin` e a CSP
/// [`API_CSP`]; `Cache-Control: no-store` só quando o handler não pôs outro (catálogo público). O
/// edge (`infra/caddy/routes.caddy`) impõe os mesmos e o HSTS; aqui é a defesa em profundidade.
pub fn with_edge_layers(router: Router) -> Router {
    edge_layers(router, REQUEST_TIMEOUT)
}

/// Só para testes: as mesmas layers com outro timeout. Não existe em `cargo build --release`.
#[cfg(feature = "test-support")]
pub fn with_edge_layers_for_tests(router: Router, timeout: Duration) -> Router {
    edge_layers(router, timeout)
}

fn edge_layers(router: Router, timeout: Duration) -> Router {
    let rid = HeaderName::from_static("x-request-id");
    // O span só leva o método e o id: nem corpo, nem cabeçalhos, nem caminho/query (podem trazer
    // tokens; a rota-modelo só se conhece depois do roteamento, na caixa negra).
    let layers = ServiceBuilder::new()
        .layer(SetResponseHeaderLayer::overriding(
            X_CONTENT_TYPE_OPTIONS,
            HeaderValue::from_static("nosniff"),
        ))
        .layer(SetResponseHeaderLayer::overriding(
            X_FRAME_OPTIONS,
            HeaderValue::from_static("DENY"),
        ))
        .layer(SetResponseHeaderLayer::overriding(
            REFERRER_POLICY,
            HeaderValue::from_static("no-referrer"),
        ))
        .layer(SetResponseHeaderLayer::overriding(
            HeaderName::from_static("cross-origin-resource-policy"),
            HeaderValue::from_static("same-origin"),
        ))
        .layer(SetResponseHeaderLayer::overriding(
            CONTENT_SECURITY_POLICY,
            HeaderValue::from_static(API_CSP),
        ))
        .layer(SetResponseHeaderLayer::if_not_present(
            CACHE_CONTROL,
            HeaderValue::from_static("no-store"),
        ))
        .layer(axum::middleware::from_fn(take_client_request_id))
        .layer(SetRequestIdLayer::new(rid.clone(), MakeRequestUuidV7))
        .layer(TraceLayer::new_for_http().make_span_with(request_span))
        .layer(PropagateRequestIdLayer::new(rid))
        .layer(TimeoutLayer::with_status_code(
            StatusCode::REQUEST_TIMEOUT,
            timeout,
        ))
        .layer(RequestBodyLimitLayer::new(MAX_BODY_BYTES));
    router.layer(layers)
}

fn request_span(req: &Request<Body>) -> Span {
    let request_id = req
        .extensions()
        .get::<RequestId>()
        .and_then(|r| r.header_value().to_str().ok())
        .unwrap_or_default();
    tracing::info_span!(
        "request",
        method = %req.method(),
        request_id = %request_id,
    )
}

#[cfg(test)]
mod tests {
    use axum::{body::Body, http::Request, response::IntoResponse, routing::get};
    use tower::ServiceExt;

    use super::*;

    type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

    async fn security_headers(path: &str) -> TestResult<axum::http::HeaderMap> {
        let app = with_edge_layers(Router::new().route("/plain", get(|| async { "ok" })).route(
            "/cached",
            get(|| async {
                (
                    [
                        (CACHE_CONTROL, "public, max-age=60"),
                        (X_FRAME_OPTIONS, "SAMEORIGIN"),
                        (CONTENT_SECURITY_POLICY, "default-src *"),
                    ],
                    "ok",
                )
                    .into_response()
            }),
        ));
        let req = Request::builder().uri(path).body(Body::empty())?;
        Ok(app.oneshot(req).await?.headers().clone())
    }

    #[tokio::test]
    async fn every_response_carries_the_security_headers() -> TestResult {
        for path in ["/plain", "/cached", "/nao-existe"] {
            let h = security_headers(path).await?;
            assert_eq!(h[X_CONTENT_TYPE_OPTIONS], "nosniff", "{path}");
            assert_eq!(h[X_FRAME_OPTIONS], "DENY", "{path}");
            assert_eq!(h[REFERRER_POLICY], "no-referrer", "{path}");
            assert_eq!(h["cross-origin-resource-policy"], "same-origin", "{path}");
            assert_eq!(h[CONTENT_SECURITY_POLICY], API_CSP, "{path}");
            assert_eq!(h.get_all(X_FRAME_OPTIONS).iter().count(), 1, "{path}");
        }
        // Sem Cache-Control do handler: no-store. Com ele (catálogo público): mantém-se.
        assert_eq!(security_headers("/plain").await?[CACHE_CONTROL], "no-store");
        assert_eq!(
            security_headers("/nao-existe").await?[CACHE_CONTROL],
            "no-store"
        );
        assert_eq!(
            security_headers("/cached").await?[CACHE_CONTROL],
            "public, max-age=60"
        );
        Ok(())
    }
}
