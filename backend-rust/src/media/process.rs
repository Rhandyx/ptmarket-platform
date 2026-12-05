//! Processamento síncrono (CPU) de uma fotografia: corre só dentro de `spawn_blocking`.
//!
//! Bytes em memória (nunca disco) → formato pelos magic bytes → estrutura do contentor (fim
//! presente, nada depois dele, dimensões do cabeçalho) → descodificação com limites → orientação
//! EXIF → só píxeis (EXIF, GPS, ICC e XMP ficam para trás) → 3 variantes WebP com perdas.
//!
//! Descodificação: `image` (Rust puro). Codificação: libwebp (C) pela crate `webp`. O libwebp só
//! recebe RGB(A) produzido aqui, nunca bytes do utilizador; o descodificador dele não é usado.
//!
//! Cor: o `image` 0.25.10 não interpreta perfis ICC (só CICP). Um perfil "Display P3" (reconhecido
//! pela descrição) é convertido para sRGB; qualquer outro ICC é descartado sem conversão (dívida:
//! AdobeRGB e afins ficam ligeiramente dessaturados). Nada é escrito no WebP além dos píxeis: o
//! encoder do libwebp não grava ICC/EXIF/XMP.

use std::{
    io::Cursor,
    time::{Duration, Instant},
};

use image::{
    ColorType, ConvertColorOptions, DynamicImage, ImageDecoder, ImageError, Limits,
    codecs::{jpeg::JpegDecoder, png::PngDecoder, webp::WebPDecoder},
    imageops::FilterType,
    metadata::{Cicp, Orientation},
};
use webp::{Encoder, PixelLayout, WebPConfig};

use super::{MediaError, keys::Variant};

/// Tamanho máximo do ficheiro de entrada: 10 MiB.
pub const MAX_INPUT_BYTES: usize = 10 * 1024 * 1024;
/// Largura e altura máximas (px).
pub const MAX_SIDE: u32 = 8000;
/// Píxeis máximos (40 MP).
pub const MAX_PIXELS: u64 = 40_000_000;
/// Píxeis máximos com 16 bits por canal (20 MP).
pub const MAX_PIXELS_16BIT: u64 = 20_000_000;
/// Memória máxima da imagem descodificada (bytes): 128 MiB.
pub const MAX_ALLOC: u64 = 128 * 1024 * 1024;
/// Alvo da variante `full` (~130 KB).
pub const FULL_TARGET_BYTES: usize = 130 * 1024;
/// Orçamento de codificação acumulada da `full`: passado isto, fica a última tentativa.
pub const FULL_ENCODE_BUDGET: Duration = Duration::from_millis(1500);
/// Qualidades tentadas na `full`, por ordem; se nenhuma chegar ao alvo, fica a última.
const FULL_QUALITIES: [f32; 4] = [80.0, 70.0, 60.0, 50.0];
/// Qualidade de `thumb` e `card`.
const QUALITY: f32 = 80.0;

/// Formatos aceites (pelo conteúdo).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Format {
    Jpeg,
    Png,
    WebP,
}

