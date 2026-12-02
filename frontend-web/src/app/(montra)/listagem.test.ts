import { type ReactElement } from "react";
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

const { default: HomePageImpl, generateMetadata: homeMetadata } = await import("./page");
const { default: CategoriaPageImpl, generateMetadata: catMetadata } = await import("./categoria/[slug]/page");
const { default: PesquisaPageImpl } = await import("./pesquisa/page");
const { default: LojasPageImpl } = await import("./lojas/page");
const { default: MontraNotFound } = await import("./not-found");
const { sanitizeCursor } = await import("./catalog");

const HomePage = (params: Record<string, string | string[] | undefined> = {}) =>
  HomePageImpl({ searchParams: Promise.resolve(params) });
const CategoriaPage = (slug: string, params: Record<string, string | string[] | undefined> = {}) =>
  CategoriaPageImpl({ params: Promise.resolve({ slug }), searchParams: Promise.resolve(params) });
const PesquisaPage = (params: Record<string, string | string[] | undefined> = {}) =>
  PesquisaPageImpl({ searchParams: Promise.resolve(params) });
const LojasPage = (params: Record<string, string | string[] | undefined> = {}) =>
  LojasPageImpl({ searchParams: Promise.resolve(params) });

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

const CATEGORIES = [
  { id: "c1", parent_id: null, slug: "alimentacao", name: "Alimentação", has_products: true },
  { id: "c2", parent_id: "c1", slug: "padaria", name: "Padaria", has_products: true },
  { id: "c3", parent_id: null, slug: "casa", name: "Casa", has_products: false },
  { id: "c4", parent_id: "c1", slug: "vazio-sub", name: "Subcategoria Vazia", has_products: false },
];

const PRODUCT = {
  id: "0194b1a0-0001-7000-8000-000000000001",
  title: "Pão de Mafra",
  image: null,
  in_stock: true,
  price_from_cents: 420,
  previous_lowest_cents: null,
  variants_count: 1,
  vat_exempt_art53: false,
  vat_rate_bps: 600,
  store: {
    name: "Padaria do Rossio",
    slug: "padaria-do-rossio",
    badges: [{ kind: "municipality", name: "Câmara Municipal Demo", slug: "camara-demo", logo_key: null }],
  },
};

const STORE = {
  name: "Padaria do Rossio",
  slug: "padaria-do-rossio",
  shipping_scope: "national",
  is_vacation_mode: false,
  badges: [{ kind: "municipality", name: "Câmara Municipal Demo", slug: "camara-demo", logo_key: null }],
};

type MockHandler = (url: URL) => { status: number; body?: unknown };

