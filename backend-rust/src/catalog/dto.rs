//! Respostas públicas do catálogo (contrato com o frontend, `openapi.json`).
//!
//! Construídas SÓ a partir dos tipos de `tenancy::portal`, campo a campo: nunca saem ids de tenant
//! ou de loja, `stock_qty`, `sku`, `compare_at*`, `catalog_item_id`, `storefront_dicofre`, IBAN,
//! comissões nem KYC. Dinheiro só em inteiros (cêntimos `i64`, bps `i32`), sem contas: o Omnibus
//! (`previous_lowest_cents`) e o IVA efetivo (art. 53.º → 0) vêm já do portal.
//!
//! Textos por língua (`{"pt": …, "es": …}`) saem já resolvidos pela língua do canal (`Lang`).
//! Imagens: na BD cada variante é uma chave relativa do storage (`storage::validate_key`); a
//! resposta leva `CDN_PUBLIC_URL` + `/` + chave (URL absoluto https, sempre no host da CDN). Só
//! contam entradas com `thumb`, `card` e `full` válidos; o resto é ignorado. Sem `CDN_PUBLIC_URL`
//! (só development/test) não sai nenhuma imagem.

use std::collections::HashMap;

use serde::Serialize;
use serde_json::Value;
use utoipa::ToSchema;
use uuid::Uuid;

use crate::storage::validate_key;
use crate::tenancy::{
    CountryCode, PortalCategory, PortalProduct, PortalProductCard, PortalStore, PortalStoreProfile,
    PortalVariant, ShippingScope, SponsorKind, StoreBadge,
};

/// Máximo de caracteres da descrição devolvida (o resto é cortado).
pub const MAX_DESCRIPTION_CHARS: usize = 20_000;

/// Língua dos textos: a do canal; se faltar, a outra; se faltarem as duas, `""`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Lang {
    primary: &'static str,
    fallback: &'static str,
}

impl Lang {
    pub fn of(country: CountryCode) -> Self {
        match country {
            CountryCode::Pt => Self {
                primary: "pt",
                fallback: "es",
            },
            CountryCode::Es => Self {
                primary: "es",
                fallback: "pt",
            },
        }
    }

    /// Texto de `v` (`{"pt": …, "es": …}`) nesta língua. Valores que não são texto contam como em
    /// falta.
    pub fn text(&self, v: &Value) -> String {
        [self.primary, self.fallback]
            .iter()
            .find_map(|k| v.get(k).and_then(Value::as_str))
            .unwrap_or_default()
            .to_owned()
    }
}

/// URL público de uma variante: `cdn` + `/` + chave, se a chave for válida para o storage
/// (`^[a-z0-9][a-z0-9/_-]{0,200}\.webp$`, sem `//` nem `..`). A chave validada não começa por `/`
/// nem tem `:`, `?`, `#`, `%` ou espaços: o URL fica sempre no host de `cdn`, sem escape.
fn cdn_url(cdn: &str, v: Option<&Value>) -> Option<String> {
    let key = v?.as_str()?;
    validate_key(key).ok()?;
    Some(format!("{cdn}/{key}"))
}

/// Imagem do cartão.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct CardImage {
    /// URL absoluto https da miniatura, no host da CDN (`CDN_PUBLIC_URL`).
    pub thumb: String,
    /// URL absoluto https da imagem do cartão, no host da CDN (`CDN_PUBLIC_URL`).
    pub card: String,
}

/// Imagem da página de produto.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct ProductImage {
    /// URL absoluto https da miniatura, no host da CDN (`CDN_PUBLIC_URL`).
    pub thumb: String,
    /// URL absoluto https da imagem do cartão, no host da CDN (`CDN_PUBLIC_URL`).
    pub card: String,
    /// URL absoluto https da imagem grande, no host da CDN (`CDN_PUBLIC_URL`).
    pub full: String,
}

/// Entradas válidas de `images` (lista de `{"thumb","card","full"}` com chaves do storage), pela
/// ordem, já com o URL da CDN. `cdn` = `CDN_PUBLIC_URL` normalizado; `None` → lista vazia.
pub fn images(v: &Value, cdn: Option<&str>) -> Vec<ProductImage> {
    let (Some(cdn), Some(list)) = (cdn, v.as_array()) else {
        return Vec::new();
    };
    list.iter()
        .filter_map(|e| {
            Some(ProductImage {
                thumb: cdn_url(cdn, e.get("thumb"))?,
                card: cdn_url(cdn, e.get("card"))?,
                full: cdn_url(cdn, e.get("full"))?,
            })
        })
        .collect()
}

