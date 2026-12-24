import { test, expect } from "@playwright/test";
import { boot, bootSettled, choose, run } from "./helpers.js";

test("settings stay pending until reset applies them", async ({ page }) => {
  await bootSettled(page);
  const k = page.locator("#cluster-k");
  const replicas = page.locator("#cluster-replicas");
  const refresh = page.locator("#cluster-refresh");
  const staleAfter = page.locator("#cluster-stale-after");
  const toggleSettings = page.locator("#toggle-settings");
  const settings = page.locator("#settings-note");

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByRole("button", { name: "Show all" })).toHaveCount(0);
  await expect(page.locator("#cluster-settings select:visible")).toHaveCount(0);
  await toggleSettings.click();
  await expect(toggleSettings).toHaveAttribute("aria-expanded", "true");
  await k.selectOption("12");
  await replicas.selectOption("12");
  await k.selectOption("10");
  await expect(replicas).toHaveValue("10");
  await expect(replicas.locator("option")).toHaveCount(10);
  const pendingRing = await page.locator(".stage-canvas").boundingBox();
  await page.locator(".site-header").click();
  await expect(k).toBeHidden();
  expect(await page.locator(".stage-canvas").boundingBox()).toEqual(pendingRing);
  await expect(toggleSettings).toHaveClass(/is-pending/);
  await toggleSettings.click();
  await expect(k).toHaveValue("10");
  await k.selectOption("4");
  await expect(replicas).toHaveValue("4");
  await expect(settings).toContainText("Active Replicas 3");
  await replicas.selectOption("3");
  await refresh.selectOption("off");
  await staleAfter.selectOption("5");
  await expect(settings).toContainText("Active Refresh 1m · Stale after 2");
  await toggleSettings.click();
  await expect(staleAfter).toBeHidden();
  await expect(toggleSettings).toHaveClass(/is-pending/);
  await toggleSettings.click();
  await refresh.selectOption("60000");
  await staleAfter.selectOption("2");
  await expect(settings).toBeEmpty();
  await expect(toggleSettings).not.toHaveClass(/is-pending/);
});

test("settings open over the page without moving the ring or deselecting the node", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await boot(page);
  const toggle = page.locator("#toggle-settings");
  const panel = page.locator("#cluster-settings");
  const ring = page.locator(".stage-canvas");
  for (const width of [320, 390, 560, 561, 800, 1100, 1101, 1440]) {
    await page.setViewportSize({ width, height: 844 });
    const before = await ring.boundingBox();
    await toggle.click();
    await expect(panel.locator("select:visible")).toHaveCount(6);
    const heights = await page.locator("#toggle-settings, .metrics select").evaluateAll((controls) =>
      controls.map((control) => control.offsetHeight),
    );
    expect(new Set(heights).size).toBe(1);
    expect(await ring.boundingBox()).toEqual(before);
    const box = await panel.boundingBox();
    expect(box.x).toBeGreaterThanOrEqual(0);
    expect(box.x + box.width).toBeLessThanOrEqual(width);
    await page.keyboard.press("Tab");
    await expect(page.locator("#cluster-k")).toBeFocused();
    await page.locator("#add-node").focus();
    await expect(panel).toBeHidden();
  }

  await page.locator('.node[data-key="1"]').click();
  await toggle.click();
  await page.keyboard.press("Escape");
  await expect(panel).toBeHidden();
  await expect(toggle).toBeFocused();
  await expect(page.locator(".node.is-selected")).toHaveCount(1);
  await page.setViewportSize({ width: 390, height: 844 });
  await toggle.click();
  await page.locator("#cluster-replicas").selectOption("1");
  await page.locator("#cluster-latency").selectOption("0");
  await toggle.click();
  const note = page.locator("#settings-note");
  await expect(note).toContainText("Active Replicas 3");
  await toggle.click();
  await page.locator("#reset").click();
  await expect(panel).toBeHidden();
  await expect(note).toBeEmpty();
  await expect(toggle).toBeFocused();
  await page.locator("#add-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(6);
  await expect(page.locator(".node.is-joining")).toHaveCount(0);
  await run(page, "put");
  await expect(page.locator(".node-count:visible")).toHaveCount(1);
  await expect(page.locator("#log .log-note").first()).toContainText("“city” stored on 1 node.");
});

test("mobile settings font sizes match across fields", async ({ page }) => {
  await bootSettled(page);
  const k = page.locator("#cluster-k");
  const toggleSettings = page.locator("#toggle-settings");

  const desktop = page.viewportSize();
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.locator("#cluster-settings")).toBeHidden();
  await toggleSettings.click();
  await expect(page.locator("#cluster-settings select:visible")).toHaveCount(6);
  const valueSize = await k.evaluate((select) => parseFloat(getComputedStyle(select).fontSize));
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-settings.png", fullPage: true });
  }
  await choose(page, "put");
  await expect(page.locator("#cluster-settings")).toBeHidden();
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-put.png", fullPage: true });
  }
  for (const input of [page.locator("#store-key"), page.locator("#store-value")]) {
    await input.focus();
    const size = await input.evaluate((field) => {
      const { fontSize, transform } = getComputedStyle(field);
      return parseFloat(fontSize) * (transform === "none" ? 1 : new DOMMatrix(transform).a);
    });
    expect(size).toBeCloseTo(valueSize);
    await input.blur();
  }
  if (process.env.CAPTURE === "1") {
    // Close the form, then go back to the ring.
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");
    await expect(page.locator(".node.is-selected")).toHaveCount(0);
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-mobile.png", fullPage: true });
  }
  await page.setViewportSize(desktop);
});
