//! Drivers `local` e `s3` do storage (épico 05, cartão 06).
//!
//! O S3 real só com `S3_TEST_ENDPOINT`, `S3_TEST_REGION`, `S3_TEST_BUCKET`, `S3_TEST_ACCESS_KEY` e
//! `S3_TEST_SECRET_KEY` (ex.: Versity de dev em http://127.0.0.1:7070, bucket `ptmarket-media-dev`);
//! sem elas essas partes são ignoradas (não falham).

mod storage {
    use std::path::{Path, PathBuf};

    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use ptmarket_api::{
        config::{Config, S3Settings},
        http::router,
        state::AppState,
        storage::{
            LocalStorage, MAX_OBJECT_BYTES, S3Storage, StorageBackend, StorageError, StoragePing,
        },
    };
    use secrecy::SecretString;
    use tower::ServiceExt;

    /// Pasta temporária apagada no fim do teste.
    struct TmpDir(PathBuf);

    impl TmpDir {
        fn new() -> Self {
            let p = std::env::temp_dir().join(format!(
                "ptmarket-storage-test-{}",
                uuid::Uuid::now_v7().simple()
            ));
            assert!(std::fs::create_dir_all(&p).is_ok());
            Self(p)
        }
    }

    impl Drop for TmpDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn local(dir: &TmpDir) -> Option<LocalStorage> {
        let s = LocalStorage::new(&dir.0);
        assert!(s.is_ok());
        s.ok()
    }

    fn settings(endpoint: &str, region: &str, bucket: &str, ak: &str, sk: &str) -> S3Settings {
        S3Settings {
            endpoint: endpoint.to_owned(),
            region: region.to_owned(),
            bucket: bucket.to_owned(),
            access_key: SecretString::from(ak.to_owned()),
            secret_key: SecretString::from(sk.to_owned()),
            allow_http: true,
        }
    }

    fn s3(s: &S3Settings) -> Option<S3Storage> {
        let st = S3Storage::new(s);
        assert!(st.is_ok());
        st.ok()
    }

    /// S3 sem nada à escuta (porta 1): prova que a validação acontece antes de qualquer E/S.
    fn unreachable_settings() -> S3Settings {
        settings(
            "http://127.0.0.1:1",
            "auto",
            "bucket-secreto-inalcancavel",
            "AKIA-ACESSO-SECRETO",
            "segredo-s3-nao-mostrar",
        )
    }

    fn test_settings() -> Option<S3Settings> {
        let v = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        Some(settings(
            &v("S3_TEST_ENDPOINT")?,
            &v("S3_TEST_REGION")?,
            &v("S3_TEST_BUCKET")?,
            &v("S3_TEST_ACCESS_KEY")?,
            &v("S3_TEST_SECRET_KEY")?,
        ))
    }

    fn unique_key() -> String {
        format!(
            "t/{}/produto-1/{}-thumb.webp",
            uuid::Uuid::now_v7().simple(),
            uuid::Uuid::now_v7().simple()
        )
    }

    fn kind(e: &anyhow::Error) -> Option<StorageError> {
        e.downcast_ref::<StorageError>().copied()
    }

    async fn roundtrip(st: &dyn StorageBackend, key: &str) {
        let body = b"RIFF\x00\x00\x00\x00WEBPVP8 conteudo".to_vec();
        assert!(st.put(key, body.clone()).await.is_ok(), "put");
        // Reescrever a mesma chave substitui o conteúdo.
        let body2 = b"RIFF\x00\x00\x00\x00WEBPVP8 outro".to_vec();
        assert!(st.put(key, body2.clone()).await.is_ok(), "put 2");
        assert_eq!(st.get(key).await.ok(), Some(body2), "get");
        assert!(st.delete(key).await.is_ok(), "delete");
        let gone = st.get(key).await;
        assert_eq!(
            gone.err().as_ref().and_then(kind),
            Some(StorageError::NotFound)
        );
        // Apagar o que já não existe não é erro.
        assert!(st.delete(key).await.is_ok(), "delete 2");
        assert_eq!(st.ping().await.ok(), Some(StoragePing::Ok), "ping");
    }