/// A primeira imagem válida, para o cartão.
fn card_image(v: &Value, cdn: Option<&str>) -> Option<CardImage> {
    images(v, cdn).into_iter().next().map(|i| CardImage {
        thumb: i.thumb,
        card: i.card,
    })
}

/// `sponsor_entities.kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum BadgeKind {
    Municipality,
    Parish,
    Association,
}

/// Âmbito de envio da loja (não esconde a loja: só limita o checkout).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, ToSchema)]
#[serde(rename_all = "snake_case")]
pub enum StoreShippingScope {
    National,
    LocalOnly,
    PickupOnly,
}

/// Selo de uma entidade patrocinadora (ordem fixa: municipality → parish → association).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct Badge {
    pub kind: BadgeKind,
    pub name: String,
    pub slug: String,
    /// Chave pública do logótipo no storage.
    pub logo_key: Option<String>,
}

fn badge(b: &StoreBadge) -> Badge {
    Badge {
        kind: match b.kind {
            SponsorKind::Municipality => BadgeKind::Municipality,
            SponsorKind::Parish => BadgeKind::Parish,
            SponsorKind::Association => BadgeKind::Association,
        },
        name: b.name.clone(),
        slug: b.slug.clone(),
        logo_key: b.logo_key.clone(),
    }
}

fn badges(s: &PortalStore) -> Vec<Badge> {
    s.badges.iter().map(badge).collect()
}

/// Loja num cartão de produto.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct ProductStore {
    pub slug: String,
    pub name: String,
    pub badges: Vec<Badge>,
}

/// Loja numa lista (e na página de produto).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct StoreCard {
    pub slug: String,
    pub name: String,
    pub shipping_scope: StoreShippingScope,
    /// Loja em férias.
    pub is_vacation_mode: bool,
    pub badges: Vec<Badge>,
}

impl From<&PortalStore> for StoreCard {
    fn from(s: &PortalStore) -> Self {
        Self {
            slug: s.slug.clone(),
            name: s.name.clone(),
            shipping_scope: match s.shipping_scope {
                ShippingScope::National => StoreShippingScope::National,
                ShippingScope::LocalOnly => StoreShippingScope::LocalOnly,
                ShippingScope::PickupOnly => StoreShippingScope::PickupOnly,
            },
            is_vacation_mode: s.is_vacation_mode,
            badges: badges(s),
        }
    }
}

/// Ficha pública da loja: `StoreCard` + identificação e contacto do comerciante (exibição
/// obrigatória: DSA art. 30.º, DL 7/2004 art. 10.º).
#[derive(Debug, Clone, PartialEq, Serialize, ToSchema)]
pub struct StoreProfile {
    #[serde(flatten)]
    pub store: StoreCard,
    pub legal_name: String,
    pub nif: String,
    pub email: String,
    pub phone: Option<String>,
    /// Morada física da loja (`storefront_address`, spec 14 §5); `{}` se não declarada.
    #[schema(value_type = Object)]
    pub address: Value,
    #[schema(value_type = Object)]
    pub business_hours: Value,
    pub vacation_message: Option<String>,
    pub supports_click_collect: bool,
    pub supports_local_courier: bool,
    pub supports_national_shipping: bool,
    /// Isenta de IVA (art. 53.º CIVA): os preços têm IVA 0%.
    pub vat_exempt_art53: bool,
}

impl From<&PortalStoreProfile> for StoreProfile {
    fn from(p: &PortalStoreProfile) -> Self {
        Self {
            store: StoreCard::from(&p.store),
            legal_name: p.store.legal_name.clone(),
            nif: p.store.nif.clone(),
            email: p.email.clone(),
            phone: p.phone.clone(),
            address: p.storefront_address.clone(),
            business_hours: p.business_hours.clone(),
            vacation_message: p.vacation_message.clone(),
            supports_click_collect: p.supports_click_collect,
            supports_local_courier: p.supports_local_courier,
            supports_national_shipping: p.supports_national_shipping,
            vat_exempt_art53: p.store.vat_exempt_art53,
        }
    }
}

/// Cartão de produto (listas e pesquisa).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct ProductCard {
    #[schema(value_type = String, format = "uuid")]
    pub id: Uuid,
    pub title: String,
    pub image: Option<CardImage>,
    pub store: ProductStore,
    /// Preço mais baixo das variantes ativas, em cêntimos (IVA incluído).
    pub price_from_cents: i64,
    pub variants_count: i64,
    pub in_stock: bool,
    /// Omnibus: preço mais baixo dos 30 dias antes da redução, em cêntimos (só com 1 variante).
    pub previous_lowest_cents: Option<i64>,
    /// IVA efetivo em bps (0 com art. 53.º).
    pub vat_rate_bps: i32,
    pub vat_exempt_art53: bool,
}

