"use server";

import { revalidatePath } from "next/cache";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { staffMe, type StaffDeps } from "../../../lib/api/staff";
import { platformHeaders } from "../session";
import {
  approveSponsorship,
  fetchMySponsors,
  rejectSponsorship,
  revokeSponsorship,
  type SponsorApiFailure,
} from "./api";
import type { DecisionActionState, DecisionFieldError } from "./state";
import { PATROCINIOS_STRINGS as S } from "./strings";
import {
  buildPatrociniosHref,
  isUuid,
  parseDecisionAction,
  parseHistoryStatus,
  parseTab,
  validateApproveDates,
  validateReason,
  type DecisionAction,
  type DoneNotice,
} from "./validation";

function field(fd: FormData, name: string): string {
  const v = fd.get(name);
  return typeof v === "string" ? v : "";
}

function doneCodeFor(action: DecisionAction): DoneNotice {
  switch (action) {
    case "aprovar":
      return "aprovado";
    case "rejeitar":
      return "rejeitado";
    case "revogar":
      return "revogado";
  }
}

function successMessageFor(action: DecisionAction): string {
  return S.success[doneCodeFor(action)];
}

async function mapFailure(
  deps: StaffDeps,
  r: SponsorApiFailure,
  storeName: string,
  attempt: number,
): Promise<DecisionActionState> {
  if (r.kind === "unauthorized") redirect("/painel/entrar");
  if (r.kind === "mfa_required") redirect("/painel/2fa");
  if (r.kind === "forbidden") {
    const me = await staffMe({ incoming: deps.incoming });
    if (!me.ok) {
      if (me.kind === "unauthorized" || me.kind === "forbidden") redirect("/painel/entrar");
    } else if (!me.value.mfa_verified) {
      redirect("/painel/2fa");
    }
    return {
      status: "error",
      message: S.errors.forbidden,
      fieldError: null,
      reload: false,
      doneAction: null,
      storeName,
      attempt,
    };
  }
  switch (r.kind) {
    case "conflict":
      return {
        status: "error",
        message: S.errors.conflict,
        fieldError: null,
        reload: true,
        doneAction: null,
        storeName,
        attempt,
      };
    case "not_eligible":
      return {
        status: "error",
        message: S.errors.notEligible,
        fieldError: null,
        reload: false,
        doneAction: null,
        storeName,
        attempt,
      };
    case "not_found":
      return {
        status: "error",
        message: S.errors.notFound,
        fieldError: null,
        reload: false,
        doneAction: null,
        storeName,
        attempt,
      };
    case "bad_request":
      return {
        status: "error",
        message: S.errors.badRequest,
        fieldError: null,
        reload: false,
        doneAction: null,
        storeName,
        attempt,
      };
    default:
      return {
        status: "error",
        message: S.errors.unavailable,
        fieldError: null,
        reload: false,
        doneAction: null,
        storeName,
        attempt,
      };
  }
}

/**
 * Executa a decisão de patrocínio (`aprovar`, `rejeitar`, `revogar`).
 * Valida antes de chamar a API, verifica se `entity_id` pertence ao utilizador (`/sponsors/mine`)
 * e não faz atualização otimista.
 */
export async function decideSponsorshipAction(
  prev: DecisionActionState,
  fd: FormData,
): Promise<DecisionActionState> {
  const incoming = await platformHeaders();
  const attempt = prev.attempt + 1;
  const action = parseDecisionAction(field(fd, "action"));
  const entityId = field(fd, "entity_id").trim();
  const sponsorshipId = field(fd, "sponsorship_id").trim();
  const storeName = field(fd, "store_name").trim();
  const mode = field(fd, "mode") === "page" ? "page" : "modal";
  const tab = parseTab(field(fd, "tab"));
  const historyStatus = parseHistoryStatus(field(fd, "history_status"));

  const failLocal = (
    message: string,
    fieldError: DecisionFieldError | null = null,
  ): DecisionActionState => ({
    status: "error",
    message,
    fieldError,
    reload: false,
    doneAction: null,
    storeName,
    attempt,
  });

  if (!action || !isUuid(entityId) || !isUuid(sponsorshipId)) {
    return failLocal(S.errors.notFound);
  }

  let approveBody: { valid_from: string | null; valid_to: string | null } | null = null;
  let reasonText: string | null = null;

  if (action === "aprovar") {
    const check = validateApproveDates(field(fd, "valid_from"), field(fd, "valid_to"));
    if (!check.ok) {
      return failLocal(check.message, { field: check.field, message: check.message });
    }
    approveBody = { valid_from: check.validFrom, valid_to: check.validTo };
  } else {
    const check = validateReason(field(fd, "reason"));
    if (!check.ok) {
      return failLocal(check.message, { field: "reason", message: check.message });
    }
    reasonText = check.reason;
  }

  const jar = await cookies();
  const deps: StaffDeps = { incoming, cookies: jar };

  const mine = await fetchMySponsors(deps);
  if (!mine.ok) {
    return mapFailure(deps, mine, storeName, attempt);
  }
  if (!mine.value.some((entity) => entity.id === entityId)) {
    return failLocal(S.errors.notFound);
  }

  const result =
    action === "aprovar"
      ? await approveSponsorship(deps, entityId, sponsorshipId, approveBody ?? {})
      : action === "rejeitar"
        ? await rejectSponsorship(deps, entityId, sponsorshipId, { reason: reasonText ?? "" })
        : await revokeSponsorship(deps, entityId, sponsorshipId, { reason: reasonText ?? "" });

  if (!result.ok) {
    return mapFailure(deps, result, storeName, attempt);
  }

  revalidatePath("/painel/patrocinios");

  if (mode === "page") {
    redirect(
      buildPatrociniosHref({
        entityId,
        tab,
        historyStatus,
        done: doneCodeFor(action),
      }),
    );
  }

  return {
    status: "done",
    message: successMessageFor(action),
    fieldError: null,
    reload: true,
    doneAction: action,
    storeName,
    attempt,
  };
}
