//! MAC do destino do pagamento das lojas (achado M1, migration 0042; ASVS L3).
//!
//! `stores.iban`, `eupago_split_key` e `stripe_account_id` só se escrevem por
//! `public.store_set_payout`, que grava também `payout_mac` (HMAC-SHA256 com a `PAYOUT_MAC_KEY`),
//! `payout_mac_kid` e `payout_version` (contador anti-replay: a função só aceita a atual + 1). A BD não tem a chave: quem altera a linha sem passar pela app (SQLi noutro
//! handler, acesso direto à BD) não consegue produzir um MAC válido.
//!
//! **Regra: todo o pagamento, payout, split ou transferência futuro TEM de ler as 6 colunas
//! (tenant, loja, `payout_version`, iban, split, stripe) + `payout_mac` + `payout_mac_kid` e chamar
//! [`PayoutMacKey::verify`]; se falhar (MAC/kid NULL, kid desconhecido, MAC errado), recusa o
//! pagamento, não usa o destino e levanta um alerta crítico.**
//!
//! Mensagem canónica v1 (bytes, sem ambiguidade; NULL ≠ vazio):
//!
//! ```text
//! b"ptmarket:payout:v1"
//! || campo(tenant_id: 16 bytes) || campo(store_id: 16 bytes)
//! || payout_version (u64 BE, 8 bytes fixos, sem byte de presença nem comprimento)
//! || campo(iban) || campo(eupago_split_key) || campo(stripe_account_id)
//! campo(None)    = 0x00
//! campo(Some(v)) = 0x01 || u32 BE (len(v)) || v
//! ```
//!
//! `kid` = 8 hex minúsculos dos 4 primeiros bytes do sha256 da chave (convenção de
//! `identity::crypto`).

use std::sync::Arc;

use hmac::{Hmac, KeyInit, Mac};
use secrecy::{ExposeSecret, SecretString};
use sha2::{Digest, Sha256};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::config::Config;

/// Prefixo de domínio da mensagem canónica (versão 1).
pub const DOMAIN_V1: &[u8] = b"ptmarket:payout:v1";
/// Tamanho mínimo da chave (bytes, depois de descodificar o hex).
pub const MIN_KEY_BYTES: usize = 32;
/// Tamanho do MAC (HMAC-SHA256).
pub const MAC_BYTES: usize = 32;

/// Erros do MAC; nunca contêm a chave nem o destino.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum PayoutMacError {
    #[error("PAYOUT_MAC_KEY inválida")]
    InvalidKey,
    #[error("destino do pagamento sem MAC: loja não pagável")]
    Missing,
    #[error("kid do MAC desconhecido: loja não pagável")]
    UnknownKid,
    #[error("MAC do destino do pagamento não confere: loja não pagável")]
    Mismatch,
}

/// Destino do pagamento de uma loja (o que se assina).
#[derive(Debug, Clone, Copy)]
pub struct PayoutDestination<'a> {
    pub tenant_id: Uuid,
    pub store_id: Uuid,
    /// `stores.payout_version` (anti-replay; a BD guarda `bigint` ≥ 0).
    pub payout_version: u64,
    pub iban: &'a str,
    pub eupago_split_key: Option<&'a str>,
    pub stripe_account_id: Option<&'a str>,
}

/// Descodifica a chave em hex (maiúsculas ou minúsculas, sem espaços), com pelo menos
/// [`MIN_KEY_BYTES`] bytes.
pub fn decode_key_hex(hex: &str) -> Result<Zeroizing<Vec<u8>>, PayoutMacError> {
    let b = hex.as_bytes();
    if !b.len().is_multiple_of(2) || b.len() < MIN_KEY_BYTES * 2 {
        return Err(PayoutMacError::InvalidKey);
    }
    let nibble = |c: u8| -> Result<u8, PayoutMacError> {
        match c {
            b'0'..=b'9' => Ok(c - b'0'),
            b'a'..=b'f' => Ok(c - b'a' + 10),
            b'A'..=b'F' => Ok(c - b'A' + 10),
            _ => Err(PayoutMacError::InvalidKey),
        }
    };
    let mut out = Zeroizing::new(Vec::with_capacity(b.len() / 2));
    let (pairs, _) = b.as_chunks::<2>();
    for &[hi, lo] in pairs {
        out.push((nibble(hi)? << 4) | nibble(lo)?);
    }
    Ok(out)
}

