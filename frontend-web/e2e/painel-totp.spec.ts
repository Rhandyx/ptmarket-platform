import { createHmac } from "node:crypto";
import { readFile } from "node:fs/promises";
import AxeBuilder from "@axe-core/playwright";
import { expect, test as base, type Browser, type BrowserContext, type Page } from "@playwright/test";

// Painel: ativação do TOTP e códigos de recuperação (cartão 04/08).
// - Sempre: /painel/2fa/ativar num Host que não é o da plataforma → 404.
// - PLATFORM_ADMIN_HOST=localhost + E2E_BACKEND=1: sem sessão → /painel/entrar.
// - E2E_ENROLL_EMAIL + E2E_ENROLL_PASSWORD: utilizador de dev SEM 2FA (fica com o TOTP ativo no fim:
//   recriar antes de repetir). Fluxo completo com JavaScript, só teclado, axe, segredos fora de
//   URL/storage/cookies/título, respostas sem cache, recarregar não repete os códigos.
// - E2E_ENROLL2_EMAIL + E2E_ENROLL2_PASSWORD (opcional): segundo utilizador sem 2FA, fluxo sem JavaScript.

const ADMIN = process.env.PLATFORM_ADMIN_HOST === "localhost";
const BACKEND = process.env.E2E_BACKEND === "1";
const USER_JS = { email: process.env.E2E_ENROLL_EMAIL ?? "", password: process.env.E2E_ENROLL_PASSWORD ?? "" };
const USER_NOJS = { email: process.env.E2E_ENROLL2_EMAIL ?? "", password: process.env.E2E_ENROLL2_PASSWORD ?? "" };
const ready = (u: { email: string; password: string }) => ADMIN && BACKEND && !!u.email && !!u.password;

const PATH = "/painel/2fa/ativar";

/** Qualquer diálogo nativo (alert/confirm/prompt) faz o teste falhar. */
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

/** TOTP RFC 6238 (SHA-1, 6 dígitos, 30 s). */
function totp(secretB32: string, at = Date.now()): string {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
  let bits = "";
  for (const ch of secretB32.replace(/[\s=-]/g, "").toUpperCase()) {
    const v = alphabet.indexOf(ch);
    if (v < 0) throw new Error("segredo TOTP inválido");
    bits += v.toString(2).padStart(5, "0");
  }
  const key = Buffer.from((bits.match(/.{8}/g) ?? []).map((b) => parseInt(b, 2)));
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(at / 30_000)));
  const h = createHmac("sha1", key).update(counter).digest();
  const o = h[h.length - 1]! & 0xf;
  const n = (h.readUInt32BE(o) & 0x7fffffff) % 1_000_000;
  return n.toString().padStart(6, "0");
}

/** Código válido com margem: se faltar pouco para mudar a janela, espera pela seguinte. */
async function safeCode(page: Page, secret: string): Promise<string> {
  const left = 30_000 - (Date.now() % 30_000);
  if (left < 5_000) await page.waitForTimeout(left + 500);
  return totp(secret);
}

/** Nenhum segredo em URL, título, localStorage, sessionStorage nem cookies. */
async function noSecretsStored(page: Page, ctx: BrowserContext, secrets: string[]) {
  const where = await page.evaluate(() => ({
    url: location.href,
    title: document.title,
    local: JSON.stringify({ ...localStorage }),
    session: JSON.stringify({ ...sessionStorage }),
  }));
  const cookies = JSON.stringify(await ctx.cookies());
  for (const s of secrets) {
    for (const [k, v] of Object.entries({ ...where, cookies })) expect(v, `${k} contém um segredo`).not.toContain(s);
  }
}

async function login(browser: Browser, baseURL: string | undefined, js: boolean, user: { email: string; password: string }) {
  const ctx = await browser.newContext({
    javaScriptEnabled: js,
    baseURL,
    ...(js ? { permissions: ["clipboard-read", "clipboard-write"] } : {}),
  });
  const page = await ctx.newPage();
  const dialogs: string[] = [];
  page.on("dialog", (d) => {
    dialogs.push(d.type());
    void d.dismiss();
  });
  await page.goto("/painel/entrar");
  await page.getByLabel("Email").focus();
  await page.keyboard.type(user.email);
  await page.keyboard.press("Tab");
  await page.keyboard.type(user.password);
  await page.keyboard.press("Enter");
  // Sem TOTP ativo, o login (→ /painel/2fa) leva diretamente à ativação.
  await expect(page).toHaveURL(new RegExp(`${PATH}$`));
  return { ctx, page, dialogs };
}

/** Respostas a POST em /painel/2fa/ativar (Server Actions): todas sem cache. */
function watchPosts(page: Page) {
  const cacheControl: string[] = [];
  page.on("response", (res) => {
    const req = res.request();
    if (req.method() === "POST" && new URL(req.url()).pathname === PATH) {
      cacheControl.push(`${res.headers()["cache-control"] ?? ""} | pragma=${res.headers()["pragma"] ?? ""}`);
    }
  });
  return cacheControl;
}

