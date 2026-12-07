//! Documento OpenAPI (contrato com o frontend): `cargo run --bin openapi` escreve `openapi.json`.

use utoipa::OpenApi;

use crate::{admin, catalog, http::health, identity, payments, sponsors, tenancy};

#[derive(OpenApi)]
#[openapi(
    paths(
        health::healthz,
        health::readyz,
        health::health_live,
        health::health_ready,
        tenancy::http::tenant_info,
        identity::http::session_status,
        identity::http::logout,
        identity::customers::register,
        identity::customers::register_form,
        identity::login::login,
        identity::customers::get_me,
        identity::customers::patch_me,
        identity::staff::login,
        identity::staff::me,
        identity::totp::enroll,
        identity::totp::confirm,
        identity::totp::verify,
        identity::passkey::register_start,
        identity::passkey::register_finish,
        identity::passkey::list,
        identity::passkey::remove,
        identity::passkey::login_start,
        identity::passkey::login_finish,
        identity::rbac::superadmin_whoami,
        admin::audit_timeline::list_events,
        sponsors::http::districts,
        sponsors::http::municipalities,
        sponsors::http::parishes,
        sponsors::http::eligible,
        sponsors::http::commission_preview,
        sponsors::http::request_sponsorship,
        sponsors::http::list_sponsorships,
        sponsors::http::eligible_for_store,
        sponsors::http::entity_sponsorships,
        sponsors::http::approve_sponsorship,
        sponsors::http::reject_sponsorship,
        sponsors::http::revoke_sponsorship,
        sponsors::http::my_sponsors,
        payments::payout::set_payout,
        catalog::http::categories,
        catalog::http::products,
        catalog::http::product,
        catalog::http::stores,
        catalog::http::store
    ),
    info(title = "PT Market API", version = "0.1.0")
)]
pub struct ApiDoc;
