import createClient, { type Middleware } from "openapi-fetch";
import { createTimeoutMiddleware, errorMiddleware, type paths } from "./index";

export const BROWSER_API_TIMEOUT_MS = 15_000;

export type BrowserApiOptions = {
  /** Token CSRF (de GET /api/v1/auth/session quando existir no contrato). */
  csrfToken?: string | (() => string | undefined);
  /** Só para testes. */
  fetch?: typeof fetch;
  baseUrl?: string;
  /** Só para testes; por omissão 15000 ms. */
  timeoutMs?: number;
};

/** Cliente do browser: mesmo domínio, cookies same-origin, X-CSRF-Token só em mutações. */
export function createBrowserApi(opts: BrowserApiOptions = {}) {
  const client = createClient<paths>({
    baseUrl: opts.baseUrl ?? "",
    credentials: "same-origin",
    ...(opts.fetch ? { fetch: opts.fetch } : {}),
  });
  const csrf: Middleware = {
    onRequest({ request }) {
      if (request.method === "GET" || request.method === "HEAD") return undefined;
      const t = typeof opts.csrfToken === "function" ? opts.csrfToken() : opts.csrfToken;
      if (t) request.headers.set("X-CSRF-Token", t);
      return request;
    },
  };
  client.use(
    csrf,
    createTimeoutMiddleware(opts.timeoutMs ?? BROWSER_API_TIMEOUT_MS),
    errorMiddleware,
  );
  return client;
}
