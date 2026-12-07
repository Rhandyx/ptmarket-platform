import { NextResponse, type NextRequest } from "next/server";

const CDN_ORIGIN_RE =
  /^https:\/\/(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*|\[[0-9a-fA-F:.]+\])(?::[1-9]\d{0,4})?$/;

/** Valida `CDN_PUBLIC_URL` como `https://host[:porta]` sem caminho/parâmetros/injeção; falha fechado (`null`). */
export function parseCdnOrigin(raw: string | undefined): string | null {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > 200) return null;
  if (!CDN_ORIGIN_RE.test(raw)) return null;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    return null;
  }
  if (
    parsed.protocol !== "https:" ||
    parsed.hostname.length === 0 ||
    parsed.username !== "" ||
    parsed.password !== "" ||
    parsed.pathname !== "/" ||
    parsed.search !== "" ||
    parsed.hash !== "" ||
    parsed.origin === "null"
  ) {
    return null;
  }
  return parsed.origin;
}

/** Cabeçalhos de segurança (spec 12 §3). CSP com nonce novo em cada pedido. */
export function buildCsp(
  nonce: string,
  isDev: boolean,
  // Sem valor por omissão: `undefined` explícito tem de dar só 'self' (testes não dependem do env).
  cdnUrl: string | undefined,
): string {
  const cdnOrigin = parseCdnOrigin(cdnUrl);
  const imgSrc = cdnOrigin ? `img-src 'self' ${cdnOrigin} blob: data:` : "img-src 'self' blob: data:";

  return [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${isDev ? " 'unsafe-eval'" : ""}`,
    `style-src 'self' 'nonce-${nonce}'`,
    imgSrc,
    "font-src 'self'",
    // Cloudflare Turnstile (só no login de staff quando a API pede captcha; o script entra pelo nonce).
    "frame-src https://challenges.cloudflare.com",
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
  ].join("; ");
}

export function proxy(request: NextRequest): NextResponse {
  const nonce = Buffer.from(crypto.randomUUID()).toString("base64");
  const csp = buildCsp(nonce, process.env.NODE_ENV === "development", process.env.CDN_PUBLIC_URL);

  const requestHeaders = new Headers(request.headers);
  requestHeaders.set("x-nonce", nonce);
  requestHeaders.set("Content-Security-Policy", csp);

  const response = NextResponse.next({ request: { headers: requestHeaders } });
  response.headers.set("Content-Security-Policy", csp);
  // Sem includeSubDomains/preload: nos subdomínios das Câmaras o preload abrangeria o domínio delas.
  response.headers.set("Strict-Transport-Security", "max-age=31536000");
  response.headers.set("X-Content-Type-Options", "nosniff");
  response.headers.set("Referrer-Policy", "strict-origin-when-cross-origin");
  response.headers.set(
    "Permissions-Policy",
    "camera=(), microphone=(), geolocation=(), payment=(), usb=()",
  );
  response.headers.set("Cross-Origin-Opener-Policy", "same-origin");
  // Painel: sessões, chave TOTP e códigos de recuperação. Nunca em cache (páginas e Server Actions).
  const path = request.nextUrl.pathname;
  if (path === "/painel" || path.startsWith("/painel/")) {
    response.headers.set("Cache-Control", "private, no-cache, no-store, max-age=0, must-revalidate");
    response.headers.set("Pragma", "no-cache");
  }
  if (path === "/robots.txt" || path === "/sitemap.xml" || path.startsWith("/sitemap/")) {
    response.headers.set("Vary", "Host");
  }
  return response;
}

export const config = {
  matcher: [
    {
      source: "/((?!_next/static|_next/image|favicon.ico).*)",
      missing: [
        { type: "header", key: "next-router-prefetch" },
        { type: "header", key: "purpose", value: "prefetch" },
      ],
    },
  ],
};
