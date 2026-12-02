import { createElement, type ReactElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

class NotFound extends Error {}

const state = vi.hoisted(() => ({
  incoming: new Headers(),
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  headers: async () => state.incoming,
}));
vi.mock("next/navigation", () => ({
  notFound: () => {
    throw new NotFound();
  },
}));

const {
  buildProductJsonLd,
  centsToJsonLdPrice,
  JsonLd,
  serializeJsonLd,
} = await import("../../../../components/storefront/JsonLd");
const {
  parseBusinessHours,
  parseStoreAddress,
  safeMailtoHref,
  safeTelHref,
} = await import("./helpers");
const { default: ProdutoPageImpl, generateMetadata: produtoMetadata } = await import("./page");
const { default: LojaPageImpl } = await import("../../loja/[slug]/page");
const { default: EntidadePageImpl } = await import("../../entidade/[slug]/page");

const ProdutoPage = (id: string, query: Record<string, string | string[] | undefined> = {}) =>
  ProdutoPageImpl({ params: Promise.resolve({ id }), searchParams: Promise.resolve(query) });
const LojaPage = (slug: string, query: Record<string, string | string[] | undefined> = {}) =>
  LojaPageImpl({ params: Promise.resolve({ slug }), searchParams: Promise.resolve(query) });
const EntidadePage = (slug: string, query: Record<string, string | string[] | undefined> = {}) =>
  EntidadePageImpl({ params: Promise.resolve({ slug }), searchParams: Promise.resolve(query) });

const PROD_ID = "0194b1a0-0001-7000-8000-000000000001";
const VAR_1 = "0194b1a0-0001-7000-8000-000000000011";
const VAR_2 = "0194b1a0-0001-7000-8000-000000000012";

const TENANT = {
  slug: "loja-portugal",
  name: "Loja Portugal",
  tenant_type: "national_portal",
  country_code: "PT",
  currency: "EUR",
  template_layout: "catalogo",
  theme_config: {},
  legal_config: {},
};

const PRODUCT_DATA = {
  id: PROD_ID,
  title: "Queijo da Serra Amanteigado",
  description: "Feito com leite cru de ovelha.\n<img onerror=alert(1)>",
  attributes: { Origem: "Serra da Estrela", Cura: "30 dias" },
  is_perishable: true,
  image: null,
  images: [],
  in_stock: true,
  price_from_cents: 1290,
  previous_lowest_cents: 1590,
  variants_count: 2,
  vat_exempt_art53: true,
  vat_rate_bps: 0,
  category: { slug: "queijos", name: "Queijos" },
  breadcrumb: [
    { slug: "alimentacao", name: "Alimentação" },
    { slug: "queijos", name: "Queijos" },
  ],
  variants: [
    {
      id: VAR_1,
      ean: "5601234567890",
      attributes: { Peso: "500 g" },
      price_cents: 1290,
      in_stock: true,
      previous_lowest_cents: 1590,
    },
    {
      id: VAR_2,
      ean: "5601234567891",
      attributes: { Peso: "1 kg" },
      price_cents: 2450,
      in_stock: false,
      previous_lowest_cents: null,
    },
  ],
  store: {
    name: "Quinta do Vale",
    slug: "quinta-do-vale",
    shipping_scope: "local_only",
    is_vacation_mode: true,
    badges: [
      { kind: "municipality", name: "Câmara Municipal Demo", slug: "demo-camara", logo_key: null },
      { kind: "parish", name: "Junta de Freguesia Demo", slug: "demo-junta", logo_key: null },
    ],
  },
};

const STORE_PROFILE = {
  name: "Quinta do Vale",
  slug: "quinta-do-vale",
  shipping_scope: "local_only",
  is_vacation_mode: true,
  vacation_message: "Em férias até ao fim do mês. <script>alert(1)</script>",
  badges: PRODUCT_DATA.store.badges,
  legal_name: "Quinta do Vale, Lda.",
  nif: "509990002",
  email: "quinta@demo.invalid",
  phone: "210 000 002",
  address: { street: "Rua Demo 2", postal_code: "3750-002", city: "Águeda" },
  business_hours: { mon: { open: "09:00", close: "18:00" }, sun: { closed: true } },
  supports_click_collect: true,
  supports_local_courier: true,
  supports_national_shipping: false,
  vat_exempt_art53: true,
};

let calls: URL[] = [];
function stubApi(handlers: Record<string, (url: URL) => { status: number; body?: unknown }>) {
  calls = [];
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: Request) => {
      const u = new URL(input.url);
      calls.push(u);
      const h = handlers[u.pathname];
      const res = h ? h(u) : { status: 404 };
      return new Response(res.body === undefined ? null : JSON.stringify(res.body), {
        status: res.status,
        headers: res.body === undefined ? undefined : { "content-type": "application/json" },
      });
    }),
  );
}

