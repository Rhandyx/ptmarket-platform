import "server-only";
import type { Middleware } from "openapi-fetch";
import { ApiError } from "../../../lib/api";
import type { components } from "../../../lib/api/schema";
import { createServerApi } from "../../../lib/api/server";
import { copySetCookies, type StaffDeps } from "../../../lib/api/staff";
import { HISTORY_STATUSES, type HistoryStatus } from "./validation";

export type MySponsorEntity = components["schemas"]["MySponsorEntity"];
export type EntitySponsorshipItem = components["schemas"]["EntitySponsorshipItem"];
export type EntitySponsorshipPage = components["schemas"]["EntitySponsorshipPage"];
export type SponsoredStore = components["schemas"]["SponsoredStore"];
export type SponsorshipDecision = components["schemas"]["SponsorshipDecision"];
export type ApproveBody = components["schemas"]["ApproveBody"];
export type DecisionReasonBody = components["schemas"]["DecisionReasonBody"];

export type SponsorApiFailure =
  | { ok: false; kind: "unauthorized" }
  | { ok: false; kind: "mfa_required" }
  | { ok: false; kind: "forbidden" }
  | { ok: false; kind: "not_found" }
  | { ok: false; kind: "conflict" }
  | { ok: false; kind: "not_eligible" }
  | { ok: false; kind: "bad_request" }
  | { ok: false; kind: "unavailable" };

export type SponsorApiResult<T> = { ok: true; value: T } | SponsorApiFailure;

type Api = ReturnType<typeof createServerApi>;

function hasMfaRequiredCode(body: unknown): boolean {
  if (!body || typeof body !== "object") return false;
  const obj = body as { code?: unknown; error?: { code?: unknown } };
  return obj.code === "mfa_required" || obj.error?.code === "mfa_required";
}

async function failureFromStatus(
  status: number,
  res: Response | undefined,
): Promise<SponsorApiFailure> {
  switch (status) {
    case 401:
      return { ok: false, kind: "unauthorized" };
    case 403: {
      if (res) {
        try {
          const body: unknown = await res.clone().json();
          if (hasMfaRequiredCode(body)) {
            return { ok: false, kind: "mfa_required" };
          }
        } catch {
          // Corpo vazio ou não-JSON: tratar como forbidden (RBAC/impersonation).
        }
      }
      return { ok: false, kind: "forbidden" };
    }
    case 404:
      return { ok: false, kind: "not_found" };
    case 409:
      return { ok: false, kind: "conflict" };
    case 422:
      return { ok: false, kind: "not_eligible" };
    case 400:
      return { ok: false, kind: "bad_request" };
    default:
      return { ok: false, kind: "unavailable" };
  }
}

async function run<T>(deps: StaffDeps, fn: (api: Api) => Promise<T>): Promise<SponsorApiResult<T>> {
  let last: Response | undefined;
  const capture: Middleware = {
    onResponse({ response }) {
      last = response.clone();
      return undefined;
    },
  };
  try {
    const api = createServerApi(deps.incoming, deps.api ?? {});
    api.use(capture);
    let data: T;
    try {
      data = await fn(api);
    } finally {
      if (last) copySetCookies(last, deps.cookies);
    }
    if (!last) return { ok: false, kind: "unavailable" };
    return { ok: true, value: data };
  } catch (e) {
    if (e instanceof ApiError) return failureFromStatus(e.status, last);
    return { ok: false, kind: "unavailable" };
  }
}

async function mutationContext(
  deps: StaffDeps,
): Promise<SponsorApiResult<{ csrfToken: string; headers: Record<string, string> }>> {
  const s = await run(deps, (api) => api.GET("/api/v1/auth/session"));
  if (!s.ok) return s;
  const session = s.value.data;
  if (!session || !session.authenticated || !session.csrf_token) {
    return { ok: false, kind: "unauthorized" };
  }
  const headers: Record<string, string> = { "X-CSRF-Token": session.csrf_token };
  const origin = deps.incoming.get("origin");
  if (origin) headers.Origin = origin;
  return { ok: true, value: { csrfToken: session.csrf_token, headers } };
}

export async function fetchMySponsors(deps: StaffDeps): Promise<SponsorApiResult<MySponsorEntity[]>> {
  const r = await run(deps, (api) => api.GET("/api/v1/sponsors/mine"));
  if (!r.ok) return r;
  return { ok: true, value: r.value.data ?? [] };
}

