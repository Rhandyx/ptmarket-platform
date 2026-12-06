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

const { formatBps, formatCents } = await import("../format/money");
const { parseLegalConfig, parseThemeConfig } = await import("./config");
const { normalizeCdnBase, resolveLogoUrl, resolveMediaUrl } = await import("./media");
const { fetchChannel, fetchChannelCategories } = await import("./channel");
const { Availability } = await import("../../components/storefront/Availability");
const { Price } = await import("../../components/storefront/Price");
const { ProductCard } = await import("../../components/storefront/ProductCard");
const { SponsorBadges } = await import("../../components/storefront/SponsorBadges");
const { StorefrontShell } = await import("../../components/storefront/StorefrontShell");
const { default: MontraLayout } = await import("../../app/(montra)/layout");

const norm = (s: string) => s.replace(/\u00a0|\u202f/g, " ");

describe("formatação monetária sem floats", () => {
  it.each([
    [1, "0,01 €"],
    [99, "0,99 €"],
    [100, "1,00 €"],
    [1290, "12,90 €"],
    [123456789, "1 234 567,89 €"],
  ])("formatCents(%i) → %s", (cents, expected) => {
    expect(norm(formatCents(cents))).toBe(expected);
  });

  it.each([
    [0, "0%"],
    [600, "6%"],
    [1300, "13%"],
    [2300, "23%"],
    [650, "6,5%"],
  ])("formatBps(%i) → %s", (bps, expected) => {
    expect(formatBps(bps)).toBe(expected);
  });

  it("recusa negativos e floats", () => {
    expect(() => formatCents(-1)).toThrow(RangeError);
    expect(() => formatCents(12.5)).toThrow(RangeError);
    expect(() => formatBps(-5)).toThrow(RangeError);
    expect(() => formatBps(6.5)).toThrow(RangeError);
  });
});

describe("<Price> nos 4 casos legais", () => {
  it("caso 1: preço simples sem Omnibus nem promoção", () => {
    const html = norm(renderToStaticMarkup(createElement(Price, { priceCents: 1290 })));
    expect(html).toContain("12,90 €");
    expect(html).toContain("IVA incluído");
    expect(html).not.toContain("<del");
    expect(html).not.toContain("desde ");
    expect(html.toLowerCase()).not.toContain("promoção");
  });

  it("caso 2: múltiplas variantes mostra 'desde'", () => {
    const html = norm(renderToStaticMarkup(createElement(Price, { priceCents: 1290, variantsCount: 3 })));
    expect(html).toContain("desde ");
    expect(html).toContain("12,90 €");
    expect(html).toContain("Preço atual desde 12,90 €.");
  });

  it("caso 3: Omnibus válido mostra <del>, texto visível de 30 dias e sr-only completo", () => {
    const html = norm(
      renderToStaticMarkup(createElement(Price, { priceCents: 1290, previousLowestCents: 1590 })),
    );
    expect(html).toContain("12,90 €");
    expect(html).toMatch(/<del[^>]*>15,90 €<\/del>/);
    expect(html).toContain("Preço mais baixo dos últimos 30 dias:");
    expect(html).toContain("Preço atual 12,90 €. Preço mais baixo dos últimos 30 dias: 15,90 €.");
    expect(html.toLowerCase()).not.toContain("promoção");
  });

  it("Omnibus não mostra <del> quando previousLowestCents <= priceCents", () => {
    const html = norm(
      renderToStaticMarkup(createElement(Price, { priceCents: 1590, previousLowestCents: 1590 })),
    );
    expect(html).not.toContain("<del");
    expect(html).not.toContain("Preço mais baixo dos últimos 30 dias");
  });

  it("caso 4: Art. 53.º CIVA mostra nota de isenção", () => {
    const html = norm(renderToStaticMarkup(createElement(Price, { priceCents: 850, vatExemptArt53: true })));
    expect(html).toContain("8,50 €");
    expect(html).toContain("IVA: regime de isenção (art. 53.º do CIVA)");
  });
});

