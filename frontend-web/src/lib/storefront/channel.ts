import "server-only";
import { cache } from "react";
import { headers } from "next/headers";
import { notFound } from "next/navigation";
import { ApiError } from "../api";
import { createServerApi, type ServerApiOptions } from "../api/server";
import { isPlatformAdminHost } from "../platform-host";
import type { Category, TenantInfo } from "./types";

type HeaderSource = { get(name: string): string | null };

export async function fetchChannel(incoming: HeaderSource, opts: ServerApiOptions = {}): Promise<TenantInfo> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  try {
    const { data } = await api.GET("/api/v1/tenant");
    if (!data) notFound();
    return data;
  } catch (err) {
    if (err instanceof ApiError && err.status === 404) notFound();
    throw err;
  }
}

export async function fetchChannelCategories(
  incoming: HeaderSource,
  opts: ServerApiOptions = {},
): Promise<Category[]> {
  if (isPlatformAdminHost(incoming.get("host"))) {
    notFound();
  }
  const api = createServerApi(incoming, opts);
  try {
    const { data } = await api.GET("/api/v1/catalog/categories");
    return data ?? [];
  } catch (err) {
    if (err instanceof ApiError && err.status === 404) return [];
    throw err;
  }
}

/** Uma única leitura de canal por pedido React. */
export const getChannel = cache(async (): Promise<TenantInfo> => fetchChannel(await headers()));

/** Uma única leitura de categorias por pedido React. */
export const getChannelCategories = cache(async (): Promise<Category[]> => fetchChannelCategories(await headers()));
