//! Cursores opacos das listas públicas do catálogo (base64url sem padding).
//!
//! - Produtos: os 16 bytes do id do último produto da página (22 caracteres).
//! - Lojas: os 16 bytes do id + o nome (UTF-8) da última loja da página (a ordem é `(name, id)`).
//!
//! Não são segredos nem autorizam nada: só dizem onde a página seguinte começa; a visibilidade é
//! sempre decidida pela BD no canal do pedido. Comprimento acima do máximo → `TooLong` (400, antes
//! de descodificar); base64 ou conteúdo inválido → `Invalid` (422).

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use uuid::Uuid;

use crate::tenancy::portal::MAX_CURSOR_NAME_CHARS;

/// Máximo de caracteres do cursor de produtos.
pub const MAX_PRODUCT_CURSOR_CHARS: usize = 128;

/// Máximo de caracteres do cursor de lojas: base64url de 16 bytes + o nome mais longo possível
/// (255 caracteres × 4 bytes UTF-8) = 1036 bytes → 1382 caracteres.
pub const MAX_STORE_CURSOR_CHARS: usize = (16 + MAX_CURSOR_NAME_CHARS * 4) * 4 / 3 + 1;

/// Cursor recusado.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorError {
    /// Mais caracteres do que o máximo (400).
    TooLong,
    /// Não é um cursor deste tipo (422).
    Invalid,
}

fn decode(s: &str, max: usize) -> Result<Vec<u8>, CursorError> {
    if s.chars().count() > max {
        return Err(CursorError::TooLong);
    }
    URL_SAFE_NO_PAD
        .decode(s.as_bytes())
        .map_err(|_| CursorError::Invalid)
}

/// Cursor de produtos para o id `id`.
pub fn encode_product(id: Uuid) -> String {
    URL_SAFE_NO_PAD.encode(id.as_bytes())
}

/// Id do cursor de produtos.
pub fn decode_product(s: &str) -> Result<Uuid, CursorError> {
    let bytes = decode(s, MAX_PRODUCT_CURSOR_CHARS)?;
    Uuid::from_slice(&bytes).map_err(|_| CursorError::Invalid)
}

/// Cursor de lojas para `(name, id)`.
pub fn encode_store(name: &str, id: Uuid) -> String {
    let mut bytes = Vec::with_capacity(16 + name.len());
    bytes.extend_from_slice(id.as_bytes());
    bytes.extend_from_slice(name.as_bytes());
    URL_SAFE_NO_PAD.encode(bytes)
}

/// `(name, id)` do cursor de lojas. Nome que não é UTF-8, com caracteres de controlo ou com mais
/// de 255 caracteres → `Invalid`.
pub fn decode_store(s: &str) -> Result<(String, Uuid), CursorError> {
    let bytes = decode(s, MAX_STORE_CURSOR_CHARS)?;
    let (id, name) = bytes.split_at_checked(16).ok_or(CursorError::Invalid)?;
    let id = Uuid::from_slice(id).map_err(|_| CursorError::Invalid)?;
    let name = String::from_utf8(name.to_vec()).map_err(|_| CursorError::Invalid)?;
    if name.chars().count() > MAX_CURSOR_NAME_CHARS || name.contains('\0') {
        return Err(CursorError::Invalid);
    }
    Ok((name, id))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn product_cursor_round_trips_and_rejects_junk() {
        let id = Uuid::now_v7();
        let c = encode_product(id);
        assert_eq!(c.len(), 22);
        assert_eq!(decode_product(&c), Ok(id));
        assert_eq!(decode_product("lixo"), Err(CursorError::Invalid));
        assert_eq!(decode_product("!!!!"), Err(CursorError::Invalid));
        assert_eq!(decode_product(""), Err(CursorError::Invalid));
        assert_eq!(
            decode_product(&"A".repeat(MAX_PRODUCT_CURSOR_CHARS + 1)),
            Err(CursorError::TooLong)
        );
        // Cursor de lojas não serve de cursor de produtos.
        assert_eq!(
            decode_product(&encode_store("Loja", id)),
            Err(CursorError::Invalid)
        );
    }

    #[test]
    fn store_cursor_round_trips_with_the_longest_name() {
        let id = Uuid::now_v7();
        for name in [
            "",
            "Padaria d'Ávó \"%\"",
            &"ã".repeat(255),
            &"𝔸".repeat(255),
        ] {
            let c = encode_store(name, id);
            assert!(c.len() <= MAX_STORE_CURSOR_CHARS, "{}", c.len());
            assert_eq!(decode_store(&c), Ok((name.to_owned(), id)));
        }
        assert_eq!(
            decode_store(&encode_store(&"a".repeat(256), id)),
            Err(CursorError::Invalid)
        );
        assert_eq!(decode_store("lixo"), Err(CursorError::Invalid));
        assert_eq!(
            decode_store(&"A".repeat(MAX_STORE_CURSOR_CHARS + 1)),
            Err(CursorError::TooLong)
        );
        let mut bad = id.as_bytes().to_vec();
        bad.push(0xff);
        assert_eq!(
            decode_store(&URL_SAFE_NO_PAD.encode(bad)),
            Err(CursorError::Invalid)
        );
    }
}
