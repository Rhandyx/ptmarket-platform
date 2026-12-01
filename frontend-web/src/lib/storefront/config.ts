import { resolveLogoUrl } from "./media";

const HEX_COLOR_RE = /^#[0-9a-fA-F]{6}$/;
const INTERNAL_PATH_RE = /^\/(?!\/)[A-Za-z0-9._~/-]*$/;
const CONTROL_OR_BS_RE = /[\s\\\u0000-\u001f\u007f]/;

export type ParsedThemeConfig = {
  primaryColor: string | null;
  logoUrl: string | null;
};

export type ParsedLegalConfig = {
  entityName: string | null;
  nif: string | null;
  ralEntity: string | null;
  livroReclamacoesUrl: string | null;
  accessibilityStatementUrl: string | null;
};

function cleanText(v: unknown, max = 240): string | null {
  if (typeof v !== "string") return null;
  const trimmed = v.trim();
  if (!trimmed || trimmed.length > max) return null;
  return trimmed;
}

function cleanExternalHttpsUrl(v: unknown): string | null {
  if (typeof v !== "string" || /[\u0000-\u001f\u007f]/.test(v)) return null;
  const s = cleanText(v, 512);
  if (!s || CONTROL_OR_BS_RE.test(s)) return null;
  try {
    const url = new URL(s);
    if (url.protocol !== "https:" || url.username || url.password) return null;
    return url.toString();
  } catch {
    return null;
  }
}

function cleanInternalOrHttpsUrl(v: unknown): string | null {
  if (typeof v !== "string" || /[\u0000-\u001f\u007f]/.test(v)) return null;
  const s = cleanText(v, 512);
  if (!s || CONTROL_OR_BS_RE.test(s)) return null;
  if (s.startsWith("/")) {
    return INTERNAL_PATH_RE.test(s) && !s.includes("..") && !s.includes("//") ? s : null;
  }
  return cleanExternalHttpsUrl(s);
}

/**
 * Extrai `theme_config` do canal:
 * - `primary_color`: só é aceite se casar com `^#[0-9a-fA-F]{6}$`.
 * - `logo_url`: só caminhos `/media/...` ou relativos seguros (externos ignorados).
 */
export function parseThemeConfig(
  raw: unknown,
  cdnBase: string | undefined = process.env.NEXT_PUBLIC_CDN_URL,
): ParsedThemeConfig {
  const obj = raw && typeof raw === "object" ? (raw as Record<string, unknown>) : {};
  const rawColor = typeof obj.primary_color === "string" ? obj.primary_color.trim() : "";
  const primaryColor = HEX_COLOR_RE.test(rawColor) ? rawColor : null;
  const logoUrl = resolveLogoUrl(typeof obj.logo_url === "string" ? obj.logo_url : null, cdnBase);
  return { primaryColor, logoUrl };
}

export function parseLegalConfig(raw: unknown): ParsedLegalConfig {
  const obj = raw && typeof raw === "object" ? (raw as Record<string, unknown>) : {};
  return {
    entityName: cleanText(obj.entity_name, 160),
    nif: cleanText(obj.nif, 32),
    ralEntity: cleanText(obj.ral_entity, 240),
    livroReclamacoesUrl: cleanExternalHttpsUrl(obj.livro_reclamacoes_url),
    accessibilityStatementUrl: cleanInternalOrHttpsUrl(obj.accessibility_statement_url),
  };
}
