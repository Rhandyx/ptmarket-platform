import { PATROCINIOS_STRINGS as S } from "./strings";

export type TabKey = "pendentes" | "ativos" | "historico";
export type HistoryStatus = "all" | "rejected" | "revoked" | "expired";
export type DecisionAction = "aprovar" | "rejeitar" | "revogar";
export type DoneNotice = "aprovado" | "rejeitado" | "revogado";
export type SponsorshipStatus = "pending" | "active" | "rejected" | "revoked" | "expired";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DATE_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

export const HISTORY_STATUSES: readonly SponsorshipStatus[] = ["rejected", "revoked", "expired"];

export function isUuid(value: string): boolean {
  return UUID_RE.test(value.trim());
}

export function singleParam(v: string | string[] | undefined): string | null {
  return typeof v === "string" ? v : null;
}

export function parseTab(v: string | string[] | undefined): TabKey {
  const s = singleParam(v);
  if (s === "ativos" || s === "historico") return s;
  return "pendentes";
}

export function parseHistoryStatus(v: string | string[] | undefined): HistoryStatus {
  const s = singleParam(v);
  if (s === "rejected" || s === "revoked" || s === "expired") return s;
  return "all";
}

export function parseDecisionAction(v: string | string[] | undefined): DecisionAction | null {
  const s = singleParam(v);
  if (s === "aprovar" || s === "rejeitar" || s === "revogar") return s;
  return null;
}

export function parseDoneNotice(v: string | string[] | undefined): DoneNotice | null {
  const s = singleParam(v);
  if (s === "aprovado" || s === "rejeitado" || s === "revogado") return s;
  return null;
}

export function parseSponsorshipStatus(raw: string): SponsorshipStatus {
  switch (raw) {
    case "pending":
    case "active":
    case "rejected":
    case "revoked":
    case "expired":
      return raw;
    default:
      return "pending";
  }
}

export function entityKindLabel(kind: string): string {
  switch (kind) {
    case "municipality":
      return S.entityKinds.municipality;
    case "parish":
      return S.entityKinds.parish;
    case "association":
      return S.entityKinds.association;
    default:
      return S.entityKinds.fallback;
  }
}

const lisbonDatePartsFormatter = new Intl.DateTimeFormat("en-CA", {
  timeZone: "Europe/Lisbon",
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
});

const lisbonDateTimePartsFormatter = new Intl.DateTimeFormat("en-GB", {
  timeZone: "Europe/Lisbon",
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
  hour: "2-digit",
  hour12: false,
});

const ptDateFormatter = new Intl.DateTimeFormat("pt-PT", {
  timeZone: "Europe/Lisbon",
  day: "2-digit",
  month: "2-digit",
  year: "numeric",
});

const ptDateTimeFormatter = new Intl.DateTimeFormat("pt-PT", {
  timeZone: "Europe/Lisbon",
  day: "2-digit",
  month: "2-digit",
  year: "numeric",
  hour: "2-digit",
  minute: "2-digit",
});

export function todayLisbon(now = new Date()): string {
  return lisbonDatePartsFormatter.format(now);
}

function addDaysIso(isoDate: string, days: number): string {
  const m = DATE_RE.exec(isoDate);
  if (!m) return isoDate;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  const dt = new Date(Date.UTC(y, mo - 1, d + days));
  return `${dt.getUTCFullYear()}-${String(dt.getUTCMonth() + 1).padStart(2, "0")}-${String(dt.getUTCDate()).padStart(2, "0")}`;
}

function parseIsoDateParts(raw: string): { y: number; m: number; d: number } | null {
  const match = DATE_RE.exec(raw);
  if (!match) return null;
  const y = Number(match[1]);
  const m = Number(match[2]);
  const d = Number(match[3]);
  const check = new Date(Date.UTC(y, m - 1, d));
  if (check.getUTCFullYear() !== y || check.getUTCMonth() !== m - 1 || check.getUTCDate() !== d) {
    return null;
  }
  return { y, m, d };
}

function lisbonOffset(y: number, m: number, d: number, boundary: "start" | "end"): "+00:00" | "+01:00" {
  const probe = new Date(Date.UTC(y, m - 1, d, boundary === "start" ? 0 : 22, 30, 0));
  const parts = lisbonDateTimePartsFormatter.formatToParts(probe);
  const hour = Number(parts.find((p) => p.type === "hour")?.value ?? "0");
  if (boundary === "start") {
    return hour === 1 ? "+01:00" : "+00:00";
  }
  return hour === 23 ? "+01:00" : "+00:00";
}

