import { type ReactElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

class Redirect extends Error {
  constructor(readonly to: string) {
    super(`redirect ${to}`);
  }
}
class NotFound extends Error {}

const state = vi.hoisted(() => ({
  incoming: new Headers(),
  jar: { set: (() => undefined) as (c: unknown) => unknown },
  revalidated: [] as string[],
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
    throw new NotFound();
  },
  useRouter: () => ({
    refresh: () => undefined,
  }),
}));
vi.mock("next/cache", () => ({
  revalidatePath: (path: string) => {
    state.revalidated.push(path);
  },
}));

const { decideSponsorshipAction } = await import("./actions");
const { DECISION_INITIAL_STATE } = await import("./state");
const { default: PatrociniosPageImpl } = await import("./page");
const { default: DecidirPageImpl } = await import("./decidir/page");
const { PATROCINIOS_STRINGS: S } = await import("./strings");
const { lisbonDateToRfc3339, todayLisbon, validateApproveDates, validateReason } = await import("./validation");

const PatrociniosPage = (params: Record<string, string | string[] | undefined> = {}) =>
  PatrociniosPageImpl({ searchParams: Promise.resolve(params) });

const DecidirPage = (params: Record<string, string | string[] | undefined> = {}) =>
  DecidirPageImpl({ searchParams: Promise.resolve(params) });

const ENTITY_A = "11111111-1111-7111-8111-111111111111";
const ENTITY_B = "22222222-2222-7222-8222-222222222222";
const ENTITY_OUTRA = "99999999-9999-7999-8999-999999999999";
const SP_A = "aaaaaaaa-aaaa-7aaa-8aaa-aaaaaaaaaaaa";
const SP_B = "bbbbbbbb-bbbb-7bbb-8bbb-bbbbbbbbbbbb";

const ENTITIES = [
  { id: ENTITY_A, kind: "municipality", name: "Câmara Municipal de Barcelos", slug: "cm-barcelos", logo_key: null, has_channel: true },
  { id: ENTITY_B, kind: "parish", name: "Junta de Barcelinhos", slug: "jf-barcelinhos", logo_key: null, has_channel: false },
];

const ME_OK = {
  status: 200,
  body: {
    id: "u1",
    full_name: "Ana Gestora",
    mfa_verified: true,
    totp_enrolled: true,
    roles: [{ role: "sponsor_admin", sponsor_entity_id: ENTITY_A }],
  },
};

const SESSION_ADMIN = {
  status: 200,
  body: { authenticated: true, actor_type: "admin", csrf_token: "csrf-sponsor-1" },
};

const STORE_SHARED = {
  id: "s-shared",
  name: "Padaria do Largo",
  slug: "padaria-do-largo",
  legal_name: "Padaria do Largo, Lda.",
  nif: "501234567",
  storefront_dicofre: "030201",
};

type MockRoute = { status: number; body?: unknown } | ((req: Request) => { status: number; body?: unknown });

let calls: Request[] = [];
function stubApi(routes: Record<string, MockRoute>) {
  calls = [];
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: Request) => {
      calls.push(input);
      const u = new URL(input.url);
      const key = `${input.method} ${u.pathname}`;
      const match = routes[key];
      const r = typeof match === "function" ? match(input) : match;
      if (!r) return new Response(null, { status: 404 });
      return new Response(r.body === undefined ? null : JSON.stringify(r.body), {
        status: r.status,
        headers: r.body === undefined ? undefined : { "content-type": "application/json" },
      });
    }),
  );
}

function form(entries: Record<string, string>): FormData {
  const fd = new FormData();
  for (const [k, v] of Object.entries(entries)) fd.set(k, v);
  return fd;
}

async function thrown(fn: () => unknown): Promise<unknown> {
  try {
    await fn();
  } catch (e) {
    return e;
  }
  return undefined;
}

