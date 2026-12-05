//! `/healthz` e `/readyz` (legado) e `/health/live` e `/health/ready` (cartão 05/05).

use std::{
    sync::atomic::Ordering,
    time::{Duration, Instant},
};

use axum::{
    Json,
    extract::State,
    http::{HeaderValue, StatusCode, header::CACHE_CONTROL},
    response::{IntoResponse, Response},
};
use serde::Serialize;
use tokio::sync::Mutex;
use utoipa::ToSchema;

use crate::{http::shutdown::DRAINING, state::AppState, storage::StoragePing};

/// Resultado do `ping` ao storage é guardado este tempo.
const STORAGE_CACHE: Duration = Duration::from_secs(30);
static STORAGE_LAST: Mutex<Option<(Instant, &'static str)>> = Mutex::const_new(None);
/// Resultado das sondas do `/health/ready` é guardado este tempo: um flood na rede interna
/// não ocupa ligações das pools (máx. 1 corrida de sondas por janela, single-flight).
const READY_CACHE: Duration = Duration::from_secs(1);
static READY_LAST: Mutex<Option<(Instant, ReadyChecks)>> = Mutex::const_new(None);

#[derive(Serialize, ToSchema)]
pub struct Status {
    pub status: &'static str,
}

#[utoipa::path(get, path = "/healthz", responses((status = 200, body = Status)))]
pub async fn healthz() -> Json<Status> {
    Json(Status { status: "ok" })
}

async fn can_acquire(pool: &sqlx::PgPool) -> bool {
    matches!(
        tokio::time::timeout(Duration::from_secs(1), pool.acquire()).await,
        Ok(Ok(_))
    )
}

#[utoipa::path(
    get,
    path = "/readyz",
    responses((status = 200, body = Status), (status = 503, body = Status))
)]
pub async fn readyz(State(s): State<AppState>) -> (StatusCode, Json<Status>) {
    let (p, r) = tokio::join!(can_acquire(&s.db_primary), can_acquire(&s.db_replica));
    if p && r {
        (StatusCode::OK, Json(Status { status: "ready" }))
    } else {
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(Status {
                status: "unavailable",
            }),
        )
    }
}

/// Corpo de `/health/ready`: só as palavras fixas `ok`, `fail`, `skipped`.
#[derive(Serialize, ToSchema, Clone, Copy)]
pub struct ReadyChecks {
    pub postgres: &'static str,
    pub redis: &'static str,
    pub storage: &'static str,
}

#[derive(Serialize, ToSchema)]
pub struct ReadyBody {
    pub status: &'static str,
    pub checks: ReadyChecks,
}

fn no_store<T: IntoResponse>(status: StatusCode, body: T) -> Response {
    let mut res = (status, body).into_response();
    res.headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    res
}

/// Liveness: sem BD, Redis nem storage; nunca 503 (nem em paragem).
#[utoipa::path(get, path = "/health/live", responses((status = 200, body = Status)))]
pub async fn health_live() -> Response {
    no_store(StatusCode::OK, Json(Status { status: "ok" }))
}

fn word(ok: bool) -> &'static str {
    if ok { "ok" } else { "fail" }
}

async fn pg_ok(pool: &sqlx::PgPool, name: &'static str) -> bool {
    let q = sqlx::query_scalar::<_, i32>("SELECT 1").fetch_one(pool);
    match tokio::time::timeout(Duration::from_secs(1), q).await {
        Ok(Ok(_)) => true,
        Ok(Err(e)) => {
            tracing::warn!(check = name, error = %e, "health: postgres falhou");
            false
        }
        Err(_) => {
            tracing::warn!(check = name, "health: postgres excedeu 1 s");
            false
        }
    }
}

async fn redis_ok(pool: &deadpool_redis::Pool) -> bool {
    let run = async {
        let mut conn = pool.get().await.map_err(|e| e.to_string())?;
        deadpool_redis::redis::cmd("PING")
            .query_async::<String>(&mut conn)
            .await
            .map_err(|e| e.to_string())
    };
    match tokio::time::timeout(Duration::from_secs(1), run).await {
        Ok(Ok(_)) => true,
        Ok(Err(e)) => {
            tracing::warn!(error = %e, "health: redis falhou");
            false
        }
        Err(_) => {
            tracing::warn!("health: redis excedeu 1 s");
            false
        }
    }
}

async fn storage_check(s: &AppState) -> &'static str {
    // Single-flight: o lock fica preso durante o ping; os pedidos concorrentes esperam e
    // leem o resultado guardado.
    let mut last = STORAGE_LAST.lock().await;
    if let Some((at, w)) = *last
        && at.elapsed() < STORAGE_CACHE
    {
        return w;
    }
    let w = match tokio::time::timeout(Duration::from_secs(2), s.storage.ping()).await {
        Ok(Ok(StoragePing::Ok)) => "ok",
        Ok(Ok(StoragePing::Skipped)) => "skipped",
        Ok(Err(e)) => {
            tracing::warn!(error = %e, "health: storage falhou");
            "fail"
        }
        Err(_) => {
            tracing::warn!("health: storage excedeu 2 s");
            "fail"
        }
    };
    *last = Some((Instant::now(), w));
    w
}