async function thrown(fn: () => unknown): Promise<unknown> {
  try {
    await fn();
  } catch (e) {
    return e;
  }
  return undefined;
}

beforeEach(() => {
  process.env.API_INTERNAL_URL = "http://api:8080";
  process.env.INTERNAL_PROXY_TOKEN = "t".repeat(32);
  process.env.PLATFORM_ADMIN_HOST = "admin.ptmarket.pt";
  state.incoming = new Headers({ host: "lojaportugal.pt", "x-nonce": "nonce-ficha" });
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("JsonLd seguro e preços sem floats", () => {
  it("centsToJsonLdPrice formata 1290 → '12.90' e 5 → '0.05' sem floats; inválido devolve null e omite Offer", () => {
    expect(centsToJsonLdPrice(1290)).toBe("12.90");
    expect(centsToJsonLdPrice(5)).toBe("0.05");
    expect(centsToJsonLdPrice(0)).toBe("0.00");
    expect(centsToJsonLdPrice(-1)).toBeNull();
    expect(centsToJsonLdPrice(1.5)).toBeNull();
    expect(
      buildProductJsonLd({
        name: "Sem oferta",
        description: "desc",
        images: [],
        priceCents: -10,
        currency: "EUR",
        inStock: false,
        sellerName: "Loja",
      }),
    ).not.toHaveProperty("offers");
  });

  it("JsonLd com título </script><script>alert(1)</script> não fecha o script e usa nonce", () => {
    const payload = buildProductJsonLd({
      name: "</script><script>alert(1)</script>",
      description: "Texto & <detalhe>",
      images: [],
      priceCents: 1290,
      currency: "EUR",
      inStock: true,
      ean: "5601234567890",
      sellerName: "Loja",
    });
    const html = renderToStaticMarkup(createElement(JsonLd, { data: payload, nonce: "nonce-1" }));
    expect(html).toContain('nonce="nonce-1"');
    expect(html).not.toContain("</script><script>");
    expect(html).toContain("\\u003c/script\\u003e");
    expect(JSON.parse(serializeJsonLd(payload).replace(/\\u003c/g, "<").replace(/\\u003e/g, ">").replace(/\\u0026/g, "&"))).toMatchObject({
      "@type": "Product",
      gtin: "5601234567890",
      offers: { price: "12.90", priceCurrency: "EUR" },
    });
  });
});

describe("Cartão 12 — páginas de produto, loja e entidade", () => {
  it("/produto/[id]: descrição XSS sai como texto, ?v inválido cai na 1.ª variante, ?v válido troca, Omnibus + Art. 53.º visíveis", async () => {
    stubApi({
      "/api/v1/tenant": () => ({ status: 200, body: TENANT }),
      [`/api/v1/catalog/products/${PROD_ID}`]: () => ({ status: 200, body: PRODUCT_DATA }),
    });

    const htmlDefault = renderToStaticMarkup((await ProdutoPage(PROD_ID, { v: "nao-existe" })) as ReactElement);
    expect(htmlDefault).toContain("Queijo da Serra Amanteigado");
    expect(htmlDefault).toContain("&lt;img onerror=alert(1)&gt;");
    expect(htmlDefault).not.toContain("<img onerror");
    expect(htmlDefault).toContain("12,90");
    expect(htmlDefault).toContain("15,90");
    expect(htmlDefault).toContain("Preço mais baixo dos últimos 30 dias:");
    expect(htmlDefault).toContain("art. 53.º do CIVA");
    expect(htmlDefault).toContain("Compra online disponível em breve.");
    expect(htmlDefault).toContain("Contactar a loja");
    expect(htmlDefault).not.toContain("disabled");
    expect(htmlDefault).toMatch(new RegExp(`checked=""[^>]*value="${VAR_1}"`));

    const htmlVar2 = renderToStaticMarkup((await ProdutoPage(PROD_ID, { v: VAR_2 })) as ReactElement);
    expect(htmlVar2).toContain("24,50");
    expect(htmlVar2).toContain("Esgotado");
    expect(htmlVar2).toMatch(new RegExp(`checked=""[^>]*value="${VAR_2}"`));

    const meta = await produtoMetadata({ params: Promise.resolve({ id: PROD_ID }) });
    expect(meta.alternates?.canonical).toBe(`https://lojaportugal.pt/produto/${PROD_ID}`);
  });

  it("/loja/[slug]: mostra os 5 dados legais, aviso de férias em texto puro e tolera JSON malformado", async () => {
    stubApi({
      "/api/v1/tenant": () => ({ status: 200, body: TENANT }),
      "/api/v1/catalog/stores/quinta-do-vale": () => ({ status: 200, body: STORE_PROFILE }),
      "/api/v1/catalog/products": () => ({ status: 200, body: { items: [], next_cursor: null } }),
    });

    const html = renderToStaticMarkup((await LojaPage("quinta-do-vale")) as ReactElement);
    expect(html).toContain("Quinta do Vale, Lda.");
    expect(html).toContain("509990002");
    expect(html).toContain("Rua Demo 2, 3750-002, Águeda");
    expect(html).toContain('href="mailto:quinta@demo.invalid"');
    expect(html).toContain('href="tel:210000002"');
    expect(html).toContain("Vendedor em regime de isenção de IVA (art. 53.º do CIVA)");
    expect(html).toContain("Em férias até ao fim do mês. &lt;script&gt;alert(1)&lt;/script&gt;");
    expect(html).not.toContain("<script>alert(1)</script>");

    // Tolerância a JSON livre inválido de lojistas
    expect(parseStoreAddress("lixo")).toBeNull();
    expect(parseBusinessHours(null)).toEqual([]);
    expect(parseBusinessHours({ mon: { unknown: 123 } })).toEqual([]);
    expect(safeMailtoHref("mau\n@x.pt")).toBeNull();
    expect(safeMailtoHref("a@b.pt,c@d.pt")).toBeNull();
    expect(safeMailtoHref("a@b.pt;c@d.pt")).toBeNull();
    expect(safeMailtoHref("a@b.pt%2Cc@d.pt")).toBeNull();
    expect(safeMailtoHref("a@b.pt?subject=x")).toBeNull();
    expect(safeTelHref("abc")).toBeNull();
  });

  it("/entidade/[slug]: 0 lojas → notFound(); com lojas mostra nome/tipo do selo e produtos; Host do painel → 404", async () => {
    stubApi({
      "/api/v1/tenant": () => ({ status: 200, body: TENANT }),
      "/api/v1/catalog/stores": (u) => {
        if (u.searchParams.get("entity") === "sem-lojas") {
          return { status: 200, body: { items: [], next_cursor: null } };
        }
        return {
          status: 200,
          body: {
            items: [
              {
                name: "Quinta do Vale",
                slug: "quinta-do-vale",
                shipping_scope: "local_only",
                is_vacation_mode: false,
                badges: PRODUCT_DATA.store.badges,
              },
            ],
            next_cursor: null,
          },
        };
      },
      "/api/v1/catalog/products": () => ({ status: 200, body: { items: [], next_cursor: null } }),
    });

    expect(await thrown(() => EntidadePage("sem-lojas"))).toBeInstanceOf(NotFound);

    const html = renderToStaticMarkup((await EntidadePage("demo-camara")) as ReactElement);
    expect(html).toContain("Câmara Municipal Demo");
    expect(html).toContain("Câmara Municipal");
    expect(html).toContain("Quinta do Vale");

    calls = [];
    state.incoming = new Headers({ host: "admin.ptmarket.pt" });
    expect(await thrown(() => ProdutoPage(PROD_ID))).toBeInstanceOf(NotFound);
    expect(await thrown(() => LojaPage("quinta-do-vale"))).toBeInstanceOf(NotFound);
    expect(await thrown(() => EntidadePage("demo-camara"))).toBeInstanceOf(NotFound);
    expect(calls).toHaveLength(0);
  });
});
