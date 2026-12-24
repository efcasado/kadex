import { test, expect } from "@playwright/test";
import { bootSettled, choose, pointOnBand, run, settled } from "./helpers.js";

test.describe("phone interactions", () => {
  test.use({ hasTouch: true, viewport: { width: 375, height: 667 } });

  test("touch previews and node actions keep the next action accessible", async ({ page }) => {
    await bootSettled(page);
    const submit = page.locator("#run");
    const node = page.locator('.node[data-key="1"]');
    await node.tap();
    await settled(page);
    await page.locator('#node-actions [data-action="put"]').tap();
    await expect(submit).toBeInViewport({ ratio: 1 });
    await submit.tap();
    await expect(page.locator("#announcement")).toContainText("stored", { timeout: 15_000 });
    await page.getByRole("button", { name: "store", exact: true }).tap();
    const message = page.locator("#log .log-row:visible").first();
    await expect(message.locator(".log-time")).toHaveText(/^\d{2}:\d{2}:\d{2}$/, { useInnerText: true });
    await message.locator(".log-highlight").tap();
    await expect(page.locator(".node.is-hot")).toHaveCount(2);
    await expect(page.locator("#log .is-paired")).toHaveCount(0, { timeout: 4000 });
    await expect(page.locator(".node.is-hot")).toHaveCount(0);
    await page.getByRole("button", { name: "store", exact: true }).tap();

    const { x, y } = await pointOnBand(page, 0);
    await page.touchscreen.tap(x, y);
    await expect(page.locator(".band.is-hot")).toHaveCount(1);
    await expect(page.locator("#focus-caption")).toHaveText(/^Bucket 0 · /);
    await expect(page.locator(".band.is-hot")).toHaveCount(0, { timeout: 4000 });
    await choose(page, "get");
    await expect(submit).toHaveText(/^Get through [0-9a-f]{4}$/);
    await expect(submit).toBeInViewport({ ratio: 1 });
    await submit.tap();
    await expect(page.locator("#announcement")).toContainText("city = Madrid", { timeout: 15_000 });
    await expect(page.locator('#node-actions [data-action="get"]')).toBeFocused();
    await page.locator("#stop-node").tap();
    await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(4);
    await expect(page.locator(".node:not(.is-ghost):focus")).toHaveCount(1);
  });

  test("a node's line keeps its place and scrolls to all of its keys", async ({ page }) => {
    await page.setViewportSize({ width: 320, height: 667 });
    await bootSettled(page);
    const legend = page.locator(".legend");
    const place = () => legend.evaluate((element) => element.getBoundingClientRect().top + window.scrollY);
    const before = await place();
    for (const name of ["city", "language", "color", "planet"]) await run(page, "put", { key: name });
    const last = page.getByRole("button", { name: "Show key city" });
    const holder = page.locator(".node:not(.is-ghost)", { hasText: "city" }).first();
    if (await holder.getAttribute("aria-pressed") === "false") await holder.tap();
    await expect(last).toBeAttached();
    expect(await place()).toBe(before);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(320);
    await last.scrollIntoViewIfNeeded();
    await last.tap();
    await expect(page.locator("#focus-title")).toHaveText("city");
    expect(await place()).toBe(before);
  });
});
