import { beforeEach, describe, expect, it, vi } from "vitest";
import type { TenantInfo } from "../api";

vi.mock("server-only", () => ({}));
const {
  buildRobotsConfig,
  buildSitemapChunkDocument,
  buildSitemapDocument,
  resetSitemapCacheForTests,
} = await import("./sitemap");

beforeEach(() => resetSitemapCacheForTests());
const { isAdminHost, parseCanonicalOrigin, resolveVerifiedTenant } = await import("./tenant-origin");

const TENANT_A: TenantInfo = {
  slug: "lojaportugal",
  name: "Loja Portugal",
  tenant_type: "national_portal",
  country_code: "PT",
  currency: "EUR",
  template_layout: "editorial",
  theme_config: {},
  legal_config: {},
};

const TENANT_B: TenantInfo = {
  slug: "braga-local",
  name: "Braga Local",
  tenant_type: "municipal",
  country_code: "PT",
  currency: "EUR",
  template_layout: "bairro",
  theme_config: {},
  legal_config: {},
};

const UUID_1 = "01950000-0000-7000-8000-000000000001";
const UUID_2 = "01950000-0000-7000-8000-000000000002";
const UUID_3 = "01950000-0000-7000-8000-000000000003";
const UUID_4 = "01950000-0000-7000-8000-000000000004";

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function makeMultiTenantFetch() {
  const seenRequests: Array<{ host: string | null; cookie: string | null; path: string }> = [];
  const fetchMock = vi.fn<typeof fetch>(async (input) => {
    const req = input as Request;
    const url = new URL(req.url);
    const forwardedHost = req.headers.get("x-forwarded-host");
    seenRequests.push({
      host: forwardedHost,
      cookie: req.headers.get("cookie"),
      path: `${url.pathname}${url.search}`,
    });

    if (forwardedHost === "lojaportugal.pt") {
      if (url.pathname === "/api/v1/tenant") return jsonResponse(TENANT_A);
      if (url.pathname === "/api/v1/catalog/categories") {
        return jsonResponse([
          { id: UUID_1, slug: "padaria", name: "Padaria", parent_id: null, has_products: true },
          { id: UUID_2, slug: "vazia", name: "Vazia", parent_id: null, has_products: false },
        ]);
      }
      if (url.pathname === "/api/v1/catalog/stores") {
        const cursor = url.searchParams.get("cursor");
        if (!cursor) {
          return jsonResponse({
            items: [{ slug: "forno-antigo", name: "Forno Antigo", badges: [], is_vacation_mode: false, shipping_scope: "national" }],
            next_cursor: "s2",
          });
        }
        if (cursor === "s2") {
          return jsonResponse({
            items: [{ slug: "mercearia-central", name: "Mercearia Central", badges: [], is_vacation_mode: false, shipping_scope: "local_only" }],
            next_cursor: null,
          });
        }
      }
      if (url.pathname === "/api/v1/catalog/products") {
        const cursor = url.searchParams.get("cursor");
        if (!cursor) {
          return jsonResponse({
            items: [{ id: UUID_1, title: "Pão", in_stock: true, price_from_cents: 150, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 600, store: { name: "Forno", slug: "forno-antigo", badges: [] } }],
            next_cursor: "p2",
          });
        }
        if (cursor === "p2") {
          return jsonResponse({
            items: [
              { id: UUID_2, title: "Broa", in_stock: true, price_from_cents: 250, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 600, store: { name: "Forno", slug: "forno-antigo", badges: [] } },
              { id: UUID_1, title: "Pão repetido", in_stock: true, price_from_cents: 150, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 600, store: { name: "Forno", slug: "forno-antigo", badges: [] } },
            ],
            next_cursor: null,
          });
        }
      }
    }

    if (forwardedHost === "braga-local.pt") {
      if (url.pathname === "/api/v1/tenant") return jsonResponse(TENANT_B);
      if (url.pathname === "/api/v1/catalog/categories") return jsonResponse([]);
      if (url.pathname === "/api/v1/catalog/stores") {
        return jsonResponse({
          items: [{ slug: "loja-braga", name: "Loja Braga", badges: [], is_vacation_mode: false, shipping_scope: "local_only" }],
          next_cursor: null,
        });
      }
      if (url.pathname === "/api/v1/catalog/products") {
        return jsonResponse({
          items: [{ id: UUID_3, title: "Vinho Verde", in_stock: true, price_from_cents: 790, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "Loja Braga", slug: "loja-braga", badges: [] } }],
          next_cursor: null,
        });
      }
    }

    return jsonResponse({ code: "not_found", message: "desconhecido" }, 404);
  });

  return { fetchMock, seenRequests };
}

