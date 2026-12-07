import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, expectTypeOf, it, vi } from "vitest";
import { BROWSER_API_TIMEOUT_MS, createBrowserApi } from "./client";
import { ApiError, MSG_TIMEOUT_ERROR, type TenantInfo } from "./index";

vi.mock("server-only", () => ({}));
const { createServerApi, SERVER_API_TIMEOUT_MS } = await import("./server");

const TENANT = {
  slug: "loja",
  name: "Loja",
  tenant_type: "store",
  country_code: "PT",
  currency: "EUR",
  template_layout: "default",
  theme_config: {},
  legal_config: {},
};

function mockFetch(status = 200, body: unknown = TENANT) {
  return vi.fn<typeof fetch>(async () =>
    new Response(JSON.stringify(body), {
      status,
      headers: { "content-type": "application/json" },
    }),
  );
}
const sent = (f: ReturnType<typeof mockFetch>) => f.mock.calls[0]![0] as Request;

describe("tipos", () => {
  it("TenantInfo só tem campos do contrato", () => {
    expectTypeOf<TenantInfo>().toHaveProperty("slug");
    // @ts-expect-error campo que não existe na resposta de /api/v1/tenant
    expectTypeOf<TenantInfo>().toHaveProperty("campo_inexistente");
    const t = {} as TenantInfo;
    // @ts-expect-error campo inexistente
    void t.campo_inexistente;
  });
});

