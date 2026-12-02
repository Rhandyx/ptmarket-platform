//! Paragem graciosa (cartão 05/04): portas efémeras, sem sleeps longos.

use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use axum::{Router, routing::get};
use ptmarket_api::http::shutdown::{Outcome, serve};
use tokio::{net::TcpListener, sync::oneshot};

mod shutdown {
    use super::*;

    async fn slow(ms: u64) -> &'static str {
        tokio::time::sleep(Duration::from_millis(ms)).await;
        "ok"
    }

    #[tokio::test]
    async fn in_flight_completes() -> anyhow::Result<()> {
        static D: AtomicBool = AtomicBool::new(false);
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let app = Router::new().route("/slow", get(|| slow(600)));
        let (tx, rx) = oneshot::channel::<()>();
        let server = tokio::spawn(serve(
            listener,
            app,
            async move {
                let _ = rx.await;
            },
            std::future::pending::<()>(),
            Duration::from_secs(5),
            &D,
        ));
        let client = reqwest::Client::new();
        let url = format!("http://{addr}/slow");
        let c2 = client.clone();
        let u2 = url.clone();
        let req = tokio::spawn(async move { c2.get(u2).send().await });
        tokio::time::sleep(Duration::from_millis(150)).await; // o pedido já chegou ao servidor
        assert!(!D.load(Ordering::SeqCst));
        tx.send(()).map_err(|_| anyhow::anyhow!("signal"))?;

        // Ligação nova depois do sinal: recusada (o listener é largado).
        let fresh = reqwest::Client::builder()
            .pool_max_idle_per_host(0)
            .build()?;
        let mut refused = false;
        for _ in 0..40 {
            if fresh.get(&url).send().await.is_err() {
                refused = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(D.load(Ordering::SeqCst), "draining marcado");
        assert!(refused, "ligação nova devia ser recusada");

        let resp = req.await??;
        assert_eq!(resp.status(), 200);
        assert_eq!(server.await??, Outcome::Drained);
        Ok(())
    }

    #[tokio::test]
    async fn grace_expires() -> anyhow::Result<()> {
        static D: AtomicBool = AtomicBool::new(false);
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let app = Router::new().route("/slow", get(|| slow(30_000)));
        let (tx, rx) = oneshot::channel::<()>();
        let server = tokio::spawn(serve(
            listener,
            app,
            async move {
                let _ = rx.await;
            },
            std::future::pending::<()>(),
            Duration::from_secs(1),
            &D,
        ));
        let url = format!("http://{addr}/slow");
        let req = tokio::spawn(async move { reqwest::get(url).await });
        tokio::time::sleep(Duration::from_millis(150)).await;
        let t0 = Instant::now();
        tx.send(()).map_err(|_| anyhow::anyhow!("signal"))?;
        let out = server.await??;
        assert!(t0.elapsed() < Duration::from_secs(2), "{:?}", t0.elapsed());
        assert_eq!(out, Outcome::GraceExpired { abandoned: 1 });
        req.abort();
        Ok(())
    }
}