fn kid_of(raw: &[u8]) -> String {
    Sha256::digest(raw)
        .iter()
        .take(4)
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn push_field(out: &mut Vec<u8>, v: Option<&[u8]>) -> Result<(), PayoutMacError> {
    match v {
        None => out.push(0),
        Some(v) => {
            let len = u32::try_from(v.len()).map_err(|_| PayoutMacError::Mismatch)?;
            out.push(1);
            out.extend_from_slice(&len.to_be_bytes());
            out.extend_from_slice(v);
        }
    }
    Ok(())
}

/// Mensagem canónica v1 (ver o cabeçalho do módulo).
pub fn canonical_message(d: &PayoutDestination<'_>) -> Result<Vec<u8>, PayoutMacError> {
    let mut out = Vec::with_capacity(128);
    out.extend_from_slice(DOMAIN_V1);
    push_field(&mut out, Some(d.tenant_id.as_bytes()))?;
    push_field(&mut out, Some(d.store_id.as_bytes()))?;
    out.extend_from_slice(&d.payout_version.to_be_bytes());
    push_field(&mut out, Some(d.iban.as_bytes()))?;
    push_field(&mut out, d.eupago_split_key.map(str::as_bytes))?;
    push_field(&mut out, d.stripe_account_id.map(str::as_bytes))?;
    Ok(out)
}

/// `PAYOUT_MAC_KEY` com o seu `kid`. `Debug` não mostra a chave.
#[derive(Clone)]
pub struct PayoutMacKey {
    key: Arc<Zeroizing<Vec<u8>>>,
    kid: String,
}

impl std::fmt::Debug for PayoutMacKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PayoutMacKey")
            .field("key", &"[REDACTED]")
            .field("kid", &self.kid)
            .finish()
    }
}

impl PayoutMacKey {
    /// Chave em hex (≥ 32 bytes).
    pub fn from_hex(hex: &SecretString) -> Result<Self, PayoutMacError> {
        let raw = decode_key_hex(hex.expose_secret())?;
        let kid = kid_of(&raw);
        Ok(Self {
            key: Arc::new(raw),
            kid,
        })
    }

    /// `PAYOUT_MAC_KEY` do ambiente (obrigatória em staging/production; dev → chave fixa).
    pub fn from_config(cfg: &Config) -> Result<Self, PayoutMacError> {
        Self::from_hex(&cfg.payout_mac_key())
    }

    /// `kid` da chave (8 hex minúsculos).
    pub fn kid(&self) -> &str {
        &self.kid
    }

    fn mac(&self, d: &PayoutDestination<'_>) -> Result<Hmac<Sha256>, PayoutMacError> {
        let msg = canonical_message(d)?;
        let mut mac = <Hmac<Sha256> as KeyInit>::new_from_slice(self.key.as_slice())
            .map_err(|_| PayoutMacError::InvalidKey)?;
        mac.update(&msg);
        Ok(mac)
    }

    /// HMAC-SHA256 do destino (32 bytes), para gravar com `kid()`.
    pub fn sign(&self, d: &PayoutDestination<'_>) -> Result<[u8; MAC_BYTES], PayoutMacError> {
        Ok(self.mac(d)?.finalize().into_bytes().into())
    }