const API_OPTS = {
  baseUrl: "http://api:8080",
  internalToken: "tok",
  adminHost: "admin.ptmarket.pt",
};

describe("tenant-origin", () => {
  it("valida Host e força sempre https://", () => {
    expect(parseCanonicalOrigin("LojaPortugal.pt")).toBe("https://lojaportugal.pt");
    expect(parseCanonicalOrigin("loja.pt.")).toBe("https://loja.pt");
    expect(parseCanonicalOrigin("localhost:3000")).toBe("https://localhost:3000");
    expect(parseCanonicalOrigin("[::1]:3000")).toBe("https://[::1]:3000");
    expect(parseCanonicalOrigin("")).toBeNull();
    expect(parseCanonicalOrigin("evil.com/path")).toBeNull();
    expect(parseCanonicalOrigin("user@evil.com")).toBeNull();
    expect(parseCanonicalOrigin("evil.com?x=1")).toBeNull();
    expect(parseCanonicalOrigin("evil.com:0")).toBeNull();
    expect(parseCanonicalOrigin("evil.com:99999")).toBeNull();
  });

  it("reconhece admin.ptmarket.pt e PLATFORM_ADMIN_HOST personalizado", () => {
    expect(isAdminHost("admin.ptmarket.pt", undefined)).toBe(true);
    expect(isAdminHost("ADMIN.PTMARKET.PT:443", undefined)).toBe(true);
    expect(isAdminHost("painel.custom.pt", "painel.custom.pt")).toBe(true);
    expect(isAdminHost("lojaportugal.pt", "painel.custom.pt")).toBe(false);
  });

  it("ignora X-Forwarded-Host, Origin e Cookie na verificação do tenant", async () => {
    const { fetchMock, seenRequests } = makeMultiTenantFetch();
    const spoofed = new Headers({
      host: "desconhecido.pt",
      "x-forwarded-host": "lojaportugal.pt",
      origin: "https://lojaportugal.pt",
      cookie: "__Host-ptm_session=secreto",
    });
    const res = await resolveVerifiedTenant(spoofed, { ...API_OPTS, fetch: fetchMock });
    expect(res).toBeNull();
    expect(seenRequests[0]?.host).toBe("desconhecido.pt");
    expect(seenRequests[0]?.cookie).toBeNull();

    const spoofedValid = new Headers({
      host: "lojaportugal.pt",
      "x-forwarded-host": "braga-local.pt",
      origin: "https://braga-local.pt",
      cookie: "__Host-ptm_session=secreto",
    });
    const resValid = await resolveVerifiedTenant(spoofedValid, { ...API_OPTS, fetch: fetchMock });
    expect(resValid?.origin).toBe("https://lojaportugal.pt");
    expect(resValid?.tenant.slug).toBe("lojaportugal");
    expect(seenRequests[1]?.host).toBe("lojaportugal.pt");
    expect(seenRequests[1]?.cookie).toBeNull();
  });
});

