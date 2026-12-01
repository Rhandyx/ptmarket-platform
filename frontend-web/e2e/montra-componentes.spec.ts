import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Page } from "@playwright/test";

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

test.beforeEach(async ({ page }) => {
  await page.goto("/design-system/montra");
  await expect(page.getByRole("heading", { level: 1, name: "Fundações da montra pública" })).toBeVisible();
});

test("mostra os 3 templates sem violações axe (claro e escuro) e com noindex", async ({ page }) => {
  await expect(page.locator('meta[name="robots"]')).toHaveAttribute("content", /noindex/);

  for (const layout of ["bairro", "editorial", "catalogo"]) {
    await expect(page.locator(`[data-template="${layout}"]`)).toBeVisible();
  }

  await axeClean(page);
});

test("reflow a 320 px sem scroll horizontal", async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 700 });
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflow).toBeLessThanOrEqual(0);
  await axeClean(page);
});

test("em mobile (375 px) o botão Categorias abre e fecha o Drawer com teclado", async ({ page }, info) => {
  test.skip(!info.project.name.startsWith("375-"), "Drawer de categorias só aparece em viewport estreita.");

  const firstTrigger = page.getByRole("button", { name: "Categorias" }).first();
  await expect(firstTrigger).toBeVisible();
  await firstTrigger.focus();
  await page.keyboard.press("Enter");

  const dialog = page.getByRole("dialog", { name: "Categorias" });
  await expect(dialog).toBeVisible();
  await axeClean(page);

  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await expect(firstTrigger).toBeFocused();
});