impl ProductCard {
    /// `cdn` = `CDN_PUBLIC_URL` (ver `images`).
    pub fn new(c: &PortalProductCard, lang: Lang, cdn: Option<&str>) -> Self {
        Self {
            id: c.id,
            title: lang.text(&c.title),
            image: card_image(&c.images, cdn),
            store: ProductStore {
                slug: c.store.slug.clone(),
                name: c.store.name.clone(),
                badges: badges(&c.store),
            },
            price_from_cents: c.price_from_cents,
            variants_count: c.variants_count,
            in_stock: c.in_stock,
            previous_lowest_cents: c.previous_lowest_cents,
            vat_rate_bps: c.vat_rate_bps,
            vat_exempt_art53: c.store.vat_exempt_art53,
        }
    }
}

/// Categoria (slug + nome).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct CategoryRef {
    pub slug: String,
    pub name: String,
}

/// Variante ativa.
#[derive(Debug, Clone, PartialEq, Serialize, ToSchema)]
pub struct Variant {
    #[schema(value_type = String, format = "uuid")]
    pub id: Uuid,
    pub ean: Option<String>,
    #[schema(value_type = Object)]
    pub attributes: Value,
    /// PVP em cêntimos (IVA incluído).
    pub price_cents: i64,
    pub in_stock: bool,
    /// Omnibus da variante, em cêntimos.
    pub previous_lowest_cents: Option<i64>,
}

impl From<&PortalVariant> for Variant {
    fn from(v: &PortalVariant) -> Self {
        Self {
            id: v.id,
            ean: v.ean.clone(),
            attributes: v.attributes.clone(),
            price_cents: v.price_cents,
            in_stock: v.in_stock,
            previous_lowest_cents: v.previous_lowest_cents,
        }
    }
}

/// Página de produto.
#[derive(Debug, Clone, PartialEq, Serialize, ToSchema)]
pub struct Product {
    #[schema(value_type = String, format = "uuid")]
    pub id: Uuid,
    pub title: String,
    pub image: Option<CardImage>,
    pub store: StoreCard,
    pub price_from_cents: i64,
    pub variants_count: i64,
    pub in_stock: bool,
    pub previous_lowest_cents: Option<i64>,
    pub vat_rate_bps: i32,
    pub vat_exempt_art53: bool,
    /// Até 20 000 caracteres.
    pub description: String,
    #[schema(value_type = Object)]
    pub attributes: Value,
    pub is_perishable: bool,
    pub images: Vec<ProductImage>,
    pub category: Option<CategoryRef>,
    /// Da categoria de topo até à do produto (inclusive); vazio sem categoria.
    pub breadcrumb: Vec<CategoryRef>,
    /// Por preço e id.
    pub variants: Vec<Variant>,
}

impl Product {
    /// `cats` = `categories()` do canal (vazio se o produto não tiver categoria); `cdn` =
    /// `CDN_PUBLIC_URL` (ver `images`).
    pub fn new(p: &PortalProduct, cats: &[PortalCategory], lang: Lang, cdn: Option<&str>) -> Self {
        let breadcrumb = p
            .category_id
            .map(|id| breadcrumb(cats, id, lang))
            .unwrap_or_default();
        let mut description = lang.text(&p.description);
        if let Some((cut, _)) = description.char_indices().nth(MAX_DESCRIPTION_CHARS) {
            description.truncate(cut);
        }
        let images = images(&p.images, cdn);
        Self {
            id: p.id,
            title: lang.text(&p.title),
            image: images.first().map(|i| CardImage {
                thumb: i.thumb.clone(),
                card: i.card.clone(),
            }),
            store: StoreCard::from(&p.store),
            price_from_cents: p.price_from_cents,
            variants_count: p.variants_count,
            in_stock: p.in_stock,
            previous_lowest_cents: p.previous_lowest_cents,
            vat_rate_bps: p.vat_rate_bps,
            vat_exempt_art53: p.store.vat_exempt_art53,
            description,
            attributes: p.attributes.clone(),
            is_perishable: p.is_perishable,
            images,
            category: breadcrumb.last().cloned(),
            breadcrumb,
            variants: p.variants.iter().map(Variant::from).collect(),
        }
    }
}

/// Da raiz até `id` (inclusive). Resiste a ciclos e a pais desconhecidos (para de subir).
fn breadcrumb(cats: &[PortalCategory], id: Uuid, lang: Lang) -> Vec<CategoryRef> {
    let by_id: HashMap<Uuid, &PortalCategory> = cats.iter().map(|c| (c.id, c)).collect();
    let mut out = Vec::new();
    let mut next = Some(id);
    while let Some(c) = next.and_then(|i| by_id.get(&i)) {
        if out.len() >= cats.len() {
            break;
        }
        out.push(CategoryRef {
            slug: c.slug.clone(),
            name: lang.text(&c.name),
        });
        next = c.parent_id;
    }
    out.reverse();
    out
}

