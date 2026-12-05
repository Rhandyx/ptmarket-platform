//! Chaves relativas das variantes no storage (formato do cartão 06):
//! `p/<store_id>/<product_id>/<uuid>-<thumb|card|full>.webp` (uuid da foto: v4 aleatório).
//!
//! O nome é gerado, único e imutável (a CDN guarda-o 1 ano); o nome original do ficheiro nunca é
//! usado.

use uuid::Uuid;

/// Variante gravada de cada fotografia.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Variant {
    Thumb,
    Card,
    Full,
}

impl Variant {
    /// Largura máxima em px (sem ampliar; proporção mantida).
    pub(crate) const fn max_width(self) -> u32 {
        match self {
            Self::Thumb => 300,
            Self::Card => 800,
            Self::Full => 1600,
        }
    }

    const fn as_str(self) -> &'static str {
        match self {
            Self::Thumb => "thumb",
            Self::Card => "card",
            Self::Full => "full",
        }
    }
}

/// Identificador da fotografia (o mesmo para as 3 variantes): UUID v4 aleatório, para o nome
/// público não revelar a hora do upload (um v7 revelaria).
pub(crate) fn new_photo_id() -> Uuid {
    uuid::Builder::from_random_bytes(rand::random()).into_uuid()
}

/// Chave de uma variante.
pub(crate) fn variant_key(store_id: Uuid, product_id: Uuid, photo_id: Uuid, v: Variant) -> String {
    format!("p/{store_id}/{product_id}/{photo_id}-{}.webp", v.as_str())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage::validate_key;

    #[test]
    fn media_keys_pass_storage_validation() {
        let (s, p, id) = (Uuid::now_v7(), Uuid::now_v7(), new_photo_id());
        assert_eq!(id.get_version_num(), 4);
        for v in [Variant::Thumb, Variant::Card, Variant::Full] {
            let k = variant_key(s, p, id, v);
            assert_eq!(validate_key(&k), Ok(()), "{k}");
            assert!(k.starts_with(&format!("p/{s}/{p}/{id}-")));
        }
    }
}
