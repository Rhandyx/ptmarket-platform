//! Configuração a partir do ambiente. Segredos em `SecretString`; nunca impressos.

use std::{
    net::SocketAddr,
    path::{Component, Path, PathBuf},
};

use ipnet::IpNet;
use secrecy::{ExposeSecret, SecretString};

use crate::tenancy::host::normalize_host;

const DEFAULT_BIND: &str = "127.0.0.1:8080";
/// Prefixo mínimo aceite em `TRUSTED_PROXY_CIDRS`.
const MIN_PROXY_PREFIX_V4: u8 = 8;
const MIN_PROXY_PREFIX_V6: u8 = 16;
/// Tamanho mínimo de `INTERNAL_PROXY_TOKEN`.
pub const MIN_INTERNAL_TOKEN_BYTES: usize = 32;
/// Tamanho mínimo de `CSRF_KEY`.
pub const MIN_CSRF_KEY_BYTES: usize = crate::identity::csrf::MIN_KEY_BYTES;
/// Tamanho mínimo de `ACCOUNT_HASH_KEY`.
pub const MIN_ACCOUNT_HASH_KEY_BYTES: usize = 32;
/// Chave fixa e PÚBLICA (está no código) de `ACCOUNT_HASH_KEY`, só para development/test sem a
/// variável. Em staging/production a variável é obrigatória (`check_strict`).
const DEV_ACCOUNT_HASH_KEY: &str =
    "2c1b5f0e7f3e4c9a8d6b1f2e3a4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e";
/// Rótulo PÚBLICO de onde se deriva (sha256) a `TOTP_ENC_KEY` de development/test sem a variável.
/// Em staging/production a variável é obrigatória (`check_strict`).
const DEV_TOTP_ENC_KEY_LABEL: &str = "ptmarket:dev-only:TOTP_ENC_KEY:v1";
/// Rótulo PÚBLICO de onde se deriva (sha256, em hex) a `PAYOUT_MAC_KEY` de development/test sem a
/// variável. Em staging/production a variável é obrigatória (`check_strict`).
const DEV_PAYOUT_MAC_KEY_LABEL: &str = "ptmarket:dev-only:PAYOUT_MAC_KEY:v1";

/// Erro de configuração legível; nunca contém valores de segredos.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("variável de ambiente em falta: {0}")]
    Missing(&'static str),
    #[error("variável de ambiente inválida: {0} ({1})")]
    Invalid(&'static str, &'static str),
}

/// `APP_ENV`: ambiente de execução (obrigatório, valor exato).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppEnv {
    Development,
    Test,
    Staging,
    Production,
}

impl AppEnv {
    /// Staging e produção exigem toda a configuração de segurança.
    pub fn is_strict(self) -> bool {
        matches!(self, Self::Staging | Self::Production)
    }

    fn parse(raw: Option<String>) -> Result<Self, ConfigError> {
        const KEY: &str = "APP_ENV";
        match raw.as_deref() {
            None | Some("") => Err(ConfigError::Missing(KEY)),
            Some("development") => Ok(Self::Development),
            Some("test") => Ok(Self::Test),
            Some("staging") => Ok(Self::Staging),
            Some("production") => Ok(Self::Production),
            Some(_) => Err(ConfigError::Invalid(
                KEY,
                "development | test | staging | production",
            )),
        }
    }
}

/// Chaves de teste da Cloudflare (aprovam/recusam sempre): prefixos 1x, 2x, 3x.
const TURNSTILE_TEST_PREFIXES: [&str; 3] = [
    "1x0000000000000000000000000000000",
    "2x0000000000000000000000000000000",
    "3x0000000000000000000000000000000",
];

#[derive(Debug)]
pub struct Config {
    pub app_env: AppEnv,
    pub database_primary_url: SecretString,
    pub database_replica_url: SecretString,
    pub redis_url: SecretString,
    pub bind_addr: SocketAddr,
    /// `TRUSTED_PROXY_CIDRS` (separadas por vírgula): só destes peers se aceita `CF-Connecting-IP`.
    /// Ausente ou vazia = nunca confiar. Prefixos IPv4 < /8 e IPv6 < /16 são recusados (seria
    /// confiar em boa parte da Internet).
    pub trusted_proxy_cidrs: Vec<IpNet>,
    /// `PLATFORM_ADMIN_HOST` (ex.: `admin.ptmarket.pt`), já normalizado: o host das rotas de
    /// plataforma (sem tenant). Ausente = nenhum host é de plataforma.
    pub platform_admin_host: Option<String>,
    /// `INTERNAL_PROXY_TOKEN` (≥ 32 bytes): só com ele o SSR do Next pode mandar
    /// `X-Forwarded-Host`. Ausente = `X-Forwarded-Host` sempre ignorado.
    pub internal_proxy_token: Option<SecretString>,
    /// `CSRF_KEY` (≥ 32 bytes; ex.: `openssl rand -hex 32`): chave HMAC dos tokens CSRF das
    /// sessões. Igual em todas as instâncias; mudá-la invalida os tokens em uso. Validada se
    /// presente; obrigatória para servir sessões (`Config::require_csrf_key`).
    pub csrf_key: Option<SecretString>,
    /// `TURNSTILE_SECRET` (chave secreta do Cloudflare Turnstile; `siteverify` no registo). Sem ela
    /// o registo de clientes não é servido (`Config::require_turnstile_secret`).
    pub turnstile_secret: Option<SecretString>,
    /// `ACCOUNT_HASH_KEY` (≥ 32 bytes; ex.: `openssl rand -hex 32`): chave HMAC-SHA256 do
    /// identificador de conta (email normalizado) na caixa negra e nas chaves Redis do login.
    /// Mudá-la desliga os eventos antigos dos novos e reinicia os contadores do login. Obrigatória
    /// em staging/production; em development/test, ausente → chave fixa de dev (com aviso).
    pub account_hash_key: Option<SecretString>,
    /// `TOTP_ENC_KEY` (32 bytes em base64 padrão; ex.: `openssl rand -base64 32`): chave AES-256-GCM
    /// dos segredos TOTP em repouso (cartão 02/20). Mudá-la torna ilegíveis os TOTP já ativos.
    /// Obrigatória em staging/production; em development/test, ausente → chave fixa derivada de um
    /// rótulo público (com aviso).
    pub totp_enc_key: Option<SecretString>,
    /// `TOTP_ENC_KEYS_OLD` (opcional; chaves antigas em base64, separadas por vírgula): SÓ decifram
    /// segredos gravados antes de uma rotação da `TOTP_ENC_KEY` (e verificam códigos de recuperação
    /// antigos). Cada uma validada como a `TOTP_ENC_KEY`.
    pub totp_enc_keys_old: Vec<SecretString>,
    /// `PAYOUT_MAC_KEY` (≥ 32 bytes em hex; ex.: `openssl rand -hex 32`): chave HMAC-SHA256 do destino
    /// do pagamento das lojas (`payments::payout_mac`; achado M1). Mudá-la deixa TODAS as lojas não
    /// pagáveis até o dono voltar a gravar o IBAN (kid desconhecido → `verify` recusa). Obrigatória
    /// em staging/production; em development/test, ausente → chave fixa derivada de um rótulo
    /// público (com aviso).
    pub payout_mac_key: Option<SecretString>,
    /// `SHUTDOWN_GRACE_SECS` (1–120, omissão 25): tempo máximo a esperar pelos pedidos em curso no SIGTERM.
    pub shutdown_grace: std::time::Duration,
    /// `STORAGE_DRIVER` (`none` por omissão | `local` | `s3`): storage da media pública.
    pub storage: StorageDriver,
    /// `CDN_PUBLIC_URL` (ex.: `https://cdn.ptmarket.pt`), já normalizado sem barra final: base dos
    /// URLs públicos das imagens (base + `/` + chave). Só `https`, host obrigatório, sem
    /// credenciais, query nem fragmento; caminho opcional sem `..` nem `//`; até 200 caracteres.
    /// Obrigatória em staging/production; em development/test, ausente → imagens não saem.
    pub cdn_public_url: Option<String>,
}

