//! Media: fotografia → 3 variantes WebP no storage → 3 chaves relativas para a BD (épico 05,
//! cartão 07). Sem rota HTTP (a rota de upload é do épico de backoffice) e sem escrita na BD.
//!
//! A API transforma as chaves no URL da CDN (`catalog::dto`, cartão 18). O original nunca é
//! gravado; o nome original do ficheiro nunca é usado nem recebido.

mod keys;
mod process;

use std::{sync::Arc, time::Duration};

use serde::Serialize;
use tokio::sync::Semaphore;
use uuid::Uuid;

use crate::storage::{StorageBackend, validate_key};
use keys::{Variant, new_photo_id, variant_key};
pub use process::{
    FULL_ENCODE_BUDGET, FULL_TARGET_BYTES, MAX_ALLOC, MAX_INPUT_BYTES, MAX_PIXELS,
    MAX_PIXELS_16BIT, MAX_SIDE,
};

/// Conversões em simultâneo (CPU), em todo o processo.
pub const MAX_PARALLEL: u32 = 2;
/// Espera máxima por uma vaga; acima disto → `MediaError::Busy` (o chamador dá 503).
pub const BUSY_WAIT: Duration = Duration::from_secs(2);

static CPU: Semaphore = Semaphore::const_new(MAX_PARALLEL as usize);

/// Erro público do media: mensagens fixas, nunca com bytes do ficheiro, nomes, chaves nem detalhes
/// do descodificador ou do storage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum MediaError {
    #[error("imagem acima do tamanho máximo (10 MB)")]
    TooLarge,
    #[error("formato de imagem não suportado (só JPEG, PNG ou WebP estático)")]
    Unsupported,
    #[error("imagem acima das dimensões máximas")]
    Dimensions,
    #[error("imagem inválida ou corrompida")]
    Invalid,
    #[error("processamento de imagens ocupado")]
    Busy,
    #[error("falha ao gravar a imagem")]
    Storage,
    #[error("erro interno no processamento da imagem")]
    Internal,
}

/// Resultado: chaves relativas do storage (sem `/media/`, domínio nem URL) e as dimensões da
/// `full` (para `<img width height>`). É a forma de cada entrada de `products.images`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct StoredImage {
    pub thumb: String,
    pub card: String,
    pub full: String,
    pub width: u32,
    pub height: u32,
}

/// Processa a fotografia (em `spawn_blocking`, no máximo `MAX_PARALLEL` em simultâneo) e grava as
/// 3 variantes. Se algum `put` falhar, apaga as já gravadas e devolve erro: nunca fica um conjunto
/// incompleto. A gravação corre numa tarefa destacada: se o chamador cancelar este future, a
/// tarefa vai até ao fim (ficam as 3 ou nenhuma).
///
/// Sem verificação de dono aqui: a rota TEM de derivar store_id/product_id do tenant autenticado.
// a rota TEM de derivar store_id/product_id do tenant autenticado
pub async fn process_and_store(
    storage: Arc<dyn StorageBackend>,
    store_id: Uuid,
    product_id: Uuid,
    bytes: Vec<u8>,
) -> Result<StoredImage, MediaError> {
    if bytes.len() > MAX_INPUT_BYTES {
        return Err(MediaError::TooLarge);
    }
    let permit = tokio::time::timeout(BUSY_WAIT, CPU.acquire())
        .await
        .map_err(|_| MediaError::Busy)?
        .map_err(|_| MediaError::Internal)?;
    // A vaga fica presa ao trabalho de CPU (mesmo que o chamador desista). Um panic no
    // descodificador/encoder volta como `JoinError` → erro fixo.
    let encoded = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        process::process(&bytes)
    })
    .await
    .map_err(|_| MediaError::Internal)??;
    tokio::spawn(store(storage, store_id, product_id, encoded))
        .await
        .map_err(|_| MediaError::Internal)?
}

/// Ocupa todas as vagas de CPU (só testes: prova do caminho `Busy`).
#[cfg(feature = "test-support")]
pub async fn hold_all_slots_for_tests() -> Option<tokio::sync::SemaphorePermit<'static>> {
    CPU.acquire_many(MAX_PARALLEL).await.ok()
}

async fn store(
    storage: Arc<dyn StorageBackend>,
    store_id: Uuid,
    product_id: Uuid,
    e: process::Encoded,
) -> Result<StoredImage, MediaError> {
    let photo_id = new_photo_id();
    let key = |v| variant_key(store_id, product_id, photo_id, v);
    let out = StoredImage {
        thumb: key(Variant::Thumb),
        card: key(Variant::Card),
        full: key(Variant::Full),
        width: e.width,
        height: e.height,
    };
    for k in [&out.thumb, &out.card, &out.full] {
        validate_key(k).map_err(|_| MediaError::Internal)?;
    }
    let mut attempted: Vec<&str> = Vec::with_capacity(3);
    for (k, data) in [
        (&out.thumb, e.thumb),
        (&out.card, e.card),
        (&out.full, e.full),
    ] {
        attempted.push(k);
        if storage.put(k, data).await.is_err() {
            // Inclui a chave que falhou: um timeout pode ter gravado o objeto na mesma.
            rollback(storage.as_ref(), &attempted).await;
            return Err(MediaError::Storage);
        }
    }
    Ok(out)
}

async fn rollback(storage: &dyn StorageBackend, keys: &[&str]) {
    let mut orphans: Vec<&str> = Vec::new();
    for &k in keys {
        if storage.delete(k).await.is_err() {
            orphans.push(k);
        }
    }
    if !orphans.is_empty() {
        // Chaves públicas (UUID aleatório), não segredo: servem para limpar à mão.
        tracing::warn!(
            ?orphans,
            "media: rollback incompleto; objetos órfãos no storage"
        );
    }
}