test(`${PATH} num Host que não é o da plataforma → 404`, async ({ request, baseURL }) => {
  const origin = ADMIN ? baseURL!.replace("localhost", "127.0.0.1") : baseURL!;
  const res = await request.get(`${origin}${PATH}`, { maxRedirects: 0 });
  expect(res.status()).toBe(404);
});

test("/painel/*: Cache-Control no-store + Pragma no-cache", async ({ request }) => {
  test.skip(!ADMIN, "precisa de PLATFORM_ADMIN_HOST=localhost");
  for (const path of ["/painel/entrar", PATH]) {
    const res = await request.get(path, { maxRedirects: 0 });
    expect(res.headers()["cache-control"] ?? "", path).toMatch(/no-store/);
    expect(res.headers()["pragma"], path).toBe("no-cache");
  }
});

test("sem sessão → /painel/entrar", async ({ page }) => {
  test.skip(!ADMIN || !BACKEND, "precisa de PLATFORM_ADMIN_HOST=localhost e E2E_BACKEND=1");
  await page.goto(PATH);
  await expect(page).toHaveURL(/\/painel\/entrar$/);
});

test.describe("ativação com o utilizador de dev", () => {
  test.describe.configure({ mode: "serial" });

  test("com JavaScript, só teclado: chave → código errado → códigos → recarregar", async ({ browser, baseURL }, info) => {
    test.skip(!ready(USER_JS), "precisa de PLATFORM_ADMIN_HOST=localhost, E2E_BACKEND=1 e E2E_ENROLL_*");
    test.skip(info.project.name !== "1440-claro", "um só projeto: a ativação só se faz uma vez por utilizador");
    test.setTimeout(120_000);
    const { ctx, page, dialogs } = await login(browser, baseURL, true, USER_JS);
    const posts = watchPosts(page);

    // Início do passo 1
    const first = await page.goto(PATH);
    expect(first?.headers()["cache-control"] ?? "").toMatch(/no-store/);
    expect(first?.headers()["pragma"]).toBe("no-cache");
    await expect(page.getByRole("heading", { level: 1, name: "Associe a aplicação de autenticação" })).toBeVisible();
    await axeClean(page);
    const start = page.getByRole("button", { name: "Começar a ativação" });
    await start.focus();
    await page.keyboard.press("Enter");

    // Chave: foco no título, grupos de 4, ligação otpauth://, "Copiar" com Toast
    const keyTitle = page.getByRole("heading", { level: 2, name: "A sua chave" });
    await expect(keyTitle).toBeFocused();
    const shown = (await page.locator("#ativar-chave").innerText()).trim();
    expect(shown).toMatch(/^[A-Z2-7=]{1,4}( [A-Z2-7=]{1,4})+$/);
    const secret = shown.replace(/\s+/g, "");
    const uri = await page.getByRole("link", { name: "Abrir na aplicação de autenticação" }).getAttribute("href");
    expect(uri ?? "").toMatch(/^otpauth:\/\//);
    await page.getByRole("button", { name: "Copiar a chave" }).focus();
    await page.keyboard.press("Enter");
    await expect(page.getByRole("status").filter({ hasText: "Copiado" })).toBeVisible();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(secret);
    await axeClean(page);
    await noSecretsStored(page, ctx, [secret]);

    // Código errado: erro ligado ao campo, foco no campo, a chave continua igual
    const code = page.getByRole("textbox", { name: "Código de 6 dígitos", exact: true });
    await expect(code).toHaveAttribute("autocomplete", "one-time-code");
    await expect(code).toHaveAttribute("inputmode", "numeric");
    await code.focus();
    await page.keyboard.type("000000");
    await page.keyboard.press("Enter");
    await expect(page.getByRole("alert").filter({ hasText: "Código incorreto." })).toBeVisible();
    await expect(code).toBeFocused();
    await expect(code).toHaveAttribute("aria-invalid", "true");
    await expect(code).toHaveAttribute("aria-describedby", /ativar-codigo-erro/);
    expect((await page.locator("#ativar-chave").innerText()).replace(/\s+/g, "")).toBe(secret);
    await axeClean(page);

    // Código certo, COLADO (WCAG 3.3.8)
    const value = await safeCode(page, secret);
    await page.evaluate((v) => navigator.clipboard.writeText(v), value);
    await code.fill("");
    await code.focus();
    await page.keyboard.press("ControlOrMeta+V");
    await expect(code).toHaveValue(value);
    await page.keyboard.press("Enter");

    // Passo 2: foco no título, 10 códigos, aviso
    const codesTitle = page.getByRole("heading", { level: 1, name: "Guarde os códigos de recuperação" });
    await expect(codesTitle).toBeFocused();
    await expect(page.getByText("Só os verá esta vez.")).toBeVisible();
    const items = page.getByRole("list", { name: "Códigos de recuperação" }).getByRole("listitem");
    await expect(items).toHaveCount(10);
    const codes = (await items.allInnerTexts()).map((t) => t.trim());
    await axeClean(page);
    await noSecretsStored(page, ctx, [secret, ...codes]);
    expect(posts.length).toBeGreaterThanOrEqual(3);
    for (const cc of posts) expect(cc, "resposta da Server Action em cache").toMatch(/no-store.*pragma=no-cache/);

    // Copiar todos e Descarregar .txt (Blob local)
    await page.getByRole("button", { name: "Copiar todos" }).click();
    await expect(page.getByRole("status").filter({ hasText: "Copiado" }).first()).toBeVisible();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(codes.join("\n"));
    const [download] = await Promise.all([
      page.waitForEvent("download"),
      page.getByRole("button", { name: "Descarregar .txt" }).click(),
    ]);
    expect(download.suggestedFilename()).toMatch(/\.txt$/);
    expect(download.url()).toMatch(/^blob:/);
    const txt = await readFile((await download.path())!, "utf8");
    for (const c of codes) expect(txt).toContain(c);

    // "Continuar" desligado até marcar a caixa (só teclado)
    const next = page.getByRole("button", { name: "Continuar" });
    await expect(next).toBeDisabled();
    await page.getByRole("checkbox", { name: "Guardei os códigos em local seguro" }).focus();
    await page.keyboard.press("Space");
    await expect(next).toBeEnabled();
    await info.attach("passo-2", { body: await page.screenshot({ fullPage: true, mask: [page.locator("ol")] }), contentType: "image/png" });

    // Recarregar o passo 2: os códigos não se repetem (nem no HTML)
    await page.reload();
    await expect(page.getByRole("heading", { level: 1, name: "A verificação já está ativa" })).toBeVisible();
    await expect(page.getByText("Os códigos já foram apresentados")).toBeVisible();
    const html = await page.content();
    for (const c of codes) expect(html).not.toContain(c);
    expect(html).not.toContain(secret);
    await axeClean(page);
    await page.getByRole("link", { name: "Ir para o painel" }).focus();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(/\/painel$/);
    await expect(page.getByRole("heading", { level: 1, name: /^Olá, / })).toBeVisible();

    // Voltar atrás também não mostra os códigos
    await page.goBack();
    const back = await page.content();
    for (const c of codes) expect(back).not.toContain(c);
    expect(dialogs, "o browser emitiu um diálogo nativo").toEqual([]);
    await ctx.close();
  });

  test("sem JavaScript: chave → código errado mantém a chave → códigos → Continuar", async ({ browser, baseURL }, info) => {
    test.skip(!ready(USER_NOJS), "precisa de E2E_ENROLL2_* (segundo utilizador sem 2FA)");
    test.skip(info.project.name !== "1440-claro", "um só projeto: a ativação só se faz uma vez por utilizador");
    test.setTimeout(120_000);
    const { ctx, page, dialogs } = await login(browser, baseURL, false, USER_NOJS);
    const posts = watchPosts(page);

    await page.goto(PATH);
    await page.getByRole("button", { name: "Começar a ativação" }).focus();
    await page.keyboard.press("Enter");
    await expect(page.getByRole("heading", { level: 2, name: "A sua chave" })).toBeVisible();
    await expect(page.getByRole("button", { name: "Copiar a chave" })).toHaveCount(0);
    const secret = (await page.locator("#ativar-chave").innerText()).replace(/\s+/g, "");
    expect(page.url()).not.toContain(secret);

    const code = page.getByRole("textbox", { name: "Código de 6 dígitos", exact: true });
    await code.focus();
    await page.keyboard.type("000000");
    await page.keyboard.press("Enter");
    await expect(page.getByRole("alert").filter({ hasText: "Código incorreto." })).toBeVisible();
    expect((await page.locator("#ativar-chave").innerText()).replace(/\s+/g, "")).toBe(secret);

    const value = await safeCode(page, secret);
    await page.getByRole("textbox", { name: "Código de 6 dígitos", exact: true }).fill(value);
    await page.keyboard.press("Enter");
    await expect(page.getByRole("heading", { level: 1, name: "Guarde os códigos de recuperação" })).toBeVisible();
    await expect(page.getByRole("button", { name: "Copiar todos" })).toHaveCount(0);
    const codes = (await page.getByRole("list", { name: "Códigos de recuperação" }).getByRole("listitem").allInnerTexts()).map((t) => t.trim());
    expect(codes).toHaveLength(10);
    await noSecretsStored(page, ctx, [secret, ...codes]);
    for (const cc of posts) expect(cc, "resposta POST em cache").toMatch(/no-store.*pragma=no-cache/);

    // Caixa obrigatória: sem ela o formulário não segue
    const next = page.getByRole("button", { name: "Continuar" });
    await next.focus();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(new RegExp(`${PATH}$`));
    await page.getByRole("checkbox", { name: "Guardei os códigos em local seguro" }).focus();
    await page.keyboard.press("Space");
    await next.focus();
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(/\/painel$/);

    // Voltar a abrir a página (GET): os códigos não se repetem
    await page.goto(PATH);
    await expect(page.getByText("Os códigos já foram apresentados")).toBeVisible();
    const html = await page.content();
    for (const c of codes) expect(html).not.toContain(c);
    expect(dialogs, "o browser emitiu um diálogo nativo").toEqual([]);
    await ctx.close();
  });
});
