import "server-only";
import { notFound } from "next/navigation";
import { ApiError } from "../../../../lib/api";
import type { components } from "../../../../lib/api/schema";
import { createServerApi, type ServerApiOptions } from "../../../../lib/api/server";
import { isPlatformAdminHost } from "../../../../lib/platform-host";

export type Product = components["schemas"]["Product"];
export type ProductList = components["schemas"]["ProductList"];
export type StoreList = components["schemas"]["StoreList"];
export type StoreProfile = components["schemas"]["StoreProfile"];
export type Variant = components["schemas"]["Variant"];

type HeaderSource = { get(name: string): string | null };

const HOST_RE = /^(?:[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\.?|\[[0-9a-f:.]+\])(?::\d{1,5})?$/;
const MAX_CURSOR_LEN = 512;

export const FICHA_PAGE_LIMIT = 24;

export function sanitizeCursor(raw: string | null | undefined): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > MAX_CURSOR_LEN || /[\s\u0000-\u001f\u007f]/.test(trimmed)) {
    return null;
  }
  return trimmed;
}

export function buildCanonicalUrl(incoming: HeaderSource, pathname: string): string | undefined {
  const host = incoming.get("host")?.trim().toLowerCase();
  if (!host || !HOST_RE.test(host)) return undefined;
  const cleanPath = pathname.startsWith("/") ? pathname : `/${pathname}`;
  return `https://${host}${cleanPath}`;
}

export async function fetchProduct(
  incoming: HeaderSource,
  id: string,
  opts: ServerApiOptions = {},
): Promise<Product> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  try {
    const { data } = await api.GET("/api/v1/catalog/products/{id}", {
      params: { path: { id } },
    });
    if (!data) notFound();
    return data;
  } catch (err) {
    if (err instanceof ApiError && (err.status === 404 || err.status === 400)) {
      notFound();
    }
    throw err;
  }
}

export async function fetchStoreProfile(
  incoming: HeaderSource,
  slug: string,
  opts: ServerApiOptions = {},
): Promise<StoreProfile> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  try {
    const { data } = await api.GET("/api/v1/catalog/stores/{slug}", {
      params: { path: { slug } },
    });
    if (!data) notFound();
    return data;
  } catch (err) {
    if (err instanceof ApiError && (err.status === 404 || err.status === 400)) {
      notFound();
    }
    throw err;
  }
}

export async function fetchProductsFiltered(
  incoming: HeaderSource,
  filter: { store?: string; entity?: string; cursor?: string | null; limit?: number },
  opts: ServerApiOptions = {},
): Promise<{ kind: "ok"; data: ProductList } | { kind: "unavailable" }> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  const initialCursor = sanitizeCursor(filter.cursor);
  const run = (cursor?: string) =>
    api.GET("/api/v1/catalog/products", {
      params: {
        query: {
          ...(filter.store ? { store: filter.store } : {}),
          ...(filter.entity ? { entity: filter.entity } : {}),
          ...(cursor ? { cursor } : {}),
          limit: filter.limit ?? FICHA_PAGE_LIMIT,
        },
      },
    });

  try {
    const { data } = await run(initialCursor ?? undefined);
    return data ? { kind: "ok", data } : { kind: "unavailable" };
  } catch (err) {
    if (err instanceof ApiError) {
      if (err.status === 404) {
        return { kind: "ok", data: { items: [], next_cursor: null } };
      }
      if ((err.status === 400 || err.status === 422) && initialCursor) {
        try {
          const { data } = await run(undefined);
          return data ? { kind: "ok", data } : { kind: "unavailable" };
        } catch {
          return { kind: "unavailable" };
        }
      }
    }
    return { kind: "unavailable" };
  }
}

export async function fetchEntityStores(
  incoming: HeaderSource,
  entitySlug: string,
  cursor?: string | null,
  opts: ServerApiOptions = {},
): Promise<{ kind: "ok"; data: StoreList } | { kind: "unavailable" }> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  const initialCursor = sanitizeCursor(cursor);
  const run = (cur?: string) =>
    api.GET("/api/v1/catalog/stores", {
      params: {
        query: {
          entity: entitySlug,
          ...(cur ? { cursor: cur } : {}),
          limit: FICHA_PAGE_LIMIT,
        },
      },
    });

  try {
    const { data } = await run(initialCursor ?? undefined);
    return data ? { kind: "ok", data } : { kind: "unavailable" };
  } catch (err) {
    if (err instanceof ApiError) {
      if (err.status === 404) notFound();
      if ((err.status === 400 || err.status === 422) && initialCursor) {
        try {
          const { data } = await run(undefined);
          return data ? { kind: "ok", data } : { kind: "unavailable" };
        } catch {
          return { kind: "unavailable" };
        }
      }
    }
    return { kind: "unavailable" };
  }
}
