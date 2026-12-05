//! Armazenamento de ficheiros públicos (media): contrato sem fornecedor e drivers escolhidos por
//! `STORAGE_DRIVER` (`none` | `local` | `s3`). Nenhum tipo do fornecedor sai deste módulo.
//!
//! Só a media pública: documentos privados (`store_verifications`), WORM da caixa negra e backups
//! da BD têm bucket e credencial próprios e nunca usam este driver.

mod local;
mod s3;

use std::sync::Arc;

use async_trait::async_trait;

pub use local::LocalStorage;
pub use s3::S3Storage;

use crate::config::StorageDriver;

/// Resultado do `ping` ao armazenamento.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StoragePing {
    /// Fornecedor alcançável.
    Ok,
    /// Sem fornecedor configurado: não é falha.
    Skipped,
}

/// Erro público do storage: nunca inclui endpoint, bucket, credenciais, chave do objeto nem o
/// corpo da resposta do fornecedor.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum StorageError {
    #[error("chave de storage inválida")]
    InvalidKey,
    #[error("objeto não encontrado no storage")]
    NotFound,
    #[error("storage indisponível")]
    Unavailable,
    #[error("objeto acima do tamanho máximo do storage")]
    TooLarge,
}

/// Tamanho máximo de um objeto (put e get, nos dois drivers): 16 MiB.
pub const MAX_OBJECT_BYTES: usize = 16 * 1024 * 1024;

/// Contrato de armazenamento de objetos.
#[async_trait]
pub trait StorageBackend: Send + Sync {
    async fn put(&self, key: &str, bytes: Vec<u8>) -> anyhow::Result<()>;
    async fn get(&self, key: &str) -> anyhow::Result<Vec<u8>>;
    async fn delete(&self, key: &str) -> anyhow::Result<()>;
    /// Verifica se o fornecedor responde (readiness). Erro = indisponível.
    async fn ping(&self) -> anyhow::Result<StoragePing>;
}

/// Implementação nula: devolve sempre erro.
pub struct NullStorage;

#[async_trait]
impl StorageBackend for NullStorage {
    async fn put(&self, _key: &str, _bytes: Vec<u8>) -> anyhow::Result<()> {
        anyhow::bail!("storage não configurado")
    }
    async fn get(&self, _key: &str) -> anyhow::Result<Vec<u8>> {
        anyhow::bail!("storage não configurado")
    }
    async fn delete(&self, _key: &str) -> anyhow::Result<()> {
        anyhow::bail!("storage não configurado")
    }
    async fn ping(&self) -> anyhow::Result<StoragePing> {
        Ok(StoragePing::Skipped)
    }
}

/// Constrói o driver configurado. Sem E/S de rede; o `local` verifica a pasta.
pub fn from_driver(driver: &StorageDriver) -> anyhow::Result<Arc<dyn StorageBackend>> {
    Ok(match driver {
        StorageDriver::None => Arc::new(NullStorage),
        StorageDriver::Local { root } => Arc::new(LocalStorage::new(root)?),
        StorageDriver::S3(s) => Arc::new(S3Storage::new(s)?),
    })
}

/// Tamanho máximo do nome antes de `.webp` (1 + 200, como no padrão da chave).
const MAX_STEM: usize = 201;
const EXT: &str = ".webp";

/// Valida a chave antes de qualquer E/S, nos dois drivers:
/// `^[a-z0-9][a-z0-9/_-]{0,200}\.webp$`, sem `//` nem `..`.
pub fn validate_key(key: &str) -> Result<(), StorageError> {
    let stem = key.strip_suffix(EXT).ok_or(StorageError::InvalidKey)?;
    let mut chars = stem.chars();
    let first_ok = chars
        .next()
        .is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit());
    let rest_ok = chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "/_-".contains(c));
    if !first_ok || !rest_ok || stem.len() > MAX_STEM || key.contains("//") || key.contains("..") {
        return Err(StorageError::InvalidKey);
    }
    Ok(())
}

/// `Content-Type` pela extensão (a validação só aceita `.webp`).
pub(crate) fn content_type(key: &str) -> Result<&'static str, StorageError> {
    if key.ends_with(EXT) {
        Ok("image/webp")
    } else {
        Err(StorageError::InvalidKey)
    }
}

/// `Cache-Control` dos objetos públicos (servidos pela CDN; chaves imutáveis).
pub(crate) const CACHE_CONTROL: &str = "public, max-age=31536000, immutable";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn storage_key_rules() {
        for ok in [
            "a.webp",
            "p/0193/abc/0193-thumb.webp",
            "x_y-z/1.webp",
            &format!("a{}.webp", "b".repeat(200)),
        ] {
            assert_eq!(validate_key(ok), Ok(()), "{ok}");
        }
        for bad in [
            "",
            ".webp",
            "../x.webp",
            "/abs.webp",
            "a//b.webp",
            "A.webp",
            "x.svg",
            "x.webp.svg",
            "a/../b.webp",
            "a b.webp",
            "a\\b.webp",
            "_a.webp",
            "-a.webp",
            "á.webp",
            "a.WEBP",
            &format!("a{}.webp", "b".repeat(201)),
            &"a".repeat(300),
        ] {
            assert_eq!(validate_key(bad), Err(StorageError::InvalidKey), "{bad}");
        }
    }

    #[test]
    fn storage_content_type_by_extension() {
        assert_eq!(content_type("a.webp"), Ok("image/webp"));
        assert_eq!(content_type("a.png"), Err(StorageError::InvalidKey));
    }
}
