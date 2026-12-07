import "server-only";
import type { TenantInfo } from "../api";
import { createServerApi, type ServerApiOptions } from "../api/server";
import { isPlatformAdminHost, normalizeHost } from "../platform-host";

export type HeaderSource = { get(name: string): string | null };

export type ResolveTenantOptions = ServerApiOptions & {
  /** Só para testes (substitui `process.env.PLATFORM_ADMIN_HOST`). */
  adminHost?: string;
};

export type VerifiedTenant = {
  origin: string;
  tenant: TenantInfo;
  api: ReturnType<typeof createServerApi>;
};

const HOSTNAME_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$/;
const IPV6_HOST_RE = /^\[[0-9a-f:.]+\]$/;
const RESERVED_ADMIN_HOST = "admin.ptmarket.pt";

/** Verdadeiro para `admin.ptmarket.pt` ou para `PLATFORM_ADMIN_HOST` configurado. */
export function isAdminHost(
  host: string | null | undefined,
  configuredAdminHost: string | undefined = process.env.PLATFORM_ADMIN_HOST,
): boolean {
  const normalized = normalizeHost(host);
  if (!normalized) return false;
  if (normalized === RESERVED_ADMIN_HOST) return true;
  return isPlatformAdminHost(normalized, configuredAdminHost);
}

/**
 * Valida o cabeçalho `Host` e constrói sempre uma origem `https://` canónica (sem caminho,
 * query, credenciais nem `/` final). Rejeita qualquer valor suspeito (`null`).
 */
export function parseCanonicalOrigin(rawHost: string | null | undefined): string | null {
  if (typeof rawHost !== "string") return null;
  const trimmed = rawHost.trim().toLowerCase();
  if (!trimmed || trimmed.length > 260) return null;
  for (let i = 0; i < trimmed.length; i++) {
    const code = trimmed.charCodeAt(i);
    if (code <= 0x20 || code === 0x7f) return null;
  }

  let hostPart = trimmed;
  let portPart = "";
  if (trimmed.startsWith("[")) {
    const end = trimmed.indexOf("]");
    if (end < 0) return null;
    hostPart = trimmed.slice(0, end + 1);
    const rest = trimmed.slice(end + 1);
    if (rest) {
      if (!/^:\d{1,5}$/.test(rest)) return null;
      portPart = rest;
    }
    if (!IPV6_HOST_RE.test(hostPart)) return null;
  } else {
    const colon = trimmed.indexOf(":");
    if (colon >= 0) {
      if (trimmed.indexOf(":", colon + 1) >= 0) return null;
      hostPart = trimmed.slice(0, colon);
      portPart = trimmed.slice(colon);
      if (!/^:\d{1,5}$/.test(portPart)) return null;
    }
    hostPart = hostPart.replace(/\.$/, "");
    if (!hostPart || hostPart.length > 253 || !HOSTNAME_RE.test(hostPart)) return null;
  }

  if (portPart) {
    const port = Number(portPart.slice(1));
    if (!Number.isInteger(port) || port < 1 || port > 65535) return null;
  }

  let parsed: URL;
  try {
    parsed = new URL(`https://${hostPart}${portPart}`);
  } catch {
    return null;
  }

  if (
    parsed.protocol !== "https:" ||
    parsed.hostname.length === 0 ||
    parsed.username !== "" ||
    parsed.password !== "" ||
    parsed.pathname !== "/" ||
    parsed.search !== "" ||
    parsed.hash !== "" ||
    parsed.origin === "null"
  ) {
    return null;
  }
  return parsed.origin;
}

/**
 * Confirma o tenant do `Host` do pedido com `GET /api/v1/tenant` (200).
 * Nunca lê `X-Forwarded-Host` nem `Origin`; não reencaminha cookies.
 * Devolve `null` em host admin, inválido, desconhecido ou erro da API (fail-closed).
 */
export async function resolveVerifiedTenant(
  incoming: HeaderSource,
  opts: ResolveTenantOptions = {},
): Promise<VerifiedTenant | null> {
  const rawHost = incoming.get("host");
  const origin = parseCanonicalOrigin(rawHost);
  if (!origin || !rawHost) return null;
  if (isAdminHost(rawHost, opts.adminHost)) return null;

  const cleanHost = origin.slice("https://".length);
  const safeHeaders: Record<string, string> = { host: cleanHost };
  const requestId = incoming.get("x-request-id");
  if (requestId) safeHeaders["x-request-id"] = requestId;
  const clientIp = incoming.get("cf-connecting-ip");
  if (clientIp) safeHeaders["cf-connecting-ip"] = clientIp;

  const safeIncoming: HeaderSource = {
    get: (name: string) => safeHeaders[name.toLowerCase()] ?? null,
  };

  try {
    const api = createServerApi(safeIncoming, opts);
    const { data } = await api.GET("/api/v1/tenant");
    if (!data || typeof data.slug !== "string" || data.slug.length === 0) {
      return null;
    }
    return { origin, tenant: data, api };
  } catch {
    return null;
  }
}
