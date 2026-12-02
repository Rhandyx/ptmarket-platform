import "server-only";
import { notFound } from "next/navigation";
import { ApiError } from "../../lib/api";
import type { components } from "../../lib/api/schema";
import { createServerApi, type ServerApiOptions } from "../../lib/api/server";
import { isPlatformAdminHost } from "../../lib/platform-host";

export type Category = components["schemas"]["Category"];
export type ProductCard = components["schemas"]["ProductCard"];
export type ProductList = components["schemas"]["ProductList"];
export type StoreCard = components["schemas"]["StoreCard"];
export type StoreList = components["schemas"]["StoreList"];
export type TenantInfo = components["schemas"]["TenantInfo"];

type HeaderSource = { get(name: string): string | null };

const SLUG_RE = /^[a-z0-9-]{1,64}$/;
const HOST_RE = /^(?:[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\.?|\[[0-9a-f:.]+\])(?::\d{1,5})?$/;
const MAX_CURSOR_LEN = 512;

export const CATALOG_PAGE_LIMIT = 24;

export function sanitizeCursor(raw: string | null | undefined): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > MAX_CURSOR_LEN || /[\s\u0000-\u001f\u007f]/.test(trimmed)) {
    return null;
  }
  return trimmed;
}

export function isValidSlug(slug: string): boolean {
  return SLUG_RE.test(slug);
}

export function singleQueryParam(v: string | string[] | undefined): string | null {
  return typeof v === "string" ? v : null;
}

export function buildCanonicalUrl(incoming: HeaderSource, pathname: string): string | undefined {
  const host = incoming.get("host")?.trim().toLowerCase();
  if (!host || !HOST_RE.test(host)) return undefined;
  const cleanPath = pathname.startsWith("/") ? pathname : `/${pathname}`;
  return `https://${host}${cleanPath}`;
}

export type CatalogProductsResult =
  | { kind: "ok"; data: ProductList; cursorReset: boolean }
  | { kind: "rate_limited" }
  | { kind: "unavailable" };

export type ProductsQuery = {
  category?: string;
  store?: string;
  entity?: string;
  q?: string;
  cursor?: string | null;
  limit?: number;
};

export async function fetchProductsPage(
  incoming: HeaderSource,
  query: ProductsQuery,
  opts: ServerApiOptions = {},
): Promise<CatalogProductsResult> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  const initialCursor = sanitizeCursor(query.cursor);
  const runQuery = (cursor?: string) =>
    api.GET("/api/v1/catalog/products", {
      params: {
        query: {
          ...(query.category ? { category: query.category } : {}),
          ...(query.store ? { store: query.store } : {}),
          ...(query.entity ? { entity: query.entity } : {}),
          ...(query.q ? { q: query.q } : {}),
          ...(cursor ? { cursor } : {}),
          limit: query.limit ?? CATALOG_PAGE_LIMIT,
        },
      },
    });

  try {
    const { data } = await runQuery(initialCursor ?? undefined);
    if (!data) return { kind: "unavailable" };
    return { kind: "ok", data, cursorReset: false };
  } catch (err) {
    if (err instanceof ApiError) {
      if (err.status === 404) notFound();
      if ((err.status === 400 || err.status === 422) && initialCursor) {
        try {
          const { data } = await runQuery(undefined);
          if (!data) return { kind: "unavailable" };
          return { kind: "ok", data, cursorReset: true };
        } catch (retryErr) {
          if (retryErr instanceof ApiError) {
            if (retryErr.status === 404) notFound();
            if (retryErr.status === 429) return { kind: "rate_limited" };
          }
          return { kind: "unavailable" };
        }
      }
      if (err.status === 429) return { kind: "rate_limited" };
      if (err.status === 400 || err.status === 422) return { kind: "ok", data: { items: [], next_cursor: null }, cursorReset: false };
    }
    return { kind: "unavailable" };
  }
}

export type CatalogStoresResult =
  | { kind: "ok"; data: StoreList; cursorReset: boolean }
  | { kind: "unavailable" };

export async function fetchStoresPage(
  incoming: HeaderSource,
  query: { entity?: string; cursor?: string | null; limit?: number } = {},
  opts: ServerApiOptions = {},
): Promise<CatalogStoresResult> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  const initialCursor = sanitizeCursor(query.cursor);
  const runQuery = (cursor?: string) =>
    api.GET("/api/v1/catalog/stores", {
      params: {
        query: {
          ...(query.entity ? { entity: query.entity } : {}),
          ...(cursor ? { cursor } : {}),
          limit: query.limit ?? CATALOG_PAGE_LIMIT,
        },
      },
    });

  try {
    const { data } = await runQuery(initialCursor ?? undefined);
    if (!data) return { kind: "unavailable" };
    return { kind: "ok", data, cursorReset: false };
  } catch (err) {
    if (err instanceof ApiError) {
      if (err.status === 404) notFound();
      if ((err.status === 400 || err.status === 422) && initialCursor) {
        try {
          const { data } = await runQuery(undefined);
          if (!data) return { kind: "unavailable" };
          return { kind: "ok", data, cursorReset: true };
        } catch {
          return { kind: "unavailable" };
        }
      }
    }
    return { kind: "unavailable" };
  }
}

/** Apenas categorias raiz com produtos; se todas tiverem pai, mostra as visíveis. */
export function visibleRootCategories(categories: readonly Category[]): Category[] {
  const withProducts = categories.filter((c) => c.has_products);
  const roots = withProducts.filter((c) => !c.parent_id);
  return roots.length > 0 ? roots : withProducts;
}

export function childCategoriesWithProducts(
  categories: readonly Category[],
  parentId: string,
): Category[] {
  return categories.filter((c) => c.has_products && c.parent_id === parentId);
}

export function categoryBreadcrumb(
  categories: readonly Category[],
  target: Category,
): Category[] {
  const byId = new Map<string, Category>();
  for (const c of categories) byId.set(c.id, c);

  const chain: Category[] = [];
  const seen = new Set<string>();
  let cur: Category | undefined = target;
  while (cur && !seen.has(cur.id)) {
    seen.add(cur.id);
    chain.unshift(cur);
    cur = cur.parent_id ? byId.get(cur.parent_id) : undefined;
  }
  return chain;
}
