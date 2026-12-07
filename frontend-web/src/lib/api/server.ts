import "server-only";
import createClient from "openapi-fetch";
import { createTimeoutMiddleware, errorMiddleware, type paths } from "./index";

export const SERVER_API_TIMEOUT_MS = 9_000;

type HeaderSource = { get(name: string): string | null };

export type ServerApiOptions = {
  /** Só para testes. */
  fetch?: typeof fetch;
  baseUrl?: string;
  internalToken?: string;
  /** Só para testes; por omissão 9000 ms (a API corta aos 10 s). */
  timeoutMs?: number;
};

const MAX_IP_LEN = 45;

function isValidIpv4(value: string): boolean {
  const parts = value.split(".");
  if (parts.length !== 4) return false;
  for (const part of parts) {
    if (!/^(?:0|[1-9]\d{0,2})$/.test(part) || Number(part) > 255) return false;
  }
  return true;
}

function countIpv6Groups(side: string, allowTrailingIpv4: boolean): number | null {
  if (side === "") return 0;
  const parts = side.split(":");
  let count = 0;
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]!;
    if (allowTrailingIpv4 && i === parts.length - 1 && part.includes(".")) {
      if (!isValidIpv4(part)) return null;
      count += 2;
    } else {
      if (!/^[0-9a-fA-F]{1,4}$/.test(part)) return null;
      count += 1;
    }
  }
  return count;
}

function isValidIpv6(value: string): boolean {
  if (!value.includes(":")) return false;
  const halves = value.split("::");
  if (halves.length > 2) return false;
  if (halves.length === 1) {
    return countIpv6Groups(halves[0]!, true) === 8;
  }
  const left = countIpv6Groups(halves[0]!, false);
  const right = countIpv6Groups(halves[1]!, true);
  return left !== null && right !== null && left + right <= 7;
}

function parseClientIp(raw: string | null): string | null {
  if (!raw) return null;
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  const value = raw.trim();
  if (value.length === 0 || value.length > MAX_IP_LEN) return null;
  if (!/^[0-9a-fA-F:.]+$/.test(value)) return null;
  return isValidIpv4(value) || isValidIpv6(value) ? value : null;
}

/**
 * Cliente para Server Components/Actions. Reencaminha o tenant (X-Forwarded-Host +
 * X-Internal-Token, segredo de servidor), o cookie de sessão, o X-Request-Id e o
 * CF-Connecting-IP (quando válido; nunca é registado nem exposto em erros).
 * Nunca registar nem expor `INTERNAL_PROXY_TOKEN`.
 */
export function createServerApi(incoming: HeaderSource, opts: ServerApiOptions = {}) {
  const baseUrl = opts.baseUrl ?? process.env.API_INTERNAL_URL;
  const token = opts.internalToken ?? process.env.INTERNAL_PROXY_TOKEN;
  if (!baseUrl) throw new Error("API_INTERNAL_URL não configurada");
  if (!token) throw new Error("INTERNAL_PROXY_TOKEN não configurado");
  const host = incoming.get("host")?.trim().toLowerCase();
  if (!host) throw new Error("Pedido sem Host");
  // Só `nome[:porta]` ou `[ipv6][:porta]`: nada mais segue para o backend como X-Forwarded-Host.
  if (!/^(?:[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\.?|\[[0-9a-f:.]+\])(?::\d{1,5})?$/.test(host)) {
    throw new Error("Host inválido");
  }

  const headers: Record<string, string> = {
    "X-Forwarded-Host": host,
    "X-Internal-Token": token,
  };
  const cookie = incoming.get("cookie");
  if (cookie) headers.Cookie = cookie;
  const requestId = incoming.get("x-request-id");
  if (requestId) headers["X-Request-Id"] = requestId;
  const clientIp = parseClientIp(incoming.get("cf-connecting-ip"));
  if (clientIp) headers["CF-Connecting-IP"] = clientIp;

  const client = createClient<paths>({
    baseUrl,
    headers,
    cache: "no-store",
    ...(opts.fetch ? { fetch: opts.fetch } : {}),
  });
  client.use(
    createTimeoutMiddleware(opts.timeoutMs ?? SERVER_API_TIMEOUT_MS),
    errorMiddleware,
  );
  return client;
}