describe("createServerApi", () => {
  const incoming = new Headers({ host: "loja.pt", cookie: "sid=abc", "x-request-id": "r1" });
  it("reencaminha tenant, token, cookie e request-id; no-store", async () => {
    const f = mockFetch();
    const api = createServerApi(incoming, { fetch: f, baseUrl: "http://api:8080", internalToken: "tok" });
    const { data } = await api.GET("/api/v1/tenant");
    expect(data?.slug).toBe("loja");
    const r = sent(f);
    expect(r.url).toBe("http://api:8080/api/v1/tenant");
    expect(r.headers.get("x-forwarded-host")).toBe("loja.pt");
    expect(r.headers.get("x-internal-token")).toBe("tok");
    expect(r.headers.get("cookie")).toBe("sid=abc");
    expect(r.headers.get("x-request-id")).toBe("r1");
    expect(r.headers.get("cf-connecting-ip")).toBeNull();
    expect(r.headers.get("x-forwarded-for")).toBeNull();
    expect(r.cache).toBe("no-store");
  });
  it("sem token configurado falha (nunca envia sem segredo)", () => {
    const saved = process.env.INTERNAL_PROXY_TOKEN;
    delete process.env.INTERNAL_PROXY_TOKEN;
    expect(() => createServerApi(incoming, { baseUrl: "http://api" })).toThrow();
    if (saved !== undefined) process.env.INTERNAL_PROXY_TOKEN = saved;
  });
  it("reenvia CF-Connecting-IP válido (IPv4 e IPv6)", async () => {
    const validIps = [
      "203.0.113.10",
      "2001:db8::1",
      "::1",
      "::ffff:203.0.113.10",
      "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255",
    ];
    for (const ip of validIps) {
      const f = mockFetch();
      const api = createServerApi(
        new Headers({ host: "loja.pt", "cf-connecting-ip": ip }),
        { fetch: f, baseUrl: "http://api:8080", internalToken: "tok" },
      );
      await api.GET("/api/v1/tenant");
      const r = sent(f);
      expect(r.headers.get("cf-connecting-ip")).toBe(ip);
      expect(r.headers.get("x-forwarded-for")).toBeNull();
    }
  });
  it("ignora CF-Connecting-IP inválido sem erro nem X-Forwarded-For", async () => {
    const invalidIps = [
      "203.0.113.10, 198.51.100.1",
      "not-an-ip",
      "203.0.113.10:8080",
      "[2001:db8::1]:443",
      "2001:db8:1:2:3:4:5:6:8080",
      "203.0.113.10\r\nX-Injected: 1",
      "203.0.113.10\r\n",
      "2001:0db8:0000:0000:0000:0000:0000:0000:000001",
      "999.0.0.1",
      "01.2.3.4",
      "fe80::1%eth0",
      "2001::db8::1",
      "",
    ];
    for (const bad of invalidIps) {
      const f = mockFetch();
      const source = {
        get: (name: string) =>
          ({ host: "loja.pt", "cf-connecting-ip": bad })[name.toLowerCase()] ?? null,
      };
      const api = createServerApi(source, {
        fetch: f,
        baseUrl: "http://api:8080",
        internalToken: "tok",
      });
      await expect(api.GET("/api/v1/tenant")).resolves.toMatchObject({
        data: { slug: "loja" },
      });
      const r = sent(f);
      expect(r.headers.get("cf-connecting-ip")).toBeNull();
      expect(r.headers.get("x-forwarded-for")).toBeNull();
    }
  });
  it("erros não expõem o token interno nem o IP do cliente", async () => {
    const secretToken = "segredo-interno-xyz";
    const clientIp = "203.0.113.10";
    let caught: unknown;
    try {
      createServerApi(
        new Headers({ host: "bad host", "cf-connecting-ip": clientIp }),
        { baseUrl: "http://api:8080", internalToken: secretToken },
      );
    } catch (err) {
      caught = err;
    }
    expect(caught).toBeInstanceOf(Error);
    expect((caught as Error).message).not.toContain(secretToken);
    expect((caught as Error).message).not.toContain(clientIp);

    const api = createServerApi(
      new Headers({ host: "loja.pt", "cf-connecting-ip": clientIp }),
      {
        fetch: mockFetch(500, { code: "internal", message: "detalhe interno" }),
        baseUrl: "http://api:8080",
        internalToken: secretToken,
      },
    );
    const err500 = await api.GET("/api/v1/tenant").catch((x: unknown) => x);
    expect(err500).toBeInstanceOf(ApiError);
    expect((err500 as ApiError).message).not.toContain(secretToken);
    expect((err500 as ApiError).message).not.toContain(clientIp);
  });

  it("aplica AbortSignal.timeout(9000) em cada pedido", async () => {
    const spy = vi.spyOn(AbortSignal, "timeout");
    try {
      const f = mockFetch();
      const api = createServerApi(incoming, { fetch: f, baseUrl: "http://api:8080", internalToken: "tok" });
      await api.GET("/api/v1/tenant");
      await api.GET("/api/v1/tenant");
      expect(SERVER_API_TIMEOUT_MS).toBe(9000);
      expect(spy).toHaveBeenCalledTimes(2);
      expect(spy).toHaveBeenNthCalledWith(1, 9000);
      expect(spy).toHaveBeenNthCalledWith(2, 9000);
    } finally {
      spy.mockRestore();
    }
  });

  it("timeout dispara e vira ApiError amigável sem vazar stack nem token", async () => {
    const secretToken = "segredo-interno-timeout";
    const clientIp = "203.0.113.99";
    const slowFetch = vi.fn<typeof fetch>(
      (input) =>
        new Promise<Response>((_resolve, reject) => {
          const req = input as Request;
          if (req.signal.aborted) {
            reject(req.signal.reason);
            return;
          }
          req.signal.addEventListener("abort", () => reject(req.signal.reason), { once: true });
        }),
    );
    const api = createServerApi(
      new Headers({ host: "loja.pt", "cf-connecting-ip": clientIp }),
      {
        fetch: slowFetch,
        baseUrl: "http://api:8080",
        internalToken: secretToken,
        timeoutMs: 25,
      },
    );
    const err = await api.GET("/api/v1/tenant").catch((x: unknown) => x);
    expect(err).toBeInstanceOf(ApiError);
    expect(err).toMatchObject({
      code: "timeout",
      status: 408,
      message: MSG_TIMEOUT_ERROR,
    });
    expect((err as ApiError).message).not.toContain(secretToken);
    expect((err as ApiError).message).not.toContain(clientIp);
    expect((err as ApiError).message).not.toContain("TimeoutError");
    expect((err as ApiError).message).not.toContain("at ");
  });

  it("signal externo continua a funcionar (abort ativo e já abortado)", async () => {
    const seenSignals: AbortSignal[] = [];
    const abortableFetch = vi.fn<typeof fetch>(
      (input) =>
        new Promise<Response>((_resolve, reject) => {
          const req = input as Request;
          seenSignals.push(req.signal);
          if (req.signal.aborted) {
            reject(req.signal.reason);
            return;
          }
          req.signal.addEventListener("abort", () => reject(req.signal.reason), { once: true });
        }),
    );
    const api = createServerApi(incoming, {
      fetch: abortableFetch,
      baseUrl: "http://api:8080",
      internalToken: "tok",
    });

    const ac = new AbortController();
    const pending = api.GET("/api/v1/tenant", { signal: ac.signal });
    setTimeout(() => ac.abort(), 10);
    const err = await pending.catch((x: unknown) => x);
    expect(err).toBeInstanceOf(ApiError);
    expect(err).toMatchObject({ code: "timeout", status: 408, message: MSG_TIMEOUT_ERROR });
    expect(seenSignals[0]?.aborted).toBe(true);

    const preAborted = new AbortController();
    preAborted.abort();
    const err2 = await api.GET("/api/v1/tenant", { signal: preAborted.signal }).catch((x: unknown) => x);
    expect(err2).toBeInstanceOf(ApiError);
    expect(err2).toMatchObject({ code: "timeout", status: 408, message: MSG_TIMEOUT_ERROR });
    expect(seenSignals[1]?.aborted).toBe(true);
  });
});

