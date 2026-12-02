import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Page } from "@playwright/test";

// Montra pública: home, categorias, listagem, pesquisa e lojas (cartão 04/11).
// - Sempre: em PLATFORM_ADMIN_HOST=localhost as rotas da montra → 404.
// - E2E_BACKEND=1 (com seed do cartão 13):
//   * Contexto com JS: axe WCAG 2.2 AA, reflow 320 px e termo longo a 375 px sem overflow.
//   * Contexto sem JS: navegação real (home → categoria → ?cursor= → pesquisa → lojas) só com toBeVisible().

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

test("no Host do painel (PLATFORM_ADMIN_HOST) a montra devolve 404", async ({ page }) => {
  test.skip(!ADMIN, "Corre apenas quando PLATFORM_ADMIN_HOST=localhost.");
  for (const path of ["/", "/lojas", "/pesquisa", "/categoria/demo-alimentacao"]) {
    const res = await page.goto(path);
    expect(res?.status()).toBe(404);
  }
});

test("com JS: axe WCAG 2.2 AA, reflow 320 px e pesquisa longa sem overflow", async ({ page }) => {
  test.skip(ADMIN || !BACKEND, "Requer E2E_BACKEND=1 num Host de canal.");

  await page.goto("/");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await expect(page.getByRole("heading", { level: 2, name: "Novidades" })).toBeVisible();
  await axeClean(page);

  await page.setViewportSize({ width: 320, height: 700 });
  const overflow320 = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflow320).toBeLessThanOrEqual(0);

  await page.setViewportSize({ width: 375, height: 812 });
  await page.goto(`/pesquisa?q=${"a".repeat(200)}`);
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  const overflowSearch = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflowSearch).toBeLessThanOrEqual(0);

  await page.goto("/categoria/demo-alimentacao");
  await expect(page.getByRole("navigation", { name: "Migalhas" })).toBeVisible();
  await axeClean(page);

  await page.goto("/pesquisa?q=P%C3%A3o");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await axeClean(page);

  await page.goto("/lojas");
  await expect(page.getByRole("heading", { level: 1, name: "Lojas" })).toBeVisible();
  await axeClean(page);
});

test("sem JS: navegação da home à categoria, paginação, pesquisa e lojas", async ({ browser, baseURL }) => {
  test.skip(ADMIN || !BACKEND, "Requer E2E_BACKEND=1 num Host de canal.");

  const ctx = await browser.newContext({ javaScriptEnabled: false, baseURL });
  const page = await ctx.newPage();

  await page.goto("/");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await expect(page.getByRole("heading", { level: 2, name: "Novidades" })).toBeVisible();
  await expect(page.locator('article a[href^="/produto/"]').first()).toBeVisible();

  await page.goto("/categoria/demo-alimentacao");
  await expect(page.getByRole("navigation", { name: "Migalhas" })).toBeVisible();

  const loadMore = page.getByRole("link", { name: "Carregar mais" });
  if (await loadMore.count()) {
    await loadMore.click();
    await expect(page).toHaveURL(/cursor=/);
    await expect(page.locator('article a[href^="/produto/"]').first()).toBeVisible();
  }

  await page.goto("/pesquisa");
  const pageSearch = page.getByRole("search", { name: "Pesquisar no catálogo" });
  await pageSearch.getByRole("searchbox").fill("Pão");
  await pageSearch.getByRole("button", { name: "Pesquisar" }).click();
  await expect(page).toHaveURL(/\/pesquisa\?q=/);
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();

  await page.goto("/lojas");
  await expect(page.getByRole("heading", { level: 1, name: "Lojas" })).toBeVisible();

  await ctx.close();
});
