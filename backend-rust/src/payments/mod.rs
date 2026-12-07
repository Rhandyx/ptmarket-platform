//! Fronteira do módulo `payments`: pagamentos e webhooks.
//!
//! Nunca lê tabelas de outros módulos; chama as funções públicas deles.
//!
//! Regra (achado M1): todo o pagamento/payout lê o destino da loja com o MAC e chama
//! `payout_mac::PayoutMacKey::verify`; se falhar, recusa (a loja não é pagável).

pub mod commission;
pub mod payout;
pub mod payout_mac;
