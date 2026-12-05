//! Pipeline de imagem → WebP (épico 05, cartão 07). Sem BD nem rede: storage em memória.
//!
//! As imagens de teste são geradas aqui (JPEG/PNG/WebP com o `image`; EXIF, XMP, ICC, APNG, WebP
//! estendido/animado e cabeçalhos falsos montados à mão), para o teste mostrar exatamente o que
//! entra. Única exceção: `fixtures/media/cmyk.jpg` (64×48 sintético, CMYK Adobe, sem metadados).

mod media {
    use std::{
        collections::HashMap,
        io::Cursor,
        sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        },
        time::{Duration, Instant},
    };

    use async_trait::async_trait;
    use image::{
        DynamicImage, ImageBuffer, ImageFormat, Rgb, RgbImage, Rgba, RgbaImage,
        codecs::jpeg::JpegEncoder,
    };
    use ptmarket_api::{
        catalog::dto,
        media::{
            BUSY_WAIT, FULL_TARGET_BYTES, MAX_PARALLEL, MediaError, StoredImage,
            hold_all_slots_for_tests, process_and_store,
        },
        storage::{StorageBackend, StoragePing, validate_key},
    };
    use serde_json::json;
    use tokio::sync::{Notify, Semaphore};
    use uuid::Uuid;

    /// Cada teste normal ocupa 1 de `MAX_PARALLEL` lugares (as conversões dentro de um teste são
    /// sequenciais): nunca há mais conversões do que vagas de CPU, por isso nenhum teste apanha
    /// `Busy` por acaso (em debug cada conversão é lenta). O teste `Busy` ocupa todos.
    static GATE: Semaphore = Semaphore::const_new(MAX_PARALLEL as usize);

    /// Storage em memória. `fail_on_put = Some(n)` falha o n.º `put` (1 = o primeiro);
    /// `put_delay` atrasa cada `put`; `put_started` avisa no início de cada `put`.
    #[derive(Default)]
    struct MemStorage {
        objects: Mutex<HashMap<String, Vec<u8>>>,
        puts: AtomicUsize,
        deletes: AtomicUsize,
        fail_on_put: Option<usize>,
        put_delay: Option<Duration>,
        put_started: Notify,
    }

    impl MemStorage {
        fn new() -> Arc<Self> {
            Arc::new(Self::default())
        }
        fn failing_on(n: usize) -> Arc<Self> {
            Arc::new(Self {
                fail_on_put: Some(n),
                ..Self::default()
            })
        }
        fn len(&self) -> usize {
            self.objects.lock().map(|m| m.len()).unwrap_or(usize::MAX)
        }
        fn object(&self, key: &str) -> Vec<u8> {
            let got = self.objects.lock().ok().and_then(|m| m.get(key).cloned());
            assert!(got.is_some(), "objeto em falta");
            got.unwrap_or_default()
        }
        fn all(&self) -> Vec<Vec<u8>> {
            self.objects
                .lock()
                .map(|m| m.values().cloned().collect())
                .unwrap_or_default()
        }
    }

    #[async_trait]
    impl StorageBackend for MemStorage {
        async fn put(&self, key: &str, bytes: Vec<u8>) -> anyhow::Result<()> {
            self.put_started.notify_one();
            if let Some(d) = self.put_delay {
                tokio::time::sleep(d).await;
            }
            let n = self.puts.fetch_add(1, Ordering::SeqCst) + 1;
            if self.fail_on_put == Some(n) {
                anyhow::bail!("falha simulada");
            }
            validate_key(key)?;
            self.objects
                .lock()
                .map_err(|_| anyhow::anyhow!("lock"))?
                .insert(key.to_owned(), bytes);
            Ok(())
        }
        async fn get(&self, key: &str) -> anyhow::Result<Vec<u8>> {
            Ok(self.object(key))
        }
        async fn delete(&self, key: &str) -> anyhow::Result<()> {
            self.objects
                .lock()
                .map_err(|_| anyhow::anyhow!("lock"))?
                .remove(key);
            self.deletes.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
        async fn ping(&self) -> anyhow::Result<StoragePing> {
            Ok(StoragePing::Ok)
        }
    }

    // ---------- geradores de ficheiros ----------

    /// Gradiente (para a compressão não ser trivial).
    fn gradient(w: u32, h: u32) -> RgbImage {
        RgbImage::from_fn(w, h, |x, y| {
            Rgb([
                (x * 255 / w) as u8,
                (y * 255 / h) as u8,
                ((x + y) % 256) as u8,
            ])
        })
    }

    fn encode(img: DynamicImage, f: ImageFormat) -> Vec<u8> {
        let mut out = Cursor::new(Vec::new());
        assert!(img.write_to(&mut out, f).is_ok());
        out.into_inner()
    }

    fn jpeg_q95(img: &RgbImage) -> Vec<u8> {
        let mut out = Vec::new();
        assert!(
            JpegEncoder::new_with_quality(&mut out, 95)
                .encode_image(img)
                .is_ok()
        );
        out
    }

    fn le16(v: &mut Vec<u8>, x: u16) {
        v.extend_from_slice(&x.to_le_bytes());
    }
    fn le32(v: &mut Vec<u8>, x: u32) {
        v.extend_from_slice(&x.to_le_bytes());
    }
    fn be32(v: &mut Vec<u8>, x: u32) {
        v.extend_from_slice(&x.to_be_bytes());
    }
    fn entry(v: &mut Vec<u8>, tag: u16, typ: u16, count: u32, value: u32) {
        le16(v, tag);
        le16(v, typ);
        le32(v, count);
        le32(v, value);
    }

    /// TIFF/EXIF little-endian: IFD0 com ImageDescription (`marker`, 15 bytes), Orientation e GPS
    /// IFD (38°42'N 9°8'W, Lisboa).
    fn exif_tiff(orientation: u16, marker: &[u8; 15]) -> Vec<u8> {
        let mut t = b"II*\0".to_vec();
        le32(&mut t, 8);
        // IFD0 em 8: 2 + 3×12 + 4 = 42 → descrição em 50 (16 bytes) → GPS IFD em 66.
        le16(&mut t, 3);
        entry(&mut t, 0x010E, 2, 16, 50);
        entry(&mut t, 0x0112, 3, 1, u32::from(orientation));
        entry(&mut t, 0x8825, 4, 1, 66);
        le32(&mut t, 0);
        t.extend_from_slice(marker);
        t.push(0);
        assert_eq!(t.len(), 66);
        // GPS IFD em 66: 2 + 4×12 + 4 = 54 → latitude em 120, longitude em 144.
        le16(&mut t, 4);
        entry(&mut t, 0x0001, 2, 2, u32::from_le_bytes(*b"N\0\0\0"));
        entry(&mut t, 0x0002, 5, 3, 120);
        entry(&mut t, 0x0003, 2, 2, u32::from_le_bytes(*b"W\0\0\0"));
        entry(&mut t, 0x0004, 5, 3, 144);
        le32(&mut t, 0);
        for (d, m, s) in [(38, 42, 0), (9, 8, 0)] {
            for x in [d, m, s] {
                le32(&mut t, x);
                le32(&mut t, 1);
            }
        }
        assert_eq!(t.len(), 168);
        t
    }

    /// Segmento JPEG `FF <marker> <len> <payload>`.
    fn jpeg_segment(marker: u8, payload: &[u8]) -> Vec<u8> {
        let mut s = vec![0xFF, marker];
        let len = u16::try_from(payload.len() + 2).unwrap_or(0);
        s.extend_from_slice(&len.to_be_bytes());
        s.extend_from_slice(payload);
        s
    }

    /// Insere segmentos logo a seguir ao SOI.
    fn jpeg_insert(jpeg: &[u8], segments: &[Vec<u8>]) -> Vec<u8> {
        let mut out = jpeg[..2].to_vec();
        for s in segments {
            out.extend_from_slice(s);
        }
        out.extend_from_slice(&jpeg[2..]);
        out
    }

    fn app1_exif(tiff: &[u8]) -> Vec<u8> {
        jpeg_segment(0xE1, &[b"Exif\0\0".as_slice(), tiff].concat())
    }
    fn app1_xmp(marker: &[u8]) -> Vec<u8> {
        let xmp = [
            b"http://ns.adobe.com/xap/1.0/\0".as_slice(),
            b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><dc>",
            marker,
            b"</dc></x:xmpmeta>",
        ]
        .concat();
        jpeg_segment(0xE1, &xmp)
    }
    fn app2_icc(profile: &[u8]) -> Vec<u8> {
        jpeg_segment(
            0xE2,
            &[b"ICC_PROFILE\0\x01\x01".as_slice(), profile].concat(),
        )
    }

    /// JPEG com segmento APP1 Exif (GPS + orientação).
    fn jpeg_with_exif(img: RgbImage, orientation: u16, marker: &[u8; 15]) -> Vec<u8> {
        let jpeg = encode(DynamicImage::ImageRgb8(img), ImageFormat::Jpeg);
        let out = jpeg_insert(&jpeg, &[app1_exif(&exif_tiff(orientation, marker))]);
        assert!(contains(&out, marker));
        out
    }

    /// Perfil ICC mínimo com a tag `desc` (tipo `mluc`, v4) = `desc`; `extra` vai no fim (para
    /// marcadores).
    fn icc_profile(desc: &str, extra: &[u8]) -> Vec<u8> {
        let text: Vec<u8> = desc.encode_utf16().flat_map(u16::to_be_bytes).collect();
        let mut tag = b"mluc\0\0\0\0".to_vec();
        be32(&mut tag, 1);
        be32(&mut tag, 12);
        tag.extend_from_slice(b"enUS");
        be32(&mut tag, text.len() as u32);
        be32(&mut tag, 28);
        tag.extend_from_slice(&text);
        let mut p = vec![0u8; 128];
        p[8..12].copy_from_slice(&[4, 0x40, 0, 0]);
        p[12..16].copy_from_slice(b"mntr");
        p[16..20].copy_from_slice(b"RGB ");
        p[20..24].copy_from_slice(b"XYZ ");
        p[36..40].copy_from_slice(b"acsp");
        be32(&mut p, 1);
        p.extend_from_slice(b"desc");
        be32(&mut p, 144);
        be32(&mut p, tag.len() as u32);
        p.extend_from_slice(&tag);
        p.extend_from_slice(extra);
        let size = p.len() as u32;
        p[0..4].copy_from_slice(&size.to_be_bytes());
        p
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut c = 0xFFFF_FFFFu32;
        for &b in data {
            c ^= u32::from(b);
            for _ in 0..8 {
                c = if c & 1 != 0 {
                    0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >> 1
                };
            }
        }
        !c
    }

    fn png_chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut c = (data.len() as u32).to_be_bytes().to_vec();
        let body = [kind.as_slice(), data].concat();
        c.extend_from_slice(&body);
        c.extend_from_slice(&crc32(&body).to_be_bytes());
        c
    }

    const PNG_SIG: &[u8] = b"\x89PNG\r\n\x1a\n";
    /// Fim do IHDR num PNG (assinatura + chunk de 13 bytes).
    const AFTER_IHDR: usize = 8 + 8 + 13 + 4;

    /// PNG só com cabeçalho (IHDR) e IEND: sem píxeis nenhuns.
    fn png_header_only(w: u32, h: u32, depth: u8) -> Vec<u8> {
        let mut ihdr = w.to_be_bytes().to_vec();
        ihdr.extend_from_slice(&h.to_be_bytes());
        ihdr.extend_from_slice(&[depth, 2, 0, 0, 0]);
        [
            PNG_SIG.to_vec(),
            png_chunk(b"IHDR", &ihdr),
            png_chunk(b"IEND", &[]),
        ]
        .concat()
    }

    /// Insere chunks num PNG válido logo a seguir ao IHDR.
    fn png_insert(png: &[u8], chunks: &[Vec<u8>]) -> Vec<u8> {
        let mut out = png[..AFTER_IHDR].to_vec();
        for c in chunks {
            out.extend_from_slice(c);
        }
        out.extend_from_slice(&png[AFTER_IHDR..]);
        out
    }

    /// zlib sem compressão (blocos "stored"): o conteúdo fica legível nos bytes do PNG.
    fn zlib_stored(data: &[u8]) -> Vec<u8> {
        let mut z = vec![0x78, 0x01];
        let chunks: Vec<&[u8]> = data.chunks(65_535).collect();
        for (k, c) in chunks.iter().enumerate() {
            z.push(u8::from(k + 1 == chunks.len()));
            let len = c.len() as u16;
            z.extend_from_slice(&len.to_le_bytes());
            z.extend_from_slice(&(!len).to_le_bytes());
            z.extend_from_slice(c);
        }
        let (mut a, mut b) = (1u32, 0u32);
        for &x in data {
            a = (a + u32::from(x)) % 65_521;
            b = (b + a) % 65_521;
        }
        z.extend_from_slice(&((b << 16) | a).to_be_bytes());
        z
    }

    /// PNG válido com um chunk `acTL` (APNG) a seguir ao IHDR.
    fn apng() -> Vec<u8> {
        let png = encode(DynamicImage::ImageRgb8(gradient(64, 64)), ImageFormat::Png);
        let mut actl = 1u32.to_be_bytes().to_vec();
        actl.extend_from_slice(&0u32.to_be_bytes());
        png_insert(&png, &[png_chunk(b"acTL", &actl)])
    }

    fn riff(body: &[u8]) -> Vec<u8> {
        let mut out = b"RIFF".to_vec();
        le32(&mut out, body.len() as u32 + 4);
        out.extend_from_slice(b"WEBP");
        out.extend_from_slice(body);
        out
    }

    fn webp_chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut c = kind.to_vec();
        le32(&mut c, data.len() as u32);
        c.extend_from_slice(data);
        if data.len() % 2 == 1 {
            c.push(0);
        }
        c
    }

    /// Chunk VP8X: flags + tela (largura-1, altura-1 em 24 bits).
    fn vp8x(flags: u8, w: u32, h: u32) -> Vec<u8> {
        let mut d = vec![flags, 0, 0, 0];
        d.extend_from_slice(&(w - 1).to_le_bytes()[..3]);
        d.extend_from_slice(&(h - 1).to_le_bytes()[..3]);
        webp_chunk(b"VP8X", &d)
    }

    /// WebP estendido (VP8X) com o bit de animação.
    fn animated_webp() -> Vec<u8> {
        riff(&[vp8x(0x02, 64, 64), webp_chunk(b"ANIM", &[0; 6])].concat())
    }

    /// WebP estendido com ICCP, EXIF e XMP à volta da imagem (chunk VP8L de um WebP simples).
    fn webp_with_metadata(icc: &[u8], exif: &[u8], xmp: &[u8]) -> Vec<u8> {
        let simple = encode(DynamicImage::ImageRgb8(gradient(96, 64)), ImageFormat::WebP);
        assert_eq!(&simple[12..16], b"VP8L");
        let image_chunk = &simple[12..];
        riff(
            &[
                vp8x(0x20 | 0x08 | 0x04, 96, 64),
                webp_chunk(b"ICCP", icc),
                image_chunk.to_vec(),
                webp_chunk(b"EXIF", exif),
                webp_chunk(b"XMP ", xmp),
            ]
            .concat(),
        )
    }

    fn contains(hay: &[u8], needle: &[u8]) -> bool {
        hay.windows(needle.len()).any(|w| w == needle)
    }

    /// Chunks RIFF de um WebP (FourCC pela ordem).
    fn webp_chunks(b: &[u8]) -> Vec<[u8; 4]> {
        assert_eq!(&b[0..4], b"RIFF");
        assert_eq!(&b[8..12], b"WEBP");
        let mut out = Vec::new();
        let mut i = 12;
        while i + 8 <= b.len() {
            let mut cc = [0u8; 4];
            cc.copy_from_slice(&b[i..i + 4]);
            let len = u32::from_le_bytes([b[i + 4], b[i + 5], b[i + 6], b[i + 7]]) as usize;
            out.push(cc);
            i += 8 + len + (len & 1);
        }
        out
    }

    /// Nenhum marcador nem chunk de metadados em nenhuma das 3 variantes.
    fn assert_clean(s: &MemStorage, img: &StoredImage, markers: &[&[u8]], what: &str) {
        for key in [&img.thumb, &img.card, &img.full] {
            let webp = s.object(key);
            for m in markers {
                assert!(
                    !contains(&webp, m),
                    "{what}: marcador {:?} no WebP",
                    String::from_utf8_lossy(m)
                );
            }
            for tag in [&b"Exif"[..], b"EXIF", b"XMP ", b"ICCP", b"xmpmeta"] {
                assert!(!contains(&webp, tag), "{what}: {tag:?} no WebP");
            }
            for cc in webp_chunks(&webp) {
                assert!(
                    [*b"VP8 ", *b"VP8L", *b"VP8X", *b"ALPH"].contains(&cc),
                    "{what}: chunk {cc:?} não permitido"
                );
            }
        }
    }

    fn decode_webp(webp: &[u8]) -> DynamicImage {
        let img = image::load_from_memory_with_format(webp, ImageFormat::WebP);
        assert!(img.is_ok(), "WebP gravado não descodifica");
        img.unwrap_or_default()
    }

    fn dims(webp: &[u8]) -> (u32, u32) {
        let i = decode_webp(webp);
        (i.width(), i.height())
    }

    fn empty() -> StoredImage {
        StoredImage {
            thumb: String::new(),
            card: String::new(),
            full: String::new(),
            width: 0,
            height: 0,
        }
    }

    async fn run(storage: &Arc<MemStorage>, bytes: Vec<u8>) -> Result<StoredImage, MediaError> {
        let st: Arc<dyn StorageBackend> = storage.clone();
        process_and_store(st, Uuid::now_v7(), Uuid::now_v7(), bytes).await
    }

    async fn ok(storage: &Arc<MemStorage>, bytes: Vec<u8>) -> StoredImage {
        let r = run(storage, bytes).await;
        assert!(r.is_ok(), "{r:?}");
        r.unwrap_or_else(|_| empty())
    }

    /// Espera (até 10 s) que a condição se cumpra.
    async fn eventually(mut cond: impl FnMut() -> bool) -> bool {
        let until = Instant::now() + Duration::from_secs(10);
        while Instant::now() < until {
            if cond() {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        cond()
    }

    // ---------- testes ----------

    #[tokio::test]
    async fn jpeg_with_gps_is_stripped() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        let store_id = Uuid::now_v7();
        let product_id = Uuid::now_v7();
        let marker = b"PTM-EXIF-MARKER";
        let input = jpeg_with_exif(gradient(1200, 900), 1, marker);
        let st: Arc<dyn StorageBackend> = s.clone();
        let r = process_and_store(st, store_id, product_id, input).await;
        assert!(r.is_ok(), "{r:?}");
        let img = r.unwrap_or_else(|_| empty());
        assert_eq!(s.len(), 3);
        for key in [&img.thumb, &img.card, &img.full] {
            // Chave relativa do cartão 06: sem domínio, sem /media/, nome gerado.
            assert_eq!(validate_key(key), Ok(()));
            assert!(
                key.starts_with(&format!("p/{store_id}/{product_id}/")),
                "{key}"
            );
            assert!(!key.contains("media") && !key.contains(':'), "{key}");
            // UUID da foto: v4 (não revela a hora do upload).
            let id = key.rsplit('/').next().and_then(|n| n.get(..36));
            let id = id.and_then(|i| Uuid::parse_str(i).ok());
            assert_eq!(id.map(|i| i.get_version_num()), Some(4), "{key}");
        }
        assert_clean(&s, &img, &[marker], "jpeg exif/gps");
        assert_eq!((img.width, img.height), (1200, 900));
        // O catalog::dto (cartão 18) aceita as 3 chaves.
        let entry = json!([{ "thumb": img.thumb, "card": img.card, "full": img.full,
            "width": img.width, "height": img.height }]);
        let urls = dto::images(&entry, Some("https://cdn.example.pt"));
        assert_eq!(urls.len(), 1);
        assert_eq!(urls[0].full, format!("https://cdn.example.pt/{}", img.full));
    }

    #[tokio::test]
    async fn metadata_markers_never_leave() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        // JPEG: APP1 EXIF + APP1 XMP + APP2 ICC.
        let (je, jx, ji) = (b"PTM-JPEG-EXIF-1", b"PTM-JPEG-XMP-02", b"PTM-JPEG-ICC-03");
        let jpeg = jpeg_insert(
            &encode(
                DynamicImage::ImageRgb8(gradient(640, 480)),
                ImageFormat::Jpeg,
            ),
            &[
                app1_exif(&exif_tiff(1, je)),
                app1_xmp(jx),
                app2_icc(&icc_profile("Some RGB", ji)),
            ],
        );
        // PNG: iCCP (zlib "stored", legível) + eXIf.
        let (pi, pe) = (b"PTM-PNG-ICC--04", b"PTM-PNG-EXIF-05");
        let iccp = [
            b"perfil\0\0".as_slice(),
            &zlib_stored(&icc_profile("Some RGB", pi)),
        ]
        .concat();
        let png = png_insert(
            &encode(
                DynamicImage::ImageRgb8(gradient(640, 480)),
                ImageFormat::Png,
            ),
            &[
                png_chunk(b"iCCP", &iccp),
                png_chunk(b"eXIf", &exif_tiff(1, pe)),
            ],
        );
        // WebP estendido: ICCP + EXIF + XMP.
        let (wi, we, wx) = (b"PTM-WEBP-ICC-06", b"PTM-WEBP-EXIF07", b"PTM-WEBP-XMP-08");
        let webp = webp_with_metadata(
            &icc_profile("Some RGB", wi),
            &exif_tiff(1, we),
            &[b"<x:xmpmeta>".as_slice(), wx, b"</x:xmpmeta>"].concat(),
        );
        for (what, input, markers) in [
            ("jpeg", jpeg, vec![&je[..], &jx[..], &ji[..]]),
            ("png", png, vec![&pi[..], &pe[..]]),
            ("webp", webp, vec![&wi[..], &we[..], &wx[..]]),
        ] {
            for m in &markers {
                assert!(
                    contains(&input, m),
                    "{what}: o marcador tem de estar na entrada"
                );
            }
            let img = ok(&s, input).await;
            assert_clean(&s, &img, &markers, what);
        }
    }

    #[tokio::test]
    async fn display_p3_becomes_srgb() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        let flat = RgbImage::from_pixel(64, 64, Rgb([200, 120, 60]));
        let p3 = jpeg_insert(
            &jpeg_q95(&flat),
            &[app2_icc(&icc_profile("Display P3", &[]))],
        );
        let other = jpeg_insert(&jpeg_q95(&flat), &[app2_icc(&icc_profile("Some RGB", &[]))]);
        let near = |got: Rgb<u8>, want: [u8; 3], what: &str| {
            for c in 0..3 {
                let d = (i16::from(got[c]) - i16::from(want[c])).abs();
                assert!(d <= 5, "{what}: {got:?} ≠ {want:?}");
            }
        };
        // P3 (200,120,60) = sRGB (213,115,42) (matriz P3→sRGB, curva sRGB).
        let img = ok(&s, p3).await;
        near(
            *decode_webp(&s.object(&img.full))
                .to_rgb8()
                .get_pixel(32, 32),
            [213, 115, 42],
            "display p3",
        );
        // Outro ICC: descartado sem conversão.
        let img = ok(&s, other).await;
        near(
            *decode_webp(&s.object(&img.full))
                .to_rgb8()
                .get_pixel(32, 32),
            [200, 120, 60],
            "outro icc",
        );
    }

    #[tokio::test]
    async fn orientation_applied() {
        let _g = GATE.acquire().await;
        // 200×100: metade esquerda vermelha, direita azul. Orientation 6 = rodar 90° no sentido
        // horário → 100×200 com o vermelho em cima.
        let src = RgbImage::from_fn(200, 100, |x, _| {
            if x < 100 {
                Rgb([255, 0, 0])
            } else {
                Rgb([0, 0, 255])
            }
        });
        let s = MemStorage::new();
        let img = ok(&s, jpeg_with_exif(src, 6, b"PTM-EXIF-MARKER")).await;
        assert_eq!((img.width, img.height), (100, 200));
        let full = decode_webp(&s.object(&img.full)).to_rgb8();
        assert_eq!(full.dimensions(), (100, 200));
        let top = full.get_pixel(50, 30);
        let bottom = full.get_pixel(50, 170);
        assert!(
            top[0] > 200 && top[2] < 60,
            "topo devia ser vermelho: {top:?}"
        );
        assert!(
            bottom[2] > 200 && bottom[0] < 60,
            "fundo devia ser azul: {bottom:?}"
        );
    }

    #[tokio::test]
    async fn no_upscale() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        // Pequena (PNG): full e card ficam no tamanho original; thumb reduz a 300.
        let small = encode(
            DynamicImage::ImageRgb8(gradient(500, 300)),
            ImageFormat::Png,
        );
        let img = ok(&s, small).await;
        assert_eq!((img.width, img.height), (500, 300));
        assert_eq!(dims(&s.object(&img.full)), (500, 300));
        assert_eq!(dims(&s.object(&img.card)), (500, 300));
        assert_eq!(dims(&s.object(&img.thumb)), (300, 180));
        // Muito pequena (WebP estático com alfa): nenhuma variante amplia.
        let tiny = RgbaImage::from_fn(120, 80, |x, _| Rgba([200, 10, 10, (x * 2) as u8]));
        let tiny = encode(DynamicImage::ImageRgba8(tiny), ImageFormat::WebP);
        let img = ok(&s, tiny).await;
        for k in [&img.full, &img.card, &img.thumb] {
            assert_eq!(dims(&s.object(k)), (120, 80));
        }
        // Grande (JPEG): 1600 / 800 / 300, proporção mantida; full ≤ ~130 KB.
        let big = encode(
            DynamicImage::ImageRgb8(gradient(2000, 1000)),
            ImageFormat::Jpeg,
        );
        let img = ok(&s, big).await;
        assert_eq!((img.width, img.height), (1600, 800));
        assert_eq!(dims(&s.object(&img.full)), (1600, 800));
        assert_eq!(dims(&s.object(&img.card)), (800, 400));
        assert_eq!(dims(&s.object(&img.thumb)), (300, 150));
        assert!(s.object(&img.full).len() <= FULL_TARGET_BYTES);
    }

    #[tokio::test]
    async fn accepts_cmyk_and_16bit() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        // CMYK (Adobe APP14), 64×48.
        let cmyk = include_bytes!("fixtures/media/cmyk.jpg").to_vec();
        let img = ok(&s, cmyk).await;
        assert_eq!((img.width, img.height), (64, 48));
        // PNG de 16 bits (≤ 20 MP): aceite e reduzido a 8 bits.
        let wide: ImageBuffer<Rgb<u16>, Vec<u16>> = ImageBuffer::from_fn(400, 300, |x, y| {
            Rgb([(x * 160) as u16, (y * 200) as u16, 40_000])
        });
        let png16 = encode(DynamicImage::ImageRgb16(wide), ImageFormat::Png);
        assert_eq!(png16[24], 16, "PNG de teste tem de ser de 16 bits");
        let img = ok(&s, png16).await;
        assert_eq!(dims(&s.object(&img.full)), (400, 300));
    }

    /// JPEG só com cabeçalho: SOI + SOF0 (w×h, 3 componentes) + EOI.
    fn jpeg_header_only(w: u16, h: u16) -> Vec<u8> {
        let mut sof = vec![8];
        sof.extend_from_slice(&h.to_be_bytes());
        sof.extend_from_slice(&w.to_be_bytes());
        sof.extend_from_slice(&[3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0]);
        [vec![0xFF, 0xD8], jpeg_segment(0xC0, &sof), vec![0xFF, 0xD9]].concat()
    }

    /// WebP simples (VP8L) só com o cabeçalho de 16384×16384.
    fn webp_vp8l_huge() -> Vec<u8> {
        let bits: u32 = 16_383 | (16_383 << 14);
        let mut d = vec![0x2F];
        d.extend_from_slice(&bits.to_le_bytes());
        riff(&webp_chunk(b"VP8L", &d))
    }

    #[tokio::test]
    async fn rejects() {
        let _g = GATE.acquire().await;
        let valid_jpeg = encode(
            DynamicImage::ImageRgb8(gradient(400, 300)),
            ImageFormat::Jpeg,
        );
        let valid_png = encode(
            DynamicImage::ImageRgb8(gradient(400, 300)),
            ImageFormat::Png,
        );
        let valid_webp = encode(DynamicImage::ImageRgb8(gradient(64, 48)), ImageFormat::WebP);
        let mut huge = valid_jpeg.clone();
        huge.resize(11 * 1024 * 1024, 0);
        let svg = br#"<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>"#;
        // GIF animado (cabeçalho GIF89a + extensão NETSCAPE2.0 de repetição).
        let mut gif = b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff".to_vec();
        gif.extend_from_slice(b"\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00\x3b");
        // "foto.jpg" que é HTML: o nome nunca chega aqui; decide o conteúdo.
        let html = b"<!DOCTYPE html><html><body><img src=x onerror=alert(1)></body></html>";
        // Cabeçalho que mente: IHDR diz 4000×3000, os dados são de 400×300.
        let mut liar = valid_png.clone();
        liar[16..20].copy_from_slice(&4000u32.to_be_bytes());
        liar[20..24].copy_from_slice(&3000u32.to_be_bytes());
        let crc = crc32(&liar[12..29]);
        liar[29..33].copy_from_slice(&crc.to_be_bytes());
        let cases: Vec<(&str, Vec<u8>, MediaError)> = vec![
            ("svg", svg.to_vec(), MediaError::Unsupported),
            ("gif animado", gif, MediaError::Unsupported),
            (
                "png 20000x20000 só cabeçalho",
                png_header_only(20_000, 20_000, 8),
                MediaError::Dimensions,
            ),
            (
                "png 7000x7000 (49 MP) só cabeçalho",
                png_header_only(7_000, 7_000, 8),
                MediaError::Dimensions,
            ),
            (
                "png 16 bits 5000x4001 (> 20 MP) só cabeçalho",
                png_header_only(5_000, 4_001, 16),
                MediaError::Dimensions,
            ),
            (
                "jpeg 16000x16000 só cabeçalho",
                jpeg_header_only(16_000, 16_000),
                MediaError::Dimensions,
            ),
            (
                "webp VP8X 16000x16000",
                riff(&vp8x(0, 16_000, 16_000)),
                MediaError::Dimensions,
            ),
            (
                "webp VP8L 16384x16384",
                webp_vp8l_huge(),
                MediaError::Dimensions,
            ),
            ("png cabeçalho que mente", liar, MediaError::Invalid),
            (
                "jpeg truncado",
                valid_jpeg[..valid_jpeg.len() / 3].to_vec(),
                MediaError::Invalid,
            ),
            (
                "png truncado",
                valid_png[..valid_png.len() / 2].to_vec(),
                MediaError::Invalid,
            ),
            (
                "webp truncado",
                valid_webp[..valid_webp.len() / 2].to_vec(),
                MediaError::Invalid,
            ),
            ("11 MB", huge, MediaError::TooLarge),
            (
                "html com extensão .jpg",
                html.to_vec(),
                MediaError::Unsupported,
            ),
            ("webp animado", animated_webp(), MediaError::Unsupported),
            ("apng", apng(), MediaError::Unsupported),
            (
                "poliglota png+jpeg",
                [valid_png.as_slice(), &valid_jpeg].concat(),
                MediaError::Unsupported,
            ),
            (
                "poliglota webp+html",
                [valid_webp.as_slice(), html].concat(),
                MediaError::Unsupported,
            ),
            ("vazio", Vec::new(), MediaError::Unsupported),
        ];
        let fixed: Vec<String> = [
            MediaError::TooLarge,
            MediaError::Unsupported,
            MediaError::Dimensions,
            MediaError::Invalid,
        ]
        .iter()
        .map(ToString::to_string)
        .collect();
        for (name, bytes, want) in cases {
            let s = MemStorage::new();
            let got = run(&s, bytes).await;
            assert_eq!(got, Err(want), "{name}");
            assert_eq!(s.len(), 0, "{name}: nada gravado");
            if let Err(e) = got {
                // Mensagem fixa: nunca bytes do ficheiro nem nomes.
                assert!(fixed.contains(&e.to_string()), "{name}: {e}");
            }
        }
    }

    #[tokio::test]
    async fn jpeg_tail_is_never_decoded() {
        let _g = GATE.acquire().await;
        let s = MemStorage::new();
        // JPEG 400×300 vermelho + PNG 640×480 azul colado depois do EOI (poliglota / Motion
        // Photo), com um marcador num chunk tEXt do PNG.
        let jpeg = jpeg_q95(&RgbImage::from_pixel(400, 300, Rgb([220, 20, 20])));
        let marker = b"PTM-PNG-TAIL-09";
        let png = png_insert(
            &encode(
                DynamicImage::ImageRgb8(RgbImage::from_pixel(640, 480, Rgb([20, 20, 220]))),
                ImageFormat::Png,
            ),
            &[png_chunk(b"tEXt", &[b"c\0".as_slice(), marker].concat())],
        );
        let input = [jpeg.as_slice(), &png].concat();
        assert!(contains(&input, marker));
        let img = ok(&s, input).await;
        // Só a JPEG foi descodificada: dimensões e cor dela; nada do PNG na saída.
        assert_eq!((img.width, img.height), (400, 300));
        let px = *decode_webp(&s.object(&img.full))
            .to_rgb8()
            .get_pixel(200, 150);
        assert!(
            px[0] > 180 && px[2] < 70,
            "devia ser o vermelho da JPEG: {px:?}"
        );
        assert_clean(&s, &img, &[marker, b"IHDR", b"tEXt"], "jpeg + png colado");
    }

    #[tokio::test]
    async fn partial_put_rolls_back() {
        let _g = GATE.acquire().await;
        let input = encode(
            DynamicImage::ImageRgb8(gradient(900, 600)),
            ImageFormat::Jpeg,
        );
        for n in 1..=3 {
            let s = MemStorage::failing_on(n);
            let got = run(&s, input.clone()).await;
            assert_eq!(got, Err(MediaError::Storage), "falha no put {n}");
            assert_eq!(s.len(), 0, "falha no put {n}: ficam 0 objetos");
        }
    }

    #[tokio::test]
    async fn cancelled_caller_still_all_or_nothing() {
        let _g = GATE.acquire().await;
        let input = encode(
            DynamicImage::ImageRgb8(gradient(900, 600)),
            ImageFormat::Jpeg,
        );
        for (fail_on, want_left) in [(Some(3), 0), (None, 3)] {
            let s = Arc::new(MemStorage {
                fail_on_put: fail_on,
                put_delay: Some(Duration::from_millis(150)),
                ..MemStorage::default()
            });
            let st: Arc<dyn StorageBackend> = s.clone();
            let fut = process_and_store(st, Uuid::now_v7(), Uuid::now_v7(), input.clone());
            // O chamador desiste (future largado) assim que começa o 1.º put.
            let finished = tokio::select! {
                r = fut => Some(r),
                () = s.put_started.notified() => None,
            };
            assert!(
                finished.is_none(),
                "o future devia ter sido cancelado a meio"
            );
            let done = eventually(|| {
                let puts = s.puts.load(Ordering::SeqCst);
                let dels = s.deletes.load(Ordering::SeqCst);
                puts == 3 && (want_left == 3 || dels == 3)
            })
            .await;
            assert!(done, "a tarefa de gravação não terminou");
            assert_eq!(s.len(), want_left, "falha no put {fail_on:?}");
        }
    }

    #[tokio::test]
    async fn busy_when_slots_taken() {
        let _g = GATE.acquire_many(MAX_PARALLEL).await;
        let held = hold_all_slots_for_tests().await;
        assert!(held.is_some());
        let s = MemStorage::new();
        let input = encode(
            DynamicImage::ImageRgb8(gradient(300, 200)),
            ImageFormat::Jpeg,
        );
        let started = Instant::now();
        let (a, b, c) = tokio::join!(
            run(&s, input.clone()),
            run(&s, input.clone()),
            run(&s, input.clone())
        );
        let waited = started.elapsed();
        for r in [a, b, c] {
            assert_eq!(r, Err(MediaError::Busy));
        }
        assert!(waited >= BUSY_WAIT && waited < BUSY_WAIT * 2, "{waited:?}");
        assert_eq!(s.len(), 0);
        drop(held);
        // Vagas livres: volta a funcionar.
        ok(&s, input).await;
        assert_eq!(s.len(), 3);
    }

    /// Medição (não corre por defeito): `PTM_MEDIA_BENCH_FILE=<ficheiro> cargo test --release
    /// -p ptmarket-api --test media -- --ignored --nocapture bench`. Para o pico de memória, correr
    /// o binário de teste com `/usr/bin/time -l` (macOS) ou `-v` (Linux).
    #[tokio::test]
    #[ignore = "medição manual"]
    async fn bench_one_file() {
        let Ok(path) = std::env::var("PTM_MEDIA_BENCH_FILE") else {
            return;
        };
        let bytes = std::fs::read(path).unwrap_or_default();
        let len = bytes.len();
        let s = MemStorage::new();
        let t = Instant::now();
        let r = run(&s, bytes).await;
        let elapsed = t.elapsed();
        let sizes: Vec<usize> = s.all().iter().map(Vec::len).collect();
        println!("bench: entrada {len} B → {r:?} em {elapsed:?}; variantes {sizes:?} B");
    }
}
