//! HEALTHCHECK mínimo (só std): GET `/health/live` em 127.0.0.1:<porta de BIND_ADDR>.
//! Sai com 0 se a resposta for 200, com 1 em qualquer outro caso. Não imprime nada.

use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    process::ExitCode,
    time::Duration,
};

fn port() -> u16 {
    std::env::var("BIND_ADDR")
        .ok()
        .and_then(|v| v.parse::<SocketAddr>().ok())
        .map_or(8080, |a| a.port())
}

fn live(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_secs(2)) else {
        return false;
    };
    let t = Some(Duration::from_secs(2));
    if s.set_read_timeout(t).is_err() || s.set_write_timeout(t).is_err() {
        return false;
    }
    let req = "GET /health/live HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = [0u8; 32];
    let Ok(n) = s.read(&mut buf) else {
        return false;
    };
    buf[..n].starts_with(b"HTTP/1.1 200")
}

fn main() -> ExitCode {
    if live(port()) {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