/// Driver do storage da media pública (`STORAGE_DRIVER`).
#[derive(Debug, Clone)]
pub enum StorageDriver {
    /// `none` (omissão): `NullStorage`; uploads indisponíveis.
    None,
    /// `local` (só development/test): `STORAGE_LOCAL_ROOT`, pasta absoluta servida pelo edge de
    /// dev em `/media/*`.
    Local { root: PathBuf },
    /// `s3`: qualquer S3 compatível (R2 em produção), path-style.
    S3(S3Settings),
}

/// `S3_*` do driver `s3`. As credenciais só saem daqui para o cliente S3.
#[derive(Debug, Clone)]
pub struct S3Settings {
    /// `S3_ENDPOINT`: `https://…` (só `https` em staging/production), sem caminho, sem `/` final.
    pub endpoint: String,
    /// `S3_REGION` (R2 = `auto`).
    pub region: String,
    /// `S3_BUCKET`.
    pub bucket: String,
    /// `S3_ACCESS_KEY`.
    pub access_key: SecretString,
    /// `S3_SECRET_KEY`.
    pub secret_key: SecretString,
    /// Aceitar `http://` no endpoint: só em development/test (Versity de dev).
    pub allow_http: bool,
}

const STORAGE_DRIVER: &str = "STORAGE_DRIVER";
const STORAGE_LOCAL_ROOT: &str = "STORAGE_LOCAL_ROOT";
const S3_ENDPOINT: &str = "S3_ENDPOINT";
const S3_REGION: &str = "S3_REGION";
const S3_BUCKET: &str = "S3_BUCKET";
const S3_ACCESS_KEY: &str = "S3_ACCESS_KEY";
const S3_SECRET_KEY: &str = "S3_SECRET_KEY";

fn required(
    get: &impl Fn(&str) -> Option<String>,
    key: &'static str,
) -> Result<String, ConfigError> {
    get(key)
        .filter(|v| !v.trim().is_empty())
        .ok_or(ConfigError::Missing(key))
}

fn storage_driver(
    get: &impl Fn(&str) -> Option<String>,
    app_env: AppEnv,
) -> Result<StorageDriver, ConfigError> {
    match get(STORAGE_DRIVER).as_deref().map(str::trim) {
        None | Some("") | Some("none") => Ok(StorageDriver::None),
        Some("local") if app_env.is_strict() => Err(ConfigError::Invalid(
            STORAGE_DRIVER,
            "local só em development/test; em staging/production use s3",
        )),
        Some("local") => storage_local_root(&required(get, STORAGE_LOCAL_ROOT)?),
        Some("s3") => Ok(StorageDriver::S3(s3_settings(get, app_env)?)),
        Some(_) => Err(ConfigError::Invalid(STORAGE_DRIVER, "none | local | s3")),
    }
}

fn storage_local_root(v: &str) -> Result<StorageDriver, ConfigError> {
    let p = Path::new(v);
    if !p.is_absolute() || p.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err(ConfigError::Invalid(
            STORAGE_LOCAL_ROOT,
            "esperada pasta absoluta, sem ..",
        ));
    }
    Ok(StorageDriver::Local {
        root: p.to_path_buf(),
    })
}

fn s3_settings(
    get: &impl Fn(&str) -> Option<String>,
    app_env: AppEnv,
) -> Result<S3Settings, ConfigError> {
    let endpoint = s3_endpoint(&required(get, S3_ENDPOINT)?, app_env)?;
    let region = required(get, S3_REGION)?;
    if region.len() > 64
        || !region
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
    {
        return Err(ConfigError::Invalid(
            S3_REGION,
            "só a-z, 0-9 e -, ex.: auto",
        ));
    }
    let bucket = required(get, S3_BUCKET)?;
    let b = bucket.as_bytes();
    let edge_ok = |c: Option<&u8>| c.is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit());
    if !(3..=63).contains(&b.len())
        || !edge_ok(b.first())
        || !edge_ok(b.last())
        || !b
            .iter()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-' || *c == b'.')
    {
        return Err(ConfigError::Invalid(
            S3_BUCKET,
            "nome de bucket S3: 3 a 63 de a-z, 0-9, - e .",
        ));
    }
    Ok(S3Settings {
        endpoint,
        region,
        bucket,
        access_key: s3_credential(get, S3_ACCESS_KEY)?,
        secret_key: s3_credential(get, S3_SECRET_KEY)?,
        allow_http: !app_env.is_strict(),
    })
}

fn s3_credential(
    get: &impl Fn(&str) -> Option<String>,
    key: &'static str,
) -> Result<SecretString, ConfigError> {
    let v = SecretString::from(get(key).unwrap_or_default());
    let s = v.expose_secret();
    if s.is_empty() {
        return Err(ConfigError::Missing(key));
    }
    if s.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(ConfigError::Invalid(
            key,
            "sem espaços nem caracteres de controlo",
        ));
    }
    Ok(v)
}

fn s3_endpoint(v: &str, app_env: AppEnv) -> Result<String, ConfigError> {
    const SHAPE: &str = "esperado URL http(s)://host[:porta], sem caminho nem credenciais";
    let u = reqwest::Url::parse(v.trim()).map_err(|_| ConfigError::Invalid(S3_ENDPOINT, SHAPE))?;
    let shape_ok = matches!(u.scheme(), "http" | "https")
        && u.host_str().is_some_and(|h| !h.is_empty())
        && u.username().is_empty()
        && u.password().is_none()
        && u.query().is_none()
        && u.fragment().is_none()
        && u.path() == "/";
    if !shape_ok {
        return Err(ConfigError::Invalid(S3_ENDPOINT, SHAPE));
    }
    if app_env.is_strict() && u.scheme() != "https" {
        return Err(ConfigError::Invalid(
            S3_ENDPOINT,
            "só https:// em staging/production",
        ));
    }
    Ok(u.as_str().trim_end_matches('/').to_owned())
}

const CDN_PUBLIC_URL: &str = "CDN_PUBLIC_URL";
/// Máximo de caracteres de `CDN_PUBLIC_URL`.
const MAX_CDN_URL_CHARS: usize = 200;

