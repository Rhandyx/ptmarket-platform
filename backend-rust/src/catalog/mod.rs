//! Fronteira do módulo `catalog`: catálogo de produtos.
//!
//! Nunca lê tabelas de outros módulos; chama as funções públicas deles. As rotas públicas da
//! montra (`http`) leem SÓ por `tenancy::portal`.

pub mod cursor;
pub mod dto;
pub mod http;