describe("robots.ts", () => {
  it("tenant válido permite montra, bloqueia /painel e aponta para <origem>/sitemap.xml", async () => {
    const { fetchMock } = makeMultiTenantFetch();
    const robots = await buildRobotsConfig(
      new Headers({ host: "lojaportugal.pt", "x-forwarded-host": "braga-local.pt" }),
      { ...API_OPTS, fetch: fetchMock },
    );
    expect(robots.sitemap).toBe("https://lojaportugal.pt/sitemap.xml");
    expect(robots.rules).toEqual({
      userAgent: "*",
      allow: "/",
      disallow: ["/painel", "/api/", "/design-system", "/pesquisa"],
    });
  });

  it.each([
    ["admin.ptmarket.pt (mesmo sem env)", new Headers({ host: "admin.ptmarket.pt" }), undefined],
    ["PLATFORM_ADMIN_HOST personalizado", new Headers({ host: "ops.exemplo.pt" }), "ops.exemplo.pt"],
    ["host desconhecido (404)", new Headers({ host: "desconhecido.pt" }), "admin.ptmarket.pt"],
    ["host inválido", new Headers({ host: "bad host" }), "admin.ptmarket.pt"],
    ["sem host", new Headers(), "admin.ptmarket.pt"],
  ])("%s → Disallow: / e sem sitemap", async (_label, headers, adminHost) => {
    const { fetchMock } = makeMultiTenantFetch();
    const robots = await buildRobotsConfig(headers, { ...API_OPTS, adminHost, fetch: fetchMock });
    expect(robots.sitemap).toBeUndefined();
    expect(robots.rules).toEqual({ userAgent: "*", disallow: "/" });
  });

  it("erro 500 ou timeout da API fecha com Disallow: /", async () => {
    const errFetch = vi.fn<typeof fetch>(async () => jsonResponse({ code: "internal" }, 500));
    const r500 = await buildRobotsConfig(new Headers({ host: "lojaportugal.pt" }), { ...API_OPTS, fetch: errFetch });
    expect(r500.sitemap).toBeUndefined();
    expect(r500.rules).toEqual({ userAgent: "*", disallow: "/" });

    const timeoutFetch = vi.fn<typeof fetch>(async () => {
      throw new DOMException("timed out", "TimeoutError");
    });
    const rTimeout = await buildRobotsConfig(new Headers({ host: "lojaportugal.pt" }), {
      ...API_OPTS,
      fetch: timeoutFetch,
    });
    expect(rTimeout.sitemap).toBeUndefined();
    expect(rTimeout.rules).toEqual({ userAgent: "*", disallow: "/" });
  });
});

