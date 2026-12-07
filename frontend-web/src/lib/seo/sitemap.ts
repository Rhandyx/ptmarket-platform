import "server-only";
import type { MetadataRoute } from "next";
import { sanitizeCursor } from "../../app/(montra)/catalog";
import { isUuid, isValidSlug } from "../../app/(montra)/produto/[id]/helpers";
import type { createServerApi } from "../api/server";
import {
  resolveVerifiedTenant,
  type HeaderSource,
  type ResolveTenantOptions,
} from "./tenant-origin";

export const MAX_URLS_PER_SITEMAP = 50_000;
export const SITEMAP_PAGE_LIMIT = 48;
export const DEFAULT_MAX_PAGES_PER_COLLECTION = 2_000;
export const DEFAULT_MAX_TOTAL_URLS = 200_000;

export type SitemapCollectOptions = {
  pageSize?: number;
  maxPagesPerCollection?: number;
  maxTotalUrls?: number;
};

export type SitemapOptions = ResolveTenantOptions &
  SitemapCollectOptions & {
    maxUrlsPerSitemap?: number;
  };

export type SitemapDocument =
  | { kind: "urlset"; xml: string; verified: boolean }
  | { kind: "index"; xml: string; chunks: number; verified: true };

export type SitemapChunkResult =
  | { status: 200; xml: string; verified: boolean }
  | { status: 404 };

type ServerApi = ReturnType<typeof createServerApi>;

const SITEMAP_CHUNK_ID_RE = /^(?:0|[1-9]\d{0,2})\.xml$/;

export function escapeXml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

export function renderUrlsetXml(urls: readonly string[]): string {
  const entries = urls.map((u) => `  <url>\n    <loc>${escapeXml(u)}</loc>\n  </url>`).join("\n");
  const body = entries ? `\n${entries}\n` : "\n";
  return `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">${body}</urlset>\n`;
}

export function renderSitemapIndexXml(locs: readonly string[]): string {
  const entries = locs.map((loc) => `  <sitemap>\n    <loc>${escapeXml(loc)}</loc>\n  </sitemap>`).join("\n");
  const body = entries ? `\n${entries}\n` : "\n";
  return `<?xml version="1.0" encoding="UTF-8"?>\n<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">${body}</sitemapindex>\n`;
}

/**
 * Regras de `robots.txt` por `Host`:
 * - Host desconhecido, inválido ou host de admin → `Disallow: /` sem `Sitemap`.
 * - Tenant confirmado pela API (`200`) → permite montra pública, bloqueia `/painel` e anuncia `<origem>/sitemap.xml`.
 */
export async function buildRobotsConfig(
  incoming: HeaderSource,
  opts: ResolveTenantOptions = {},
): Promise<MetadataRoute.Robots> {
  const verified = await resolveVerifiedTenant(incoming, opts);
  if (!verified) {
    return {
      rules: {
        userAgent: "*",
        disallow: "/",
      },
    };
  }
  return {
    rules: {
      userAgent: "*",
      allow: "/",
      disallow: ["/painel", "/api/", "/design-system", "/pesquisa"],
    },
    sitemap: `${verified.origin}/sitemap.xml`,
  };
}

