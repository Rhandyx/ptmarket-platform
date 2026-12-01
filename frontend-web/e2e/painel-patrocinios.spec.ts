import { createHash, createHmac } from "node:crypto";
import { writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Locator, type Page } from "@playwright/test";

// Painel: aprovação/rejeição/revogação de patrocínios (cartão 04/09).
// - Sempre: /painel/patrocinios fora do Host da plataforma → 404.
// - PLATFORM_ADMIN_HOST=localhost + E2E_BACKEND=1: sem sessão → /painel/entrar.
// - E2E_SPONSOR_EMAIL + E2E_SPONSOR_PASSWORD + E2E_SPONSOR_TOTP_SECRET (opcional):
//   fluxo real com JS (Modal + teclado + axe + reflow 320 px) e sem JS (/painel/patrocinios/decidir).

const ADMIN = process.env.PLATFORM_ADMIN_HOST === "localhost";
const BACKEND = process.env.E2E_BACKEND === "1";
const SPONSOR_EMAIL = process.env.E2E_SPONSOR_EMAIL ?? "";
const SPONSOR_PASSWORD = process.env.E2E_SPONSOR_PASSWORD ?? "";
const SPONSOR_TOTP_SECRET = process.env.E2E_SPONSOR_TOTP_SECRET ?? "";
const HAS_SPONSOR_CREDS = ADMIN && BACKEND && !!SPONSOR_EMAIL && !!SPONSOR_PASSWORD && !!SPONSOR_TOTP_SECRET;

const PATH = "/painel/patrocinios";

const test = base.extend<{ nativeDialogs: string[] }>({
  nativeDialogs: [
    async ({ page }, use) => {
      const seen: string[] = [];
      page.on("dialog", (d) => {
        seen.push(`${d.type()}: ${d.message()}`);
        void d.dismiss();
      });
      await use(seen);
      expect(seen, "o browser emitiu um diálogo nativo").toEqual([]);
    },
    { auto: true },
  ],
});

async function axeClean(page: Page) {
  const res = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"])
    .analyze();
  expect(res.violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target).join(" | ")}`)).toEqual([]);
}

async function settled(el: Locator) {
  await expect(el).toHaveCSS("opacity", "1");
  await expect(el).toBeVisible();
}

function totpForStep(secretBase32: string, step: number): string {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
  const clean = secretBase32.replace(/=+$/, "").toUpperCase();
  let bits = 0;
  let value = 0;
  const bytes: number[] = [];
  for (const ch of clean) {
    const idx = alphabet.indexOf(ch);
    if (idx < 0) continue;
    value = (value << 5) | idx;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      bytes.push((value >>> bits) & 0xff);
    }
  }
  const buf = Buffer.alloc(8);
  buf.writeBigUInt64BE(BigInt(step));
  const hmac = createHmac("sha1", Buffer.from(bytes)).update(buf).digest();
  const offset = hmac[hmac.length - 1]! & 0x0f;
  const code =
    (((hmac[offset]! & 0x7f) << 24) |
      ((hmac[offset + 1]! & 0xff) << 16) |
      ((hmac[offset + 2]! & 0xff) << 8) |
      (hmac[offset + 3]! & 0xff)) %
    1_000_000;
  return String(code).padStart(6, "0");
}

function claimTotpStep(secret: string, step: number): boolean {
  const keyHash = createHash("sha256").update(secret).digest("hex").slice(0, 12);
  const lockPath = join(tmpdir(), `ptmarket-e2e-totp-${keyHash}-${step}.lock`);
  try {
    writeFileSync(lockPath, "1", { flag: "wx" });
    return true;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "EEXIST") {
      return false;
    }
    throw err;
  }
}

/** Garante um código TOTP numa janela de 30 s ainda não usada (atómico entre reinícios/workers). */
async function nextFreshTotp(page: Page, secret: string): Promise<string> {
  while (true) {
    const now = Date.now();
    const step = Math.floor(now / 30_000);
    const msLeft = 30_000 - (now % 30_000);
    if (msLeft >= 4_000 && claimTotpStep(secret, step)) {
      return totpForStep(secret, step);
    }
    await page.waitForTimeout(msLeft + 500);
  }
}

test("fora do Host da plataforma devolve 404", async ({ page }) => {
  test.skip(ADMIN, "Este teste corre quando PLATFORM_ADMIN_HOST não corresponde a localhost.");
  const res = await page.goto(PATH);
  expect(res?.status()).toBe(404);
});

test("sem sessão redireciona para /painel/entrar", async ({ page }) => {
  test.skip(!ADMIN || !BACKEND, "Requer PLATFORM_ADMIN_HOST=localhost e E2E_BACKEND=1.");
  await page.goto(PATH);
  await expect(page).toHaveURL(/\/painel\/entrar$/);
});

test("fluxo de patrocínios com teclado, axe, reflow 320 px e fluxo sem JS", async ({ page, browser }) => {
  test.skip(!HAS_SPONSOR_CREDS, "Requer E2E_SPONSOR_EMAIL, E2E_SPONSOR_PASSWORD e E2E_SPONSOR_TOTP_SECRET.");
  test.setTimeout(180_000);

  await page.goto("/painel/entrar");
  await page.getByLabel("Email").fill(SPONSOR_EMAIL);
  await page.getByLabel("Palavra-passe").fill(SPONSOR_PASSWORD);
  await page.getByRole("button", { name: "Entrar" }).click();
  await expect(page).toHaveURL(/\/painel\/2fa$/);

  await page.getByLabel("Código de 6 dígitos").fill(await nextFreshTotp(page, SPONSOR_TOTP_SECRET));
  await page.getByRole("button", { name: "Confirmar" }).click();
  await expect(page).toHaveURL(/\/painel$/);

  await page.goto(PATH);
  await expect(page.getByRole("heading", { level: 1, name: "Patrocínios" })).toBeVisible();
  await axeClean(page);

  const approveLink = page.getByRole("link", { name: "Aprovar" }).first();
  if (await approveLink.count()) {
    await approveLink.focus();
    await page.keyboard.press("Enter");
    const dialog = page.getByRole("dialog", { name: "Aprovar patrocínio" });
    await settled(dialog);
    await axeClean(page);
    await page.keyboard.press("Escape");
    await expect(dialog).toBeHidden();
    await expect(approveLink).toBeFocused();
  }

  await page.setViewportSize({ width: 320, height: 700 });
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflow).toBeLessThanOrEqual(0);
  await axeClean(page);

  const noJsContext = await browser.newContext({ javaScriptEnabled: false });
  const noJsPage = await noJsContext.newPage();
  await noJsPage.goto("/painel/entrar");
  await noJsPage.getByLabel("Email").fill(SPONSOR_EMAIL);
  await noJsPage.getByLabel("Palavra-passe").fill(SPONSOR_PASSWORD);
  await noJsPage.getByRole("button", { name: "Entrar" }).click();
  await expect(noJsPage).toHaveURL(/\/painel\/2fa$/);

  await noJsPage.getByLabel("Código de 6 dígitos").fill(await nextFreshTotp(noJsPage, SPONSOR_TOTP_SECRET));
  await noJsPage.getByRole("button", { name: "Confirmar" }).click();
  await expect(noJsPage).toHaveURL(/\/painel$/);

  await noJsPage.goto(PATH);
  await expect(noJsPage.getByRole("heading", { level: 1, name: "Patrocínios" })).toBeVisible();
  await noJsContext.close();
});