describe("segurança de tema e URLs de imagens (CDN_PUBLIC_URL)", () => {
  it("normaliza CDN_PUBLIC_URL e rejeita valores inseguros", () => {
    expect(normalizeCdnBase("https://cdn.ptmarket.pt/")).toBe("https://cdn.ptmarket.pt");
    expect(normalizeCdnBase("https://localhost:8443/media/")).toBe("https://localhost:8443/media");
    expect(normalizeCdnBase("http://cdn.ptmarket.pt")).toBeNull();
    expect(normalizeCdnBase("https://u:p@cdn.ptmarket.pt")).toBeNull();
    expect(normalizeCdnBase("https://cdn.ptmarket.pt?x=1")).toBeNull();
  });

  it("combina CDN_PUBLIC_URL com caminho relativo e bloqueia URLs externos", () => {
    expect(resolveMediaUrl("lojas/42/prod-991.webp", "https://cdn.ptmarket.pt/")).toBe(
      "https://cdn.ptmarket.pt/lojas/42/prod-991.webp",
    );
    expect(resolveMediaUrl("lojas/42/prod-991.webp", undefined)).toBe("/media/lojas/42/prod-991.webp");
    expect(resolveMediaUrl("/media/logos/camara.webp", "https://cdn.ptmarket.pt")).toBe("/media/logos/camara.webp");
    expect(resolveMediaUrl("https://evil.invalid/img.webp", "https://cdn.ptmarket.pt")).toBeNull();
    expect(resolveMediaUrl("//evil.invalid/img.webp", "https://cdn.ptmarket.pt")).toBeNull();
    expect(resolveMediaUrl("javascript:alert(1)", "https://cdn.ptmarket.pt")).toBeNull();
    expect(resolveMediaUrl("lojas/../segredo.webp", "https://cdn.ptmarket.pt")).toBeNull();
    expect(resolveMediaUrl("/etc/passwd", "https://cdn.ptmarket.pt")).toBeNull();
  });

  it("aceita o URL absoluto da API (cartão 18) com CDN_PUBLIC_URL só origem (runtime, cartão 19)", () => {
    // Produção: a API e o Next têm a mesma origem.
    expect(resolveMediaUrl("https://cdn.ptmarket.pt/p/ab/card.webp", "https://cdn.ptmarket.pt")).toBe(
      "https://cdn.ptmarket.pt/p/ab/card.webp",
    );
    // Dev: a API usa https://localhost:3101/media e o Next só a origem.
    expect(resolveMediaUrl("https://localhost:3101/media/demo/broa-card.webp", "https://localhost:3101")).toBe(
      "https://localhost:3101/media/demo/broa-card.webp",
    );
    // Sem CDN configurada (ou outra origem), um URL absoluto nunca passa.
    expect(resolveMediaUrl("https://cdn.ptmarket.pt/p/ab/card.webp", undefined)).toBeNull();
    expect(resolveMediaUrl("https://cdn.ptmarket.pt.evil.pt/p/ab/card.webp", "https://cdn.ptmarket.pt")).toBeNull();
  });

  it("parseThemeConfig ignora cor inválida e logo_url externo", () => {
    expect(parseThemeConfig({ primary_color: "#0F4C81", logo_url: "/media/logo.webp" })).toEqual({
      primaryColor: "#0F4C81",
      logoUrl: "/media/logo.webp",
    });

    for (const badColor of ["red", "#fff", "#0F4C8G", "expression(1)", "#0F4C81; color:red"]) {
      expect(parseThemeConfig({ primary_color: badColor }).primaryColor).toBeNull();
    }

    for (const badLogo of ["https://evil.pt/a.png", "//evil.pt/a.png", "javascript:alert(1)", "/outro/a.png"]) {
      expect(resolveLogoUrl(badLogo, "https://cdn.ptmarket.pt")).toBeNull();
      expect(parseThemeConfig({ logo_url: badLogo }, "https://cdn.ptmarket.pt").logoUrl).toBeNull();
    }
  });

  it("parseLegalConfig aceita apenas https no Livro de Reclamações", () => {
    expect(
      parseLegalConfig({
        entity_name: "Município Teste",
        nif: "500000000",
        ral_entity: "CNIACC",
        livro_reclamacoes_url: "https://www.livroreclamacoes.pt/Inicio/",
      }),
    ).toMatchObject({
      entityName: "Município Teste",
      nif: "500000000",
      ralEntity: "CNIACC",
      livroReclamacoesUrl: "https://www.livroreclamacoes.pt/Inicio/",
    });
    expect(parseLegalConfig({ livro_reclamacoes_url: "javascript:alert(1)" }).livroReclamacoesUrl).toBeNull();
  });

  it("parseLegalConfig rejeita /\\evil.com, //evil.com e controlo em accessibility_statement_url", () => {
    expect(parseLegalConfig({ accessibility_statement_url: "/acessibilidade" }).accessibilityStatementUrl).toBe(
      "/acessibilidade",
    );
    expect(
      parseLegalConfig({ accessibility_statement_url: "https://exemplo.pt/acessibilidade" }).accessibilityStatementUrl,
    ).toBe("https://exemplo.pt/acessibilidade");

    for (const bad of [
      "/\\evil.com",
      "//evil.com",
      "/acessibilidade\n",
      "/a\u0000b",
      "/a/../b",
      "javascript:alert(1)",
      "http://exemplo.pt/acessibilidade",
    ]) {
      expect(parseLegalConfig({ accessibility_statement_url: bad }).accessibilityStatementUrl, bad).toBeNull();
    }
  });
});

