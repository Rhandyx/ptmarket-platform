//! Paragem graciosa: SIGTERM/SIGINT -> `draining` -> sem ligações novas -> espera pelos pedidos
//! em curso até ao limite (`SHUTDOWN_GRACE_SECS`). Um 2.º sinal sai de imediato.

use std::{
    future::Future,
    io,
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};

use axum::{
    Router, extract::Request, extract::State, middleware, middleware::Next, response::Response,
};
use tokio::{net::TcpListener, signal::unix, sync::oneshot};

/// `true` assim que a paragem começa; o `/health/ready` (cartão 05) lê-o para responder 503.
pub static DRAINING: AtomicBool = AtomicBool::new(false);

/// Como o servidor terminou.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Todos os pedidos em curso acabaram.
    Drained,
    /// O limite passou; `abandoned` pedidos ainda estavam em curso.
    GraceExpired { abandoned: usize },
    /// 2.º sinal: saída imediata.
    Forced { abandoned: usize },
}

/// Conta os pedidos em curso; decrementa no `Drop` (também se o pedido for cancelado).
struct InFlight(Arc<AtomicUsize>);

impl InFlight {
    fn enter(counter: &Arc<AtomicUsize>) -> Self {
        counter.fetch_add(1, Ordering::SeqCst);
        Self(Arc::clone(counter))
    }
}

impl Drop for InFlight {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

async fn count(State(counter): State<Arc<AtomicUsize>>, req: Request, next: Next) -> Response {
    let _guard = InFlight::enter(&counter);
    next.run(req).await
}

/// Regista SIGTERM e SIGINT já (erro de registo = erro de arranque) e devolve dois futuros:
/// o 1.º sinal e o 2.º sinal.
pub fn os_signals() -> io::Result<(impl Future<Output = ()>, impl Future<Output = ()>)> {
    let mut term = unix::signal(unix::SignalKind::terminate())?;
    let mut int = unix::signal(unix::SignalKind::interrupt())?;
    let (first_tx, first_rx) = oneshot::channel::<()>();
    let (second_tx, second_rx) = oneshot::channel::<()>();
    tokio::spawn(async move {
        tokio::select! { _ = term.recv() => {}, _ = int.recv() => {} }
        let _ = first_tx.send(());
        tokio::select! { _ = term.recv() => {}, _ = int.recv() => {} }
        let _ = second_tx.send(());
    });
    Ok((arrives(first_rx), arrives(second_rx)))
}

async fn arrives(rx: oneshot::Receiver<()>) {
    if rx.await.is_err() {
        // O emissor desapareceu sem sinal: nunca disparar.
        std::future::pending::<()>().await;
    }
}

/// Serve `app` até `signal`; depois recusa ligações novas e espera até `grace` pelos pedidos em curso.
/// `force` (2.º sinal) termina de imediato. Marca `draining` ao receber o sinal.
pub async fn serve(
    listener: TcpListener,
    app: Router,
    signal: impl Future<Output = ()> + Send + 'static,
    force: impl Future<Output = ()>,
    grace: Duration,
    draining: &'static AtomicBool,
) -> io::Result<Outcome> {
    let in_flight = Arc::new(AtomicUsize::new(0));
    let app = app
        .layer(middleware::from_fn_with_state(
            Arc::clone(&in_flight),
            count,
        ))
        .into_make_service_with_connect_info::<SocketAddr>();
    let (started_tx, started_rx) = oneshot::channel::<()>();
    let server = axum::serve(listener, app).with_graceful_shutdown(async move {
        signal.await;
        draining.store(true, Ordering::SeqCst);
        tracing::info!("a parar");
        let _ = started_tx.send(());
    });
    let server = std::future::IntoFuture::into_future(server);
    tokio::pin!(server);
    let deadline = async {
        // Só conta a partir do sinal.
        if started_rx.await.is_ok() {
            tokio::select! {
                () = tokio::time::sleep(grace) => false,
                () = force => true,
            }
        } else {
            std::future::pending::<bool>().await
        }
    };
    tokio::select! {
        r = &mut server => {
            r?;
            Ok(Outcome::Drained)
        }
        forced = deadline => {
            let abandoned = in_flight.load(Ordering::SeqCst);
            if forced {
                tracing::warn!(abandoned, "2.º sinal: saída imediata");
                Ok(Outcome::Forced { abandoned })
            } else {
                tracing::warn!(abandoned, "limite de paragem excedido: pedidos abandonados");
                Ok(Outcome::GraceExpired { abandoned })
            }
        }
    }
}
