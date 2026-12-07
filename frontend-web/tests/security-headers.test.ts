import { NextRequest } from "next/server";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { buildCsp, parseCdnOrigin, proxy } from "../src/proxy";

const get = (url = "https://exemplo.pt/") => proxy(new NextRequest(url));

function parseDirectives(csp: string): Record<string, string> {
  return Object.fromEntries(
    csp.split(";").map((d) => {
      const [name = "", ...values] = d.trim().split(/\s+/);
      return [name, values.join(" ")];
    }),
  );
}

describe("cabeçalhos de segurança em /", () => {
  const h = get().headers;

  it("CSP com as diretivas obrigatórias", () => {
    const csp = h.get("content-security-policy") ?? "";
    expect(csp).toContain("default-src 'self'");
    expect(csp).toMatch(/script-src 'self' 'nonce-[^']+' 'strict-dynamic'/);
    expect(csp).toContain("object-src 'none'");
    expect(csp).toContain("base-uri 'self'");
    expect(csp).toContain("frame-ancestors 'none'");
  });

  it("Turnstile: só frame-src https://challenges.cloudflare.com; script-src sem hosts nem unsafe-inline", () => {
    const csp = h.get("content-security-policy") ?? "";
    const directives = parseDirectives(csp);
    expect(directives["frame-src"]).toBe("https://challenges.cloudflare.com");
    expect(directives["script-src"]).toMatch(/^'self' 'nonce-[^']+' 'strict-dynamic'$/);
    expect(csp).not.toContain("unsafe-inline");
    expect(Object.keys(directives).sort()).toEqual(
      [
        "default-src",
        "script-src",
        "style-src",
        "img-src",
        "font-src",
        "frame-src",
        "object-src",
        "base-uri",
        "form-action",
        "frame-ancestors",
      ].sort(),
    );
  });

  it("HSTS sem includeSubDomains nem preload", () => {
    const hsts = h.get("strict-transport-security") ?? "";
    expect(hsts).toBe("max-age=31536000");
    expect(hsts).not.toMatch(/preload|includeSubDomains/i);
  });

  it("restantes cabeçalhos", () => {
    expect(h.get("x-content-type-options")).toBe("nosniff");
    expect(h.get("referrer-policy")).toBe("strict-origin-when-cross-origin");
    expect(h.get("permissions-policy")).toBeTruthy();
    expect(h.get("cross-origin-opener-policy")).toBe("same-origin");
  });

  it("nonce diferente em cada pedido", () => {
    const nonce = (r: Response) => /'nonce-([^']+)'/.exec(r.headers.get("content-security-policy") ?? "")?.[1];
    const a = nonce(get());
    const b = nonce(get());
    expect(a).toBeTruthy();
    expect(a).not.toBe(b);
  });

  it("define Vary: Host em /robots.txt, /sitemap.xml e /sitemap/0.xml", () => {
    for (const path of ["/robots.txt", "/sitemap.xml", "/sitemap/0.xml"]) {
      const res = get(`https://lojaportugal.pt${path}`);
      expect(res.headers.get("vary")).toBe("Host");
    }
  });
});

describe("CSP img-src com CDN_PUBLIC_URL (cartão 19)", () => {
  let prevCdn: string | undefined;

  beforeEach(() => {
    prevCdn = process.env.CDN_PUBLIC_URL;
  });

  afterEach(() => {
    if (prevCdn === undefined) {
      delete process.env.CDN_PUBLIC_URL;
    } else {
      process.env.CDN_PUBLIC_URL = prevCdn;
    }
  });

  it.each([
    ["https://cdn.ptmarket.pt", "https://cdn.ptmarket.pt"],
    ["https://localhost:3101", "https://localhost:3101"],
    ["https://CDN.ptmarket.pt", "https://cdn.ptmarket.pt"],
  ])("origem válida (%s) entra em img-src e o resto da CSP fica idêntico", (raw, expectedOrigin) => {
    expect(parseCdnOrigin(raw)).toBe(expectedOrigin);

    for (const isDev of [false, true]) {
      const baseCsp = buildCsp("nonce-teste", isDev, undefined);
      const cdnCsp = buildCsp("nonce-teste", isDev, raw);

      expect(cdnCsp).toBe(
        baseCsp.replace("img-src 'self' blob: data:", `img-src 'self' ${expectedOrigin} blob: data:`),
      );

      const baseDirs = parseDirectives(baseCsp);
      const cdnDirs = parseDirectives(cdnCsp);
      expect(cdnDirs["img-src"]).toBe(`'self' ${expectedOrigin} blob: data:`);
      for (const key of Object.keys(baseDirs)) {
        if (key !== "img-src") {
          expect(cdnDirs[key]).toBe(baseDirs[key]);
        }
      }
    }
  });

  it.each([
    undefined,
    "",
    "   ",
    "http://cdn.ptmarket.pt",
    "https://cdn.ptmarket.pt/x",
    "https://cdn.ptmarket.pt/",
    "https://a.pt; script-src *",
    "https://a.pt,https://b.pt",
    "https://a.pt https://b.pt",
    " https://cdn.ptmarket.pt",
    "https://cdn.ptmarket.pt ",
    "https://*.ptmarket.pt",
    "https:",
    "*",
    "https://user:pass@cdn.ptmarket.pt",
    "https://cdn.ptmarket.pt?q=1",
    "https://cdn.ptmarket.pt#h",
    "https://cdn.ptmarket.pt:0",
    "https://cdn.ptmarket.pt:99999",
    "https://cdn.ptmarket.pt\nscript-src *",
  ])("valor inválido ou ausente (%j) falha fechado para 'self' blob: data:", (raw) => {
    expect(parseCdnOrigin(raw)).toBeNull();
    const baseCsp = buildCsp("nonce-teste", false, undefined);
    const actualCsp = buildCsp("nonce-teste", false, raw);
    expect(actualCsp).toBe(baseCsp);
    expect(parseDirectives(actualCsp)["img-src"]).toBe("'self' blob: data:");
  });

  it("proxy aplica a mesma origem válida em todos os Hosts e falha fechado se inválida", () => {
    process.env.CDN_PUBLIC_URL = "https://cdn.ptmarket.pt";
    for (const url of [
      "https://lojaportugal.pt/",
      "https://demo-camara.localhost/",
      "https://admin.ptmarket.pt/painel",
    ]) {
      const csp = get(url).headers.get("content-security-policy") ?? "";
      expect(parseDirectives(csp)["img-src"]).toBe("'self' https://cdn.ptmarket.pt blob: data:");
    }

    process.env.CDN_PUBLIC_URL = "https://a.pt; script-src *";
    const badCsp = get("https://demo-camara.localhost/").headers.get("content-security-policy") ?? "";
    expect(parseDirectives(badCsp)["img-src"]).toBe("'self' blob: data:");

    delete process.env.CDN_PUBLIC_URL;
    const missingCsp = get("https://demo-camara.localhost/").headers.get("content-security-policy") ?? "";
    expect(parseDirectives(missingCsp)["img-src"]).toBe("'self' blob: data:");
  });
});