beforeEach(() => {
  process.env.API_INTERNAL_URL = "http://api:8080";
  process.env.INTERNAL_PROXY_TOKEN = "t".repeat(32);
  process.env.PLATFORM_ADMIN_HOST = "admin.ptmarket.pt";
  state.incoming = new Headers({
    host: "admin.ptmarket.pt",
    origin: "https://admin.ptmarket.pt",
    cookie: "__Host-ptm_admin=sessao",
  });
  state.revalidated = [];
  state.jar = { set: vi.fn() };
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("validação local (datas Lisbon e motivo 1..500)", () => {
  it("motivo vazio, só espaços ou 501 caracteres falha antes de enviar; 500 passa", () => {
    expect(validateReason("")).toEqual({ ok: false, message: S.validation.reasonEmpty });
    expect(validateReason("   \n\t ")).toEqual({ ok: false, message: S.validation.reasonEmpty });
    expect(validateReason("a".repeat(501))).toEqual({ ok: false, message: S.validation.reasonTooLong });
    expect(validateReason("a".repeat(500))).toEqual({ ok: true, reason: "a".repeat(500) });
  });

  it("aprovar: fim <= início ou início no passado falha antes de enviar; datas válidas usam Europe/Lisbon", () => {
    const fixedNow = new Date("2026-07-10T10:00:00Z"); // verão (WEST +01:00)
    expect(todayLisbon(fixedNow)).toBe("2026-07-10");
    expect(validateApproveDates("2026-07-15", "2026-07-15", fixedNow)).toEqual({
      ok: false,
      field: "valid_to",
      message: S.validation.endNotAfterStart,
    });
    expect(validateApproveDates("2026-07-15", "2026-07-14", fixedNow)).toEqual({
      ok: false,
      field: "valid_to",
      message: S.validation.endNotAfterStart,
    });
    expect(validateApproveDates("2026-07-09", "", fixedNow)).toEqual({
      ok: false,
      field: "valid_from",
      message: S.validation.startInPast,
    });
    expect(validateApproveDates("", "2026-07-10", fixedNow)).toEqual({
      ok: false,
      field: "valid_to",
      message: S.validation.endNotAfterToday,
    });
    expect(validateApproveDates("", "", fixedNow)).toEqual({
      ok: true,
      validFrom: null,
      validTo: null,
    });
    expect(validateApproveDates("2026-07-12", "2026-07-20", fixedNow)).toEqual({
      ok: true,
      validFrom: "2026-07-12T00:00:00+01:00",
      validTo: "2026-07-20T23:59:59+01:00",
    });
    expect(lisbonDateToRfc3339("2026-12-15", "start")).toBe("2026-12-15T00:00:00+00:00");
  });
});

describe("página /painel/patrocinios (entidades, anti-IDOR, co-patrocínio e acessibilidade)", () => {
  it("0 entidades → 'Sem entidades atribuídas' sem chamar /sponsorships", async () => {
    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/sponsors/mine": { status: 200, body: [] },
    });
    const html = renderToStaticMarkup((await PatrociniosPage()) as ReactElement);
    expect(html).toContain("Sem entidades atribuídas");
    expect(calls.some((c) => new URL(c.url).pathname.includes("/sponsorships"))).toBe(false);
  });

  it("2 entidades → seletor com nome e tipo; tabela acessível + minimização RGPD", async () => {
    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      [`GET /api/v1/sponsors/${ENTITY_A}/sponsorships`]: {
        status: 200,
        body: {
          items: [
            {
              id: SP_A,
              status: "pending",
              requested_at: "2026-12-01T10:30:00Z",
              decided_at: null,
              valid_from: null,
              valid_to: null,
              store: STORE_SHARED,
            },
          ],
          next_cursor: "cur-2",
        },
      },
    });

    const html = renderToStaticMarkup((await PatrociniosPage()) as ReactElement);
    expect(html).toContain("Câmara Municipal de Barcelos");
    expect(html).toContain("Câmara Municipal");
    expect(html).toContain("Junta de Barcelinhos");
    expect(html).toContain("Junta de Freguesia");
    expect(html).toContain("<table");
    expect(html).toContain("<caption");
    expect(html).toContain('scope="col"');
    expect(html).toContain('scope="row"');
    expect(html).toContain("Padaria do Largo");
    expect(html).toContain("Padaria do Largo, Lda.");
    expect(html).toContain("501234567");
    expect(html).toContain("030201");
    expect(html).toContain("Pendente");
    expect(html).toContain("Carregar mais");
    expect(html).toContain("cursor=cur-2");
    expect(html).toContain(`/painel/patrocinios/decidir?entidade=${ENTITY_A}&amp;id=${SP_A}&amp;acao=aprovar`);
    expect(html.toLowerCase()).not.toContain("iban");
    expect(html.toLowerCase()).not.toContain("comiss");
  });

  it("?entidade fora de /sponsors/mine → notFound() sem chamar /sponsorships", async () => {
    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
    });
    expect(await thrown(() => PatrociniosPage({ entidade: ENTITY_OUTRA }))).toBeInstanceOf(NotFound);
    expect(await thrown(() => DecidirPage({ entidade: ENTITY_OUTRA, id: SP_A, acao: "aprovar" }))).toBeInstanceOf(NotFound);
    expect(calls.some((c) => new URL(c.url).pathname.includes("/sponsorships"))).toBe(false);
  });

  it("co-patrocínio: mesma loja aparece em A e B; revogar em A não altera B", async () => {
    const stateByEntity: Record<string, string> = { [ENTITY_A]: "active", [ENTITY_B]: "active" };

    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/auth/session": SESSION_ADMIN,
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      [`GET /api/v1/sponsors/${ENTITY_A}/sponsorships`]: () => ({
        status: 200,
        body: {
          items: [
            {
              id: SP_A,
              status: stateByEntity[ENTITY_A],
              requested_at: "2026-11-20T09:00:00Z",
              decided_at: "2026-11-21T09:00:00Z",
              valid_from: "2026-11-21T09:00:00Z",
              valid_to: null,
              store: STORE_SHARED,
            },
          ],
          next_cursor: null,
        },
      }),
      [`GET /api/v1/sponsors/${ENTITY_B}/sponsorships`]: () => ({
        status: 200,
        body: {
          items: [
            {
              id: SP_B,
              status: stateByEntity[ENTITY_B],
              requested_at: "2026-11-20T09:05:00Z",
              decided_at: "2026-11-21T09:05:00Z",
              valid_from: "2026-11-21T09:05:00Z",
              valid_to: null,
              store: STORE_SHARED,
            },
          ],
          next_cursor: null,
        },
      }),
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/revoke`]: () => {
        stateByEntity[ENTITY_A] = "revoked";
        return {
          status: 200,
          body: { id: SP_A, status: "revoked", valid_from: "2026-11-21T09:00:00Z", valid_to: "2026-12-01T23:00:00Z" },
        };
      },
    });

    const htmlA = renderToStaticMarkup((await PatrociniosPage({ entidade: ENTITY_A, aba: "ativos" })) as ReactElement);
    const htmlB = renderToStaticMarkup((await PatrociniosPage({ entidade: ENTITY_B, aba: "ativos" })) as ReactElement);
    expect(htmlA.match(/Padaria do Largo/g)?.length).toBeGreaterThanOrEqual(2); // desktop + mobile card
    expect(htmlB).toContain("Padaria do Largo");

    const res = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({
        action: "revogar",
        entity_id: ENTITY_A,
        sponsorship_id: SP_A,
        store_name: STORE_SHARED.name,
        mode: "modal",
        tab: "ativos",
        reason: "Loja mudou de morada para outro concelho.",
      }),
    );
    expect(res.status).toBe("done");
    expect(res.reload).toBe(true);
    expect(stateByEntity[ENTITY_A]).toBe("revoked");
    expect(stateByEntity[ENTITY_B]).toBe("active");

    const htmlBAfter = renderToStaticMarkup((await PatrociniosPage({ entidade: ENTITY_B, aba: "ativos" })) as ReactElement);
    expect(htmlBAfter).toContain("Padaria do Largo");
    expect(htmlBAfter).toContain("Ativo");
  });
});

describe("decideSponsorshipAction (erros exatos, anti-IDOR, CSRF e fluxo sem JS)", () => {
  it("motivo vazio ou 501 chars / fim <= início não chama a API", async () => {
    stubApi({ "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES } });

    const rEmpty = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({ action: "rejeitar", entity_id: ENTITY_A, sponsorship_id: SP_A, store_name: "Loja", reason: "   " }),
    );
    expect(rEmpty.status).toBe("error");
    expect(rEmpty.message).toBe(S.validation.reasonEmpty);
    expect(calls).toHaveLength(0);

    const rLong = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({ action: "revogar", entity_id: ENTITY_A, sponsorship_id: SP_A, store_name: "Loja", reason: "x".repeat(501) }),
    );
    expect(rLong.status).toBe("error");
    expect(rLong.message).toBe(S.validation.reasonTooLong);
    expect(calls).toHaveLength(0);

    const rBadDates = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({
        action: "aprovar",
        entity_id: ENTITY_A,
        sponsorship_id: SP_A,
        store_name: "Loja",
        valid_from: "2027-02-10",
        valid_to: "2027-02-10",
      }),
    );
    expect(rBadDates.status).toBe("error");
    expect(rBadDates.message).toBe(S.validation.endNotAfterStart);
    expect(calls).toHaveLength(0);
  });

  it("entity_id fora de /sponsors/mine não chama mutação", async () => {
    stubApi({ "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES } });
    const res = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({
        action: "rejeitar",
        entity_id: ENTITY_OUTRA,
        sponsorship_id: SP_A,
        store_name: "Loja",
        reason: "Motivo válido",
      }),
    );
    expect(res.status).toBe("error");
    expect(res.message).toBe(S.errors.notFound);
    expect(calls).toHaveLength(1); // apenas /sponsors/mine
  });

  it.each([
    [409, S.errors.conflict, true],
    [422, S.errors.notEligible, false],
    [404, S.errors.notFound, false],
  ])("erro %i devolve mensagem certa (reload=%s) e envia X-CSRF-Token", async (status, expectedMessage, expectedReload) => {
    stubApi({
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      "GET /api/v1/auth/session": SESSION_ADMIN,
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/approve`]: { status },
    });

    const res = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({
        action: "aprovar",
        entity_id: ENTITY_A,
        sponsorship_id: SP_A,
        store_name: "Padaria",
        mode: "modal",
      }),
    );

    expect(res.status).toBe("error");
    expect(res.message).toBe(expectedMessage);
    expect(res.reload).toBe(expectedReload);
    const postCall = calls.find((c) => c.method === "POST");
    expect(postCall?.headers.get("x-csrf-token")).toBe("csrf-sponsor-1");
  });

  it("401 redireciona para /painel/entrar; 403 mfa_required → /painel/2fa; 403 RBAC → Sem permissão (sem ciclo)", async () => {
    stubApi({
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      "GET /api/v1/auth/session": SESSION_ADMIN,
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/reject`]: { status: 401 },
    });
    const e401 = await thrown(() =>
      decideSponsorshipAction(
        DECISION_INITIAL_STATE,
        form({ action: "rejeitar", entity_id: ENTITY_A, sponsorship_id: SP_A, store_name: "L", reason: "Motivo" }),
      ),
    );
    expect((e401 as Redirect).to).toBe("/painel/entrar");

    stubApi({
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      "GET /api/v1/auth/session": SESSION_ADMIN,
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/reject`]: {
        status: 403,
        body: { error: { code: "mfa_required" } },
      },
    });
    const e403Mfa = await thrown(() =>
      decideSponsorshipAction(
        DECISION_INITIAL_STATE,
        form({ action: "rejeitar", entity_id: ENTITY_A, sponsorship_id: SP_A, store_name: "L", reason: "Motivo" }),
      ),
    );
    expect((e403Mfa as Redirect).to).toBe("/painel/2fa");

    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      "GET /api/v1/auth/session": SESSION_ADMIN,
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/reject`]: {
        status: 403,
        body: { error: { code: "forbidden" } },
      },
    });
    const rbacActionRes = await decideSponsorshipAction(
      DECISION_INITIAL_STATE,
      form({ action: "rejeitar", entity_id: ENTITY_A, sponsorship_id: SP_A, store_name: "L", reason: "Motivo" }),
    );
    expect(rbacActionRes.status).toBe("error");
    expect(rbacActionRes.message).toBe(S.errors.forbidden);

    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/sponsors/mine": { status: 403, body: { error: { code: "forbidden" } } },
    });
    const forbiddenPageHtml = renderToStaticMarkup((await PatrociniosPage()) as ReactElement);
    expect(forbiddenPageHtml).toContain(S.forbiddenTitle);
    expect(forbiddenPageHtml).toContain(S.forbiddenBody);
  });

  it("fluxo sem JS: página /decidir mostra aviso de revogação e action redireciona com feito=revogado", async () => {
    stubApi({
      "GET /api/v1/staff/me": ME_OK,
      "GET /api/v1/auth/session": SESSION_ADMIN,
      "GET /api/v1/sponsors/mine": { status: 200, body: ENTITIES },
      [`GET /api/v1/sponsors/${ENTITY_A}/sponsorships`]: {
        status: 200,
        body: {
          items: [
            {
              id: SP_A,
              status: "active",
              requested_at: "2026-11-20T09:00:00Z",
              decided_at: "2026-11-21T09:00:00Z",
              valid_from: "2026-11-21T09:00:00Z",
              valid_to: null,
              store: STORE_SHARED,
            },
          ],
          next_cursor: null,
        },
      },
      [`POST /api/v1/sponsors/${ENTITY_A}/sponsorships/${SP_A}/revoke`]: {
        status: 200,
        body: { id: SP_A, status: "revoked", valid_from: "2026-11-21T09:00:00Z", valid_to: "2026-12-01T23:00:00Z" },
      },
    });

    const decidirHtml = renderToStaticMarkup(
      (await DecidirPage({ entidade: ENTITY_A, id: SP_A, acao: "revogar", aba: "ativos" })) as ReactElement,
    );
    expect(decidirHtml).toContain(S.modals.revokeWarning);
    expect(decidirHtml).toContain("Revogar patrocínio");

    const redir = await thrown(() =>
      decideSponsorshipAction(
        DECISION_INITIAL_STATE,
        form({
          action: "revogar",
          entity_id: ENTITY_A,
          sponsorship_id: SP_A,
          store_name: STORE_SHARED.name,
          mode: "page",
          tab: "ativos",
          reason: "Encerramento do estabelecimento.",
        }),
      ),
    );
    expect(redir).toBeInstanceOf(Redirect);
    expect((redir as Redirect).to).toBe(`/painel/patrocinios?entidade=${ENTITY_A}&aba=ativos&feito=revogado`);
    expect(state.revalidated).toContain("/painel/patrocinios");

    const afterHtml = renderToStaticMarkup(
      (await PatrociniosPage({ entidade: ENTITY_A, aba: "ativos", feito: "revogado" })) as ReactElement,
    );
    expect(afterHtml).toContain('role="status"');
    expect(afterHtml).toContain(S.success.revogado);
  });
});
