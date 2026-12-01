const SAFE_SEGMENT_RE = /^[a-zA-Z0-9._-]+$/;

/**
 * Normaliza a base da CDN (`NEXT_PUBLIC_CDN_URL`), aceitando apenas `https://host[:port][/path]`
 * sem credenciais, query, fragmento, espaços ou travessia. Sem URL hardcoded de reserva.
 */
export function normalizeCdnBase(raw?: string | null): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 200 || /[\s\\?#]/.test(trimmed)) return null;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:") return null;
  if (parsed.username || parsed.password || parsed.search || parsed.hash) return null;
  const path = parsed.pathname.replace(/\/+$/, "");
  if (path.includes("..") || path.includes("//")) return null;
  return `${parsed.origin}${path}`;
}

function encodeRelativePath(relative: string): string | null {
  if (!relative || relative.length > 512) return null;
  if (/[\s\\\u0000-\u001f\u007f?#:]/.test(relative)) return null;
  if (relative.startsWith("/") || relative.includes("//") || relative.includes("..")) return null;
  const parts = relative.split("/");
  for (const part of parts) {
    if (!part || part === "." || part === ".." || !SAFE_SEGMENT_RE.test(part)) return null;
  }
  return parts.map(encodeURIComponent).join("/");
}

/**
 * Constrói o URL seguro para imagens da montra:
 * - Caminho relativo (ex.: `lojas/42/prod.webp`) → `NEXT_PUBLIC_CDN_URL + "/" + caminho` (ou `/media/<caminho>` sem CDN).
 * - Caminho `/media/...` → validado e devolvido no próprio domínio.
 * - URL já prefixado pelo próprio `NEXT_PUBLIC_CDN_URL` → aceite após validação de caminho.
 * - Qualquer URL externo, `//...`, `javascript:`, `data:` ou travessia → `null`.
 */
export function resolveMediaUrl(
  raw: string | null | undefined,
  cdnBase: string | undefined = process.env.NEXT_PUBLIC_CDN_URL,
): string | null {
  if (typeof raw !== "string") return null;
  const value = raw.trim();
  if (!value || value.length > 512) return null;
  if (/[\s\\\u0000-\u001f\u007f?#]/.test(value)) return null;
  if (value.includes("..") || value.startsWith("//")) return null;

  const base = normalizeCdnBase(cdnBase);

  if (base && value.startsWith(`${base}/`)) {
    const rest = value.slice(base.length + 1);
    const encoded = encodeRelativePath(rest);
    return encoded ? `${base}/${encoded}` : null;
  }

  if (value.startsWith("/media/")) {
    const rest = value.slice("/media/".length);
    const encoded = encodeRelativePath(rest);
    return encoded ? `/media/${encoded}` : null;
  }

  if (value.startsWith("/") || /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(value)) {
    return null;
  }

  const encoded = encodeRelativePath(value);
  if (!encoded) return null;
  return base ? `${base}/${encoded}` : `/media/${encoded}`;
}

/**
 * Valida `theme_config.logo_url`: aceita `/media/...` ou caminho relativo seguro
 * (combinado com `NEXT_PUBLIC_CDN_URL`); ignora URLs externos ou inseguros.
 */
export function resolveLogoUrl(
  raw: string | null | undefined,
  cdnBase: string | undefined = process.env.NEXT_PUBLIC_CDN_URL,
): string | null {
  return resolveMediaUrl(raw, cdnBase);
}
