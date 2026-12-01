import { createElement, type ReactElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// ---------------------------------------------------------------- mocks do Next

class Redirect extends Error {
  constructor(readonly to: string) {
    super(`redirect ${to}`);
  }
}

const state = vi.hoisted(() => ({
  incoming: new Headers(),
  jar: { set: (() => undefined) as (c: unknown) => unknown, toString: (): string => "" },
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  headers: async () => state.incoming,
  cookies: async () => state.jar,
}));
vi.mock("next/navigation", () => ({
  redirect: (to: string) => {
    throw new Redirect(to);
  },
  notFound: () => {
    throw new Error("notFound");
  },
}));

const { ativarAction, continuarAction } = await import("./actions");
const S = await import("./state");
type AtivarState = import("./state").AtivarState;
const { KeyFields, CodesStep, StartFields } = await import("./AtivarFlow");
const { default: AtivarPage } = await import("./page");
const { default: MfaPage } = await import("../page");
const { NextRequest } = await import("next/server");
const { proxy } = await import("../../../../proxy");

// ---------------------------------------------------------------- API falsa

type Route = { status: number; body?: unknown; headers?: [string, string][] };
const SESSION_ADMIN: Route = { status: 200, body: { authenticated: true, actor_type: "admin", csrf_token: "csrf-1" } };
const ADMIN_COOKIE = "__Host-ptm_admin=tok_NOVO; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=28800";
const SECRET = "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP";
const URI = `otpauth://totp/PT%20Market:ana?secret=${SECRET}&issuer=PT%20Market`;
const CODES = Array.from({ length: 10 }, (_, i) => `k3f9-${i}x7q`);
const CODE = "482913";

let calls: Request[] = [];
function api(routes: Record<string, Route>) {
  calls = [];
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: Request) => {
      calls.push(input);
      const r = routes[`${input.method} ${new URL(input.url).pathname}`];
      if (!r) return new Response(null, { status: 503 });
      const h = new Headers(r.headers ?? []);
      if (r.body !== undefined) h.set("content-type", "application/json");
      return new Response(r.body === undefined ? null : JSON.stringify(r.body), { status: r.status, headers: h });
    }),
  );
}

function form(entries: Record<string, string>) {
  const fd = new FormData();
  for (const [k, v] of Object.entries(entries)) fd.set(k, v);
  return fd;
}

async function thrown(p: Promise<unknown>): Promise<unknown> {
  try {
    await p;
  } catch (e) {
    return e;
  }
  return undefined;
}

const html = (el: ReactElement) => renderToStaticMarkup(el);
const KEY: AtivarState & { step: "key" } = { step: "key", secret: SECRET, uri: URI, message: null, codeError: null, attempt: 1 };
const noop = () => undefined;

let setCookie: ReturnType<typeof vi.fn<(c: unknown) => unknown>>;
beforeEach(() => {
  process.env.API_INTERNAL_URL = "http://api:8080";
  process.env.INTERNAL_PROXY_TOKEN = "t".repeat(32);
  process.env.PLATFORM_ADMIN_HOST = "admin.ptmarket.pt";
  state.incoming = new Headers({ host: "admin.ptmarket.pt", origin: "https://admin.ptmarket.pt", cookie: "velho=1" });
  setCookie = vi.fn<(c: unknown) => unknown>();
  state.jar = { set: setCookie, toString: () => "__Host-ptm_admin=tok_NOVO" };
});
afterEach(() => vi.unstubAllGlobals());

// ---------------------------------------------------------------- regras puras

describe("regras puras", () => {
  it("otpauthHref: só otpauth:// vira ligação", () => {
    expect(S.otpauthHref(URI)).toBe(URI);
    for (const bad of ["javascript:alert(1)", "https://exemplo.pt", " otpauth://x", "OTPAUTH://x", "", null, undefined]) {
      expect(S.otpauthHref(bad)).toBeNull();
    }
  });
  it("chave em grupos de 4 e validação base32", () => {
    expect(S.groupSecret("JBSWY3DPEHPK3PXP")).toBe("JBSW Y3DP EHPK 3PXP");
    expect(S.cleanSecret("jbsw y3dp ehpk 3pxp")).toBe("JBSWY3DPEHPK3PXP");
    expect(S.cleanSecret("<script>")).toBeNull();
    expect(S.cleanSecret("ABC")).toBeNull();
  });
  it("o .txt tem os 10 códigos, um por linha", () => {
    const t = S.codesText(CODES);
    for (const c of CODES) expect(t).toContain(c);
    expect(t.split("\n").filter((l) => /^\s?\d+\. /.test(l))).toHaveLength(10);
  });
});