/// `CDN_PUBLIC_URL`: ausente/vazia → `None`; senão validada e normalizada (sem barra final).
fn cdn_public_url(raw: Option<String>) -> Result<Option<String>, ConfigError> {
    const SHAPE: &str = "esperado https://host[:porta][/caminho], sem credenciais, query, \
                         fragmento, .. nem //, até 200 caracteres";
    let Some(v) = raw.filter(|v| !v.trim().is_empty()) else {
        return Ok(None);
    };
    let v = v.trim();
    let invalid = || ConfigError::Invalid(CDN_PUBLIC_URL, SHAPE);
    // Verificações no texto cru: o parser de URL resolve `..` e `%2e%2e` sozinho e esconderia-os.
    let rest = v.strip_prefix("https://").ok_or_else(invalid)?;
    let chars_ok = v
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "-._~/:[]".contains(c));
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    if v.chars().count() > MAX_CDN_URL_CHARS
        || !chars_ok
        || rest.is_empty()
        || rest.starts_with('/')
        || rest.ends_with('/')
        || rest.contains("//")
        || rest.contains("..")
    {
        return Err(invalid());
    }
    let u = reqwest::Url::parse(v).map_err(|_| invalid())?;
    let shape_ok = u.scheme() == "https"
        && u.host_str().is_some_and(|h| !h.is_empty())
        && u.username().is_empty()
        && u.password().is_none()
        && u.query().is_none()
        && u.fragment().is_none();
    if !shape_ok {
        return Err(invalid());
    }
    Ok(Some(u.as_str().trim_end_matches('/').to_owned()))
}

const SHUTDOWN_GRACE_SECS: &str = "SHUTDOWN_GRACE_SECS";

fn shutdown_grace(raw: Option<String>) -> Result<std::time::Duration, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(std::time::Duration::from_secs(25));
    };
    match v.parse::<u64>() {
        Ok(n) if (1..=120).contains(&n) => Ok(std::time::Duration::from_secs(n)),
        _ => Err(ConfigError::Invalid(
            SHUTDOWN_GRACE_SECS,
            "inteiro entre 1 e 120",
        )),
    }
}

fn platform_host(raw: Option<String>) -> Result<Option<String>, ConfigError> {
    const KEY: &str = "PLATFORM_ADMIN_HOST";
    match raw.filter(|v| !v.trim().is_empty()) {
        None => Ok(None),
        Some(v) => normalize_host(v.trim())
            .map(Some)
            .ok_or(ConfigError::Invalid(
                KEY,
                "esperado nome de domínio, ex.: admin.ptmarket.pt",
            )),
    }
}

fn internal_token(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    const KEY: &str = "INTERNAL_PROXY_TOKEN";
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let token = SecretString::from(v);
    let t = token.expose_secret();
    if t.len() < MIN_INTERNAL_TOKEN_BYTES || t.trim() != t {
        return Err(ConfigError::Invalid(
            KEY,
            "mínimo 32 bytes, sem espaços nas pontas",
        ));
    }
    if axum::http::HeaderValue::from_str(t).is_err() {
        return Err(ConfigError::Invalid(KEY, "só caracteres visíveis"));
    }
    Ok(Some(token))
}

const CSRF_KEY: &str = "CSRF_KEY";

fn csrf_key(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let key = SecretString::from(v);
    let k = key.expose_secret();
    if k.len() < MIN_CSRF_KEY_BYTES || k.trim() != k {
        return Err(ConfigError::Invalid(
            CSRF_KEY,
            "mínimo 32 bytes, sem espaços nas pontas",
        ));
    }
    Ok(Some(key))
}

const TURNSTILE_SECRET: &str = "TURNSTILE_SECRET";
const ACCOUNT_HASH_KEY: &str = "ACCOUNT_HASH_KEY";

fn account_hash_key(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let key = SecretString::from(v);
    let k = key.expose_secret();
    if k.len() < MIN_ACCOUNT_HASH_KEY_BYTES || k.trim() != k {
        return Err(ConfigError::Invalid(
            ACCOUNT_HASH_KEY,
            "mínimo 32 bytes, sem espaços nas pontas",
        ));
    }
    Ok(Some(key))
}

const TOTP_ENC_KEY: &str = "TOTP_ENC_KEY";

fn totp_enc_key(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let key = SecretString::from(v);
    if crate::identity::crypto::decode_key(key.expose_secret()).is_err() {
        return Err(ConfigError::Invalid(
            TOTP_ENC_KEY,
            "esperados 32 bytes em base64 padrão (openssl rand -base64 32)",
        ));
    }
    Ok(Some(key))
}

const TOTP_ENC_KEYS_OLD: &str = "TOTP_ENC_KEYS_OLD";
const PAYOUT_MAC_KEY: &str = "PAYOUT_MAC_KEY";

fn payout_mac_key(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let key = SecretString::from(v);
    if crate::payments::payout_mac::decode_key_hex(key.expose_secret()).is_err() {
        return Err(ConfigError::Invalid(
            PAYOUT_MAC_KEY,
            "esperados ≥ 32 bytes em hex, sem espaços (openssl rand -hex 32)",
        ));
    }
    Ok(Some(key))
}

fn totp_enc_keys_old(raw: Option<String>) -> Result<Vec<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.trim().is_empty()) else {
        return Ok(Vec::new());
    };
    let v = SecretString::from(v);
    v.expose_secret()
        .split(',')
        .map(|k| {
            let k = k.trim();
            crate::identity::crypto::decode_key(k)
                .map(|_| SecretString::from(k.to_owned()))
                .map_err(|_| {
                    ConfigError::Invalid(
                        TOTP_ENC_KEYS_OLD,
                        "cada chave: 32 bytes em base64 padrão, separadas por vírgula",
                    )
                })
        })
        .collect()
}

fn turnstile_secret(raw: Option<String>) -> Result<Option<SecretString>, ConfigError> {
    let Some(v) = raw.filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let secret = SecretString::from(v);
    let s = secret.expose_secret();
    if s.trim() != s || s.chars().any(char::is_control) {
        return Err(ConfigError::Invalid(
            TURNSTILE_SECRET,
            "sem espaços nas pontas nem caracteres de controlo",
        ));
    }
    Ok(Some(secret))
}

fn trusted_proxies(raw: Option<String>) -> Result<Vec<IpNet>, ConfigError> {
    const KEY: &str = "TRUSTED_PROXY_CIDRS";
    let raw = raw.unwrap_or_default();
    let mut nets = Vec::new();
    for item in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let net: IpNet = item
            .parse()
            .map_err(|_| ConfigError::Invalid(KEY, "esperado CIDR, ex.: 173.245.48.0/20"))?;
        let min = match net {
            IpNet::V4(_) => MIN_PROXY_PREFIX_V4,
            IpNet::V6(_) => MIN_PROXY_PREFIX_V6,
        };
        if net.prefix_len() < min {
            return Err(ConfigError::Invalid(
                KEY,
                "rede demasiado larga: o prefixo mínimo é /8 em IPv4 e /16 em IPv6",
            ));
        }
        nets.push(net.trunc());
    }
    Ok(nets)
}

fn secret(
    get: &impl Fn(&str) -> Option<String>,
    key: &'static str,
    schemes: &[&str],
) -> Result<SecretString, ConfigError> {
    let v = get(key)
        .filter(|v| !v.trim().is_empty())
        .ok_or(ConfigError::Missing(key))?;
    if !schemes.iter().any(|s| v.starts_with(s)) {
        return Err(ConfigError::Invalid(key, "esquema de URL não suportado"));
    }
    Ok(SecretString::from(v))
}

/// Chave de dev: base64(sha256(rótulo público)). Nunca usada em staging/production.
fn dev_totp_enc_key() -> String {
    use base64::Engine;
    use sha2::Digest;
    base64::engine::general_purpose::STANDARD
        .encode(sha2::Sha256::digest(DEV_TOTP_ENC_KEY_LABEL.as_bytes()))
}