export function lisbonDateToRfc3339(dateStr: string, boundary: "start" | "end"): string | null {
  const p = parseIsoDateParts(dateStr.trim());
  if (!p) return null;
  const off = lisbonOffset(p.y, p.m, p.d, boundary);
  const hhmmss = boundary === "start" ? "00:00:00" : "23:59:59";
  return `${dateStr.trim()}T${hhmmss}${off}`;
}

export type ApproveDatesValidation =
  | { ok: true; validFrom: string | null; validTo: string | null }
  | { ok: false; field: "valid_from" | "valid_to"; message: string };

export function validateApproveDates(
  rawStart: string,
  rawEnd: string,
  now = new Date(),
): ApproveDatesValidation {
  const start = rawStart.trim();
  const end = rawEnd.trim();
  const today = todayLisbon(now);
  const maxStart = addDaysIso(today, 366);

  if (start && !parseIsoDateParts(start)) {
    return { ok: false, field: "valid_from", message: S.validation.dateInvalid };
  }
  if (end && !parseIsoDateParts(end)) {
    return { ok: false, field: "valid_to", message: S.validation.dateInvalid };
  }
  if (start && start < today) {
    return { ok: false, field: "valid_from", message: S.validation.startInPast };
  }
  if (start && start > maxStart) {
    return { ok: false, field: "valid_from", message: S.validation.startTooFar };
  }
  if (start && end && end <= start) {
    return { ok: false, field: "valid_to", message: S.validation.endNotAfterStart };
  }
  if (!start && end && end <= today) {
    return { ok: false, field: "valid_to", message: S.validation.endNotAfterToday };
  }

  let validFrom: string | null = null;
  if (start && start > today) {
    const rfc = lisbonDateToRfc3339(start, "start");
    if (!rfc) return { ok: false, field: "valid_from", message: S.validation.dateInvalid };
    validFrom = rfc;
  }

  let validTo: string | null = null;
  if (end) {
    const rfc = lisbonDateToRfc3339(end, "end");
    if (!rfc) return { ok: false, field: "valid_to", message: S.validation.dateInvalid };
    validTo = rfc;
  }

  return { ok: true, validFrom, validTo };
}

export const REASON_MAX_LENGTH = 500;

export function countChars(value: string): number {
  return Array.from(value).length;
}

export type ReasonValidation =
  | { ok: true; reason: string }
  | { ok: false; message: string };

export function validateReason(raw: string): ReasonValidation {
  const trimmed = raw.trim();
  const len = countChars(trimmed);
  if (len === 0) {
    return { ok: false, message: S.validation.reasonEmpty };
  }
  if (len > REASON_MAX_LENGTH) {
    return { ok: false, message: S.validation.reasonTooLong };
  }
  return { ok: true, reason: trimmed };
}

export function formatDateTimePt(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  return ptDateTimeFormatter.format(d);
}

export function formatDatePt(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  return ptDateFormatter.format(d);
}

export function formatValidity(validFrom?: string | null, validTo?: string | null): string {
  if (!validFrom && !validTo) return S.validityNone;
  const fromText = validFrom ? formatDatePt(validFrom) : S.validityImmediate;
  const toText = validTo ? formatDatePt(validTo) : S.validityNoEnd;
  if (!validFrom && validTo) {
    return `${S.validityUntilPrefix} ${toText}`;
  }
  return `${fromText} — ${toText}`;
}

export function buildPatrociniosHref(opts: {
  entityId?: string;
  tab?: TabKey;
  historyStatus?: HistoryStatus;
  cursor?: string | null;
  done?: DoneNotice | null;
}): string {
  const sp = new URLSearchParams();
  if (opts.entityId) sp.set("entidade", opts.entityId);
  if (opts.tab && opts.tab !== "pendentes") sp.set("aba", opts.tab);
  if (opts.tab === "historico" && opts.historyStatus && opts.historyStatus !== "all") {
    sp.set("estado", opts.historyStatus);
  }
  if (opts.cursor) sp.set("cursor", opts.cursor);
  if (opts.done) sp.set("feito", opts.done);
  const qs = sp.toString();
  return qs ? `/painel/patrocinios?${qs}` : "/painel/patrocinios";
}

export function buildDecidirHref(opts: {
  entityId: string;
  sponsorshipId: string;
  action: DecisionAction;
  tab: TabKey;
  historyStatus?: HistoryStatus;
}): string {
  const sp = new URLSearchParams({
    entidade: opts.entityId,
    id: opts.sponsorshipId,
    acao: opts.action,
    aba: opts.tab,
  });
  if (opts.tab === "historico" && opts.historyStatus && opts.historyStatus !== "all") {
    sp.set("estado", opts.historyStatus);
  }
  return `/painel/patrocinios/decidir?${sp.toString()}`;
}