    #[tokio::test]
    async fn roundtrip_local() {
        let dir = TmpDir::new();
        let Some(st) = local(&dir) else { return };
        let key = unique_key();
        roundtrip(&st, &key).await;
        // Nenhum temporário fica para trás.
        let parent = dir
            .0
            .join(Path::new(&key).parent().unwrap_or(Path::new("")));
        let left: Vec<_> = std::fs::read_dir(&parent)
            .map(|r| r.filter_map(Result::ok).collect())
            .unwrap_or_default();
        assert!(left.is_empty(), "{left:?}");
        // Sem a pasta, o ping falha.
        drop(dir);
        assert!(st.ping().await.is_err());
    }

    #[tokio::test]
    async fn roundtrip_s3() {
        let Some(cfg) = test_settings() else {
            eprintln!("SKIPPED: S3_TEST_* não definidas (roundtrip_s3)");
            return;
        };
        let Some(st) = s3(&cfg) else { return };
        roundtrip(&st, &unique_key()).await;

        // Content-Type e Cache-Control gravados no objeto (HeadObject assinado à parte).
        use rusty_s3::{Bucket, Credentials, S3Action, UrlStyle};
        use secrecy::ExposeSecret;
        let key = unique_key();
        assert!(st.put(&key, b"webp".to_vec()).await.is_ok());
        let Ok(endpoint) = reqwest::Url::parse(&cfg.endpoint) else {
            return;
        };
        let bucket = Bucket::new(
            endpoint,
            UrlStyle::Path,
            cfg.bucket.clone(),
            cfg.region.clone(),
        );
        assert!(bucket.is_ok());
        let Ok(bucket) = bucket else { return };
        let creds = Credentials::new(
            cfg.access_key.expose_secret(),
            cfg.secret_key.expose_secret(),
        );
        let url = bucket
            .head_object(Some(&creds), &key)
            .sign(std::time::Duration::from_secs(60));
        let head = reqwest::Client::new().head(url).send().await;
        assert!(head.as_ref().is_ok_and(|r| r.status().is_success()));
        let Ok(head) = head else { return };
        let h = |n: &str| {
            head.headers()
                .get(n)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned)
        };
        assert_eq!(h("content-type").as_deref(), Some("image/webp"));
        assert_eq!(
            h("cache-control").as_deref(),
            Some("public, max-age=31536000, immutable")
        );
        assert!(st.delete(&key).await.is_ok());
    }

    const BAD_KEYS: [&str; 5] = ["../x.webp", "/abs.webp", "a//b.webp", "A.webp", "x.svg"];

    async fn assert_rejects(st: &dyn StorageBackend, name: &str) {
        let long = format!("{}.webp", "a".repeat(295));
        let keys = BAD_KEYS.iter().copied().chain([long.as_str()]);
        for key in keys {
            let p = st.put(key, b"x".to_vec()).await;
            let g = st.get(key).await;
            let d = st.delete(key).await;
            for (op, k) in [
                ("put", p.err().as_ref().and_then(kind)),
                ("get", g.err().as_ref().and_then(kind)),
                ("delete", d.err().as_ref().and_then(kind)),
            ] {
                assert_eq!(k, Some(StorageError::InvalidKey), "{name} {op} {key}");
            }
        }
    }

    #[tokio::test]
    async fn rejects_bad_keys() {
        let dir = TmpDir::new();
        let Some(l) = local(&dir) else { return };
        assert_rejects(&l, "local").await;
        // Nada foi escrito (nem fora da pasta).
        assert!(std::fs::read_dir(&dir.0).is_ok_and(|mut r| r.next().is_none()));
        // S3 inalcançável: InvalidKey (não Unavailable) prova que não houve E/S.
        let Some(off) = s3(&unreachable_settings()) else {
            return;
        };
        assert_rejects(&off, "s3").await;
        if let Some(dev) = test_settings().as_ref().and_then(s3) {
            assert_rejects(&dev, "s3 dev").await;
        } else {
            eprintln!("SKIPPED: S3_TEST_* não definidas (rejects_bad_keys, parte S3 real)");
        }
    }

    /// 16 MiB + 1 recusado no put dos dois drivers (antes de qualquer E/S) e no get do local.
    #[tokio::test]
    async fn rejects_too_large() {
        let over = vec![0u8; MAX_OBJECT_BYTES + 1];
        let key = unique_key();
        let dir = TmpDir::new();
        let Some(l) = local(&dir) else { return };
        let r = l.put(&key, over.clone()).await;
        assert_eq!(
            r.err().as_ref().and_then(kind),
            Some(StorageError::TooLarge)
        );
        assert!(std::fs::read_dir(&dir.0).is_ok_and(|mut r| r.next().is_none()));
        // S3 inalcançável: TooLarge (não Unavailable) prova que não houve E/S.
        let Some(off) = s3(&unreachable_settings()) else {
            return;
        };
        let r = off.put(&key, over.clone()).await;
        assert_eq!(
            r.err().as_ref().and_then(kind),
            Some(StorageError::TooLarge)
        );
        // Exatamente no limite passa; acima dele, o get do local recusa pelo tamanho.
        assert!(l.put(&key, vec![0u8; MAX_OBJECT_BYTES]).await.is_ok());
        assert_eq!(
            l.get(&key).await.ok().map(|b| b.len()),
            Some(MAX_OBJECT_BYTES)
        );
        let path = dir.0.join(&key);
        let grown = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .and_then(|mut f| std::io::Write::write_all(&mut f, b"x"));
        assert!(grown.is_ok());
        let g = l.get(&key).await;
        assert_eq!(
            g.err().as_ref().and_then(kind),
            Some(StorageError::TooLarge)
        );
        assert!(l.delete(&key).await.is_ok());
    }

    /// Fornecedor falso que responde sempre com `head` seguido de `body_len` bytes.
    async fn fake_s3(head: &'static str, body_len: usize) -> Option<String> {
        use tokio::{
            io::{AsyncReadExt, AsyncWriteExt},
            net::TcpListener,
        };
        let l = TcpListener::bind("127.0.0.1:0").await.ok()?;
        let addr = l.local_addr().ok()?;
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                tokio::spawn(async move {
                    let mut buf = [0u8; 8192];
                    let _ = s.read(&mut buf).await;
                    let _ = s.write_all(head.as_bytes()).await;
                    let chunk = vec![b'x'; 1 << 20];
                    let mut left = body_len;
                    while left > 0 {
                        let n = left.min(chunk.len());
                        if s.write_all(&chunk[..n]).await.is_err() {
                            break;
                        }
                        left -= n;
                    }
                });
            }
        });
        Some(format!("http://{addr}"))
    }

    #[tokio::test]
    async fn s3_get_rejects_too_large() {
        // Content-Length acima do limite: recusa sem ler o corpo.
        let declared = Box::leak(
            format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                MAX_OBJECT_BYTES + 1
            )
            .into_boxed_str(),
        );
        // Sem Content-Length (fim por fecho da ligação): o contador do stream aborta.
        let undeclared = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n";
        for (head, len) in [(&*declared, 0), (undeclared, MAX_OBJECT_BYTES + (1 << 20))] {
            let Some(endpoint) = fake_s3(head, len).await else {
                return;
            };
            let mut cfg = unreachable_settings();
            cfg.endpoint = endpoint;
            let Some(st) = s3(&cfg) else { return };
            let g = st.get(&unique_key()).await;
            assert_eq!(
                g.err().as_ref().and_then(kind),
                Some(StorageError::TooLarge),
                "{head}"
            );
        }
    }

    /// `http://` só com `allow_http` explícito.
    #[test]
    fn s3_rejects_http_without_allow_http() {
        let mut cfg = unreachable_settings();
        cfg.allow_http = false;
        let e = S3Storage::new(&cfg).err().map(|e| format!("{e:#}"));
        assert!(
            e.as_deref()
                .is_some_and(|s| s.contains("S3_ENDPOINT") && !s.contains("127.0.0.1")),
            "{e:?}"
        );
        let mut https = unreachable_settings();
        https.endpoint = "https://127.0.0.1:1".to_owned();
        https.allow_http = false;
        assert!(S3Storage::new(&https).is_ok());
    }

    fn assert_no_leak(e: &anyhow::Error, secrets: &[&str]) {
        for text in [format!("{e}"), format!("{e:#}"), format!("{e:?}")] {
            for s in secrets {
                assert!(!text.contains(s), "fuga de {s:?} em {text:?}");
            }
            // Parâmetros do URL assinado (X-Amz-Credential, X-Amz-Signature, …) e o próprio URL.
            let lower = text.to_ascii_lowercase();
            for s in ["x-amz-", "http://", "https://", "signature"] {
                assert!(!lower.contains(s), "fuga de {s:?} em {text:?}");
            }
        }
    }

    #[tokio::test]
    async fn errors_do_not_leak() {
        let key = "p/segredo-loja/produto/chave-objeto-thumb.webp";
        // Fornecedor inalcançável.
        let cfg = unreachable_settings();
        let Some(st) = s3(&cfg) else { return };
        let secrets = [
            "127.0.0.1",
            ":1",
            "bucket-secreto",
            "AKIA-ACESSO",
            "segredo-s3",
            "segredo-loja",
            "chave-objeto",
        ];
        for e in [
            st.put(key, b"x".to_vec()).await.err(),
            st.get(key).await.err(),
            st.delete(key).await.err(),
            st.ping().await.err(),
        ] {
            assert!(e.is_some());
            if let Some(e) = e {
                assert_eq!(kind(&e), Some(StorageError::Unavailable));
                assert_no_leak(&e, &secrets);
            }
        }

        // Credencial errada contra o S3 real.
        let Some(real) = test_settings() else {
            eprintln!("SKIPPED: S3_TEST_* não definidas (errors_do_not_leak, parte S3 real)");
            return;
        };
        let wrong = settings(
            &real.endpoint,
            &real.region,
            &real.bucket,
            "AKIA-ACESSO-ERRADO",
            "segredo-s3-errado",
        );
        let Some(st) = s3(&wrong) else { return };
        let host = real
            .endpoint
            .split("://")
            .nth(1)
            .unwrap_or(real.endpoint.as_str())
            .to_owned();
        let secrets = [
            host.as_str(),
            real.endpoint.as_str(),
            real.bucket.as_str(),
            "AKIA-ACESSO",
            "segredo-s3",
            "segredo-loja",
            "chave-objeto",
            "<Error>",
            "SignatureDoesNotMatch",
            "InvalidAccessKeyId",
        ];
        for e in [
            st.put(key, b"x".to_vec()).await.err(),
            st.get(key).await.err(),
            st.ping().await.err(),
        ] {
            assert!(e.is_some());
            if let Some(e) = e {
                assert_eq!(kind(&e), Some(StorageError::Unavailable));
                assert_no_leak(&e, &secrets);
            }
        }
    }

    /// Um 3xx do fornecedor é erro: o destino do redirect nunca recebe pedidos (nem credenciais).
    #[tokio::test]
    async fn s3_does_not_follow_redirects() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use tokio::{
            io::{AsyncReadExt, AsyncWriteExt},
            net::TcpListener,
        };
        let (Ok(target), Ok(redirector)) = (
            TcpListener::bind("127.0.0.1:0").await,
            TcpListener::bind("127.0.0.1:0").await,
        ) else {
            return;
        };
        let (Ok(t_addr), Ok(r_addr)) = (target.local_addr(), redirector.local_addr()) else {
            return;
        };
        let hits = Arc::new(AtomicUsize::new(0));
        let h = Arc::clone(&hits);
        let t_task = tokio::spawn(async move {
            while let Ok((_s, _)) = target.accept().await {
                h.fetch_add(1, Ordering::SeqCst);
            }
        });
        let r_task = tokio::spawn(async move {
            while let Ok((mut s, _)) = redirector.accept().await {
                let mut buf = [0u8; 8192];
                let _ = s.read(&mut buf).await;
                let resp = format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{t_addr}/x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                );
                let _ = s.write_all(resp.as_bytes()).await;
            }
        });
        let cfg = settings(
            &format!("http://{r_addr}"),
            "auto",
            "ptmarket-media-dev",
            "AKIA-ACESSO-SECRETO",
            "segredo-s3-nao-mostrar",
        );
        let Some(st) = s3(&cfg) else { return };
        let key = unique_key();
        for e in [
            st.put(&key, b"x".to_vec()).await.err(),
            st.get(&key).await.err(),
            st.ping().await.err(),
        ] {
            assert_eq!(e.as_ref().and_then(kind), Some(StorageError::Unavailable));
        }
        assert_eq!(hits.load(Ordering::SeqCst), 0, "o redirect foi seguido");
        t_task.abort();
        r_task.abort();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn local_does_not_follow_symlinks() {
        let dir = TmpDir::new();
        let outside = TmpDir::new();
        let Some(st) = local(&dir) else { return };
        assert!(std::os::unix::fs::symlink(&outside.0, dir.0.join("lnk")).is_ok());
        let r = st.put("lnk/a.webp", b"x".to_vec()).await;
        assert_eq!(
            r.err().as_ref().and_then(kind),
            Some(StorageError::Unavailable)
        );
        assert!(std::fs::read_dir(&outside.0).is_ok_and(|mut r| r.next().is_none()));
        // Ficheiro final como symlink para fora: get recusa, delete apaga só a ligação.
        let secret = outside.0.join("segredo.txt");
        assert!(std::fs::write(&secret, b"nao ler").is_ok());
        assert!(std::os::unix::fs::symlink(&secret, dir.0.join("b.webp")).is_ok());
        let g = st.get("b.webp").await;
        assert_eq!(
            g.err().as_ref().and_then(kind),
            Some(StorageError::Unavailable)
        );
        assert!(st.delete("b.webp").await.is_ok());
        assert!(secret.exists());
        // A raiz não pode ser um symlink.
        assert!(LocalStorage::new(&dir.0.join("lnk")).is_err());
        assert!(LocalStorage::new(Path::new("relativa")).is_err());
    }

    /// `/health/ready` com o driver `local` montado pelo `AppState` (Re-provar do cartão 05).
    #[tokio::test]
    async fn ready_health_local_ok() {
        let dir = TmpDir::new();
        let root = dir.0.to_string_lossy().into_owned();
        let cfg = Config::from_lookup(|k| match k {
            "APP_ENV" => Some("test".into()),
            "DATABASE_PRIMARY_URL" | "DATABASE_REPLICA_URL" => {
                Some("postgres://u:segredo1@127.0.0.1:1/db".into())
            }
            "REDIS_URL" => Some("redis://127.0.0.1:1".into()),
            "STORAGE_DRIVER" => Some("local".into()),
            "STORAGE_LOCAL_ROOT" => Some(root.clone()),
            _ => None,
        });
        assert!(cfg.is_ok());
        let Ok(cfg) = cfg else { return };
        let state = AppState::from_config(&cfg);
        assert!(state.is_ok());
        let Ok(state) = state else { return };
        let Ok(req) = Request::get("/health/ready").body(Body::empty()) else {
            return;
        };
        let Ok(res) = router(state).oneshot(req).await;
        let bytes = res.into_body().collect().await.map(|b| b.to_bytes());
        let b = String::from_utf8_lossy(&bytes.unwrap_or_default()).into_owned();
        assert!(b.contains(r#""storage":"ok""#), "{b}");
        assert!(!b.contains(&root), "{b}");

        // Pasta inexistente: o AppState não arranca e o erro nomeia a variável sem o valor.
        let missing = format!("{root}/nao-existe");
        let cfg = Config::from_lookup(|k| match k {
            "APP_ENV" => Some("test".into()),
            "DATABASE_PRIMARY_URL" | "DATABASE_REPLICA_URL" => {
                Some("postgres://u:segredo1@127.0.0.1:1/db".into())
            }
            "REDIS_URL" => Some("redis://127.0.0.1:1".into()),
            "STORAGE_DRIVER" => Some("local".into()),
            "STORAGE_LOCAL_ROOT" => Some(missing.clone()),
            _ => None,
        });
        let Ok(cfg) = cfg else { return };
        let e = AppState::from_config(&cfg).err().map(|e| format!("{e:#}"));
        assert!(
            e.as_deref()
                .is_some_and(|s| s.contains("STORAGE_LOCAL_ROOT") && !s.contains("nao-existe")),
            "{e:?}"
        );
    }
}
