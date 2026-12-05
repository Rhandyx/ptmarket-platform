//! Estado partilhado da aplicação.

use std::sync::Arc;

use deadpool_redis::Runtime;
use secrecy::ExposeSecret;
use sqlx::postgres::PgPoolOptions;

use crate::{
    config::Config, http::client_ip::TrustedProxies, storage::StorageBackend, tenancy::HostResolver,
};

#[derive(Clone)]
pub struct AppState {
    /// Escritas, checkout, stock, admin.
    pub db_primary: sqlx::PgPool,
    /// Leituras públicas, catálogo, pesquisa.
    pub db_replica: sqlx::PgPool,
    pub redis: deadpool_redis::Pool,
    pub storage: Arc<dyn StorageBackend>,
    /// Resolve o tenant pelo `Host` (cache partilhada entre pedidos; lê da réplica; travão a hosts
    /// desconhecidos por IP no Redis, com falha aberta).
    pub hosts: Arc<HostResolver>,
    /// `CDN_PUBLIC_URL` validado, sem barra final: base dos URLs das imagens do catálogo. `None`
    /// (só development/test) → as listas de imagens saem vazias.
    pub cdn_public_url: Option<Arc<str>>,
}

impl AppState {
    /// Pools preguiçosos: arranca sem BD; ligações só no primeiro uso.
    pub fn from_config(cfg: &Config) -> anyhow::Result<Self> {
        let lazy = |url: &str| {
            PgPoolOptions::new()
                .max_connections(10)
                .acquire_timeout(std::time::Duration::from_secs(1))
                .connect_lazy(url)
        };
        let redis = deadpool_redis::Config::from_url(cfg.redis_url.expose_secret())
            .create_pool(Some(Runtime::Tokio1))
            .map_err(|_| anyhow::anyhow!("REDIS_URL inválida"))?;
        let db_replica = lazy(cfg.database_replica_url.expose_secret())
            .map_err(|_| anyhow::anyhow!("DATABASE_REPLICA_URL inválida"))?;
        let hosts = HostResolver::new(
            db_replica.clone(),
            cfg.platform_admin_host.clone(),
            cfg.internal_proxy_token.clone(),
        )
        .with_miss_limit(
            redis.clone(),
            TrustedProxies::new(cfg.trusted_proxy_cidrs.clone()),
        );
        Ok(Self {
            db_primary: lazy(cfg.database_primary_url.expose_secret())
                .map_err(|_| anyhow::anyhow!("DATABASE_PRIMARY_URL inválida"))?,
            db_replica,
            redis,
            // STORAGE_DRIVER (cartão 05/06): none | local | s3; sem E/S de rede no arranque.
            storage: crate::storage::from_driver(&cfg.storage)?,
            hosts: Arc::new(hosts),
            cdn_public_url: cfg.cdn_public_url.as_deref().map(Arc::from),
        })
    }
}
