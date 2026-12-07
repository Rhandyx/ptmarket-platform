//! Destino do pagamento da loja (achado M1, migration 0042): `PUT /api/v1/stores/{store_id}/payout`.
//!
//! Só o `merchant_owner` da loja, numa sessão de plataforma sem impersonação, com o 2FA feito há no
//! máximo [`MFA_FRESHNESS`] e com o ator `merchant` (o único que a porta da BD aceita). O corpo traz
//! só o IBAN: a chave de split da eupago e a conta Stripe vêm das integrações (nunca do lojista);
//! o handler lê o estado atual com `SELECT … FOR UPDATE` e só mantém o split/Stripe se o MAC atual
//! passar no `verify` (senão vão a NULL: um split/Stripe plantado sem a chave nunca é assinado) e
//! assina o estado COMPLETO com a versão seguinte (`payments::payout_mac`, anti-replay). A escrita é
//! só pela DEFINER `public.store_set_payout`. O IBAN nunca vai para logs nem para a caixa negra (a
//! L1 da BD grava-o mascarado); os erros da BD só registam o SQLSTATE.

use std::time::{Duration, SystemTime};

use axum::{
    Extension, Json,
    extract::{State, rejection::JsonRejection},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use utoipa::ToSchema;

use crate::{
    audit::{ActorType, AuditCtx, AuditEvent, Outcome, record},
    error::{AppError, FieldError},
    http::audit_layer::Denied,
    identity::{
        elevate::NoImpersonation,
        http::{CurrentSession, no_store},
        rbac::{DENIED_IDOR, DENIED_MFA, DENIED_RBAC, RequireStoreOwner},
    },
    payments::payout_mac::{PayoutDestination, PayoutMacError},
    state::AppState,
    tenancy::db::begin_store_tx,
};

/// Idade máxima do 2FA da sessão para mudar o destino do pagamento (= a porta da 0042).
pub const MFA_FRESHNESS: Duration = Duration::from_secs(15 * 60);
/// Máximo de caracteres do IBAN recebido (antes de tirar os espaços; o IBAN tem no máximo 34).
pub const MAX_IBAN_INPUT_CHARS: usize = 64;
/// A porta da BD recusou depois de a app ter aceitado (ex.: 2FA expirou entretanto).
pub const DENIED_PAYOUT_GATE: Denied = Denied("payout_gate");

const ACTION_PAYOUT_SET: &str = "store.payout_set";
const TARGET_STORE: &str = "store";
/// SQLSTATE `insufficient_privilege` (porta da `store_set_payout`).
const SQLSTATE_GATE: &str = "42501";
/// SQLSTATE `invalid_parameter_value` (validação da `store_set_payout`).
const SQLSTATE_INVALID: &str = "22023";

/// Corpo de `PUT /api/v1/stores/{store_id}/payout`: só o IBAN (com ou sem espaços).
#[derive(Deserialize, ToSchema)]
#[serde(deny_unknown_fields)]
pub struct PayoutRequest {
    pub iban: String,
}

/// Resposta: só os 4 últimos caracteres do IBAN gravado.
#[derive(Serialize, ToSchema)]
pub struct PayoutUpdated {
    pub iban_last4: String,
}

/// IBAN normalizado (sem espaços, maiúsculas) e validado como na BD: `^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$`,
/// PT ⇒ 25 caracteres, ISO 13616 mod-97 = 1. Erro → mensagem para o campo `iban` (sem o valor).
pub fn normalize_iban(raw: &str) -> Result<String, &'static str> {
    if raw.chars().count() > MAX_IBAN_INPUT_CHARS {
        return Err("IBAN demasiado longo");
    }
    let iban: String = raw
        .chars()
        .filter(|c| !c.is_whitespace())
        .map(|c| c.to_ascii_uppercase())
        .collect();
    let b = iban.as_bytes();
    let shape = (15..=34).contains(&b.len())
        && b.iter().take(2).all(u8::is_ascii_uppercase)
        && b.iter().skip(2).take(2).all(u8::is_ascii_digit)
        && b.iter()
            .skip(4)
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit());
    if !shape {
        return Err("IBAN com formato inválido");
    }
    if iban.starts_with("PT") && b.len() != 25 {
        return Err("IBAN português tem 25 caracteres");
    }
    let rem = b
        .iter()
        .skip(4)
        .chain(b.iter().take(4))
        .fold(0_u32, |rem, &c| {
            if c.is_ascii_digit() {
                (rem * 10 + u32::from(c - b'0')) % 97
            } else {
                (rem * 100 + u32::from(c - b'A' + 10)) % 97
            }
        });
    if rem != 1 {
        return Err("IBAN com dígitos de controlo errados");
    }
    Ok(iban)
}