    /// Verifica o MAC gravado (tempo constante). MAC/kid NULL → `Missing`; kid de outra chave →
    /// `UnknownKid`; MAC errado (ou com outro tamanho) → `Mismatch`. Qualquer erro = não pagar.
    pub fn verify(
        &self,
        d: &PayoutDestination<'_>,
        mac: Option<&[u8]>,
        kid: Option<&str>,
    ) -> Result<(), PayoutMacError> {
        let (Some(mac), Some(kid)) = (mac, kid) else {
            return Err(PayoutMacError::Missing);
        };
        if kid != self.kid {
            return Err(PayoutMacError::UnknownKid);
        }
        self.mac(d)?
            .verify_slice(mac)
            .map_err(|_| PayoutMacError::Mismatch)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(b: u8) -> PayoutMacKey {
        let hex: String = std::iter::repeat_n(format!("{b:02x}"), 32).collect();
        PayoutMacKey::from_hex(&SecretString::from(hex)).unwrap_or_else(|_| unreachable!())
    }

    fn dest<'a>(
        iban: &'a str,
        split: Option<&'a str>,
        stripe: Option<&'a str>,
    ) -> PayoutDestination<'a> {
        PayoutDestination {
            tenant_id: Uuid::from_u128(1),
            store_id: Uuid::from_u128(2),
            payout_version: 0x0102_0304_0506_0708,
            iban,
            eupago_split_key: split,
            stripe_account_id: stripe,
        }
    }

    #[test]
    fn canonical_layout_is_fixed() {
        let m = canonical_message(&dest("PT50", None, Some(""))).unwrap_or_default();
        let mut want = DOMAIN_V1.to_vec();
        want.extend([1, 0, 0, 0, 16]);
        want.extend(Uuid::from_u128(1).as_bytes());
        want.extend([1, 0, 0, 0, 16]);
        want.extend(Uuid::from_u128(2).as_bytes());
        want.extend([1, 2, 3, 4, 5, 6, 7, 8]);
        want.extend([1, 0, 0, 0, 4]);
        want.extend(b"PT50");
        want.push(0);
        want.extend([1, 0, 0, 0, 0]);
        assert_eq!(m, want);
    }

    #[test]
    fn sign_verify_and_every_field_counts() {
        let k = key(7);
        assert_eq!(k.kid().len(), 8);
        let d = dest("PT50000201231234567890154", Some("split"), Some("acct_1"));
        let mac = k.sign(&d).unwrap_or_default();
        assert_eq!(k.verify(&d, Some(&mac), Some(k.kid())), Ok(()));
        // NULL ≠ vazio, e cada campo entra no MAC.
        let others = [
            dest("PT50000201231234567890155", Some("split"), Some("acct_1")),
            dest("PT50000201231234567890154", None, Some("acct_1")),
            dest("PT50000201231234567890154", Some(""), Some("acct_1")),
            dest("PT50000201231234567890154", Some("split"), None),
            PayoutDestination {
                tenant_id: Uuid::from_u128(9),
                ..d
            },
            PayoutDestination {
                store_id: Uuid::from_u128(9),
                ..d
            },
            // Versão anterior ou seguinte (replay de um destino antigo legítimo).
            PayoutDestination {
                payout_version: d.payout_version - 1,
                ..d
            },
            PayoutDestination {
                payout_version: d.payout_version + 1,
                ..d
            },
        ];
        for o in others {
            assert_eq!(
                k.verify(&o, Some(&mac), Some(k.kid())),
                Err(PayoutMacError::Mismatch),
                "{o:?}"
            );
        }
        // Campos que mudam de fronteira não colidem (prefixo de comprimento).
        let a = dest("PT5", Some("0x"), None);
        let b = dest("PT50", Some("x"), None);
        assert_ne!(
            k.sign(&a).unwrap_or_default(),
            k.sign(&b).unwrap_or_default()
        );
    }

    #[test]
    fn verify_refuses_missing_unknown_kid_and_bad_length() {
        let k = key(7);
        let d = dest("PT50000201231234567890154", None, None);
        let mac = k.sign(&d).unwrap_or_default();
        assert_eq!(
            k.verify(&d, None, Some(k.kid())),
            Err(PayoutMacError::Missing)
        );
        assert_eq!(k.verify(&d, Some(&mac), None), Err(PayoutMacError::Missing));
        let other = key(8);
        assert_ne!(other.kid(), k.kid());
        assert_eq!(
            other.verify(&d, Some(&mac), Some(k.kid())),
            Err(PayoutMacError::UnknownKid)
        );
        // Outra chave com o kid forjado: o MAC não confere.
        assert_eq!(
            other.verify(&d, Some(&mac), Some(other.kid())),
            Err(PayoutMacError::Mismatch)
        );
        assert_eq!(
            k.verify(&d, mac.get(..31), Some(k.kid())),
            Err(PayoutMacError::Mismatch)
        );
    }

    #[test]
    fn key_hex_rules_and_debug_hides_key() {
        assert!(decode_key_hex(&"ab".repeat(31)).is_err());
        assert!(decode_key_hex(&"ag".repeat(32)).is_err());
        assert!(decode_key_hex(&format!("{} ", "ab".repeat(32))).is_err());
        assert!(decode_key_hex(&"AB".repeat(40)).is_ok_and(|k| k.len() == 40));
        let k = key(0xab);
        assert!(!format!("{k:?}").contains("abab"));
    }
}