describe("<SponsorBadges>, <Availability> e <ProductCard>", () => {
  it("selos mantêm a ordem exata da API e omitem <img> sem logo_key", () => {
    const html = renderToStaticMarkup(
      createElement(SponsorBadges, {
        badges: [
          { kind: "municipality", name: "Câmara A", slug: "camara-a", logo_key: "logos/a.webp" },
          { kind: "parish", name: "Junta B", slug: "junta-b", logo_key: null },
          { kind: "association", name: "Associação C", slug: "assoc-c", logo_key: "https://evil.pt/c.png" },
        ],
        cdnBase: "https://cdn.ptmarket.pt",
      }),
    );
    const idxA = html.indexOf("Câmara A");
    const idxB = html.indexOf("Junta B");
    const idxC = html.indexOf("Associação C");
    expect(idxA).toBeGreaterThan(-1);
    expect(idxA).toBeLessThan(idxB);
    expect(idxB).toBeLessThan(idxC);
    expect(html).toContain("Câmara Municipal");
    expect(html).toContain("Junta de Freguesia");
    expect(html).toContain("Associação");
    expect(html.match(/<img/g)).toHaveLength(1);
    expect(html).toContain('alt="Câmara A"');
    expect(html).toContain('src="https://cdn.ptmarket.pt/logos/a.webp"');
  });

  it("disponibilidade mostra apenas Disponível ou Esgotado", () => {
    expect(renderToStaticMarkup(createElement(Availability, { inStock: true }))).toContain("Disponível");
    expect(renderToStaticMarkup(createElement(Availability, { inStock: false }))).toContain("Esgotado");
  });

  it("<ProductCard> tem 1 <article>, 1 única ligação principal e marcador tipográfico sem imagem", () => {
    const html = renderToStaticMarkup(
      createElement(ProductCard, {
        product: {
          id: "0194b1a0-0001-7000-8000-000000000001",
          title: "Broa de Milho Tradicional",
          image: null,
          in_stock: true,
          price_from_cents: 320,
          previous_lowest_cents: null,
          variants_count: 1,
          vat_exempt_art53: false,
          vat_rate_bps: 600,
          store: {
            name: "Padaria Central",
            slug: "padaria-central",
            badges: [{ kind: "municipality", name: "Câmara X", slug: "camara-x", logo_key: null }],
          },
        },
      }),
    );
    expect(html.match(/<article/g)).toHaveLength(1);
    expect(html.match(/<a /g)).toHaveLength(1);
    expect(html).toContain('href="/produto/0194b1a0-0001-7000-8000-000000000001"');
    expect(html).not.toContain("<img");
    expect(html).toContain("Disponível");
  });
});

