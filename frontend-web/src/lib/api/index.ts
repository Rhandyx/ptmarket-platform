// Parte partilhada (servidor e browser) do cliente da API. Não importa server.ts.
import type { Middleware } from "openapi-fetch";
import type { components, paths } from "./schema";

export type { paths };
export type TenantInfo = components["schemas"]["TenantInfo"];

export type ApiErrorCode =
  | "not_found"
  | "unauthorized"
  | "forbidden"
  | "validation"
  | "conflict"
  | "timeout"
  | "internal";

const CODES: readonly ApiErrorCode[] = [
  "not_found",
  "unauthorized",
  "forbidden",
  "validation",
  "conflict",
  "timeout",
  "internal",
];

const BY_STATUS: Record<number, ApiErrorCode> = {
  400: "validation",
  401: "unauthorized",
  403: "forbidden",
  404: "not_found",
  408: "timeout",
  409: "conflict",
  422: "validation",
  504: "timeout",
};

export const MSG_INTERNAL_ERROR = "Erro interno. Tente novamente mais tarde.";
export const MSG_TIMEOUT_ERROR = "O pedido demorou demasiado tempo. Tente novamente.";

/** Erro tipado da API. `message` de erros `internal` e `timeout` nunca vem da API (texto genérico). */
export class ApiError extends Error {
  readonly code: ApiErrorCode;
  readonly status: number;
  readonly fields?: Record<string, unknown>;

  constructor(code: ApiErrorCode, status: number, message: string, fields?: Record<string, unknown>) {
    const safeMessage =
      code === "internal"
        ? MSG_INTERNAL_ERROR
        : code === "timeout"
          ? MSG_TIMEOUT_ERROR
          : message;
    super(safeMessage);
    this.name = "ApiError";
    this.code = code;
    this.status = status;
    this.fields = fields;
  }
}

function isTimeoutOrAbortError(err: unknown): boolean {
  if (typeof err !== "object" || err === null) return false;
  const name = (err as { name?: unknown }).name;
  return name === "TimeoutError" || name === "AbortError";
}

/** Cria middleware que aplica `AbortSignal.timeout(timeoutMs)` combinado com qualquer `signal` existente. */
export function createTimeoutMiddleware(timeoutMs: number): Middleware {
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    throw new RangeError("timeoutMs deve ser um número finito positivo");
  }
  return {
    onRequest({ request }) {
      const timeoutSignal = AbortSignal.timeout(timeoutMs);
      const signal = request.signal
        ? AbortSignal.any([request.signal, timeoutSignal])
        : timeoutSignal;
      return new Request(request, { signal });
    },
  };
}

/** Middleware: respostas não-2xx e timeouts/aborts viram ApiError (corpo nunca é registado em consola). */
export const errorMiddleware: Middleware = {
  onError({ error }) {
    if (isTimeoutOrAbortError(error)) {
      return new ApiError("timeout", 408, MSG_TIMEOUT_ERROR);
    }
    return undefined;
  },
  async onResponse({ response }) {
    if (response.ok) return undefined;
    let body: unknown;
    try {
      body = await response.clone().json();
    } catch {
      body = undefined;
    }
    const b = (body && typeof body === "object" ? body : {}) as Record<string, unknown>;
    const fromBody = CODES.find((c) => c === b.code);
    const code = fromBody ?? BY_STATUS[response.status] ?? "internal";
    const message = typeof b.message === "string" ? b.message : response.statusText;
    const fields =
      b.fields && typeof b.fields === "object" ? (b.fields as Record<string, unknown>) : undefined;
    throw new ApiError(code, response.status, message, fields);
  },
};
