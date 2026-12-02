import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Page } from "@playwright/test";

// Montra pública: ficha de produto, loja e entidade (cartão 04/12).
// - Sempre: em PLATFORM_ADMIN_HOST=localhost estas rotas → 404.
// - E2E_BACKEND=1 (com seed do cartão 13):
//   * Contexto com JS: axe WCAG 2.2 AA, 0 erros CSP na consola, JSON-LD válido com nonce, reflow 320 px.
//   * Contexto sem JS: troca de variante (?v=), ficha de loja e página da entidade só com toBeVisible().

const ADMIN = process.env.PLATFORM_ADMIN_HOST === "localhost";
const BACKEND = process.env.E2E_BACKEND === "1";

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

test("no Host do painel (PLATFORM_ADMIN_HOST) produto/loja/entidade devolvem 404", async ({ page }) => {
  test.skip(!ADMIN, "Corre apenas quando PLATFORM_ADMIN_HOST=localhost.");
  for (const path of [
    "/produto/0194b1a0-0001-7000-8000-000000000001",
    "/loja/demo-padaria-do-rossio",
    "/entidade/demo-camara-municipio",
  ]) {
    const res = await page.goto(path);
    expect(res?.status()).toBe(404);
  }
});

test("com JS: axe WCAG 2.2 AA, JSON-LD válido com nonce, CSP limpa e reflow 320 px", async ({ page }) => {
  test.skip(ADMIN || !BACKEND, "Requer E2E_BACKEND=1 num Host de canal.");

  const cspErrors: string[] = [];
  page.on("console", (msg) => {
    if (msg.type() === "error" && /content security policy|csp/i.test(msg.text())) {
      cspErrors.push(msg.text());
    }
  });

  await page.goto("/");
  const firstProductHref = await page.locator('article a[href^="/produto/"]').first().getAttribute("href");
  expect(firstProductHref).toBeTruthy();

  await page.goto(firstProductHref!);
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await axeClean(page);

  const jsonLdScripts = await page.locator('script[type="application/ld+json"]').allTextContents();
  expect(jsonLdScripts.length).toBeGreaterThanOrEqual(1);
  const parsed = jsonLdScripts.map((raw) => JSON.parse(raw) as { "@type"?: string });
  expect(parsed.some((item) => item["@type"] === "Product")).toBe(true);
  // O browser esconde o atributo `nonce` depois do parse (HTML, "nonce hiding"): ler a propriedade.
  const jsonLdNonce = await page
    .locator('script[type="application/ld+json"]')
    .first()
    .evaluate((el) => (el as HTMLScriptElement).nonce);
  expect(jsonLdNonce).toMatch(/.+/);

  await page.setViewportSize({ width: 320, height: 700 });
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflow).toBeLessThanOrEqual(0);

  await page.goto("/loja/demo-quinta-do-vale");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await axeClean(page);

  await page.goto("/entidade/demo-camara-municipio");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await axeClean(page);

  expect(cspErrors).toEqual([]);
});

test("sem JS: ficha de produto com troca de variante, loja e entidade", async ({ browser, baseURL }) => {
  test.skip(ADMIN || !BACKEND, "Requer E2E_BACKEND=1 num Host de canal.");

  const ctx = await browser.newContext({ javaScriptEnabled: false, baseURL });
  const page = await ctx.newPage();

  await page.goto("/");
  const firstProductLink = page.locator('article a[href^="/produto/"]').first();
  await expect(firstProductLink).toBeVisible();
  await firstProductLink.click();
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();

  const variantRadios = page.locator('form input[type="radio"][name="v"]');
  if ((await variantRadios.count()) > 1) {
    await variantRadios.nth(1).check();
    await page.getByRole("button", { name: "Ver opção" }).click();
    await expect(page).toHaveURL(/\?v=/);
    await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  }

  await page.goto("/loja/demo-quinta-do-vale");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await expect(page.getByRole("heading", { level: 2, name: "Identificação legal do vendedor" })).toBeVisible();

  await page.goto("/entidade/demo-camara-municipio");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();

  await ctx.close();
});
