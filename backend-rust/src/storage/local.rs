//! Driver `local` (só development/test): ficheiros em `STORAGE_LOCAL_ROOT`, a pasta que o edge de
//! dev serve em `/media/*`. Escrita atómica (temporário + rename) e sem seguir symlinks: cada pasta
//! do caminho e o ficheiro final são verificados com `symlink_metadata` antes de os usar.
//! Corrida verificação→uso aceite (sem `O_NOFOLLOW`): o driver é só de development/test.

use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::Arc,
};

use async_trait::async_trait;

use super::{MAX_OBJECT_BYTES, StorageBackend, StorageError, StoragePing, validate_key};

pub struct LocalStorage {
    root: Arc<PathBuf>,
}

impl std::fmt::Debug for LocalStorage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("LocalStorage")
    }
}

impl LocalStorage {
    /// `root` tem de ser uma pasta absoluta já existente e não um symlink.
    pub fn new(root: &Path) -> anyhow::Result<Self> {
        let ok = root.is_absolute() && fs::symlink_metadata(root).is_ok_and(|m| m.is_dir());
        if !ok {
            anyhow::bail!(
                "variável de ambiente inválida: STORAGE_LOCAL_ROOT (pasta absoluta existente, não symlink)"
            );
        }
        Ok(Self {
            root: Arc::new(root.to_path_buf()),
        })
    }

    async fn blocking<T, F>(&self, key: &str, f: F) -> anyhow::Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&Path, &str) -> Result<T, StorageError> + Send + 'static,
    {
        validate_key(key)?;
        let root = Arc::clone(&self.root);
        let key = key.to_owned();
        match tokio::task::spawn_blocking(move || f(&root, &key)).await {
            Ok(r) => Ok(r?),
            Err(_) => Err(StorageError::Unavailable.into()),
        }
    }
}

fn io_err(e: &io::Error) -> StorageError {
    if e.kind() == io::ErrorKind::NotFound {
        StorageError::NotFound
    } else {
        // Só o tipo do erro: a mensagem do SO pode incluir caminhos.
        tracing::warn!(kind = ?e.kind(), "storage local: erro de E/S");
        StorageError::Unavailable
    }
}

/// Pasta do objeto (sem seguir symlinks) e nome do ficheiro. `create` cria as pastas em falta.
fn parent_dir(root: &Path, key: &str, create: bool) -> Result<(PathBuf, String), StorageError> {
    let mut parts: Vec<&str> = key.split('/').collect();
    let name = parts.pop().ok_or(StorageError::InvalidKey)?.to_owned();
    let mut dir = root.to_path_buf();
    for seg in parts {
        dir.push(seg);
        match fs::symlink_metadata(&dir) {
            Ok(m) if m.is_dir() => {}
            Ok(_) => {
                tracing::warn!("storage local: componente do caminho não é pasta (ou é symlink)");
                return Err(StorageError::Unavailable);
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound && create => {
                match fs::create_dir(&dir) {
                    Ok(()) => {}
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                        // Corrida com outro put: só aceita se for mesmo uma pasta.
                        if !fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir()) {
                            return Err(StorageError::Unavailable);
                        }
                    }
                    Err(e) => return Err(io_err(&e)),
                }
            }
            Err(e) => return Err(io_err(&e)),
        }
    }
    Ok((dir, name))
}

fn put_blocking(root: &Path, key: &str, bytes: &[u8]) -> Result<(), StorageError> {
    let (dir, name) = parent_dir(root, key, true)?;
    // Começa por `.`: nunca colide com uma chave válida (começam por [a-z0-9]).
    let tmp = dir.join(format!(".tmp-{}", uuid::Uuid::now_v7().simple()));
    let write = || -> io::Result<()> {
        // `create_new` (O_EXCL) falha se já existir, incluindo um symlink.
        let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        // `rename` substitui a entrada final (mesmo um symlink) sem seguir o alvo.
        fs::rename(&tmp, dir.join(&name))
    };
    write().map_err(|e| {
        let _ = fs::remove_file(&tmp);
        io_err(&e)
    })
}

fn get_blocking(root: &Path, key: &str) -> Result<Vec<u8>, StorageError> {
    let (dir, name) = parent_dir(root, key, false)?;
    let path = dir.join(name);
    match fs::symlink_metadata(&path) {
        Ok(m) if m.is_file() && m.len() > MAX_OBJECT_BYTES as u64 => Err(StorageError::TooLarge),
        Ok(m) if m.is_file() => fs::read(&path).map_err(|e| io_err(&e)),
        Ok(_) => {
            tracing::warn!("storage local: objeto não é ficheiro regular (ou é symlink)");
            Err(StorageError::Unavailable)
        }
        Err(e) => Err(io_err(&e)),
    }
}

fn delete_blocking(root: &Path, key: &str) -> Result<(), StorageError> {
    // Apagar o que não existe não é erro (como no S3).
    let (dir, name) = match parent_dir(root, key, false) {
        Err(StorageError::NotFound) => return Ok(()),
        r => r?,
    };
    let path = dir.join(name);
    match fs::symlink_metadata(&path) {
        // `remove_file` num symlink apaga a ligação, nunca o alvo.
        Ok(m) if !m.is_dir() => match fs::remove_file(&path) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(io_err(&e)),
            _ => Ok(()),
        },
        Ok(_) => Err(StorageError::Unavailable),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(io_err(&e)),
    }
}

#[async_trait]
impl StorageBackend for LocalStorage {
    async fn put(&self, key: &str, bytes: Vec<u8>) -> anyhow::Result<()> {
        validate_key(key)?;
        if bytes.len() > MAX_OBJECT_BYTES {
            return Err(StorageError::TooLarge.into());
        }
        self.blocking(key, move |root, key| put_blocking(root, key, &bytes))
            .await
    }

    async fn get(&self, key: &str) -> anyhow::Result<Vec<u8>> {
        self.blocking(key, get_blocking).await
    }

    async fn delete(&self, key: &str) -> anyhow::Result<()> {
        self.blocking(key, delete_blocking).await
    }

    async fn ping(&self) -> anyhow::Result<StoragePing> {
        let root = Arc::clone(&self.root);
        let ok = tokio::task::spawn_blocking(move || {
            fs::symlink_metadata(root.as_path()).is_ok_and(|m| m.is_dir())
        })
        .await
        .unwrap_or(false);
        if ok {
            Ok(StoragePing::Ok)
        } else {
            Err(StorageError::Unavailable.into())
        }
    }
}