describe("createBrowserApi", () => {
  it("não envia cabeçalhos internos; CSRF só em mutações", async () => {
    const f = mockFetch();
    const api = createBrowserApi({ fetch: f, baseUrl: "http://localhost", csrfToken: "csrf1" });
    await api.GET("/api/v1/tenant");
    const g = sent(f);
    expect(g.headers.get("x-forwarded-host")).toBeNull();
    expect(g.headers.get("x-internal-token")).toBeNull();
    expect(g.headers.get("x-csrf-token")).toBeNull();
    expect(g.credentials).toBe("same-origin");

    const f2 = mockFetch();
    const api2 = createBrowserApi({ fetch: f2, baseUrl: "http://localhost", csrfToken: "csrf1" });
    // Rota de mutação ainda não existe no contrato: chamada não tipada só para o teste.
    await (api2 as unknown as { POST(p: string, init?: unknown): Promise<unknown> }).POST("/api/v1/x", {
      body: { ok: true },
    });
    const p = sent(f2);
    expect(p.headers.get("x-csrf-token")).toBe("csrf1");
    expect(await p.text()).toBe(JSON.stringify({ ok: true }));
  });
  it("404 vira ApiError not_found; internal esconde a mensagem", async () => {
    const api = createBrowserApi({
      fetch: mockFetch(404, { code: "not_found", message: "x" }),
      baseUrl: "http://localhost",
    });
    await expect(api.GET("/api/v1/tenant")).rejects.toMatchObject({ code: "not_found", status: 404 });
    const api2 = createBrowserApi({
      fetch: mockFetch(500, { code: "internal", message: "segredo SQL" }),
      baseUrl: "http://localhost",
    });
    const e = await api2.GET("/api/v1/tenant").catch((x: unknown) => x);
    expect(e).toBeInstanceOf(ApiError);
    expect((e as ApiError).message).not.toContain("SQL");
  });

  it("aplica AbortSignal.timeout(15000) em cada pedido", async () => {
    const spy = vi.spyOn(AbortSignal, "timeout");
    try {
      const f = mockFetch();
      const api = createBrowserApi({ fetch: f, baseUrl: "http://localhost" });
      await api.GET("/api/v1/tenant");
      await api.GET("/api/v1/tenant");
      expect(BROWSER_API_TIMEOUT_MS).toBe(15000);
      expect(spy).toHaveBeenCalledTimes(2);
      expect(spy).toHaveBeenNthCalledWith(1, 15000);
      expect(spy).toHaveBeenNthCalledWith(2, 15000);
    } finally {
      spy.mockRestore();
    }
  });

  it("timeout dispara e AbortError vira ApiError amigável", async () => {
    const slowFetch = vi.fn<typeof fetch>(
      (input) =>
        new Promise<Response>((_resolve, reject) => {
          const req = input as Request;
          if (req.signal.aborted) {
            reject(req.signal.reason);
            return;
          }
          req.signal.addEventListener("abort", () => reject(req.signal.reason), { once: true });
        }),
    );
    const api = createBrowserApi({
      fetch: slowFetch,
      baseUrl: "http://localhost",
      timeoutMs: 25,
    });
    const err = await api.GET("/api/v1/tenant").catch((x: unknown) => x);
    expect(err).toBeInstanceOf(ApiError);
    expect(err).toMatchObject({
      code: "timeout",
      status: 408,
      message: MSG_TIMEOUT_ERROR,
    });

    const abortFetch = vi.fn<typeof fetch>(async () => {
      throw new DOMException("aborted", "AbortError");
    });
    const apiAbort = createBrowserApi({ fetch: abortFetch, baseUrl: "http://localhost" });
    const errAbort = await apiAbort.GET("/api/v1/tenant").catch((x: unknown) => x);
    expect(errAbort).toBeInstanceOf(ApiError);
    expect(errAbort).toMatchObject({
      code: "timeout",
      status: 408,
      message: MSG_TIMEOUT_ERROR,
    });
  });

  it("signal externo continua a funcionar no browser", async () => {
    const seenSignals: AbortSignal[] = [];
    const abortableFetch = vi.fn<typeof fetch>(
      (input) =>
        new Promise<Response>((_resolve, reject) => {
          const req = input as Request;
          seenSignals.push(req.signal);
          if (req.signal.aborted) {
            reject(req.signal.reason);
            return;
          }
          req.signal.addEventListener("abort", () => reject(req.signal.reason), { once: true });
        }),
    );
    const api = createBrowserApi({ fetch: abortableFetch, baseUrl: "http://localhost" });

    const ac = new AbortController();
    const pending = api.GET("/api/v1/tenant", { signal: ac.signal });
    setTimeout(() => ac.abort(), 10);
    const err = await pending.catch((x: unknown) => x);
    expect(err).toBeInstanceOf(ApiError);
    expect(err).toMatchObject({ code: "timeout", status: 408, message: MSG_TIMEOUT_ERROR });
    expect(seenSignals[0]?.aborted).toBe(true);
  });
});

describe("check:api", () => {
  const run = (spec?: string) =>
    spawnSync("node", ["scripts/check-api.mjs", ...(spec ? [spec] : [])], { encoding: "utf8" });
  it("contrato atual sai 0", () => {
    expect(run().status).toBe(0);
  });
  it("contrato alterado sai ≠ 0 com a mensagem", () => {
    const spec = JSON.parse(readFileSync("../backend-rust/openapi.json", "utf8"));
    spec.paths["/healthz"] = spec.paths["/healthz"] ?? {};
    spec.paths["/novo"] = { get: { responses: { "200": { description: "ok" } } } };
    const f = join(mkdtempSync(join(tmpdir(), "oa-")), "openapi.json");
    writeFileSync(f, JSON.stringify(spec));
    const r = run(f);
    expect(r.status).not.toBe(0);
    expect(r.stderr).toContain("npm run gen:api");
  });
});