export async function fetchEntitySponsorships(
  deps: StaffDeps,
  opts: { entityId: string; status?: string; cursor?: string | null; limit?: number },
): Promise<SponsorApiResult<EntitySponsorshipPage>> {
  const r = await run(deps, (api) =>
    api.GET("/api/v1/sponsors/{entity_id}/sponsorships", {
      params: {
        path: { entity_id: opts.entityId },
        query: {
          ...(opts.status ? { status: opts.status } : {}),
          ...(opts.cursor ? { cursor: opts.cursor } : {}),
          limit: opts.limit ?? 25,
        },
      },
    }),
  );
  if (!r.ok) return r;
  if (!r.value.data) return { ok: false, kind: "unavailable" };
  return { ok: true, value: r.value.data };
}

export async function fetchHistorySponsorships(
  deps: StaffDeps,
  opts: { entityId: string; historyStatus: HistoryStatus; cursor?: string | null; limit?: number },
): Promise<SponsorApiResult<EntitySponsorshipPage>> {
  if (opts.historyStatus !== "all") {
    return fetchEntitySponsorships(deps, {
      entityId: opts.entityId,
      status: opts.historyStatus,
      cursor: opts.cursor,
      limit: opts.limit ?? 25,
    });
  }

  const collected: EntitySponsorshipItem[] = [];
  let cursor = opts.cursor ?? null;
  let pages = 0;

  while (pages < 3) {
    pages += 1;
    const page = await fetchEntitySponsorships(deps, {
      entityId: opts.entityId,
      cursor,
      limit: opts.limit ?? 25,
    });
    if (!page.ok) return page;
    for (const item of page.value.items) {
      if ((HISTORY_STATUSES as readonly string[]).includes(item.status)) {
        collected.push(item);
      }
    }
    cursor = page.value.next_cursor ?? null;
    if (collected.length > 0 || !cursor) {
      break;
    }
  }

  return {
    ok: true,
    value: {
      items: collected,
      next_cursor: cursor,
    },
  };
}

export async function approveSponsorship(
  deps: StaffDeps,
  entityId: string,
  id: string,
  body: ApproveBody,
): Promise<SponsorApiResult<SponsorshipDecision>> {
  const ctx = await mutationContext(deps);
  if (!ctx.ok) return ctx;
  const r = await run(deps, (api) =>
    api.POST("/api/v1/sponsors/{entity_id}/sponsorships/{id}/approve", {
      params: {
        header: { "X-CSRF-Token": ctx.value.csrfToken },
        path: { entity_id: entityId, id },
      },
      body,
      headers: ctx.value.headers,
    }),
  );
  if (!r.ok) return r;
  if (!r.value.data) return { ok: false, kind: "unavailable" };
  return { ok: true, value: r.value.data };
}

export async function rejectSponsorship(
  deps: StaffDeps,
  entityId: string,
  id: string,
  body: DecisionReasonBody,
): Promise<SponsorApiResult<SponsorshipDecision>> {
  const ctx = await mutationContext(deps);
  if (!ctx.ok) return ctx;
  const r = await run(deps, (api) =>
    api.POST("/api/v1/sponsors/{entity_id}/sponsorships/{id}/reject", {
      params: {
        header: { "X-CSRF-Token": ctx.value.csrfToken },
        path: { entity_id: entityId, id },
      },
      body,
      headers: ctx.value.headers,
    }),
  );
  if (!r.ok) return r;
  if (!r.value.data) return { ok: false, kind: "unavailable" };
  return { ok: true, value: r.value.data };
}

export async function revokeSponsorship(
  deps: StaffDeps,
  entityId: string,
  id: string,
  body: DecisionReasonBody,
): Promise<SponsorApiResult<SponsorshipDecision>> {
  const ctx = await mutationContext(deps);
  if (!ctx.ok) return ctx;
  const r = await run(deps, (api) =>
    api.POST("/api/v1/sponsors/{entity_id}/sponsorships/{id}/revoke", {
      params: {
        header: { "X-CSRF-Token": ctx.value.csrfToken },
        path: { entity_id: entityId, id },
      },
      body,
      headers: ctx.value.headers,
    }),
  );
  if (!r.ok) return r;
  if (!r.value.data) return { ok: false, kind: "unavailable" };
  return { ok: true, value: r.value.data };
}