// ---------------------------------------------------------------- passo 1

describe("passo 1: a chave", () => {
  it("enroll: POST com CSRF, mostra a chave e foca o título da chave", async () => {
    api({ "GET /api/v1/auth/session": SESSION_ADMIN, "POST /api/v1/staff/mfa/totp/enroll": { status: 200, body: { otpauth_uri: URI, secret_base32: SECRET } } });
    const s = await ativarAction(S.ATIVAR_INITIAL, form({ intent: "enroll" }));
    expect(s).toEqual({ step: "key", secret: SECRET, uri: URI, message: null, codeError: null, attempt: 1 });
    expect(calls[1]!.headers.get("x-csrf-token")).toBe("csrf-1");
    expect(S.ativarFocusId(s)).toBe(S.ids.keyTitle);
  });

  it("409 no enroll → /painel/2fa", async () => {
    api({ "GET /api/v1/auth/session": SESSION_ADMIN, "POST /api/v1/staff/mfa/totp/enroll": { status: 409 } });
    const e = await thrown(ativarAction(S.ATIVAR_INITIAL, form({ intent: "enroll" })));
    expect(e).toBeInstanceOf(Redirect);
    expect((e as Redirect).to).toBe("/painel/2fa");
  });

  it("enroll com URI que não é otpauth:// → sem ligação", async () => {
    api({
      "GET /api/v1/auth/session": SESSION_ADMIN,
      "POST /api/v1/staff/mfa/totp/enroll": { status: 200, body: { otpauth_uri: "javascript:alert(1)", secret_base32: SECRET } },
    });
    const s = await ativarAction(S.ATIVAR_INITIAL, form({ intent: "enroll" }));
    expect(s.step === "key" && s.uri).toBe("");
    const out = html(createElement(KeyFields, { state: { ...KEY, uri: "javascript:alert(1)" }, action: noop, pending: false, enhanced: true }));
    expect(out).not.toContain("alert(1)");
    expect(out).not.toMatch(/href="(?!otpauth:)/);
    expect(out).not.toContain("Abrir na aplicação");
  });

  it("render: chave em <code> em grupos de 4, ligação otpauth://, campo do código acessível", () => {
    const out = html(createElement(KeyFields, { state: KEY, action: noop, pending: false, enhanced: false }));
    expect(out).toContain(`<code id="${S.ids.secret}"`);
    expect(out).toContain(S.groupSecret(SECRET));
    expect(out).toContain(`href="${URI.replace(/&/g, "&amp;")}"`);
    expect(out).toContain('autoComplete="one-time-code"');
    expect(out).toContain('inputMode="numeric"');
    expect(out).not.toContain("maxlength");
    for (const name of ["intent", "secret", "uri"]) expect(out).toMatch(new RegExp(`<input type="hidden" autoComplete="off" name="${name}"`));
    expect(out).not.toContain("onpaste");
    // Sem JavaScript não há botão "Copiar" (o texto continua selecionável).
    expect(out).not.toContain("Copiar");
    const js = html(createElement(KeyFields, { state: KEY, action: noop, pending: false, enhanced: true, onCopy: noop }));
    expect(js).toContain("Copiar");
  });

  it("início: botão Começar e mensagem de erro em role=alert", () => {
    const out = html(createElement(StartFields, { state: { step: "start", message: "Serviço indisponível. Tente de novo.", attempt: 1 }, action: noop, pending: false }));
    expect(out).toContain('role="alert"');
    expect(out).toContain("Começar a ativação");
    expect(out).toContain('name="intent" value="enroll"');
  });
});

// ---------------------------------------------------------------- confirmar

describe("confirmar", () => {
  const confirm = (prev: AtivarState, code: string, extra: Record<string, string> = { secret: SECRET, uri: URI }) =>
    ativarAction(prev, form({ intent: "confirm", code, ...extra }));

  it("401 mostra o erro no campo sem perder a chave (também sem JavaScript: a chave volta no POST)", async () => {
    api({ "GET /api/v1/auth/session": SESSION_ADMIN, "POST /api/v1/staff/mfa/totp/confirm": { status: 401 } });
    // Sem JavaScript o estado anterior é o inicial: a chave vem dos campos ocultos.
    const s = await confirm(S.ATIVAR_INITIAL, "000 000");
    expect(s).toMatchObject({ step: "key", secret: SECRET, uri: URI, codeError: S.MSG_ATIVAR_CODE });
    expect(await calls[1]!.clone().json()).toEqual({ code: "000000" });
    expect(S.ativarFocusId(s)).toBe(S.ids.input);
    expect(JSON.stringify(s)).not.toContain("000000");

    const out = html(createElement(KeyFields, { state: s as typeof KEY, action: noop, pending: false, enhanced: false }));
    expect(out).toContain(S.groupSecret(SECRET));
    expect(out).toContain('aria-invalid="true"');
    expect(out).toContain(`aria-describedby="${S.ids.hint} ${S.ids.error}"`);
    expect(out).toContain(S.MSG_ATIVAR_CODE);
  });

  it("código vazio ou mal formado: erro no campo, sem chamar a API", async () => {
    api({});
    expect(await confirm(KEY, "")).toMatchObject({ codeError: S.MSG_ATIVAR_EMPTY, secret: SECRET });
    expect(await confirm(KEY, "12a456")).toMatchObject({ codeError: S.MSG_ATIVAR_FORMAT, secret: SECRET });
    expect(calls).toHaveLength(0);
  });

  it("chave adulterada no POST: usa a do estado; sem nenhuma → recomeçar", async () => {
    api({});
    const other = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    expect(await confirm(KEY, "", { secret: other, uri: `otpauth://totp/x?secret=${other}` })).toMatchObject({ secret: SECRET, uri: URI });
    expect(await confirm(KEY, "", { secret: "<x>", uri: "javascript:x" })).toMatchObject({ secret: SECRET, uri: URI });
    expect(await confirm(S.ATIVAR_INITIAL, CODE, { secret: "<x>" })).toMatchObject({ step: "start", message: S.MSG_ATIVAR_RESTART });
    expect(calls).toHaveLength(0);
  });

  it("429 → 'Demasiadas tentativas… N minutos', mantém a chave", async () => {
    api({ "GET /api/v1/auth/session": SESSION_ADMIN, "POST /api/v1/staff/mfa/totp/confirm": { status: 429, headers: [["retry-after", "120"]] } });
    const s = await confirm(KEY, CODE);
    expect(s).toMatchObject({ step: "key", secret: SECRET, message: "Demasiadas tentativas. Tente de novo dentro de 2 minutos." });
    expect(S.ativarFocusId(s)).toBe(S.ids.alert);
  });

  it("409 no confirm → recomeçar (a página mostra 'já apresentados' se o 2FA já estiver feito)", async () => {
    api({ "GET /api/v1/auth/session": SESSION_ADMIN, "POST /api/v1/staff/mfa/totp/confirm": { status: 409 } });
    expect(await confirm(KEY, CODE)).toMatchObject({ step: "start", message: S.MSG_ATIVAR_RESTART });
  });

  it("200: códigos de recuperação, sessão nova copiada, foco no título do passo 2", async () => {
    api({
      "GET /api/v1/auth/session": SESSION_ADMIN,
      "POST /api/v1/staff/mfa/totp/confirm": { status: 200, body: { recovery_codes: CODES }, headers: [["set-cookie", ADMIN_COOKIE]] },
    });
    const s = await confirm(KEY, CODE);
    expect(s).toEqual({ step: "codes", codes: CODES, attempt: 2 });
    expect(setCookie).toHaveBeenCalledWith(expect.objectContaining({ name: "__Host-ptm_admin", value: "tok_NOVO", httpOnly: true }));
    expect(S.ativarFocusId(s)).toBe(S.ids.codesTitle);
    expect(JSON.stringify(s)).not.toContain(SECRET);
  });
});

// ---------------------------------------------------------------- passo 2

describe("passo 2: códigos de recuperação", () => {
  it("'Continuar' fica desligado até marcar a caixa (com JavaScript)", () => {
    const off = html(createElement(CodesStep, { codes: CODES, enhanced: true, acknowledged: false }));
    expect(off).toMatch(/<button[^>]*disabled=""[^>]*>Continuar<\/button>/);
    const on = html(createElement(CodesStep, { codes: CODES, enhanced: true, acknowledged: true }));
    expect(on).not.toMatch(/<button[^>]*disabled=""[^>]*>Continuar<\/button>/);
    expect(on).toContain(">Continuar</button>");
  });

  it("sem JavaScript: caixa obrigatória (required), sem botões de copiar/descarregar", () => {
    const out = html(createElement(CodesStep, { codes: CODES, enhanced: false, acknowledged: false }));
    expect(out).toMatch(/type="checkbox"[^>]*required=""/);
    expect(out).not.toMatch(/disabled=""/);
    expect(out).not.toContain("Copiar todos");
    expect(out).not.toContain("Descarregar .txt");
  });

  it("lista ordenada com os 10 códigos, aviso e título focável", () => {
    const out = html(createElement(CodesStep, { codes: CODES, enhanced: true, acknowledged: false, onCopy: noop, onDownload: noop }));
    expect(out.match(/<li><code>/g)).toHaveLength(10);
    expect(out).toContain("<ol");
    expect(out).toContain("Só os verá esta vez.");
    expect(out).toContain("Cada código serve uma vez.");
    expect(out).toContain(`id="${S.ids.codesTitle}" tabindex="-1"`);
    expect(out).toContain("Copiar todos");
    expect(out).toContain("Descarregar .txt");
  });

  it("continuar: /painel só com a caixa marcada", async () => {
    expect(await continuarAction(form({}))).toBeUndefined();
    const e = await thrown(continuarAction(form({ guardei: "sim" })));
    expect((e as Redirect).to).toBe("/painel");
  });
});

// ---------------------------------------------------------------- página

describe("página", () => {
  const ME = (mfa_verified: boolean, totp_enrolled = mfa_verified): Route => ({
    status: 200,
    body: { id: "u1", full_name: "Ana Lopes", mfa_verified, totp_enrolled, roles: [{ role: "sponsor_admin", sponsor_entity_id: "e1" }] },
  });

  it("sem sessão → /painel/entrar", async () => {
    api({ "GET /api/v1/staff/me": { status: 401 } });
    expect(((await thrown(AtivarPage())) as Redirect).to).toBe("/painel/entrar");
  });

  it("lê a sessão de cookies() (a sessão rodada pelo confirm), não do cabeçalho original", async () => {
    api({ "GET /api/v1/staff/me": ME(false) });
    await AtivarPage();
    expect(calls[0]!.headers.get("cookie")).toBe("__Host-ptm_admin=tok_NOVO");
  });

  it("com o 2FA feito (ex.: recarregar o passo 2): 'Os códigos já foram apresentados'", async () => {
    api({ "GET /api/v1/staff/me": ME(true) });
    const el = (await AtivarPage()) as ReactElement<{ done: boolean }>;
    expect(el.props.done).toBe(true);
    const { DoneView } = await import("./AtivarFlow");
    const out = html(createElement(DoneView));
    expect(out).toContain("Os códigos já foram apresentados");
    expect(out).toContain('href="/painel"');
  });

  it("sem TOTP: /painel/2fa → /painel/2fa/ativar; com TOTP e sem 2FA: /painel/2fa/ativar → /painel/2fa", async () => {
    api({ "GET /api/v1/staff/me": ME(false, false) });
    expect(((await thrown(MfaPage())) as Redirect).to).toBe("/painel/2fa/ativar");
    const el = (await AtivarPage()) as ReactElement<{ done: boolean }>;
    expect(el.props.done).toBe(false);

    api({ "GET /api/v1/staff/me": ME(false, true) });
    expect(((await thrown(AtivarPage())) as Redirect).to).toBe("/painel/2fa");
    expect(await thrown(MfaPage())).toBeUndefined();
  });

  it("API indisponível → página de serviço indisponível", async () => {
    api({ "GET /api/v1/staff/me": { status: 503 } });
    const el = (await AtivarPage()) as ReactElement<{ retry: string }>;
    expect(el.props.retry).toBe("/painel/2fa/ativar");
  });
});

// ---------------------------------------------------------------- cabeçalhos

describe("proxy: /painel nunca em cache", () => {
  it("Cache-Control no-store + Pragma no-cache em /painel/* (páginas e Server Actions)", () => {
    for (const [method, path] of [
      ["GET", "/painel"],
      ["GET", "/painel/2fa/ativar"],
      ["POST", "/painel/2fa/ativar"],
      ["GET", "/painel/entrar"],
    ] as const) {
      const res = proxy(new NextRequest(`https://admin.ptmarket.pt${path}`, { method, ...(method === "POST" ? { headers: { "next-action": "x" } } : {}) }));
      expect(res.headers.get("cache-control"), path).toMatch(/no-store/);
      expect(res.headers.get("pragma"), path).toBe("no-cache");
    }
  });
  it("fora de /painel não força no-store", () => {
    for (const path of ["/", "/painelx", "/registar-loja"]) {
      expect(proxy(new NextRequest(`https://exemplo.pt${path}`)).headers.get("pragma"), path).toBeNull();
    }
  });
});