async fn ready_checks(s: &AppState) -> ReadyChecks {
    let mut last = READY_LAST.lock().await;
    if let Some((at, c)) = *last
        && at.elapsed() < READY_CACHE
    {
        return c;
    }
    let (p, r, rd, st) = tokio::join!(
        pg_ok(&s.db_primary, "primary"),
        pg_ok(&s.db_replica, "replica"),
        redis_ok(&s.redis),
        storage_check(s)
    );
    let c = ReadyChecks {
        postgres: word(p && r),
        redis: word(rd),
        storage: st,
    };
    *last = Some((Instant::now(), c));
    c
}

/// Readiness: Postgres (primária e réplica), Redis e storage em paralelo; 503 se algum falhar
/// ou em paragem. Não tira a API do tráfego: serve deploy, compose e monitor.
#[utoipa::path(
    get,
    path = "/health/ready",
    responses((status = 200, body = ReadyBody), (status = 503, body = ReadyBody))
)]
pub async fn health_ready(State(s): State<AppState>) -> Response {
    let checks = ready_checks(&s).await;
    let all_ok = checks.postgres == "ok"
        && checks.redis == "ok"
        && checks.storage != "fail"
        && !DRAINING.load(Ordering::SeqCst);
    let body = ReadyBody {
        status: if all_ok { "ready" } else { "unavailable" },
        checks,
    };
    let code = if all_ok {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    no_store(code, Json(body))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{config::Config, http::router};
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    fn app() -> Option<axum::Router> {
        let cfg = Config::from_lookup(|k| match k {
            "APP_ENV" => Some("test".into()),
            "DATABASE_PRIMARY_URL" | "DATABASE_REPLICA_URL" => {
                Some("postgres://u:segredo1@127.0.0.1:1/db".into())
            }
            "REDIS_URL" => Some("redis://127.0.0.1:1".into()),
            _ => None,
        })
        .ok()?;
        Some(router(AppState::from_config(&cfg).ok()?))
    }

    async fn get(path: &str) -> (u16, String) {
        let Some(app) = app() else {
            return (0, String::new());
        };
        let Ok(req) = Request::get(path).body(Body::empty()) else {
            return (0, String::new());
        };
        let Ok(res) = app.oneshot(req).await;
        let status = res.status().as_u16();
        let bytes = res.into_body().collect().await.map(|b| b.to_bytes());
        (
            status,
            String::from_utf8_lossy(&bytes.unwrap_or_default()).into_owned(),
        )
    }

    #[tokio::test]
    async fn healthz_ok_without_db() {
        let (s, b) = get("/healthz").await;
        assert_eq!((s, b.as_str()), (200, r#"{"status":"ok"}"#));
    }

    #[tokio::test]
    async fn readyz_503_when_db_down_and_no_leak() {
        let (s, b) = get("/readyz").await;
        assert_eq!((s, b.as_str()), (503, r#"{"status":"unavailable"}"#));
        assert!(!b.contains("segredo1") && !b.contains("127.0.0.1"));
    }

    static DRAIN_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[tokio::test]
    async fn ready_503_no_leak() {
        let (s, b) = get("/health/ready").await;
        assert_eq!(s, 503);
        assert!(
            b.contains(r#""postgres":"fail""#) && b.contains(r#""redis":"fail""#),
            "{b}"
        );
        assert!(b.contains(r#""status":"unavailable""#), "{b}");
        assert!(!b.contains("segredo1") && !b.contains("127.0.0.1"), "{b}");
    }

    #[tokio::test]
    async fn ready_storage_skipped() {
        let (_, b) = get("/health/ready").await;
        assert!(b.contains(r#""storage":"skipped""#), "{b}");
    }

    #[tokio::test]
    async fn ready_503_when_draining() {
        let _g = DRAIN_LOCK.lock().await;
        DRAINING.store(true, Ordering::SeqCst);
        let (s, b) = get("/health/ready").await;
        DRAINING.store(false, Ordering::SeqCst);
        assert_eq!(s, 503);
        assert!(b.contains("unavailable"), "{b}");
    }

    #[tokio::test]
    async fn live_ok_when_draining() {
        let _g = DRAIN_LOCK.lock().await;
        DRAINING.store(true, Ordering::SeqCst);
        let (s, b) = get("/health/live").await;
        DRAINING.store(false, Ordering::SeqCst);
        assert_eq!((s, b.as_str()), (200, r#"{"status":"ok"}"#));
    }
}