fn denied(reason: Denied, err: AppError) -> Response {
    no_store((Extension(reason), err).into_response())
}

fn invalid_field(field: &str, message: &str) -> Response {
    no_store(
        AppError::Validation(vec![FieldError {
            field: field.to_owned(),
            message: message.to_owned(),
        }])
        .into_response(),
    )
}

fn invalid_iban(message: &str) -> Response {
    invalid_field("iban", message)
}

/// Erro da BD neste handler → 500 registando só o SQLSTATE (ou o tipo de erro): o `Debug` de um
/// erro do Postgres pode trazer o DETAIL "Failing row contains (…)" com o IBAN.
fn payout_db_error(e: &sqlx::Error) -> AppError {
    let what = match e {
        sqlx::Error::Database(d) => d
            .code()
            .map_or_else(|| "sem SQLSTATE".to_owned(), |c| format!("SQLSTATE {c}")),
        sqlx::Error::PoolTimedOut => "pool esgotado".to_owned(),
        sqlx::Error::Io(_) | sqlx::Error::Tls(_) => "ligação".to_owned(),
        _ => "outro erro do sqlx".to_owned(),
    };
    AppError::Internal(anyhow::anyhow!("destino do pagamento: erro da BD ({what})"))
}

/// Estado atual do destino: iban, eupago_split_key, stripe_account_id, payout_mac, payout_mac_kid,
/// payout_version.
type CurrentPayout = (
    String,
    Option<String>,
    Option<String>,
    Option<Vec<u8>>,
    Option<String>,
    i64,
);

fn bad_request() -> Response {
    let body = json!({ "error": {
        "code": "bad_request",
        "message": "Parâmetros inválidos.",
        "fields": [{ "field": "iban", "message": "corpo JSON só com iban (texto)" }],
    }});
    no_store((StatusCode::BAD_REQUEST, Json(body)).into_response())
}

/// 2FA da sessão feito há no máximo `MFA_FRESHNESS`. Um carimbo no futuro (relógios da app e da BD
/// desfasados) conta como recente: a porta da BD volta a verificar com o relógio dela.
fn mfa_fresh(at: Option<SystemTime>) -> bool {
    at.is_some_and(|t| {
        SystemTime::now()
            .duration_since(t)
            .map_or(true, |d| d <= MFA_FRESHNESS)
    })
}

