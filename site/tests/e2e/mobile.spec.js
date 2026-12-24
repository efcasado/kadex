import { test, expect } from "@playwright/test";
import { bootSettled, choose, pointOnBand, settled } from "./helpers.js";

test.describe("phone interactions", () => {
  test.use({ hasTouch: true, viewport: { width: 375, height: 667 } });

  test("touch previews and node actions keep the next action accessible", async ({ page }) => {
    await bootSettled(page);
    const run = page.locator("#run");
    await run.tap();
    await expect(page.locator("#announcement")).toContainText("stored", { timeout: 15_000 });
    await page.getByRole("button", { name: "store", exact: true }).tap();
    await page.locator("#log .log-row:visible .log-highlight").first().tap();
    await expect(page.locator(".node.is-hot")).toHaveCount(2);
    await expect(page.locator("#log .is-paired")).toHaveCount(0, { timeout: 4000 });
    await expect(page.locator(".node.is-hot")).toHaveCount(0);
    await page.getByRole("button", { name: "store", exact: true }).tap();

    await settled(page);
    await page.locator(".node.has-copy").first().tap();
    await expect(page.locator(".band").first()).toBeVisible();
    const { x, y } = await pointOnBand(page, 0);
    await page.touchscreen.tap(x, y);
    await expect(page.locator(".band.is-hot")).toHaveCount(1);
    await expect(page.locator("#focus-title")).toHaveText("Bucket 0");
    await expect(page.locator(".band.is-hot")).toHaveCount(0, { timeout: 4000 });
    await choose(page, "get");
    await expect(run).toHaveText("Get");
    await expect(run).toBeFocused();
    await expect(run).toBeInViewport({ ratio: 1 });
    await page.keyboard.press("Enter");
    await expect(page.locator("#announcement")).toContainText("city = Madrid", { timeout: 15_000 });
    await expect(run).toBeFocused();
    await page.locator(".node").first().tap();
    await page.locator("#stop-node").tap();
    await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(4);
    await expect(page.locator("#stop-node")).toBeFocused();
  });
});
