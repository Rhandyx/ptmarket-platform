import type { components } from "../../../../lib/api/schema";

type Variant = components["schemas"]["Variant"];

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SLUG_RE = /^[a-z0-9-]{1,64}$/;

export function isUuid(value: string): boolean {
  return UUID_RE.test(value);
}

export function isValidSlug(slug: string): boolean {
  return SLUG_RE.test(slug);
}

export function singleQueryParam(v: string | string[] | undefined): string | null {
  return typeof v === "string" ? v : null;
}

/** Divide descrição de lojista em parágrafos de texto puro (nunca interpreta HTML/Markdown). */
export function splitPlainTextParagraphs(raw: string): string[] {
  return raw
    .split(/\r?\n\s*\r?\n|\r?\n/)
    .map((p) => p.trim())
    .filter(Boolean);
}

function scalarText(value: unknown): string | null {
  if (typeof value === "string") {
    const trimmed = value.trim();
    return trimmed ? trimmed.slice(0, 240) : null;
  }
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  if (typeof value === "boolean") return value ? "Sim" : "Não";
  if (Array.isArray(value)) {
    const parts = value
      .map((item) => (typeof item === "string" ? item.trim() : typeof item === "number" && Number.isFinite(item) ? String(item) : null))
      .filter((x): x is string => Boolean(x));
    return parts.length > 0 ? parts.join(", ").slice(0, 240) : null;
  }
  return null;
}

/** Extrai pares chave/valor seguros de `attributes` (JSON livre). */
export function parseSafeAttributes(raw: unknown): Array<{ key: string; value: string }> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return [];
  const entries: Array<{ key: string; value: string }> = [];
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    const key = k.trim();
    const value = scalarText(v);
    if (key && value) {
      entries.push({ key: key.slice(0, 80), value });
    }
    if (entries.length >= 30) break;
  }
  return entries;
}

export function formatVariantLabel(variant: Variant, index: number, fallbackPrefix = "Opção"): string {
  const attrs = parseSafeAttributes(variant.attributes);
  if (attrs.length === 0) {
    return `${fallbackPrefix} ${index + 1}`;
  }
  return attrs.map((a) => `${a.key}: ${a.value}`).join(" · ");
}

/** Tolera JSON livre de morada do lojista; devolve apenas texto simples. */
export function parseStoreAddress(raw: unknown): string | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  const keys = [
    "street",
    "line1",
    "address_line1",
    "line2",
    "address_line2",
    "postal_code",
    "city",
    "locality",
    "parish",
    "municipality",
    "district",
    "country",
  ];
  const parts: string[] = [];
  for (const k of keys) {
    const val = obj[k];
    if (typeof val === "string") {
      const cleaned = val.trim();
      if (cleaned) parts.push(cleaned.slice(0, 120));
    }
  }
  if (parts.length === 0) {
    for (const val of Object.values(obj)) {
      if (typeof val === "string" && val.trim()) {
        parts.push(val.trim().slice(0, 120));
      }
      if (parts.length >= 6) break;
    }
  }
  return parts.length > 0 ? parts.join(", ") : null;
}

const DAY_LABELS: Record<string, string> = {
  mon: "Segunda-feira",
  monday: "Segunda-feira",
  tue: "Terça-feira",
  tuesday: "Terça-feira",
  wed: "Quarta-feira",
  wednesday: "Quarta-feira",
  thu: "Quinta-feira",
  thursday: "Quinta-feira",
  fri: "Sexta-feira",
  friday: "Sexta-feira",
  sat: "Sábado",
  saturday: "Sábado",
  sun: "Domingo",
  sunday: "Domingo",
};

function formatDayValue(raw: unknown): string | null {
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    return trimmed ? trimmed.slice(0, 120) : null;
  }
  if (raw && typeof raw === "object" && !Array.isArray(raw)) {
    const o = raw as Record<string, unknown>;
    if (o.closed === true) return "Encerrado";
    const open = typeof o.open === "string" ? o.open.trim() : "";
    const close = typeof o.close === "string" ? o.close.trim() : "";
    if (open && close) return `${open} – ${close}`.slice(0, 60);
    if (typeof o.hours === "string" && o.hours.trim()) return o.hours.trim().slice(0, 120);
  }
  return null;
}

/** Valida `business_hours` (JSON livre do lojista) para texto legível seguro. */
export function parseBusinessHours(raw: unknown): Array<{ label: string; value: string }> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return [];
  const rows: Array<{ label: string; value: string }> = [];
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    const cleanKey = k.trim();
    const label = DAY_LABELS[cleanKey.toLowerCase()] ?? cleanKey.slice(0, 40);
    const value = formatDayValue(v);
    if (label && value) {
      rows.push({ label, value });
    }
    if (rows.length >= 14) break;
  }
  return rows;
}

const SIMPLE_EMAIL_RE = /^[A-Za-z0-9._+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/;

export function safeMailtoHref(email: string | null | undefined): string | null {
  if (typeof email !== "string") return null;
  const trimmed = email.trim();
  if (!trimmed || trimmed.length > 254 || !SIMPLE_EMAIL_RE.test(trimmed)) return null;
  return `mailto:${trimmed}`;
}

export function safeTelHref(phone: string | null | undefined): string | null {
  if (typeof phone !== "string") return null;
  const cleaned = phone.trim().replace(/[^+\d]/g, "");
  if (cleaned.length < 6 || cleaned.length > 20) return null;
  return `tel:${cleaned}`;
}
