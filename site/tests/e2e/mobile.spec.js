import { test, expect } from "@playwright/test";
import { bootSettled } from "./helpers.js";

test.describe("phone interactions", () => {
  test.use({ hasTouch: true, viewport: { width: 375, height: 667 } });

  test("touch previews and inspector actions keep the next action accessible", async ({ page }) => {
    await bootSettled(page);
    const run = page.locator("#run");
    const inspector = page.locator("#inspector");
    await run.tap();
    await expect(page.locator("#announcement")).toContainText("stored", { timeout: 15_000 });
    await page.locator(".is-result .log-route").first().tap();
    await expect(page.locator(".node.is-hot")).toHaveCount(1);
    await page.locator("[data-request] .log-route").first().tap();
    await expect(page.locator(".node.is-hot")).toHaveCount(2);
    await expect(page.locator("#log .is-paired")).toHaveCount(0, { timeout: 4000 });
    await expect(page.locator(".node.is-hot")).toHaveCount(0);

    await page.locator(".node.has-copy").first().tap();
    await inspector.locator(".bucket-index").first().tap();
    await expect(page.locator(".band.is-hot")).toHaveCount(1);
    const contact = inspector.locator("button.contact-chip").first();
    const key = await contact.getAttribute("data-contact");
    await contact.tap();
    await expect(page.locator(`.node.is-hot[data-key="${key}"]`)).toHaveCount(1);
    await expect(page.locator(".band.is-hot")).toHaveCount(0);
    await inspector.locator(".node-key").first().tap();
    await expect(run).toHaveText("Get");
    await expect(run).toBeFocused();
    await expect(run).toBeInViewport({ ratio: 1 });
    await page.keyboard.press("Enter");
    await expect(page.locator("#announcement")).toContainText("city = Madrid", { timeout: 15_000 });
    await expect(run).toBeFocused();
    await page.locator(".node").first().tap();
    await page.locator("#remove-node").press("Enter");
    await expect(page.locator(".node:not(.is-ghost):focus")).toHaveCount(1);
  });
});
