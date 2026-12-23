import { test, expect } from "@playwright/test";
import { boot, bootSettled, choose, run } from "./helpers.js";

test("a reply shares its request's color and context", async ({ page }) => {
  await bootSettled(page);
  await page.locator("#store-key").fill("missing");
  await run(page, "get");
  await expect(page.locator("#log .log-note").first()).toContainText("“missing” was not found.");

  const rows = page.locator('#log [data-context="get"]');
  const request = rows.filter({ hasText: "find_value" }).first();
  await expect(request).toHaveClass(/kind-find_value/);
  await expect(request.locator(".log-context")).toHaveText("get missing");

  const id = await request.getAttribute("data-request");
  const reply = page.locator(`#log .is-reply[data-request="${id}"]`);
  await expect(reply.locator(".log-kind")).toHaveText("nodes");
  await expect(reply).toHaveClass(/kind-find_value/);
  await expect(reply.locator(".log-context")).toHaveText("get missing");
  await expect(reply.locator(".log-source")).toHaveText(await request.locator(".log-target").textContent());

  await request.locator(".log-highlight").focus();
  await page.keyboard.press("Enter");
  await expect(reply).toHaveClass(/is-paired/);
});

test("the filter keeps one context and the notes", async ({ page }) => {
  await bootSettled(page);
  await run(page, "put");
  const visible = page.locator("#log .log-row:visible");
  const notes = page.locator("#log .log-note:visible");
  const noted = await notes.count();

  await page.locator("#log-filter").selectOption("put");
  await expect(visible.first()).toBeVisible();
  const contexts = await visible.locator(".log-context").allTextContents();
  expect(new Set(contexts)).toEqual(new Set(["put city"]));
  await expect(notes).toHaveCount(noted);

  // New messages respect the filter too.
  await choose(page, "delete");
  await run(page, "delete");
  expect(new Set(await visible.locator(".log-context").allTextContents())).toEqual(new Set(["put city"]));
  await page.locator("#log-filter").selectOption("delete");
  await expect(visible.first().locator(".log-context")).toHaveText("delete city");
});

test("new messages do not move the rows someone is reading", async ({ page }) => {
  await boot(page);
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#reset").click();
  await expect(page.locator("#run")).toBeEnabled();
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  const scroller = page.locator("#log-scroller");
  const row = page.locator("#log tr").nth(12);
  const handle = await row.elementHandle();
  await scroller.evaluate((el) => { el.scrollTop = 200; });
  const top = () => handle.evaluate((el) => Math.round(el.getBoundingClientRect().top));
  const before = await top();
  const count = await page.locator("#log tr").count();
  await run(page, "put");
  expect(await page.locator("#log tr").count()).toBeGreaterThan(count);
  expect(Math.abs((await top()) - before)).toBeLessThanOrEqual(1);
});
