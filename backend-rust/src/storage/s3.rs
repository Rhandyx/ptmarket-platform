//! Driver `s3`: qualquer S3 compatível (R2 em produção, Versity em dev), path-style.
//!
//! - `rusty-s3` é sans-IO: só assina URLs (SigV4 na query string, validade de 60 s, gerada mesmo
//!   antes de cada pedido). O HTTP é um `reqwest::Client` só deste driver: timeout 10 s, sem seguir
//!   redirects (um 3xx é erro), sem proxy do ambiente, só `https` quando o endpoint é `https`.
//! - Credenciais só estáticas (`S3_ACCESS_KEY`/`S3_SECRET_KEY`); nunca lê `AWS_*`, IMDS nem ECS.
//! - O URL assinado tem o access key id e a assinatura: nunca entra em erros nem no log. Os erros
//!   são mensagens fixas (`StorageError`); no log só a operação e o código HTTP, nunca o URL, o
//!   corpo da resposta nem o bucket.

use std::time::Duration;

use async_trait::async_trait;
use reqwest::{StatusCode, header};
use rusty_s3::{Bucket, Credentials, S3Action, UrlStyle};
use secrecy::ExposeSecret;

use super::{
    CACHE_CONTROL, MAX_OBJECT_BYTES, StorageBackend, StorageError, StoragePing, content_type,
    validate_key,
};
use crate::config::S3Settings;

/// Timeout de cada pedido ao fornecedor.
const TIMEOUT: Duration = Duration::from_secs(10);
/// Validade da assinatura de cada pedido.
const SIGNATURE_TTL: Duration = Duration::from_secs(60);

pub struct S3Storage {
    bucket: Bucket,
    credentials: Credentials,
    http: reqwest::Client,
}

impl std::fmt::Debug for S3Storage {
    // Nunca o bucket nem o `Debug` de `Credentials` (mostra o access key id).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("S3Storage")
    }
}

impl S3Storage {
    /// Sem E/S de rede: só monta o bucket, as credenciais e o cliente HTTP.
    pub fn new(s: &S3Settings) -> anyhow::Result<Self> {
        const BAD: &str = "configuração do storage s3 inválida (S3_ENDPOINT/S3_REGION/S3_BUCKET)";
        let endpoint = reqwest::Url::parse(&s.endpoint).map_err(|_| anyhow::anyhow!(BAD))?;
        let https = endpoint.scheme() == "https";
        // `http://` só com `allow_http` explícito (a config só o liga em development/test).
        if !https && !s.allow_http {
            anyhow::bail!("variável de ambiente inválida: S3_ENDPOINT (só https://)");
        }
        let bucket = Bucket::new(endpoint, UrlStyle::Path, s.bucket.clone(), s.region.clone())
            .map_err(|_| anyhow::anyhow!(BAD))?;
        let credentials =
            Credentials::new(s.access_key.expose_secret(), s.secret_key.expose_secret());
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(TIMEOUT)
            .connect_timeout(Duration::from_secs(5))
            .https_only(https)
            .no_proxy()
            .user_agent("ptmarket-api")
            .build()
            .map_err(|_| anyhow::anyhow!("cliente HTTP do storage s3 inválido"))?;
        Ok(Self {
            bucket,
            credentials,
            http,
        })
    }

    /// Envia o pedido; erros de rede → mensagem fixa (o erro do reqwest tem o URL assinado).
    async fn send(
        &self,
        op: &'static str,
        req: reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, StorageError> {
        req.send().await.map_err(|e| {
            tracing::warn!(
                op,
                timeout = e.is_timeout(),
                connect = e.is_connect(),
                "storage s3: pedido falhou"
            );
            StorageError::Unavailable
        })
    }
}

/// Código HTTP inesperado → `StorageError`; o corpo nunca é lido.
fn status_err(op: &'static str, status: StatusCode) -> StorageError {
    if status == StatusCode::NOT_FOUND {
        return StorageError::NotFound;
    }
    tracing::warn!(op, status = status.as_u16(), "storage s3: resposta de erro");
    StorageError::Unavailable
}

#[async_trait]
impl StorageBackend for S3Storage {
    async fn put(&self, key: &str, bytes: Vec<u8>) -> anyhow::Result<()> {
        validate_key(key)?;
        if bytes.len() > MAX_OBJECT_BYTES {
            return Err(StorageError::TooLarge.into());
        }
        let ct = content_type(key)?;
        // Content-Type e Cache-Control vão assinados (o fornecedor recusa se forem alterados).
        let mut action = self.bucket.put_object(Some(&self.credentials), key);
        action.headers_mut().insert("content-type", ct);
        action.headers_mut().insert("cache-control", CACHE_CONTROL);
        let url = action.sign(SIGNATURE_TTL);
        let req = self
            .http
            .put(url)
            .header(header::CONTENT_TYPE, ct)
            .header(header::CACHE_CONTROL, CACHE_CONTROL)
            .body(bytes);
        let res = self.send("put", req).await?;
        if res.status().is_success() {
            Ok(())
        } else {
            Err(status_err("put", res.status()).into())
        }
    }

    async fn get(&self, key: &str) -> anyhow::Result<Vec<u8>> {
        validate_key(key)?;
        let url = self
            .bucket
            .get_object(Some(&self.credentials), key)
            .sign(SIGNATURE_TTL);
        let mut res = self.send("get", self.http.get(url)).await?;
        if !res.status().is_success() {
            return Err(status_err("get", res.status()).into());
        }
        // Recusa logo pelo Content-Length; sem ele (ou se mentir), o contador do stream aborta.
        let declared = res.content_length().unwrap_or(0);
        if usize::try_from(declared).map_or(true, |n| n > MAX_OBJECT_BYTES) {
            return Err(StorageError::TooLarge.into());
        }
        let cap = usize::try_from(declared).unwrap_or(0);
        let mut body = Vec::with_capacity(cap);
        loop {
            let chunk = res.chunk().await.map_err(|e| {
                tracing::warn!(timeout = e.is_timeout(), "storage s3: corpo do get falhou");
                StorageError::Unavailable
            })?;
            let Some(chunk) = chunk else { break };
            if body.len() + chunk.len() > MAX_OBJECT_BYTES {
                return Err(StorageError::TooLarge.into());
            }
            body.extend_from_slice(&chunk);
        }
        Ok(body)
    }

    async fn delete(&self, key: &str) -> anyhow::Result<()> {
        validate_key(key)?;
        let url = self
            .bucket
            .delete_object(Some(&self.credentials), key)
            .sign(SIGNATURE_TTL);
        let res = self.send("delete", self.http.delete(url)).await?;
        // Apagar o que não existe não é erro.
        if res.status().is_success() || res.status() == StatusCode::NOT_FOUND {
            Ok(())
        } else {
            Err(status_err("delete", res.status()).into())
        }
    }

    async fn ping(&self) -> anyhow::Result<StoragePing> {
        // HeadBucket: prova endpoint, credencial e bucket.
        let url = self
            .bucket
            .head_bucket(Some(&self.credentials))
            .sign(SIGNATURE_TTL);
        let res = self.send("ping", self.http.head(url)).await?;
        if res.status().is_success() {
            Ok(StoragePing::Ok)
        } else {
            // 404 aqui é bucket em falta: indisponível, não "objeto não encontrado".
            status_err("ping", res.status());
            Err(StorageError::Unavailable.into())
        }
    }
}