/// As 3 variantes codificadas; `width`/`height` são os da `full`.
pub(crate) struct Encoded {
    pub thumb: Vec<u8>,
    pub card: Vec<u8>,
    pub full: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

/// Processa a fotografia inteira. Erros fixos: nunca levam bytes do ficheiro nem nomes.
pub(crate) fn process(bytes: &[u8]) -> Result<Encoded, MediaError> {
    if bytes.len() > MAX_INPUT_BYTES {
        return Err(MediaError::TooLarge);
    }
    let (format, image_bytes) = sniff(bytes)?;
    let (img, p3) = decode(image_bytes, format)?;
    // 1.º passo (o maior): média por área, escrita direta no destino (sem buffer intermédio em
    // f32); o original sai de memória aqui.
    let mut full = to_8bit(first_resize(img, Variant::Full.max_width()));
    if p3 {
        // Depois da 1.ª redução: converter o original inteiro duplicaria o pico de memória.
        p3_to_srgb(&mut full);
    }
    let card = resize_ref(&full, Variant::Card.max_width());
    let thumb = resize_ref(&card, Variant::Thumb.max_width());
    Ok(Encoded {
        thumb: encode(&thumb, QUALITY)?,
        card: encode(&card, QUALITY)?,
        width: full.width(),
        height: full.height(),
        full: encode_full(&full)?,
    })
}

// ---------------------------------------------------------------- contentor (antes de descodificar)

/// Formato pelos magic bytes (nunca pela extensão nem pelo `Content-Type`) e estrutura do
/// contentor: dimensões do cabeçalho e fim presente (truncado → `Invalid`). Devolve só os bytes da
/// imagem a descodificar.
///
/// - JPEG: o que vem depois do EOI da imagem principal (ex.: o MP4 das Motion Photos, ou um
///   poliglota) é cortado e nunca lido; recodificamos sempre só a imagem principal.
/// - PNG e WebP: estritos; depois do fim só enchimento (poliglota → `Unsupported`). Recusa WebP
///   animado e APNG.
fn sniff(b: &[u8]) -> Result<(Format, &[u8]), MediaError> {
    if b.starts_with(&[0xFF, 0xD8, 0xFF]) {
        let (w, h, end) = jpeg_scan(b)?;
        check_dims(w, h)?;
        Ok((Format::Jpeg, &b[..end]))
    } else if b.starts_with(PNG_SIG) {
        png_scan(b)?;
        Ok((Format::Png, b))
    } else if b.get(0..4) == Some(b"RIFF".as_slice()) && b.get(8..12) == Some(b"WEBP".as_slice()) {
        webp_scan(b)?;
        Ok((Format::WebP, b))
    } else {
        Err(MediaError::Unsupported)
    }
}

/// PNG/WebP: depois do fim só se aceita enchimento (0x00 ou 0xFF); outro conteúdo = poliglota.
fn trailing_ok(rest: &[u8]) -> Result<(), MediaError> {
    if rest.iter().all(|&x| x == 0x00 || x == 0xFF) {
        Ok(())
    } else {
        Err(MediaError::Unsupported)
    }
}

/// Percorre os segmentos do JPEG desde o SOI até ao EOI da imagem principal e devolve as dimensões
/// do 1.º SOF e o fim da imagem (logo a seguir ao EOI; o resto é ignorado). Os segmentos com comprimento são saltados (o SOF/EOI de uma miniatura no EXIF não
/// contam); nos dados de entropia, `FF 00`, `FF D0..D7` e `FF FF` não são marcadores. O
/// descodificador é tolerante (preenche o que falta), por isso sem EOI → `Invalid`.
fn jpeg_scan(b: &[u8]) -> Result<(u32, u32, usize), MediaError> {
    let n = b.len();
    let mut i = 2;
    let mut dims = None;
    loop {
        if i >= n || b[i] != 0xFF {
            return Err(MediaError::Invalid);
        }
        while i < n && b[i] == 0xFF {
            i += 1;
        }
        let m = *b.get(i).ok_or(MediaError::Invalid)?;
        i += 1;
        match m {
            0xD9 => return dims.map(|(w, h)| (w, h, i)).ok_or(MediaError::Invalid),
            0x01 | 0xD0..=0xD7 => continue,
            0x00 | 0xD8 => return Err(MediaError::Invalid),
            _ => {}
        }
        let len = usize::from(be_u16(b, i)?);
        if len < 2 || i + len > n {
            return Err(MediaError::Invalid);
        }
        // SOF0..SOF15 (exceto DHT C4, JPG C8 e DAC CC): P(1) Y(2) X(2).
        if matches!(m, 0xC0..=0xCF) && !matches!(m, 0xC4 | 0xC8 | 0xCC) && dims.is_none() {
            let h = u32::from(be_u16(b, i + 3)?);
            let w = u32::from(be_u16(b, i + 5)?);
            dims = Some((w, h));
        }
        i += len;
        if m == 0xDA {
            loop {
                match (b.get(i), b.get(i + 1)) {
                    (Some(0xFF), Some(0x00 | 0xD0..=0xD7)) => i += 2,
                    (Some(0xFF), Some(0xFF)) => i += 1,
                    (Some(0xFF), Some(_)) => break,
                    (Some(_), _) => i += 1,
                    (None, _) => return Err(MediaError::Invalid),
                }
            }
        }
    }
}

const PNG_SIG: &[u8] = b"\x89PNG\r\n\x1a\n";

/// Percorre os chunks do PNG: IHDR primeiro (dimensões e profundidade, verificadas já), sem `acTL`
/// (APNG), IEND presente e nada depois.
fn png_scan(b: &[u8]) -> Result<(), MediaError> {
    let n = b.len();
    let mut i = PNG_SIG.len();
    let mut first = true;
    loop {
        let len = usize::try_from(be_u32(b, i)?).map_err(|_| MediaError::Invalid)?;
        let kind = b.get(i + 4..i + 8).ok_or(MediaError::Invalid)?;
        let end = i
            .checked_add(12)
            .and_then(|x| x.checked_add(len))
            .ok_or(MediaError::Invalid)?;
        if end > n {
            return Err(MediaError::Invalid);
        }
        if first {
            if kind != b"IHDR" || len != 13 {
                return Err(MediaError::Invalid);
            }
            let (w, h) = (be_u32(b, i + 8)?, be_u32(b, i + 12)?);
            check_dims(w, h)?;
            if b[i + 16] == 16 && u64::from(w) * u64::from(h) > MAX_PIXELS_16BIT {
                return Err(MediaError::Dimensions);
            }
            first = false;
        }
        match kind {
            b"acTL" => return Err(MediaError::Unsupported),
            b"IEND" => return trailing_ok(&b[end..]),
            _ => {}
        }
        i = end;
    }
}

/// RIFF completo (tamanho declarado = ficheiro, salvo enchimento), sem animação e, no formato
/// estendido (VP8X), com as dimensões da tela verificadas já.
fn webp_scan(b: &[u8]) -> Result<(), MediaError> {
    let riff = usize::try_from(le_u32(b, 4)?).map_err(|_| MediaError::Invalid)?;
    let end = riff.checked_add(8).ok_or(MediaError::Invalid)?;
    if end > b.len() {
        return Err(MediaError::Invalid);
    }
    trailing_ok(&b[end..])?;
    if b.get(12..16) == Some(b"VP8X".as_slice()) {
        let flags = *b.get(20).ok_or(MediaError::Invalid)?;
        if flags & 0x02 != 0 {
            return Err(MediaError::Unsupported);
        }
        let le24 = |at: usize| -> Result<u32, MediaError> {
            let s = b.get(at..at + 3).ok_or(MediaError::Invalid)?;
            Ok(u32::from(s[0]) | u32::from(s[1]) << 8 | u32::from(s[2]) << 16)
        };
        check_dims(le24(24)? + 1, le24(27)? + 1)?;
    }
    Ok(())
}

fn be_u16(b: &[u8], at: usize) -> Result<u16, MediaError> {
    let s = b.get(at..at + 2).ok_or(MediaError::Invalid)?;
    Ok(u16::from_be_bytes([s[0], s[1]]))
}

fn be_u32(b: &[u8], at: usize) -> Result<u32, MediaError> {
    let s = b.get(at..at + 4).ok_or(MediaError::Invalid)?;
    Ok(u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
}

fn le_u32(b: &[u8], at: usize) -> Result<u32, MediaError> {
    let s = b.get(at..at + 4).ok_or(MediaError::Invalid)?;
    Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

/// Largura e altura ≤ 8000 e ≤ 40 MP (bomba de descompressão).
fn check_dims(w: u32, h: u32) -> Result<(), MediaError> {
    if w == 0 || h == 0 {
        return Err(MediaError::Invalid);
    }
    if w > MAX_SIDE || h > MAX_SIDE || u64::from(w) * u64::from(h) > MAX_PIXELS {
        return Err(MediaError::Dimensions);
    }
    Ok(())
}

// ---------------------------------------------------------------- descodificação

fn limits() -> Limits {
    let mut l = Limits::default();
    l.max_image_width = Some(MAX_SIDE);
    l.max_image_height = Some(MAX_SIDE);
    l.max_alloc = Some(MAX_ALLOC);
    l
}

/// Erro do `image` → erro fixo (a mensagem do `image` nunca sai).
fn decode_err(e: ImageError) -> MediaError {
    match e {
        ImageError::Limits(_) => MediaError::Dimensions,
        ImageError::Unsupported(_) => MediaError::Unsupported,
        _ => MediaError::Invalid,
    }
}

/// Píxeis descodificados e se o perfil ICC de entrada era Display P3.
fn decode(bytes: &[u8], format: Format) -> Result<(DynamicImage, bool), MediaError> {
    let cur = Cursor::new(bytes);
    match format {
        Format::Jpeg => finish(JpegDecoder::new(cur).map_err(decode_err)?),
        Format::Png => {
            let d = PngDecoder::with_limits(cur, limits()).map_err(decode_err)?;
            if d.is_apng().map_err(decode_err)? {
                return Err(MediaError::Unsupported);
            }
            finish(d)
        }
        Format::WebP => {
            let d = WebPDecoder::new(cur).map_err(decode_err)?;
            if d.has_animation() {
                return Err(MediaError::Unsupported);
            }
            finish(d)
        }
    }
}

/// Mais de 8 bits por canal (16 bits ou vírgula flutuante).
fn is_wide(c: ColorType) -> bool {
    c.bytes_per_pixel() > c.channel_count()
}

/// Cabeçalho já lido pelo descodificador: verifica dimensões e memória, descodifica e aplica a
/// orientação EXIF. O resultado só tem píxeis; do ICC só fica a decisão "é Display P3".
fn finish(mut d: impl ImageDecoder) -> Result<(DynamicImage, bool), MediaError> {
    let (w, h) = d.dimensions();
    check_dims(w, h)?;
    if is_wide(d.color_type()) && u64::from(w) * u64::from(h) > MAX_PIXELS_16BIT {
        return Err(MediaError::Dimensions);
    }
    if d.total_bytes() > MAX_ALLOC {
        return Err(MediaError::Dimensions);
    }
    d.set_limits(limits()).map_err(decode_err)?;
    // EXIF/ICC ilegíveis não recusam a foto: fica sem rotação / sem conversão.
    let orientation = d.orientation().unwrap_or(Orientation::NoTransforms);
    let p3 = d
        .icc_profile()
        .ok()
        .flatten()
        .is_some_and(|icc| is_display_p3(&icc));
    let mut img = DynamicImage::from_decoder(d).map_err(decode_err)?;
    img.apply_orientation(orientation);
    Ok((img, p3))
}

/// O perfil ICC é o "Display P3" (descrição exata da tag `desc`, tipos `desc` v2 ou `mluc` v4)?
/// Leitura defensiva: qualquer coisa fora dos limites → não.
fn is_display_p3(icc: &[u8]) -> bool {
    icc_description(icc).is_some_and(|d| d.trim_end_matches('\0').trim() == "Display P3")
}

fn icc_description(icc: &[u8]) -> Option<String> {
    let rd = |at: usize| be_u32(icc, at).ok().and_then(|v| usize::try_from(v).ok());
    let count = rd(128)?;
    if count > 256 {
        return None;
    }
    let (off, size) = (0..count).find_map(|k| {
        let e = 132 + k * 12;
        (icc.get(e..e + 4)? == b"desc").then(|| Some((rd(e + 4)?, rd(e + 8)?)))?
    })?;
    let tag = icc.get(off..off.checked_add(size)?)?;
    match tag.get(0..4)? {
        b"desc" => {
            let n = usize::try_from(be_u32(tag, 8).ok()?).ok()?;
            let s = tag.get(12..12usize.checked_add(n)?)?;
            Some(String::from_utf8_lossy(s).into_owned())
        }
        b"mluc" => {
            // 1.º registo: língua(2) país(2) comprimento(4) deslocamento(4), UTF-16BE.
            if be_u32(tag, 8).ok()? == 0 {
                return None;
            }
            let len = usize::try_from(be_u32(tag, 20).ok()?).ok()?;
            let at = usize::try_from(be_u32(tag, 24).ok()?).ok()?;
            let s = tag.get(at..at.checked_add(len)?)?;
            let units: Vec<u16> = s
                .as_chunks::<2>()
                .0
                .iter()
                .map(|c| u16::from_be_bytes(*c))
                .collect();
            Some(String::from_utf16_lossy(&units))
        }
        _ => None,
    }
}

/// Display P3 → sRGB (primárias e curva pelo CICP do `image`, via moxcms). Se a conversão falhar,
/// os píxeis ficam como estão (como qualquer outro ICC).
fn p3_to_srgb(img: &mut DynamicImage) {
    let converted = img
        .set_color_space(Cicp::DISPLAY_P3)
        .and_then(|()| img.apply_color_space(Cicp::SRGB, ConvertColorOptions::default()));
    if converted.is_err() {
        tracing::debug!("media: conversão Display P3 → sRGB falhou; píxeis sem conversão");
        img.set_rgb_primaries(Cicp::SRGB.primaries);
        img.set_transfer_function(Cicp::SRGB.transfer);
    }
}

// ---------------------------------------------------------------- variantes

/// Tamanho alvo: largura ≤ `max_w`, sem ampliar, proporção mantida.
fn target(w: u32, h: u32, max_w: u32) -> Option<(u32, u32)> {
    if w <= max_w {
        return None;
    }
    let nh = (u64::from(h) * u64::from(max_w) + u64::from(w) / 2) / u64::from(w);
    Some((max_w, u32::try_from(nh.max(1)).unwrap_or(1)))
}

/// 1.ª redução (a maior): média por área (`thumbnail_exact`), sem buffer intermédio.
fn first_resize(img: DynamicImage, max_w: u32) -> DynamicImage {
    match target(img.width(), img.height(), max_w) {
        Some((w, h)) => img.thumbnail_exact(w, h),
        None => img,
    }
}

/// 8 bits: RGB, ou RGBA se houver canal alfa.
fn to_8bit(img: DynamicImage) -> DynamicImage {
    if img.color().has_alpha() {
        DynamicImage::ImageRgba8(img.into_rgba8())
    } else {
        DynamicImage::ImageRgb8(img.into_rgb8())
    }
}

/// Reduções seguintes (já pequenas): CatmullRom.
fn resize_ref(img: &DynamicImage, max_w: u32) -> DynamicImage {
    match target(img.width(), img.height(), max_w) {
        Some((w, h)) => img.resize_exact(w, h, FilterType::CatmullRom),
        None => img.clone(),
    }
}

/// WebP com perdas pela API avançada do libwebp (`encode_advanced` devolve `Result`; o `encode`
/// faz `unwrap`). Entrada: só os píxeis RGB(A) 8 bits produzidos aqui.
fn encode(img: &DynamicImage, quality: f32) -> Result<Vec<u8>, MediaError> {
    let (data, layout) = match img {
        DynamicImage::ImageRgb8(b) => (b.as_raw().as_slice(), PixelLayout::Rgb),
        DynamicImage::ImageRgba8(b) => (b.as_raw().as_slice(), PixelLayout::Rgba),
        _ => return Err(MediaError::Internal),
    };
    let mut config = WebPConfig::new().map_err(|()| MediaError::Internal)?;
    config.lossless = 0;
    config.quality = quality;
    config.method = 4;
    let out = Encoder::new(data, layout, img.width(), img.height())
        .encode_advanced(&config)
        .map_err(|_| MediaError::Internal)?;
    Ok(out.to_vec())
}

/// `full`: baixa a qualidade de 80 até 50 até ficar ≤ ~130 KB; se não chegar, fica a 50. Passado o
/// orçamento de codificação acumulada, fica a última tentativa.
fn encode_full(img: &DynamicImage) -> Result<Vec<u8>, MediaError> {
    let started = Instant::now();
    let mut last = Vec::new();
    for q in FULL_QUALITIES {
        last = encode(img, q)?;
        if last.len() <= FULL_TARGET_BYTES || started.elapsed() > FULL_ENCODE_BUDGET {
            break;
        }
    }
    Ok(last)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_target_never_upscales() {
        assert_eq!(target(300, 200, 300), None);
        assert_eq!(target(200, 100, 300), None);
        assert_eq!(target(2000, 1000, 1600), Some((1600, 800)));
        assert_eq!(target(8000, 1, 300), Some((300, 1)));
    }

    #[test]
    fn media_dims_limits() {
        assert!(check_dims(8000, 5000).is_ok());
        assert_eq!(check_dims(8001, 10), Err(MediaError::Dimensions));
        assert_eq!(check_dims(7000, 7000), Err(MediaError::Dimensions));
        assert_eq!(check_dims(0, 10), Err(MediaError::Invalid));
    }

    #[test]
    fn media_jpeg_needs_main_eoi() {
        // SOI, APP1 com uma "miniatura" (FF D9 lá dentro), SOF0 10×20, SOS, entropia, EOI.
        let head: &[u8] = &[0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x06, 0xFF, 0xD9, 0x00, 0x00];
        let sof: &[u8] = &[0xFF, 0xC0, 0x00, 0x08, 0x08, 0x00, 0x14, 0x00, 0x0A, 0x03];
        let sos: &[u8] = &[
            0xFF, 0xDA, 0x00, 0x03, 0x01, 0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56,
        ];
        let full = [head, sof, sos, &[0xFF, 0xD9]].concat();
        assert_eq!(jpeg_scan(&full), Ok((10, 20, full.len())));
        // Depois do EOI: ignorado (o fim devolvido corta-o), seja enchimento, MP4 ou outro formato.
        for tail in [&[0u8, 0, 0xFF][..], b"PK\x03\x04", b"\x89PNG\r\n\x1a\n"] {
            let with_tail = [full.as_slice(), tail].concat();
            assert_eq!(jpeg_scan(&with_tail), Ok((10, 20, full.len())));
        }
        // Sem o EOI principal (o da miniatura não conta) → incompleto.
        assert_eq!(
            jpeg_scan(&[head, sof, sos].concat()),
            Err(MediaError::Invalid)
        );
        assert_eq!(jpeg_scan(head), Err(MediaError::Invalid));
        // Sem SOF → inválido.
        assert_eq!(
            jpeg_scan(&[head, sos, &[0xFF, 0xD9]].concat()),
            Err(MediaError::Invalid)
        );
        assert_eq!(
            jpeg_scan(&[0xFF, 0xD8, 0xFF, 0xE0, 0x00]),
            Err(MediaError::Invalid)
        );
    }

    #[test]
    fn media_icc_description() {
        assert!(!is_display_p3(&[]));
        assert!(!is_display_p3(&[0u8; 200]));
        // Tag count enorme / deslocamentos fora → não.
        let mut bad = vec![0u8; 140];
        bad[128..132].copy_from_slice(&u32::MAX.to_be_bytes());
        assert!(!is_display_p3(&bad));
    }
}