/// Categoria na árvore plana (por `sort_order`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct Category {
    #[schema(value_type = String, format = "uuid")]
    pub id: Uuid,
    #[schema(value_type = Option<String>, format = "uuid")]
    pub parent_id: Option<Uuid>,
    pub slug: String,
    pub name: String,
    /// Há produto visível neste canal nesta categoria ou numa descendente.
    pub has_products: bool,
}

impl Category {
    pub fn new(c: &PortalCategory, lang: Lang) -> Self {
        Self {
            id: c.id,
            parent_id: c.parent_id,
            slug: c.slug.clone(),
            name: lang.text(&c.name),
            has_products: c.has_products,
        }
    }
}

/// Página de produtos.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct ProductList {
    pub items: Vec<ProductCard>,
    /// Cursor da página seguinte; `null` no fim.
    pub next_cursor: Option<String>,
}

/// Página de lojas.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ToSchema)]
pub struct StoreList {
    pub items: Vec<StoreCard>,
    /// Cursor da página seguinte; `null` no fim.
    pub next_cursor: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn text_follows_the_channel_language_then_the_other() {
        let pt = Lang::of(CountryCode::Pt);
        let es = Lang::of(CountryCode::Es);
        let both = json!({"pt": "Pão", "es": "Pan"});
        assert_eq!(pt.text(&both), "Pão");
        assert_eq!(es.text(&both), "Pan");
        assert_eq!(es.text(&json!({"pt": "Pão"})), "Pão");
        assert_eq!(pt.text(&json!({"pt": 3, "es": "Pan"})), "Pan");
        assert_eq!(pt.text(&json!({})), "");
        assert_eq!(pt.text(&json!("Pão")), "");
    }

    const CDN: &str = "https://cdn.ptmarket.pt";

    fn img(t: &str, c: &str, f: &str) -> Value {
        json!({"thumb": t, "card": c, "full": f})
    }

    #[test]
    fn image_keys_become_cdn_urls_and_the_rest_is_ignored() {
        let (t, c, f) = (
            "p/0193/abc-thumb.webp",
            "p/0193/abc-card.webp",
            "p/0193/abc-full.webp",
        );
        let v = json!([
            img("/media/a/t.webp", c, f),
            img("https://x.invalid/t.webp", c, f),
            img("javascript:alert(1)", c, f),
            img("p/../etc.webp", c, f),
            img("//x.invalid/t.webp", c, f),
            img("p/a b.webp", c, f),
            img("P/A.webp", c, f),
            img("p/t.svg", c, f),
            json!({"thumb": t, "card": c}),
            json!({"thumb": t, "card": 3, "full": f}),
            img(t, c, "https://x.invalid/f.webp"),
            "p/solta.webp",
            img(t, c, f),
        ]);
        let got = images(&v, Some(CDN));
        assert_eq!(
            got,
            vec![ProductImage {
                thumb: "https://cdn.ptmarket.pt/p/0193/abc-thumb.webp".to_owned(),
                card: "https://cdn.ptmarket.pt/p/0193/abc-card.webp".to_owned(),
                full: "https://cdn.ptmarket.pt/p/0193/abc-full.webp".to_owned(),
            }]
        );
        assert_eq!(
            card_image(&v, Some(CDN)).map(|i| i.card),
            Some("https://cdn.ptmarket.pt/p/0193/abc-card.webp".to_owned())
        );
        // Com caminho na base (dev: edge em /media).
        let dev = images(&json!([img(t, c, f)]), Some("https://localhost:3101/media"));
        assert_eq!(
            dev.first().map(|i| i.full.as_str()),
            Some("https://localhost:3101/media/p/0193/abc-full.webp")
        );
        // Nunca outro host que não o da CDN.
        assert!(
            got.iter()
                .flat_map(|i| [&i.thumb, &i.card, &i.full])
                .all(|u| u.starts_with("https://cdn.ptmarket.pt/"))
        );
        assert!(images(&json!({"thumb": t}), Some(CDN)).is_empty());
    }

    #[test]
    fn without_cdn_public_url_there_are_no_images() {
        let v = json!([img("p/t.webp", "p/c.webp", "p/f.webp")]);
        assert!(images(&v, None).is_empty());
        assert_eq!(card_image(&v, None), None);
        assert_eq!(images(&v, Some(CDN)).len(), 1);
    }
}