describe("canal pelo Host e (montra)/layout.tsx", () => {
  let calls: Request[] = [];

  beforeEach(() => {
    calls = [];
    process.env.API_INTERNAL_URL = "http://api:8080";
    process.env.INTERNAL_PROXY_TOKEN = "t".repeat(32);
    process.env.PLATFORM_ADMIN_HOST = "admin.ptmarket.pt";
    state.incoming = new Headers({ host: "lojaportugal.pt", "x-nonce": "nonce-123" });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  function stubApi(routes: Record<string, { status: number; body?: unknown }>) {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: Request) => {
        calls.push(input);
        const r = routes[new URL(input.url).pathname];
        if (!r) return new Response(null, { status: 404 });
        return new Response(r.body === undefined ? null : JSON.stringify(r.body), {
          status: r.status,
          headers: r.body === undefined ? undefined : { "content-type": "application/json" },
        });
      }),
    );
  }

  it("Host do painel (PLATFORM_ADMIN_HOST) → notFound() sem chamar a API", async () => {
    stubApi({});
    state.incoming = new Headers({ host: "admin.ptmarket.pt" });
    await expect(fetchChannel(state.incoming)).rejects.toBeInstanceOf(NotFound);
    await expect(MontraLayout({ children: createElement("p", null, "ola") })).rejects.toBeInstanceOf(NotFound);
    expect(calls).toHaveLength(0);
  });

  it("API 404 → notFound()", async () => {
    stubApi({ "/api/v1/tenant": { status: 404 } });
    await expect(fetchChannel(state.incoming)).rejects.toBeInstanceOf(NotFound);
  });

  it("canal válido aplica data-template, <style nonce> só com cor válida e rodapé legal", async () => {
    stubApi({
      "/api/v1/tenant": {
        status: 200,
        body: {
          slug: "barcelos",
          name: "Mercado de Barcelos",
          tenant_type: "municipal",
          country_code: "PT",
          currency: "EUR",
          template_layout: "bairro",
          theme_config: { primary_color: "#A33B12", logo_url: "/media/barcelos.webp" },
          legal_config: {
            entity_name: "Município de Barcelos",
            nif: "505584760",
            ral_entity: "CIAB",
            livro_reclamacoes_url: "https://www.livroreclamacoes.pt/Inicio/",
          },
        },
      },
      "/api/v1/catalog/categories": {
        status: 200,
        body: [{ id: "c1", name: "Mercearia", slug: "mercearia", has_products: true }],
      },
    });

    const tree = (await MontraLayout({ children: createElement("p", null, "Conteúdo") })) as ReactElement;
    const html = renderToStaticMarkup(tree);
    expect(html).toContain('data-template="bairro"');
    expect(html).toContain('<style nonce="nonce-123">');
    expect(html).toContain("--brand-accent: #A33B12");
    expect(html).toContain("Saltar para o conteúdo");
    expect(html).toContain('role="search"');
    expect(html).toContain("Município de Barcelos");
    expect(html).toContain("NIF 505584760");
    expect(html).toContain("Livro de Reclamações");

    const categories = await fetchChannelCategories(state.incoming);
    expect(categories).toHaveLength(1);
  });

  it("StorefrontShell omite <style> quando primary_color é inválido", () => {
    const html = renderToStaticMarkup(
      createElement(
        StorefrontShell,
        {
          channel: {
            slug: "canal",
            name: "Canal Teste",
            tenant_type: "niche",
            country_code: "PT",
            currency: "EUR",
            template_layout: "editorial",
            theme_config: { primary_color: "red; } body { display:none" } as unknown as never,
            legal_config: {} as unknown as never,
          },
          categories: [],
          nonce: "n1",
        },
        createElement("p", null, "Corpo"),
      ),
    );
    expect(html).toContain('data-template="editorial"');
    expect(html).not.toContain("<style");
  });
});