/** Recolhe URLs canónicos (sem query strings e nunca `/painel`) percorrendo cursores com teto. */
export async function collectTenantSitemapUrls(
  api: ServerApi,
  origin: string,
  opts: SitemapCollectOptions = {},
): Promise<string[]> {
  const pageSize = Math.min(SITEMAP_PAGE_LIMIT, Math.max(1, opts.pageSize ?? SITEMAP_PAGE_LIMIT));
  const maxPages = Math.max(1, opts.maxPagesPerCollection ?? DEFAULT_MAX_PAGES_PER_COLLECTION);
  const maxTotal = Math.max(1, opts.maxTotalUrls ?? DEFAULT_MAX_TOTAL_URLS);

  const urls = new Set<string>();
  const addPath = (path: string): boolean => {
    if (urls.size >= maxTotal) return false;
    if (!path.startsWith("/") || path.includes("?") || path.includes("#")) return true;
    if (path === "/painel" || path.startsWith("/painel/")) return true;
    urls.add(`${origin}${path}`);
    return urls.size < maxTotal;
  };

  if (!addPath("/")) return [...urls];
  if (!addPath("/lojas")) return [...urls];

  try {
    const { data: categories } = await api.GET("/api/v1/catalog/categories");
    for (const c of categories ?? []) {
      if (!c.has_products || !isValidSlug(c.slug)) continue;
      if (!addPath(`/categoria/${encodeURIComponent(c.slug)}`)) return [...urls];
    }
  } catch {
    // Falha parcial numa coleção não impede devolver os restantes URLs válidos.
  }

  // Lojas (paginação por cursor com deteção de ciclo e teto).
  try {
    const seenCursors = new Set<string>();
    let cursor: string | undefined;
    for (let page = 0; page < maxPages && urls.size < maxTotal; page++) {
      const { data } = await api.GET("/api/v1/catalog/stores", {
        params: {
          query: {
            ...(cursor ? { cursor } : {}),
            limit: pageSize,
          },
        },
      });
      const items = data?.items ?? [];
      for (const store of items) {
        if (!isValidSlug(store.slug)) continue;
        if (!addPath(`/loja/${encodeURIComponent(store.slug)}`)) return [...urls];
      }
      const next = sanitizeCursor(data?.next_cursor);
      if (!next || seenCursors.has(next)) break;
      seenCursors.add(next);
      cursor = next;
    }
  } catch {
    // Continua para os produtos se a listagem de lojas falhar.
  }

  // Produtos (paginação por cursor com deteção de ciclo e teto).
  try {
    const seenCursors = new Set<string>();
    let cursor: string | undefined;
    for (let page = 0; page < maxPages && urls.size < maxTotal; page++) {
      const { data } = await api.GET("/api/v1/catalog/products", {
        params: {
          query: {
            ...(cursor ? { cursor } : {}),
            limit: pageSize,
          },
        },
      });
      const items = data?.items ?? [];
      for (const product of items) {
        if (!isUuid(product.id)) continue;
        if (!addPath(`/produto/${encodeURIComponent(product.id)}`)) return [...urls];
      }
      const next = sanitizeCursor(data?.next_cursor);
      if (!next || seenCursors.has(next)) break;
      seenCursors.add(next);
      cursor = next;
    }
  } catch {
    // Devolve o que já foi recolhido com segurança.
  }

  return [...urls];
}

export async function buildSitemapDocument(
  incoming: HeaderSource,
  opts: SitemapOptions = {},
): Promise<SitemapDocument> {
  const verified = await resolveVerifiedTenant(incoming, opts);
  if (!verified) {
    return { kind: "urlset", xml: renderUrlsetXml([]), verified: false };
  }

  const maxPerSitemap = Math.max(1, opts.maxUrlsPerSitemap ?? MAX_URLS_PER_SITEMAP);
  const urls = await collectTenantSitemapUrls(verified.api, verified.origin, opts);

  if (urls.length <= maxPerSitemap) {
    return { kind: "urlset", xml: renderUrlsetXml(urls), verified: true };
  }

  const chunks = Math.ceil(urls.length / maxPerSitemap);
  const locs = Array.from({ length: chunks }, (_, i) => `${verified.origin}/sitemap/${i}.xml`);
  return {
    kind: "index",
    xml: renderSitemapIndexXml(locs),
    chunks,
    verified: true,
  };
}

export async function buildSitemapChunkDocument(
  incoming: HeaderSource,
  rawId: string,
  opts: SitemapOptions = {},
): Promise<SitemapChunkResult> {
  if (!SITEMAP_CHUNK_ID_RE.test(rawId)) {
    return { status: 404 };
  }
  const index = Number(rawId.slice(0, -4));
  const verified = await resolveVerifiedTenant(incoming, opts);
  if (!verified) {
    return { status: 200, xml: renderUrlsetXml([]), verified: false };
  }

  const maxPerSitemap = Math.max(1, opts.maxUrlsPerSitemap ?? MAX_URLS_PER_SITEMAP);
  const configuredMaxTotal = Math.max(1, opts.maxTotalUrls ?? DEFAULT_MAX_TOTAL_URLS);
  const neededLimit = (index + 1) * maxPerSitemap;
  if (index * maxPerSitemap >= configuredMaxTotal) {
    return { status: 404 };
  }

  const urls = await collectTenantSitemapUrls(verified.api, verified.origin, {
    ...opts,
    maxTotalUrls: Math.min(configuredMaxTotal, neededLimit),
  });
  const slice = urls.slice(index * maxPerSitemap, neededLimit);
  if (index > 0 && slice.length === 0) {
    return { status: 404 };
  }
  return { status: 200, xml: renderUrlsetXml(slice), verified: true };
}