let calls: URL[] = [];
function stubApi(handlers: Record<string, MockHandler | { status: number; body?: unknown }>) {
  calls = [];
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: Request) => {
      const u = new URL(input.url);
      calls.push(u);
      const h = handlers[u.pathname];
      const res = typeof h === "function" ? h(u) : h;
      if (!res) return new Response(null, { status: 404 });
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
  state.incoming = new Headers({ host: "lojaportugal.pt" });
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("Cartão 11 — home, categorias, listagem, pesquisa e lojas", () => {
  it("home mostra categorias com produtos, omite sem produtos, mostra critério de ordenação e Carregar mais só com next_cursor", async () => {
    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/categories": { status: 200, body: CATEGORIES },
      "/api/v1/catalog/products": { status: 200, body: { items: [PRODUCT], next_cursor: "cur-2" } },
      "/api/v1/catalog/stores": { status: 200, body: { items: [STORE], next_cursor: null } },
    });

    const html = renderToStaticMarkup((await HomePage()) as ReactElement);
    expect(html).toContain("<h1");
    expect(html).toContain("Loja Portugal");
    expect(html).toContain("Alimentação");
    expect(html).not.toContain("Casa");
    expect(html).toContain("Ordenado por mais recentes primeiro.");
    expect(html).toContain("Pão de Mafra");
    expect(html).toContain("Carregar mais");
    expect(html).toContain("cursor=cur-2");
    expect(html).toContain("Padaria do Rossio");

    const meta = await homeMetadata();
    expect(meta.alternates?.canonical).toBe("https://lojaportugal.pt/");
  });

  it("home sem next_cursor não mostra Carregar mais; lista vazia mostra EmptyState", async () => {
    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/categories": { status: 200, body: CATEGORIES },
      "/api/v1/catalog/products": { status: 200, body: { items: [], next_cursor: null } },
      "/api/v1/catalog/stores": { status: 200, body: { items: [], next_cursor: null } },
    });

    const html = renderToStaticMarkup((await HomePage()) as ReactElement);
    expect(html).not.toContain("Carregar mais");
    expect(html).toContain("Ainda sem produtos publicados");
  });

  it("categoria mostra migalhas, subcategorias com produtos e trata 404 + cursor 422", async () => {
    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/categories": { status: 200, body: CATEGORIES },
      "/api/v1/catalog/products": (u) => {
        if (u.searchParams.get("cursor") === "mau") return { status: 422 };
        return { status: 200, body: { items: [PRODUCT], next_cursor: null } };
      },
    });

    const html = renderToStaticMarkup((await CategoriaPage("alimentacao", { cursor: "mau" })) as ReactElement);
    expect(html).toContain('aria-label="Migalhas"');
    expect(html).toContain("Padaria");
    expect(html).not.toContain("Subcategoria Vazia");
    expect(html).toContain("Pão de Mafra");
    expect(calls.filter((u) => u.pathname === "/api/v1/catalog/products")).toHaveLength(2);

    const meta = await catMetadata({ params: Promise.resolve({ slug: "alimentacao" }) });
    expect(meta.alternates?.canonical).toBe("https://lojaportugal.pt/categoria/alimentacao");

    expect(await thrown(() => CategoriaPage("inexistente"))).toBeInstanceOf(NotFound);
    expect(await thrown(() => CategoriaPage("INVALIDO!"))).toBeInstanceOf(NotFound);
  });

  it("pesquisa: q com <script> sai como texto; q vazio não chama /products; 0 resultados mostra EmptyState", async () => {
    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/categories": { status: 200, body: CATEGORIES },
      "/api/v1/catalog/products": { status: 200, body: { items: [], next_cursor: null } },
    });

    const emptyHtml = renderToStaticMarkup((await PesquisaPage()) as ReactElement);
    expect(emptyHtml).toContain("Pesquisar na montra");
    expect(calls.some((u) => u.pathname === "/api/v1/catalog/products")).toBe(false);

    const xss = "<script>alert(1)</script>";
    const xssHtml = renderToStaticMarkup((await PesquisaPage({ q: xss })) as ReactElement);
    expect(xssHtml).not.toContain("<script>alert(1)</script>");
    expect(xssHtml).toContain("&lt;script&gt;alert(1)&lt;/script&gt;");
    expect(xssHtml).toContain("Sem resultados para a sua pesquisa");
    expect(xssHtml).toContain("Alimentação");
  });

  it("lojas pagina por cursor; Host do painel (PLATFORM_ADMIN_HOST) dá 404 sem chamar /catalog/*", async () => {
    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/stores": { status: 200, body: { items: [STORE], next_cursor: "st-2" } },
    });

    const html = renderToStaticMarkup((await LojasPage()) as ReactElement);
    expect(html).toContain("Padaria do Rossio");
    expect(html).toContain("Carregar mais");
    expect(html).toContain("cursor=st-2");

    calls = [];
    state.incoming = new Headers({ host: "admin.ptmarket.pt" });
    expect(await thrown(() => HomePage())).toBeInstanceOf(NotFound);
    expect(await thrown(() => CategoriaPage("alimentacao"))).toBeInstanceOf(NotFound);
    expect(await thrown(() => PesquisaPage({ q: "pao" }))).toBeInstanceOf(NotFound);
    expect(await thrown(() => LojasPage())).toBeInstanceOf(NotFound);
    expect(calls).toHaveLength(0);
  });

  it("cursor > 512 é ignorado; q com surrogate pair e controlo não parte surrogate; 404 em pt-PT sem <style>", async () => {
    expect(sanitizeCursor("a".repeat(513))).toBeNull();
    expect(sanitizeCursor("ok-cursor")).toBe("ok-cursor");

    stubApi({
      "/api/v1/tenant": { status: 200, body: TENANT },
      "/api/v1/catalog/categories": { status: 200, body: CATEGORIES },
      "/api/v1/catalog/products": { status: 200, body: { items: [PRODUCT], next_cursor: null } },
      "/api/v1/catalog/stores": { status: 200, body: { items: [STORE], next_cursor: null } },
    });

    await HomePage({ cursor: "x".repeat(513) });
    const productsCall = calls.find((u) => u.pathname === "/api/v1/catalog/products");
    expect(productsCall?.searchParams.has("cursor")).toBe(false);

    // 199 'a' + 1 emoji (surrogate pair = 2 code units UTF-16) = 200 code points
    const surrogateQuery = `${"a".repeat(199)}🥖\u0007extra`;
    const searchHtml = renderToStaticMarkup((await PesquisaPage({ q: surrogateQuery })) as ReactElement);
    expect(searchHtml).toContain(`${"a".repeat(199)}🥖`);
    expect(searchHtml).not.toContain("\u0007");
    expect(searchHtml).not.toContain("<template");

    const notFoundHtml = renderToStaticMarkup(MontraNotFound() as ReactElement);
    expect(notFoundHtml).toContain("Página não encontrada");
    expect(notFoundHtml).toContain("Voltar ao início");
    expect(notFoundHtml).not.toContain("<style");
  });
});
