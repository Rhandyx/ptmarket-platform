use ptmarket_api::{
    config::Config,
    http,
    http::client_ip::TrustedProxies,
    identity::{Login, Passkeys, Registration, Sessions, Totp},
    state::AppState,
};

#[tokio::main]
async fn main() -> std::process::ExitCode {
    http::telemetry::init();
    match run().await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            // Mensagens de Config/estado nunca contêm segredos.
            eprintln!("erro de arranque: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

async fn run() -> anyhow::Result<()> {
    let cfg = Config::from_env()?;
    // Um binário com `test-support` tem rotas e construtores só de testes (ex.: `/api/v1/_test/*`,
    // cartão 02/19): nunca arranca em staging/production.
    #[cfg(feature = "test-support")]
    if cfg.app_env.is_strict() {
        anyhow::bail!(
            "binário compilado com a feature test-support: recusado em staging/production"
        );
    }
    // Sem CSRF_KEY o binário não arranca (as sessões precisam dela).
    let csrf_key = cfg.require_csrf_key()?;
    let state = AppState::from_config(&cfg)?;
    // A API nunca pode ser membro dos papéis de bootstrap/operador (0024: criar super_admin).
    let separated = sqlx::query_scalar!(
        r#"SELECT (NOT pg_has_role(current_user, 'ptmarket_operator', 'MEMBER')
                   AND NOT pg_has_role(current_user, 'ptmarket_bootstrap', 'MEMBER')) AS "ok!""#
    )
    .fetch_one(&state.db_primary)
    .await;
    if !matches!(separated, Ok(true)) {
        anyhow::bail!(
            "papel da API com acesso a ptmarket_operator/ptmarket_bootstrap (ou BD indisponível): recusado"
        );
    }
    let mut sessions = Sessions::new(state.db_primary.clone(), state.redis.clone(), csrf_key)
        .with_internal_token(cfg.internal_proxy_token.clone())
        // 2FA TOTP (cartão 02/20): TOTP_ENC_KEY obrigatória em staging/production (`Config`).
        .with_totp(Totp::from_config(&cfg)?)
        // Passkeys de staff (cartão 02/21): origem https://<Host>; http:// só em development/test.
        .with_passkeys(Passkeys::from_config(&cfg))
        // Destino do pagamento das lojas (achado M1): PAYOUT_MAC_KEY obrigatória em staging/production.
        .with_payout_mac(
            ptmarket_api::payments::payout_mac::PayoutMacKey::from_config(&cfg)
                .map_err(|e| anyhow::anyhow!(e))?,
        );
    // Sem TURNSTILE_SECRET o registo e o login de clientes respondem 503 (falha fechado; nunca sem captcha).
    // Em staging/production `Config` já recusa o arranque sem ela (cartão 02/24b).
    if cfg.turnstile_secret.is_some() {
        sessions = sessions
            .with_registration(Registration::from_config(&cfg)?)
            .with_login(Login::from_config(&cfg)?);
    } else {
        tracing::warn!(
            "TURNSTILE_SECRET ausente: /api/v1/auth/register e /api/v1/auth/login respondem 503"
        );
    }
    let listener = tokio::net::TcpListener::bind(cfg.bind_addr).await?;
    tracing::info!(addr = %cfg.bind_addr, app_env = ?cfg.app_env, "a escutar");
    let trusted = TrustedProxies::new(cfg.trusted_proxy_cidrs);
    // ConnectInfo: o peer TCP decide se `CF-Connecting-IP`/`x-request-id` contam (caixa negra).
    let (db_primary, db_replica, redis) = (
        state.db_primary.clone(),
        state.db_replica.clone(),
        state.redis.clone(),
    );
    let app = http::router_with_sessions(state, trusted, sessions);
    let (signal, force) = http::shutdown::os_signals()?;
    let outcome = http::shutdown::serve(
        listener,
        app,
        signal,
        force,
        cfg.shutdown_grace,
        &http::shutdown::DRAINING,
    )
    .await?;
    if matches!(outcome, http::shutdown::Outcome::Drained) {
        // Pools só depois de os pedidos acabarem.
        db_primary.close().await;
        db_replica.close().await;
        redis.close();
    }
    tracing::info!("parado");
    Ok(())
}