/// O dono da loja grava o IBAN de recebimento. O estado completo (tenant, loja, versão, IBAN, split
/// eupago, conta Stripe) é assinado com a `PAYOUT_MAC_KEY`; sem MAC válido a loja não é pagável.
#[utoipa::path(
    put,
    path = "/api/v1/stores/{store_id}/payout",
    tag = "payments",
    params(
        ("store_id" = String, Path, description = "Id da loja"),
        ("X-CSRF-Token" = String, Header, description = "Token CSRF da sessão")
    ),
    request_body = PayoutRequest,
    responses(
        (status = 200, description = "IBAN gravado e assinado", body = PayoutUpdated),
        (status = 400, description = "Corpo inválido ou com campos desconhecidos"),
        (status = 401, description = "Sem sessão de backoffice"),
        (status = 403, description = "Não é o dono da loja ou tem outro papel de staff (`rbac`), 2FA em falta ou com mais de 15 minutos (`mfa_required`), impersonação (`impersonation`), CSRF (`csrf`) ou porta da BD (`payout_gate`)"),
        (status = 404, description = "Loja sem papel do utilizador ou inexistente"),
        (status = 422, description = "IBAN inválido (campo `iban`) ou destino inválido (campo `payout`)"),
        (status = 503, description = "Serviço temporariamente indisponível")
    )
)]
pub async fn set_payout(
    State(st): State<AppState>,
    r: RequireStoreOwner,
    // Destino do dinheiro: nunca por impersonação (a porta da BD também o recusa).
    _ni: NoImpersonation,
    ctx: AuditCtx,
    cur: CurrentSession,
    body: Result<Json<PayoutRequest>, JsonRejection>,
) -> Result<Response, AppError> {
    // A porta da BD só aceita `app.actor_type = 'merchant'`: um dono de loja que seja também
    // super_admin/tenant_admin/sponsor_admin tem outro ator e é recusado já aqui (falha fechado).
    if ctx.actor_type() != ActorType::Merchant {
        return Ok(denied(DENIED_RBAC, AppError::Forbidden));
    }
    let Some(info) = cur.info() else {
        return Err(AppError::Unauthorized);
    };
    if !mfa_fresh(info.mfa_verified_at) {
        return Ok(denied(DENIED_MFA, AppError::Forbidden));
    }
    let Ok(Json(body)) = body else {
        return Ok(bad_request());
    };
    let iban = match normalize_iban(&body.iban) {
        Ok(iban) => iban,
        Err(message) => return Ok(invalid_iban(message)),
    };
    let Some(key) = cur.sessions().payout_mac().cloned() else {
        tracing::error!("destino do pagamento sem PAYOUT_MAC_KEY (Sessions::with_payout_mac); 503");
        return Err(AppError::ServiceUnavailable);
    };

    let mut tx = begin_store_tx(&st.db_primary, &r.scope(), &ctx).await?;
    // Estado atual bloqueado até ao COMMIT. `query_as` com SQL estático: as colunas `payout_*` só
    // existem com a 0042 (a BD de dev partilhada pode ainda não a ter para o `cargo sqlx prepare`).
    let current: Option<CurrentPayout> = sqlx::query_as(
        "SELECT iban::text, eupago_split_key::text, stripe_account_id::text, payout_mac::bytea,
                payout_mac_kid::text, payout_version::bigint
         FROM stores WHERE id = $1::uuid AND tenant_id = $2::uuid FOR UPDATE",
    )
    .bind(r.store_id)
    .bind(r.tenant_id.as_uuid())
    .fetch_optional(&mut *tx)
    .await
    .map_err(|e| payout_db_error(&e))?;
    let Some((cur_iban, cur_split, cur_stripe, cur_mac, cur_kid, cur_version)) = current else {
        return Ok(denied(DENIED_IDOR, AppError::NotFound));
    };
    let next_version = u64::try_from(cur_version)
        .ok()
        .and_then(|v| v.checked_add(1).map(|n| (v, n)))
        .and_then(|(v, n)| i64::try_from(n).ok().map(|n_db| (v, n, n_db)));
    let Some((cur_version, next_version, next_version_db)) = next_version else {
        return Err(AppError::Internal(anyhow::anyhow!(
            "destino do pagamento: payout_version fora do intervalo"
        )));
    };
    // O split/Stripe atuais só se mantêm se o estado atual estiver assinado pela chave atual: um
    // valor plantado na BD sem a chave (MAC NULL, falso ou de outra chave) nunca chega a ser
    // assinado; vai a NULL e as integrações têm de voltar a ligar.
    let previous = key.verify(
        &PayoutDestination {
            tenant_id: r.tenant_id.as_uuid(),
            store_id: r.store_id,
            payout_version: cur_version,
            iban: &cur_iban,
            eupago_split_key: cur_split.as_deref(),
            stripe_account_id: cur_stripe.as_deref(),
        },
        cur_mac.as_deref(),
        cur_kid.as_deref(),
    );
    let had_integrations = cur_split.is_some() || cur_stripe.is_some();
    let integrations_reset = previous.is_err() && had_integrations;
    let (split, stripe) = if previous.is_ok() {
        (cur_split.as_deref(), cur_stripe.as_deref())
    } else {
        (None, None)
    };
    if integrations_reset
        || matches!(
            previous,
            Err(PayoutMacError::Mismatch | PayoutMacError::UnknownKid)
        )
    {
        tracing::warn!(
            store_id = %r.store_id,
            reason = ?previous.err(),
            integrations_reset,
            "destino do pagamento anterior sem MAC válido: split/Stripe a NULL"
        );
    }
    let dest = PayoutDestination {
        tenant_id: r.tenant_id.as_uuid(),
        store_id: r.store_id,
        payout_version: next_version,
        iban: &iban,
        eupago_split_key: split,
        stripe_account_id: stripe,
    };
    let mac = key
        .sign(&dest)
        .map_err(|e| AppError::Internal(anyhow::anyhow!(e)))?;

    // Exceção à regra `query!` (como `audit.*`/`identity_*`): `store_set_payout` é DEFINER de dona
    // `ptmarket_identity` com EXECUTE só para a app; o migrator (DATABASE_URL de dev/CI) não a pode
    // EXPLAIN. SQL estático, tudo por parâmetro, cast de tipo exato em cada argumento.
    let set = sqlx::query(
        "SELECT public.store_set_payout($1::uuid, $2::text, $3::text, $4::text, $5::bytea, $6::text,
                                        $7::bigint)",
    )
    .bind(r.store_id)
    .bind(&iban)
    .bind(dest.eupago_split_key)
    .bind(dest.stripe_account_id)
    .bind(mac.as_slice())
    .bind(key.kid())
    .bind(next_version_db)
    .execute(&mut *tx)
    .await;
    if let Err(e) = set {
        // A transação abortou: cai no drop (rollback). A recusa vai para a caixa negra pelo `Denied`.
        // As mensagens da função são fixas (nunca trazem valores).
        let (code, iban_error) = e.as_database_error().map_or((None, false), |d| {
            (
                d.code().map(|c| c.into_owned()),
                d.message().starts_with("store_set_payout: IBAN"),
            )
        });
        return match code.as_deref() {
            Some(SQLSTATE_GATE) => Ok(denied(DENIED_PAYOUT_GATE, AppError::Forbidden)),
            Some(SQLSTATE_INVALID) if iban_error => Ok(invalid_iban("IBAN inválido")),
            Some(SQLSTATE_INVALID) => Ok(invalid_field("payout", "destino do pagamento inválido")),
            _ => Err(payout_db_error(&e)),
        };
    }
    record(
        &mut tx,
        AuditEvent {
            action: ACTION_PAYOUT_SET,
            target_type: Some(TARGET_STORE),
            target_id: Some(r.store_id.to_string()),
            outcome: Outcome::Success,
            reason: None,
            // Nunca o IBAN (nem mascarado), o split ou a conta: só o kid, a versão e se as
            // integrações foram limpas por o estado anterior não estar assinado.
            changes: Some(json!({
                "payout_mac_kid": key.kid(),
                "payout_version": next_version,
                "integrations_reset": integrations_reset,
            })),
            store_id: Some(r.store_id),
        },
    )
    .await?;
    tx.commit().await?;
    let iban_last4: String = iban
        .get(iban.len().saturating_sub(4)..)
        .unwrap_or_default()
        .to_owned();
    Ok(no_store(Json(PayoutUpdated { iban_last4 }).into_response()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iban_normalized_and_checked_like_the_db() {
        assert_eq!(
            normalize_iban(" pt50 0002 0123 1234 5678 9015 4 "),
            Ok("PT50000201231234567890154".to_owned())
        );
        assert_eq!(
            normalize_iban("DE89 3704 0044 0532 0130 00"),
            Ok("DE89370400440532013000".to_owned())
        );
        for bad in [
            "",
            "PT50000201231234567890155",  // controlo errado
            "PT5000020123123456789015",   // PT com 24
            "P150000201231234567890154",  // país
            "PTAB000201231234567890154",  // dígitos de controlo
            "PT50-0002-0123-1234-5678-9", // símbolos
            "PT50000201231234567890154ÿ", // não ASCII
            "GB82WEST1234",               // curto
        ] {
            assert!(normalize_iban(bad).is_err(), "{bad}");
        }
        assert!(normalize_iban(&" ".repeat(65)).is_err());
    }

    #[test]
    fn mfa_freshness_window() {
        let now = SystemTime::now();
        assert!(!mfa_fresh(None));
        assert!(mfa_fresh(Some(now)));
        assert!(mfa_fresh(now.checked_sub(Duration::from_secs(14 * 60))));
        assert!(!mfa_fresh(now.checked_sub(Duration::from_secs(16 * 60))));
        assert!(mfa_fresh(now.checked_add(Duration::from_secs(5))));
    }
}