describe("sitemap multi-tenant", () => {
  it("host desconhecido ou admin devolve urlset vazio e verified=false", async () => {
    const { fetchMock } = makeMultiTenantFetch();
    const unknown = await buildSitemapDocument(new Headers({ host: "nao-existe.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
    });
    expect(unknown.verified).toBe(false);
    expect(unknown.kind).toBe("urlset");
    expect(unknown.xml).not.toContain("<url>");

    const admin = await buildSitemapDocument(new Headers({ host: "admin.ptmarket.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
    });
    expect(admin.verified).toBe(false);
    expect(admin.xml).not.toContain("<url>");
  });

  it("tenant válido inclui home, /lojas, categorias com produtos, lojas e produtos por cursor", async () => {
    const { fetchMock } = makeMultiTenantFetch();
    const doc = await buildSitemapDocument(new Headers({ host: "lojaportugal.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
    });
    expect(doc.verified).toBe(true);
    expect(doc.kind).toBe("urlset");
    const locs = Array.from(doc.xml.matchAll(/<loc>([^<]+)<\/loc>/g), (m) => m[1]);
    expect(locs).toEqual([
      "https://lojaportugal.pt/",
      "https://lojaportugal.pt/lojas",
      "https://lojaportugal.pt/categoria/padaria",
      "https://lojaportugal.pt/loja/forno-antigo",
      "https://lojaportugal.pt/loja/mercearia-central",
      `https://lojaportugal.pt/produto/${UUID_1}`,
      `https://lojaportugal.pt/produto/${UUID_2}`,
    ]);
    for (const loc of locs) {
      expect(loc).toMatch(/^https:\/\/lojaportugal\.pt\//);
      expect(loc).not.toContain("?");
      expect(loc).not.toContain("/painel");
    }
    expect(doc.xml).not.toContain("vazia");
  });

  it("isola estritamente pedidos consecutivos entre tenants distintos", async () => {
    const { fetchMock } = makeMultiTenantFetch();
    const docA = await buildSitemapDocument(new Headers({ host: "lojaportugal.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
    });
    const docB = await buildSitemapDocument(new Headers({ host: "braga-local.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
    });
    expect(docA.xml).toContain("https://lojaportugal.pt/loja/forno-antigo");
    expect(docA.xml).not.toContain("braga-local.pt");
    expect(docB.xml).toContain("https://braga-local.pt/loja/loja-braga");
    expect(docB.xml).toContain(`https://braga-local.pt/produto/${UUID_3}`);
    expect(docB.xml).not.toContain("lojaportugal.pt");
    expect(docB.xml).not.toContain("forno-antigo");
  });

  it("deteta ciclo de cursor e respeita teto de páginas", async () => {
    let productCalls = 0;
    const loopFetch = vi.fn<typeof fetch>(async (input) => {
      const url = new URL((input as Request).url);
      if (url.pathname === "/api/v1/tenant") return jsonResponse(TENANT_A);
      if (url.pathname === "/api/v1/catalog/categories") return jsonResponse([]);
      if (url.pathname === "/api/v1/catalog/stores") {
        return jsonResponse({ items: [], next_cursor: "loop" });
      }
      if (url.pathname === "/api/v1/catalog/products") {
        productCalls += 1;
        return jsonResponse({
          items: [{ id: `01950000-0000-7000-8000-00000000001${productCalls}`, title: "P", in_stock: true, price_from_cents: 100, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "S", slug: "s", badges: [] } }],
          next_cursor: `next-${productCalls}`,
        });
      }
      return jsonResponse({}, 404);
    });

    const doc = await buildSitemapDocument(new Headers({ host: "lojaportugal.pt" }), {
      ...API_OPTS,
      fetch: loopFetch,
      maxPagesPerCollection: 2,
    });
    expect(doc.verified).toBe(true);
    expect(productCalls).toBe(2);
    expect(doc.xml).toContain("01950000-0000-7000-8000-000000000011");
    expect(doc.xml).toContain("01950000-0000-7000-8000-000000000012");
  });

  it("acima de maxUrlsPerSitemap gera sitemapindex e chunks paginados", async () => {
    const bigFetch = vi.fn<typeof fetch>(async (input) => {
      const url = new URL((input as Request).url);
      if (url.pathname === "/api/v1/tenant") return jsonResponse(TENANT_A);
      if (url.pathname === "/api/v1/catalog/categories") {
        return jsonResponse([
          { id: UUID_1, slug: "cat-1", name: "Cat 1", parent_id: null, has_products: true },
        ]);
      }
      if (url.pathname === "/api/v1/catalog/stores") {
        return jsonResponse({
          items: [{ slug: "loja-1", name: "Loja 1", badges: [], is_vacation_mode: false, shipping_scope: "national" }],
          next_cursor: null,
        });
      }
      if (url.pathname === "/api/v1/catalog/products") {
        return jsonResponse({
          items: [
            { id: UUID_1, title: "P1", in_stock: true, price_from_cents: 100, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "L", slug: "loja-1", badges: [] } },
            { id: UUID_2, title: "P2", in_stock: true, price_from_cents: 100, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "L", slug: "loja-1", badges: [] } },
            { id: UUID_3, title: "P3", in_stock: true, price_from_cents: 100, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "L", slug: "loja-1", badges: [] } },
            { id: UUID_4, title: "P4", in_stock: true, price_from_cents: 100, variants_count: 1, vat_exempt_art53: false, vat_rate_bps: 2300, store: { name: "L", slug: "loja-1", badges: [] } },
          ],
          next_cursor: null,
        });
      }
      return jsonResponse({}, 404);
    });

    const opts = { ...API_OPTS, fetch: bigFetch, maxUrlsPerSitemap: 4 };
    const indexDoc = await buildSitemapDocument(new Headers({ host: "lojaportugal.pt" }), opts);
    expect(indexDoc.kind).toBe("index");
    if (indexDoc.kind !== "index") throw new Error("esperado sitemapindex");
    expect(indexDoc.chunks).toBe(2);
    expect(indexDoc.xml).toContain("<sitemapindex");
    expect(indexDoc.xml).toContain("<loc>https://lojaportugal.pt/sitemap/0.xml</loc>");
    expect(indexDoc.xml).toContain("<loc>https://lojaportugal.pt/sitemap/1.xml</loc>");

    const chunk0 = await buildSitemapChunkDocument(new Headers({ host: "lojaportugal.pt" }), "0.xml", opts);
    expect(chunk0.status).toBe(200);
    if (chunk0.status !== 200) throw new Error("esperado 200");
    expect(Array.from(chunk0.xml.matchAll(/<loc>/g))).toHaveLength(4);

    const chunk1 = await buildSitemapChunkDocument(new Headers({ host: "lojaportugal.pt" }), "1.xml", opts);
    expect(chunk1.status).toBe(200);
    if (chunk1.status !== 200) throw new Error("esperado 200");
    expect(Array.from(chunk1.xml.matchAll(/<loc>/g))).toHaveLength(4);

    expect(await buildSitemapChunkDocument(new Headers({ host: "lojaportugal.pt" }), "2.xml", opts)).toEqual({
      status: 404,
    });
    expect(await buildSitemapChunkDocument(new Headers({ host: "lojaportugal.pt" }), "abc.xml", opts)).toEqual({
      status: 404,
    });
    expect(await buildSitemapChunkDocument(new Headers({ host: "lojaportugal.pt" }), "../0.xml", opts)).toEqual({
      status: 404,
    });
  });
});

describe("sitemap anti-DoS (cache por origem e orçamento de tempo)", () => {
  it("pedidos simultâneos e repetidos partilham uma só recolha; chunks não repercorrem o catálogo", async () => {
    const { fetchMock, seenRequests } = makeMultiTenantFetch();
    const opts = { ...API_OPTS, fetch: fetchMock };
    const host = () => new Headers({ host: "lojaportugal.pt" });
    const docs = await Promise.all(Array.from({ length: 10 }, () => buildSitemapDocument(host(), opts)));
    await buildSitemapDocument(host(), opts);
    await buildSitemapChunkDocument(host(), "0.xml", opts);
    for (const d of docs) expect(d.xml).toBe(docs[0]!.xml);
    const catalogCalls = seenRequests.filter((r) => r.path.startsWith("/api/v1/catalog/"));
    // 1 categorias + 2 páginas de lojas + 2 páginas de produtos, uma única vez.
    expect(catalogCalls).toHaveLength(5);
    // Outro tenant tem a sua própria entrada (sem mistura).
    const docB = await buildSitemapDocument(new Headers({ host: "braga-local.pt" }), opts);
    expect(docB.xml).toContain("https://braga-local.pt/loja/loja-braga");
    expect(docB.xml).not.toContain("lojaportugal.pt");
  });

  it("orçamento de tempo esgotado para de paginar e devolve o recolhido", async () => {
    const { fetchMock, seenRequests } = makeMultiTenantFetch();
    const doc = await buildSitemapDocument(new Headers({ host: "lojaportugal.pt" }), {
      ...API_OPTS,
      fetch: fetchMock,
      budgetMs: 0,
    });
    expect(doc.verified).toBe(true);
    expect(seenRequests.some((r) => r.path.startsWith("/api/v1/catalog/stores"))).toBe(false);
    expect(seenRequests.some((r) => r.path.startsWith("/api/v1/catalog/products"))).toBe(false);
    expect(doc.xml).toContain("<loc>https://lojaportugal.pt/</loc>");
  });
});
