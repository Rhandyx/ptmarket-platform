//! Super-admin REAL para os testes (0041): `app_is_platform_admin()` confirma na BD o ator `admin`
//! (super_admin global ativo com TOTP) e a sessão (`app.session_id`, da plataforma, com MFA, não
//! revogada nem expirada, sem impersonação). O GUC `app.actor_type = 'admin'` sozinho já não abre
//! o âmbito por loja (0035/0039) nem a leitura de `audit.audit_events` (0038).
//!
//! Incluído com `#[path = "support/real_admin.rs"] mod real_admin;` (um só item: sem dead_code).

use ptmarket_api::audit::{ActorType, AuditCtx};
use sqlx::PgPool;
use uuid::Uuid;

/// Cria um super_admin global (ativo, TOTP ligado) e uma sessão da plataforma com MFA (8 h) e
/// devolve o contexto `admin` com essa sessão. `pool` liga como o migrator (dono das tabelas),
/// com ou sem `SET ROLE ptmarket_app` por ligação: a escrita corre com `SET LOCAL ROLE NONE` e o
/// FORCE RLS de users/user_roles/sessions desligado só nesta transação.
pub async fn real_admin(pool: &PgPool) -> anyhow::Result<AuditCtx> {
    let user = Uuid::now_v7();
    let session = Uuid::now_v7();
    let mut tx = pool.begin().await?;
    for q in [
        "SET LOCAL ROLE NONE",
        "ALTER TABLE users NO FORCE ROW LEVEL SECURITY",
        "ALTER TABLE user_roles NO FORCE ROW LEVEL SECURITY",
        "ALTER TABLE sessions NO FORCE ROW LEVEL SECURITY",
    ] {
        sqlx::query(q).execute(&mut *tx).await?;
    }
    sqlx::query(
        "INSERT INTO users (id, email, full_name, is_active, totp_secret_enc, totp_enabled)
         VALUES ($1, $2, 'Admin dos Testes', true, 'v1:teste:admin', true)",
    )
    .bind(user)
    .bind(format!("admin-{user}@x.pt"))
    .execute(&mut *tx)
    .await?;
    sqlx::query("INSERT INTO user_roles (id, user_id, role) VALUES ($1, $2, 'super_admin')")
        .bind(Uuid::now_v7())
        .bind(user)
        .execute(&mut *tx)
        .await?;
    sqlx::query(
        "INSERT INTO sessions (id, subject_type, subject_id, token_hash, tenant_id, mfa_verified_at,
                               expires_at)
         VALUES ($1, 'user', $2, sha256($1::text::bytea), NULL, now(), now() + interval '8 hours')",
    )
    .bind(session)
    .bind(user)
    .execute(&mut *tx)
    .await?;
    for q in [
        "ALTER TABLE users FORCE ROW LEVEL SECURITY",
        "ALTER TABLE user_roles FORCE ROW LEVEL SECURITY",
        "ALTER TABLE sessions FORCE ROW LEVEL SECURITY",
    ] {
        sqlx::query(q).execute(&mut *tx).await?;
    }
    tx.commit().await?;
    Ok(
        AuditCtx::for_tests(ActorType::Admin, Some(user), None, None)
            .with_session_for_tests(session),
    )
}