/// Chave de dev: hex(sha256(rótulo público)). Nunca usada em staging/production.
fn dev_payout_mac_key() -> String {
    use sha2::Digest;
    sha2::Sha256::digest(DEV_PAYOUT_MAC_KEY_LABEL.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

impl Config {
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_lookup(|k| std::env::var(k).ok())
    }

    /// `CSRF_KEY` para servir sessões (`http::router_with_sessions`); ausente → erro de arranque.
    pub fn require_csrf_key(&self) -> Result<SecretString, ConfigError> {
        self.csrf_key.clone().ok_or(ConfigError::Missing(CSRF_KEY))
    }

    /// `TURNSTILE_SECRET` para servir o registo de clientes; ausente → erro de arranque.
    pub fn require_turnstile_secret(&self) -> Result<SecretString, ConfigError> {
        self.turnstile_secret
            .clone()
            .ok_or(ConfigError::Missing(TURNSTILE_SECRET))
    }

    /// `ACCOUNT_HASH_KEY` (HMAC do identificador de conta). Em staging/production é garantida pelo
    /// arranque; em development/test, ausente → chave fixa de dev e um aviso no log.
    pub fn account_hash_key(&self) -> SecretString {
        match &self.account_hash_key {
            Some(k) => k.clone(),
            None => {
                tracing::warn!(
                    app_env = ?self.app_env,
                    "ACCOUNT_HASH_KEY ausente: a usar a chave fixa de desenvolvimento (nunca em produção)"
                );
                SecretString::from(DEV_ACCOUNT_HASH_KEY)
            }
        }
    }

    /// `TOTP_ENC_KEY` (base64 de 32 bytes). Em staging/production é garantida pelo arranque; em
    /// development/test, ausente → chave fixa derivada de um rótulo público e um aviso no log.
    pub fn totp_enc_key(&self) -> SecretString {
        match &self.totp_enc_key {
            Some(k) => k.clone(),
            None => {
                tracing::warn!(
                    app_env = ?self.app_env,
                    "TOTP_ENC_KEY ausente: a usar a chave fixa de desenvolvimento (nunca em produção)"
                );
                SecretString::from(dev_totp_enc_key())
            }
        }
    }

    /// `PAYOUT_MAC_KEY` (hex, ≥ 32 bytes). Em staging/production é garantida pelo arranque; em
    /// development/test, ausente → chave fixa derivada de um rótulo público e um aviso no log.
    pub fn payout_mac_key(&self) -> SecretString {
        match &self.payout_mac_key {
            Some(k) => k.clone(),
            None => {
                tracing::warn!(
                    app_env = ?self.app_env,
                    "PAYOUT_MAC_KEY ausente: a usar a chave fixa de desenvolvimento (nunca em produção)"
                );
                SecretString::from(dev_payout_mac_key())
            }
        }
    }

    pub fn from_lookup(get: impl Fn(&str) -> Option<String>) -> Result<Self, ConfigError> {
        let app_env = AppEnv::parse(get("APP_ENV"))?;
        let pg = ["postgres://", "postgresql://"];
        let bind = get("BIND_ADDR")
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| DEFAULT_BIND.to_owned());
        let cfg = Self {
            app_env,
            database_primary_url: secret(&get, "DATABASE_PRIMARY_URL", &pg)?,
            database_replica_url: secret(&get, "DATABASE_REPLICA_URL", &pg)?,
            redis_url: secret(&get, "REDIS_URL", &["redis://", "rediss://"])?,
            bind_addr: bind
                .parse()
                .map_err(|_| ConfigError::Invalid("BIND_ADDR", "esperado endereço:porta"))?,
            trusted_proxy_cidrs: trusted_proxies(get("TRUSTED_PROXY_CIDRS"))?,
            platform_admin_host: platform_host(get("PLATFORM_ADMIN_HOST"))?,
            internal_proxy_token: internal_token(get("INTERNAL_PROXY_TOKEN"))?,
            csrf_key: csrf_key(get("CSRF_KEY"))?,
            turnstile_secret: turnstile_secret(get(TURNSTILE_SECRET))?,
            account_hash_key: account_hash_key(get(ACCOUNT_HASH_KEY))?,
            totp_enc_key: totp_enc_key(get(TOTP_ENC_KEY))?,
            totp_enc_keys_old: totp_enc_keys_old(get(TOTP_ENC_KEYS_OLD))?,
            payout_mac_key: payout_mac_key(get(PAYOUT_MAC_KEY))?,
            shutdown_grace: shutdown_grace(get(SHUTDOWN_GRACE_SECS))?,
            storage: storage_driver(&get, app_env)?,
            cdn_public_url: cdn_public_url(get(CDN_PUBLIC_URL))?,
        };
        if app_env.is_strict() {
            cfg.check_strict()?;
        }
        Ok(cfg)
    }

    /// Regras de staging/produção: o que em dev é opcional passa a obrigatório.
    fn check_strict(&self) -> Result<(), ConfigError> {
        if self.trusted_proxy_cidrs.is_empty() {
            return Err(ConfigError::Invalid(
                "TRUSTED_PROXY_CIDRS",
                "obrigatória em staging/production (sem ela todos os clientes contam como um só IP)",
            ));
        }
        if self.internal_proxy_token.is_none() {
            return Err(ConfigError::Invalid(
                "INTERNAL_PROXY_TOKEN",
                "obrigatória em staging/production",
            ));
        }
        if self.csrf_key.is_none() {
            return Err(ConfigError::Invalid(
                CSRF_KEY,
                "obrigatória em staging/production",
            ));
        }
        if self.platform_admin_host.is_none() {
            return Err(ConfigError::Invalid(
                "PLATFORM_ADMIN_HOST",
                "obrigatória em staging/production",
            ));
        }
        if self.account_hash_key.is_none() {
            return Err(ConfigError::Invalid(
                ACCOUNT_HASH_KEY,
                "obrigatória em staging/production",
            ));
        }
        if self.totp_enc_key.is_none() {
            return Err(ConfigError::Invalid(
                TOTP_ENC_KEY,
                "obrigatória em staging/production",
            ));
        }
        match &self.payout_mac_key {
            None => {
                return Err(ConfigError::Invalid(
                    PAYOUT_MAC_KEY,
                    "obrigatória em staging/production",
                ));
            }
            // A chave de dev deriva de um rótulo público: quem a conhece assina destinos falsos.
            Some(k)
                if k.expose_secret()
                    .eq_ignore_ascii_case(&dev_payout_mac_key()) =>
            {
                return Err(ConfigError::Invalid(
                    PAYOUT_MAC_KEY,
                    "a chave de desenvolvimento não é aceite em staging/production",
                ));
            }
            Some(_) => {}
        }
        if self.cdn_public_url.is_none() {
            return Err(ConfigError::Invalid(
                CDN_PUBLIC_URL,
                "obrigatória em staging/production",
            ));
        }
        match &self.turnstile_secret {
            None => Err(ConfigError::Invalid(
                TURNSTILE_SECRET,
                "obrigatória em staging/production",
            )),
            Some(s)
                if TURNSTILE_TEST_PREFIXES
                    .iter()
                    .any(|p| s.expose_secret().starts_with(p)) =>
            {
                Err(ConfigError::Invalid(
                    TURNSTILE_SECRET,
                    "chave de teste da Cloudflare não é aceite em staging/production",
                ))
            }
            Some(_) => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use secrecy::ExposeSecret;
    use std::collections::HashMap;

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let m: HashMap<String, String> = pairs
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect();
        move |k| m.get(k).cloned()
    }

    const OK: [(&str, &str); 5] = [
        ("APP_ENV", "development"),
        ("DATABASE_PRIMARY_URL", "postgres://u:segredo1@h/db"),
        ("DATABASE_REPLICA_URL", "postgres://u:segredo1@h/db"),
        ("REDIS_URL", "redis://h:6379"),
        ("CSRF_KEY", "chave-csrf-segredo-com-32-bytes-ok"),
    ];

    #[test]
    fn valid_with_default_bind() {
        let c = Config::from_lookup(env(&OK));
        assert!(c.is_ok());
        if let Ok(c) = c {
            assert_eq!(c.bind_addr.to_string(), DEFAULT_BIND);
            assert_eq!(c.redis_url.expose_secret(), "redis://h:6379");
        }
    }

    #[test]
    fn missing_is_readable_error() {
        let e = Config::from_lookup(env(&[("APP_ENV", "test")]))
            .err()
            .map(|e| e.to_string());
        assert_eq!(
            e.as_deref(),
            Some("variável de ambiente em falta: DATABASE_PRIMARY_URL")
        );
    }

    #[test]
    fn invalid_scheme_and_bind_do_not_leak_secret() {
        let mut v = OK.to_vec();
        v[0] = ("DATABASE_PRIMARY_URL", "mysql://u:segredo1@h/db");
        let e = Config::from_lookup(env(&v)).err().map(|e| e.to_string());
        assert!(e.as_deref().is_some_and(|s| !s.contains("segredo1")));

        let mut v = OK.to_vec();
        v.push(("BIND_ADDR", "nope"));
        assert!(Config::from_lookup(env(&v)).is_err());
    }

    #[test]
    fn trusted_proxy_cidrs_optional_and_validated() {
        let c = Config::from_lookup(env(&OK));
        assert!(c.is_ok_and(|c| c.trusted_proxy_cidrs.is_empty()));

        let mut v = OK.to_vec();
        v.push(("TRUSTED_PROXY_CIDRS", " 173.245.48.0/20, 2400:cb00::/32 ,"));
        let c = Config::from_lookup(env(&v));
        assert!(c.is_ok_and(|c| c.trusted_proxy_cidrs.len() == 2));

        for bad in [
            "nope",
            "10.0.0.1",
            "0.0.0.0/0",
            "::/0",
            "0.0.0.0/1",
            "10.0.0.0/7",
            "2400::/15",
            "10.0.0.0/8, 0.0.0.0/1",
        ] {
            let mut v = OK.to_vec();
            v.push(("TRUSTED_PROXY_CIDRS", bad));
            assert!(Config::from_lookup(env(&v)).is_err(), "{bad}");
        }
        let mut v = OK.to_vec();
        v.push(("TRUSTED_PROXY_CIDRS", "0.0.0.0/1"));
        let e = Config::from_lookup(env(&v)).err().map(|e| e.to_string());
        assert_eq!(
            e.as_deref(),
            Some(
                "variável de ambiente inválida: TRUSTED_PROXY_CIDRS (rede demasiado larga: o \
                 prefixo mínimo é /8 em IPv4 e /16 em IPv6)"
            )
        );
        for edge in ["10.0.0.0/8", "2400::/16"] {
            let mut v = OK.to_vec();
            v.push(("TRUSTED_PROXY_CIDRS", edge));
            assert!(Config::from_lookup(env(&v)).is_ok(), "{edge}");
        }
    }

    #[test]
    fn debug_hides_secrets() {
        let token = "segredo-interno-".repeat(3);
        let mut v = OK.to_vec();
        v.push(("INTERNAL_PROXY_TOKEN", token.as_str()));
        let c = Config::from_lookup(env(&v));
        let dbg = format!("{c:?}");
        assert!(!dbg.contains("segredo1") && !dbg.contains("segredo-interno"));
        assert!(!dbg.contains("chave-csrf"));
    }

    #[test]
    fn payout_mac_key_validated_dev_fallback_and_hidden() {
        // Dev/test sem a variável: chave fixa derivada do rótulo público (32 bytes em hex).
        let c = Config::from_lookup(env(&OK));
        assert!(c.as_ref().is_ok_and(|c| c.payout_mac_key.is_none()));
        let dev = c.map(|c| c.payout_mac_key().expose_secret().to_owned());
        assert!(
            dev.as_ref()
                .is_ok_and(|k| k.len() == 64 && *k == dev_payout_mac_key())
        );
        // Curta, não hex, ímpar ou com espaços → erro que nomeia a variável sem o valor.
        for bad in [
            "abcd",
            &"zz".repeat(32),
            &"a".repeat(65),
            &format!(" {}", "ab".repeat(32)),
        ] {
            let mut v = OK.to_vec();
            v.push(("PAYOUT_MAC_KEY", bad));
            assert!(
                err_of(&v).is_some_and(|s| s.contains("PAYOUT_MAC_KEY") && !s.contains(bad)),
                "{bad}"
            );
        }
        let good = "AB".repeat(32);
        let mut v = OK.to_vec();
        v.push(("PAYOUT_MAC_KEY", &good));
        assert!(
            Config::from_lookup(env(&v)).is_ok_and(|c| c.payout_mac_key().expose_secret() == good)
        );
    }

    #[test]
    fn account_hash_key_validated_dev_fallback_and_hidden() {
        // Dev/test sem a variável: chave fixa de desenvolvimento.
        let c = Config::from_lookup(env(&OK));
        assert!(c.as_ref().is_ok_and(|c| c.account_hash_key.is_none()));
        assert!(c.is_ok_and(|c| c.account_hash_key().expose_secret() == DEV_ACCOUNT_HASH_KEY));
        for bad in ["curta", " chave-conta-segredo-com-32-bytes-ok"] {
            let mut v = OK.to_vec();
            v.push(("ACCOUNT_HASH_KEY", bad));
            let e = Config::from_lookup(env(&v)).err().map(|e| e.to_string());
            assert!(
                e.as_deref()
                    .is_some_and(|s| s.contains("ACCOUNT_HASH_KEY") && !s.contains("chave-conta")),
                "{bad}"
            );
        }
        let mut v = OK.to_vec();
        v.push(("ACCOUNT_HASH_KEY", "chave-conta-segredo-com-32-bytes-ok"));
        let c = Config::from_lookup(env(&v));
        assert!(!format!("{c:?}").contains("chave-conta"));
        assert!(c.is_ok_and(
            |c| c.account_hash_key().expose_secret() == "chave-conta-segredo-com-32-bytes-ok"
        ));
    }

    #[test]
    fn totp_enc_key_validated_dev_fallback_and_hidden() {
        let v = OK.to_vec();
        let c = Config::from_lookup(env(&v));
        assert!(c.as_ref().is_ok_and(|c| c.totp_enc_key.is_none()));
        let dev = c.map(|c| c.totp_enc_key().expose_secret().to_owned());
        assert!(
            dev.as_deref()
                .is_ok_and(|k| crate::identity::crypto::decode_key(k).is_ok())
        );
        assert!(dev.is_ok_and(|k| k == dev_totp_enc_key()));
        // 31 e 33 bytes, não-base64, espaços: recusadas sem mostrar o valor.
        for bad in [
            "c2VncmVkby1kZS0zMS1ieXRlcy1hcGVuYXMtLS0tLQ==",
            "c2VncmVkby1kZS0zMy1ieXRlcy1hLW1haXMtLS0tLS0t 33",
            "segredo-sem-base64!!",
            " dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s=",
        ] {
            let mut v = OK.to_vec();
            v.push(("TOTP_ENC_KEY", bad));
            let e = err_of(&v);
            assert!(
                e.as_deref()
                    .is_some_and(|s| s.contains("TOTP_ENC_KEY") && !s.contains("segredo")),
                "{bad}: {e:?}"
            );
        }
        let good = "dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s=";
        // Antigas: opcionais, separadas por vírgula, cada uma validada.
        let mut v = OK.to_vec();
        v.push(("TOTP_ENC_KEYS_OLD", "dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s=, dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s="));
        assert!(Config::from_lookup(env(&v)).is_ok_and(|c| c.totp_enc_keys_old.len() == 2));
        let mut v = OK.to_vec();
        v.push((
            "TOTP_ENC_KEYS_OLD",
            "dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s=,segredo-mau",
        ));
        assert!(
            err_of(&v).is_some_and(|s| s.contains("TOTP_ENC_KEYS_OLD") && !s.contains("segredo"))
        );
        let mut v = OK.to_vec();
        v.push(("TOTP_ENC_KEY", good));
        let c = Config::from_lookup(env(&v));
        assert!(
            c.as_ref()
                .is_ok_and(|c| c.totp_enc_key().expose_secret() == good)
        );
        assert!(c.is_ok_and(|c| !format!("{c:?}").contains(good)));
    }

    #[test]
    fn csrf_key_required_and_min_32_bytes() {
        let v: Vec<_> = OK
            .iter()
            .copied()
            .filter(|(k, _)| *k != "CSRF_KEY")
            .collect();
        let c = Config::from_lookup(env(&v));
        assert!(c.as_ref().is_ok_and(|c| c.csrf_key.is_none()));
        let e = c
            .ok()
            .and_then(|c| c.require_csrf_key().err())
            .map(|e| e.to_string());
        assert_eq!(
            e.as_deref(),
            Some("variável de ambiente em falta: CSRF_KEY")
        );
        let full = Config::from_lookup(env(&OK));
        assert!(full.is_ok_and(|c| c.require_csrf_key().is_ok()));
        let short = "c".repeat(31);
        let ok = "c".repeat(32);
        let spaced = format!("{} ", "c".repeat(40));
        for (val, good) in [(&short, false), (&ok, true), (&spaced, false)] {
            let mut v = v.clone();
            v.push(("CSRF_KEY", val.as_str()));
            let c = Config::from_lookup(env(&v));
            assert_eq!(c.is_ok(), good, "{}", val.len());
            if let Err(e) = c {
                assert!(!e.to_string().contains("cccc"));
            }
        }
    }

    #[test]
    fn turnstile_secret_optional_validated_and_hidden() {
        let c = Config::from_lookup(env(&OK));
        assert!(c.as_ref().is_ok_and(|c| c.turnstile_secret.is_none()));
        let e = c
            .ok()
            .and_then(|c| c.require_turnstile_secret().err())
            .map(|e| e.to_string());
        assert_eq!(
            e.as_deref(),
            Some("variável de ambiente em falta: TURNSTILE_SECRET")
        );
        let mut v = OK.to_vec();
        v.push(("TURNSTILE_SECRET", "0x4AAAsegredo-turnstile"));
        let c = Config::from_lookup(env(&v));
        assert!(
            c.as_ref()
                .is_ok_and(|c| c.require_turnstile_secret().is_ok())
        );
        assert!(!format!("{c:?}").contains("segredo-turnstile"));
        for bad in [" 0x4AAAsegredo", "0x4AAA\nsegredo"] {
            let mut v = OK.to_vec();
            v.push(("TURNSTILE_SECRET", bad));
            let e = Config::from_lookup(env(&v)).err().map(|e| e.to_string());
            assert!(
                e.as_deref().is_some_and(|s| !s.contains("segredo")),
                "{bad:?}"
            );
        }
    }

    #[test]
    fn shutdown_grace_default_and_validated() {
        let c = Config::from_lookup(env(&OK));
        assert!(c.is_ok_and(|c| c.shutdown_grace.as_secs() == 25));
        for (val, good) in [
            ("1", true),
            ("120", true),
            ("0", false),
            ("121", false),
            ("abc", false),
            ("-1", false),
        ] {
            let mut v = OK.to_vec();
            v.push(("SHUTDOWN_GRACE_SECS", val));
            let r = Config::from_lookup(env(&v));
            assert_eq!(r.is_ok(), good, "{val}");
            if let Err(e) = r {
                assert!(e.to_string().contains("SHUTDOWN_GRACE_SECS"));
            }
        }
    }

    #[test]
    fn platform_host_optional_and_normalized() {
        assert!(Config::from_lookup(env(&OK)).is_ok_and(|c| c.platform_admin_host.is_none()));
        let mut v = OK.to_vec();
        v.push(("PLATFORM_ADMIN_HOST", "Admin.PTMarket.pt."));
        let c = Config::from_lookup(env(&v));
        assert!(c.is_ok_and(|c| c.platform_admin_host.as_deref() == Some("admin.ptmarket.pt")));
        for bad in [
            "127.0.0.1",
            "admin ptmarket.pt",
            "https://admin.ptmarket.pt",
        ] {
            let mut v = OK.to_vec();
            v.push(("PLATFORM_ADMIN_HOST", bad));
            assert!(Config::from_lookup(env(&v)).is_err(), "{bad}");
        }
    }

    #[test]
    fn internal_token_optional_and_min_32_bytes() {
        assert!(Config::from_lookup(env(&OK)).is_ok_and(|c| c.internal_proxy_token.is_none()));
        let short = "a".repeat(31);
        let ok = "a".repeat(32);
        let spaced = format!(" {}", "a".repeat(40));
        let ctrl = format!("{}\n", "a".repeat(40));
        for (val, good) in [
            (&short, false),
            (&ok, true),
            (&spaced, false),
            (&ctrl, false),
        ] {
            let mut v = OK.to_vec();
            v.push(("INTERNAL_PROXY_TOKEN", val.as_str()));
            let c = Config::from_lookup(env(&v));
            assert_eq!(c.is_ok(), good, "{}", val.len());
            if let Err(e) = c {
                assert!(!e.to_string().contains("aaaa"));
            }
        }
    }

    const PROD: [(&str, &str); 14] = [
        ("APP_ENV", "production"),
        ("DATABASE_PRIMARY_URL", "postgres://u:segredo1@h/db"),
        ("DATABASE_REPLICA_URL", "postgres://u:segredo1@h/db"),
        ("REDIS_URL", "redis://h:6379"),
        ("CSRF_KEY", "chave-csrf-segredo-com-32-bytes-ok"),
        ("TRUSTED_PROXY_CIDRS", "173.245.48.0/20"),
        (
            "INTERNAL_PROXY_TOKEN",
            "token-interno-segredo-com-32-bytes-ok",
        ),
        ("PLATFORM_ADMIN_HOST", "admin.ptmarket.pt"),
        ("TURNSTILE_SECRET", "0x4AAAsegredo-turnstile"),
        ("BIND_ADDR", "0.0.0.0:8080"),
        ("ACCOUNT_HASH_KEY", "chave-conta-segredo-com-32-bytes-ok"),
        (
            "TOTP_ENC_KEY",
            "dG90cC1lbmMta2V5LXNlZ3JlZG8tMzItYnl0ZXMtb2s=",
        ),
        (
            "PAYOUT_MAC_KEY",
            "7061796f75742d6d61632d6b65792d7365677265646f2d33322d62797465732d6f6b",
        ),
        ("CDN_PUBLIC_URL", "https://cdn.ptmarket.pt"),
    ];

    fn err_of(v: &[(&str, &str)]) -> Option<String> {
        Config::from_lookup(env(v)).err().map(|e| e.to_string())
    }

    #[test]
    fn app_env_required_and_exact() {
        let v: Vec<_> = OK
            .iter()
            .copied()
            .filter(|(k, _)| *k != "APP_ENV")
            .collect();
        assert_eq!(
            err_of(&v).as_deref(),
            Some("variável de ambiente em falta: APP_ENV")
        );
        for bad in ["prod", "Production", " production", "dev"] {
            let mut v = v.clone();
            v.push(("APP_ENV", bad));
            let e = err_of(&v);
            assert!(
                e.as_deref().is_some_and(|s| s.contains("APP_ENV")
                    && s.contains("development | test | staging | production")),
                "{bad}"
            );
        }
        for good in ["development", "test"] {
            let mut v = v.clone();
            v.push(("APP_ENV", good));
            assert!(Config::from_lookup(env(&v)).is_ok_and(|c| !c.app_env.is_strict()));
        }
    }

    #[test]
    fn strict_complete_ok_and_each_missing_named() {
        for e in ["production", "staging"] {
            let mut v = PROD.to_vec();
            v[0] = ("APP_ENV", e);
            assert!(
                Config::from_lookup(env(&v)).is_ok_and(|c| c.app_env.is_strict()),
                "{e}"
            );
        }
        for key in [
            "TRUSTED_PROXY_CIDRS",
            "INTERNAL_PROXY_TOKEN",
            "CSRF_KEY",
            "PLATFORM_ADMIN_HOST",
            "TURNSTILE_SECRET",
            "ACCOUNT_HASH_KEY",
            "TOTP_ENC_KEY",
            "PAYOUT_MAC_KEY",
            "CDN_PUBLIC_URL",
        ] {
            let v: Vec<_> = PROD.iter().copied().filter(|(k, _)| *k != key).collect();
            let e = err_of(&v);
            assert!(e.as_deref().is_some_and(|s| s.contains(key)), "{key}");
            let mut v2 = v.clone();
            v2.push((key, ""));
            assert!(err_of(&v2).is_some_and(|s| s.contains(key)), "{key} vazio");
        }
    }

    #[test]
    fn strict_rejects_dev_payout_mac_key() {
        let dev = dev_payout_mac_key();
        for e in ["production", "staging"] {
            for k in [dev.clone(), dev.to_ascii_uppercase()] {
                let mut v = PROD.to_vec();
                v[0] = ("APP_ENV", e);
                v.retain(|(n, _)| *n != "PAYOUT_MAC_KEY");
                v.push(("PAYOUT_MAC_KEY", k.as_str()));
                let err = err_of(&v);
                assert!(
                    err.as_deref().is_some_and(|s| s.contains("PAYOUT_MAC_KEY")
                        && s.contains("desenvolvimento")
                        && !s.contains(&dev)),
                    "{e}"
                );
            }
        }
        // Em development a mesma chave explícita é aceite.
        let mut v = OK.to_vec();
        v.push(("PAYOUT_MAC_KEY", dev.as_str()));
        assert!(Config::from_lookup(env(&v)).is_ok());
    }

    #[test]
    fn strict_rejects_turnstile_test_keys_without_leaking() {
        for k in [
            "1x00000000000000000000000000000000AA",
            "2x0000000000000000000000000000000AA",
            "3x0000000000000000000000000000000AA",
        ] {
            let mut v = PROD.to_vec();
            v.push(("TURNSTILE_SECRET", k));
            let e = err_of(&v);
            assert!(
                e.as_deref()
                    .is_some_and(|s| s.contains("TURNSTILE_SECRET") && !s.contains(k)),
                "{k}"
            );
        }
        // Em development a chave de teste continua aceite.
        let mut v = OK.to_vec();
        v.push(("TURNSTILE_SECRET", "1x0000000000000000000000000000000AA"));
        assert!(Config::from_lookup(env(&v)).is_ok());
    }

    const S3_OK: [(&str, &str); 6] = [
        ("STORAGE_DRIVER", "s3"),
        ("S3_ENDPOINT", "https://conta.r2.cloudflarestorage.com"),
        ("S3_REGION", "auto"),
        ("S3_BUCKET", "ptmarket-media"),
        ("S3_ACCESS_KEY", "acesso-segredo-s3"),
        ("S3_SECRET_KEY", "chave-segredo-s3"),
    ];

    fn with(
        base: &[(&'static str, &'static str)],
        extra: &[(&'static str, &'static str)],
    ) -> Vec<(&'static str, &'static str)> {
        let mut v: Vec<_> = base
            .iter()
            .copied()
            .filter(|(k, _)| !extra.iter().any(|(e, _)| e == k))
            .collect();
        v.extend_from_slice(extra);
        v
    }

    fn assert_no_s3_values(e: &str) {
        for leak in [
            "acesso-segredo",
            "chave-segredo",
            "cloudflarestorage",
            "ptmarket-media",
            "/tmp",
        ] {
            assert!(!e.contains(leak), "{e}: {leak}");
        }
    }

    #[test]
    fn storage_driver_default_none_and_unknown_rejected() {
        assert!(
            Config::from_lookup(env(&OK)).is_ok_and(|c| matches!(c.storage, StorageDriver::None))
        );
        let v = with(&OK, &[("STORAGE_DRIVER", "none")]);
        assert!(
            Config::from_lookup(env(&v)).is_ok_and(|c| matches!(c.storage, StorageDriver::None))
        );
        for bad in ["S3", "minio", "r2", "Local"] {
            let v = with(&OK, &[("STORAGE_DRIVER", bad)]);
            let e = err_of(&v);
            assert!(
                e.as_deref().is_some_and(
                    |s| s.contains("STORAGE_DRIVER") && s.contains("none | local | s3")
                ),
                "{bad}: {e:?}"
            );
        }
    }

    #[test]
    fn storage_s3_each_missing_named_without_values() {
        let v = with(&OK, &S3_OK);
        let c = Config::from_lookup(env(&v));
        assert!(
            c.as_ref()
                .is_ok_and(|c| matches!(&c.storage, StorageDriver::S3(s)
            if s.endpoint == "https://conta.r2.cloudflarestorage.com" && s.region == "auto"))
        );
        let dbg = format!("{c:?}");
        assert!(
            !dbg.contains("chave-segredo-s3") && !dbg.contains("acesso-segredo-s3"),
            "{dbg}"
        );
        for key in [
            "S3_ENDPOINT",
            "S3_REGION",
            "S3_BUCKET",
            "S3_ACCESS_KEY",
            "S3_SECRET_KEY",
        ] {
            let v: Vec<_> = v.iter().copied().filter(|(k, _)| *k != key).collect();
            let e = err_of(&v).unwrap_or_default();
            assert_eq!(e, format!("variável de ambiente em falta: {key}"));
            let v2 = with(&v, &[(key, "")]);
            assert!(err_of(&v2).is_some_and(|s| s.contains(key)), "{key} vazio");
        }
        for (key, bad) in [
            ("S3_ENDPOINT", "ftp://conta.r2.cloudflarestorage.com"),
            (
                "S3_ENDPOINT",
                "https://u:acesso-segredo@conta.r2.cloudflarestorage.com",
            ),
            (
                "S3_ENDPOINT",
                "https://conta.r2.cloudflarestorage.com/ptmarket-media",
            ),
            ("S3_ENDPOINT", "https://conta.r2.cloudflarestorage.com?x=1"),
            ("S3_ENDPOINT", "conta.r2.cloudflarestorage.com"),
            ("S3_REGION", "Auto Region"),
            ("S3_BUCKET", "Ptmarket-media"),
            ("S3_BUCKET", "ptmarket-media-"),
            ("S3_BUCKET", "pt"),
            ("S3_ACCESS_KEY", "acesso-segredo s3"),
            ("S3_SECRET_KEY", "chave-segredo\ns3"),
        ] {
            let e = err_of(&with(&v, &[(key, bad)])).unwrap_or_default();
            assert!(e.contains(key), "{key}={bad}: {e}");
            assert_no_s3_values(&e);
        }
    }

    #[test]
    fn storage_http_endpoint_only_outside_strict() {
        let dev = with(&OK, &S3_OK);
        let dev = with(&dev, &[("S3_ENDPOINT", "http://127.0.0.1:7070/")]);
        assert!(
            Config::from_lookup(env(&dev)).is_ok_and(|c| matches!(&c.storage, StorageDriver::S3(s)
            if s.endpoint == "http://127.0.0.1:7070"))
        );
        for e in ["production", "staging"] {
            let p = with(&PROD, &S3_OK);
            let ok = with(&p, &[("APP_ENV", e)]);
            assert!(Config::from_lookup(env(&ok)).is_ok(), "{e}");
            let bad = with(
                &ok,
                &[("S3_ENDPOINT", "http://conta.r2.cloudflarestorage.com")],
            );
            let msg = err_of(&bad).unwrap_or_default();
            assert!(
                msg.contains("S3_ENDPOINT") && msg.contains("https"),
                "{e}: {msg}"
            );
            assert_no_s3_values(&msg);
        }
    }

    #[test]
    fn storage_local_dev_only_absolute_root() {
        let v = with(
            &OK,
            &[
                ("STORAGE_DRIVER", "local"),
                ("STORAGE_LOCAL_ROOT", "/tmp/media"),
            ],
        );
        assert!(
            Config::from_lookup(env(&v))
                .is_ok_and(|c| matches!(&c.storage, StorageDriver::Local { root }
            if root == Path::new("/tmp/media")))
        );
        let missing = with(&OK, &[("STORAGE_DRIVER", "local")]);
        assert_eq!(
            err_of(&missing).as_deref(),
            Some("variável de ambiente em falta: STORAGE_LOCAL_ROOT")
        );
        for bad in ["media", "./media", "/tmp/../etc"] {
            let e = err_of(&with(&v, &[("STORAGE_LOCAL_ROOT", bad)])).unwrap_or_default();
            assert!(
                e.contains("STORAGE_LOCAL_ROOT") && !e.contains(bad),
                "{bad}: {e}"
            );
        }
        for env_name in ["production", "staging"] {
            let p = with(
                &PROD,
                &[
                    ("APP_ENV", env_name),
                    ("STORAGE_DRIVER", "local"),
                    ("STORAGE_LOCAL_ROOT", "/tmp/media"),
                ],
            );
            let e = err_of(&p).unwrap_or_default();
            assert!(
                e.contains("STORAGE_DRIVER") && e.contains("local"),
                "{env_name}: {e}"
            );
            assert_no_s3_values(&e);
        }
    }

    #[test]
    fn cdn_public_url_https_only_normalized_and_validated() {
        // Development/test: opcional.
        assert!(Config::from_lookup(env(&OK)).is_ok_and(|c| c.cdn_public_url.is_none()));
        for (raw, want) in [
            ("https://cdn.ptmarket.pt/", "https://cdn.ptmarket.pt"),
            ("https://cdn.ptmarket.pt", "https://cdn.ptmarket.pt"),
            (
                "https://localhost:3101/media",
                "https://localhost:3101/media",
            ),
            (
                "https://localhost:3101/media/",
                "https://localhost:3101/media",
            ),
            (" https://CDN.ptmarket.pt ", "https://cdn.ptmarket.pt"),
        ] {
            let c = Config::from_lookup(env(&with(&PROD, &[("CDN_PUBLIC_URL", raw)])));
            assert!(
                c.as_ref()
                    .is_ok_and(|c| c.cdn_public_url.as_deref() == Some(want)),
                "{raw}: {:?}",
                c.map(|c| c.cdn_public_url)
            );
        }
        let long = format!("https://cdn.ptmarket.pt/{}", "a".repeat(180));
        for bad in [
            "http://cdn.ptmarket.pt",
            "https://u:p@cdn.ptmarket.pt",
            "https://@cdn.ptmarket.pt",
            "https://cdn.ptmarket.pt/a/../b",
            "https://cdn.ptmarket.pt/a/%2e%2e/b",
            "https://cdn.ptmarket.pt?x=1",
            "https://cdn.ptmarket.pt/#f",
            "https://cdn.ptmarket.pt//media",
            "https://cdn.ptmarket.pt/media//",
            "https:///cdn.ptmarket.pt",
            "https://",
            "https://cdn.ptmarket.pt/a b",
            "cdn.ptmarket.pt",
            "//cdn.ptmarket.pt",
            "javascript:alert(1)",
            long.as_str(),
        ] {
            for base in [&OK[..], &PROD[..]] {
                let mut v: Vec<(&str, &str)> = base.to_vec();
                v.push(("CDN_PUBLIC_URL", bad));
                let e = err_of(&v).unwrap_or_default();
                assert!(e.contains("CDN_PUBLIC_URL"), "{bad}: {e}");
            }
        }
        // Vazia ou ausente em staging/production → erro de arranque com o nome.
        for e in ["production", "staging"] {
            let v = with(&PROD, &[("APP_ENV", e), ("CDN_PUBLIC_URL", "")]);
            assert!(
                err_of(&v).is_some_and(|s| s.contains("CDN_PUBLIC_URL")),
                "{e}"
            );
        }
    }

    #[test]
    fn strict_errors_do_not_leak_values() {
        for key in ["CSRF_KEY", "TRUSTED_PROXY_CIDRS", "TURNSTILE_SECRET"] {
            let v: Vec<_> = PROD.iter().copied().filter(|(k, _)| *k != key).collect();
            let e = err_of(&v).unwrap_or_default();
            for secret in [
                "chave-csrf",
                "segredo1",
                "postgres://",
                "redis://",
                "segredo-turnstile",
            ] {
                assert!(!e.contains(secret), "{key}: {secret}");
            }
        }
    }
}
