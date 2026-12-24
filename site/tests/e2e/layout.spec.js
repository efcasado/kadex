import { test, expect } from "@playwright/test";
import { boot, bootSettled, nodeId, pointOnBand, settled } from "./helpers.js";

test("boots with the default cluster and layout", async ({ page }) => {
  await boot(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await expect(page.locator(".hero")).toHaveCount(0);
  await expect(page.locator(".library-strip")).toHaveCount(0);
  await expect(page.getByRole("link", { name: "View Kadex on GitHub" })).toBeVisible();
  await expect(page.locator(".nav-github svg")).toBeVisible();
  await expect(page.locator(".site-footer")).toHaveText(
    "Made with ❤️ by @efcasado; Powered by Elixir & Popcorn VM.",
  );
  await expect(page.getByRole("img", { name: "love" })).toHaveText("❤️");
  await expect(page.getByRole("link", { name: "Elixir", exact: true })).toHaveAttribute(
    "href",
    "https://github.com/elixir-lang/elixir",
  );
  await expect(page.getByRole("link", { name: "Popcorn VM", exact: true })).toHaveAttribute(
    "href",
    "https://github.com/software-mansion/popcorn",
  );

  const k = page.locator("#cluster-k");
  const replicas = page.locator("#cluster-replicas");
  const ttl = page.locator("#store-ttl");
  const refresh = page.locator("#cluster-refresh");
  const repair = page.locator("#cluster-repair");
  const latency = page.locator("#cluster-latency");
  const toggleSettings = page.locator("#toggle-settings");

  await expect(page.locator("#cluster-settings")).toBeHidden();
  await toggleSettings.click();
  await expect(refresh).toBeVisible();
  await expect(refresh).toHaveValue("30000");
  await expect(repair).toHaveValue("15000");
  await expect(page.locator("#cluster-stale-after")).toHaveValue("2");
  await expect(latency).toHaveValue("500");
  await expect(k).toHaveValue("20");
  await expect(replicas).toHaveValue("3");
  await expect(replicas.locator("option")).toHaveCount(20);
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#boot-message")).toBeHidden();
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#log .log-note", { hasText: "started" })).toHaveCount(5);
  await expect(page.locator('#log .log-row[data-context="join"]').first()).toBeAttached();
});

test("layout holds across viewport sizes", async ({ page }) => {
  await bootSettled(page);
  // Playwright can scroll to click a node, because ripples change its size.
  const placeOnPage = (selector) => page.locator(selector).evaluate((element) => {
    const { x, y, width, height } = element.getBoundingClientRect();
    return { x: x + window.scrollX, y: y + window.scrollY, width, height };
  });
  const firstNode = page.locator('.node[data-key="1"]');
  const toggleSettings = page.locator("#toggle-settings");

  await page.locator("#choose-action").click();
  await page.keyboard.press("Escape");
  await expect(page.locator("#operations")).toBeHidden();

  const viewports = [
    [320, 640], [360, 800], [375, 740], [390, 844], [581, 940], [621, 960], [768, 1024],
    [1024, 768], [1152, 864], [1280, 800], [1440, 1000],
  ];
  for (const [width, height] of viewports) {
    await page.setViewportSize({ width, height });
    await page.evaluate(() => window.scrollTo(0, 0));
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    const ring = await page.locator(".stage").boundingBox();
    const bar = await page.locator(".stage-bar").boundingBox();
    const events = await placeOnPage(".log-panel");
    const list = await page.locator("#log").boundingBox();
    const canvas = await placeOnPage(".stage-canvas");
    if (width === 1440) expect(canvas.width).toBeGreaterThan(600);
    if (width > 800) expect((await page.locator("#store-key").boundingBox()).width).toBeGreaterThan(150);
    expect(list.y + 26).toBeLessThanOrEqual(height);
    const legend = await page.locator(".legend").boundingBox();
    expect(legend.height).toBeLessThan(width <= 560 ? 56 : 28);
    expect(list.width).toBe(events.width);
    if (width > 1100) {
      expect(events.x).toBeGreaterThan(ring.x + ring.width);
      expect(events.x + events.width).toBeCloseTo(bar.x + bar.width, 0);
      expect(events.y + events.height).toBeCloseTo(ring.y + ring.height, 0);
      const footer = await page.locator(".site-footer").boundingBox();
      expect(footer.y + footer.height, `footer at ${width}px`).toBeCloseTo(height, 0);
    } else {
      expect(events.y).toBeGreaterThanOrEqual(ring.y + ring.height);
      expect(events.x).toBe(bar.x);
      expect(events.width).toBe(bar.width);
    }
    const heights = await page.locator(".stage-bar .button:visible").evaluateAll((buttons) =>
      buttons.map((button) => button.offsetHeight),
    );
    expect(new Set(heights).size).toBe(1);
    if (width <= 720) {
      const actions = await page.locator(".stage-actions").boundingBox();
      const toggle = await toggleSettings.boundingBox();
      const field = await page.locator(".field").first().boundingBox();
      expect(heights[0]).toBe(34);
      expect(field.height).toBe(heights[0]);
      expect(toggle.x + toggle.width, `settings button at ${width}px`).toBeLessThan(actions.x);
      await expect(page.locator("#stop-node")).toBeVisible();
      expect(Math.abs(toggle.y + toggle.height / 2 - actions.y - actions.height / 2)).toBeLessThan(1);
      expect(field.y).toBeGreaterThan(actions.y + actions.height);
    }
    await firstNode.click();
    await expect(page.locator(".band").first()).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    // Selecting a node changes the ring and nothing around it.
    expect(await placeOnPage(".stage-canvas")).toEqual(canvas);
    expect(await placeOnPage(".log-panel")).toEqual(events);
    await settled(page);
    await firstNode.click();
    await settled(page);
  }
});

test("a full ring keeps IDs legible across screen sizes and node replacements", async ({ page }) => {
  await boot(page);
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  await expect(add).toBeEnabled({ timeout: 90_000 });
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(add).toBeEnabled();
  for (let i = 5; i < 32; i++) await add.click();
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(live).toHaveCount(32);
  await page.locator("#run").click();
  await expect(page.locator("#announcement")).toContainText("stored", { timeout: 15_000 });

  const overlaps = () => live.locator(".node-core").evaluateAll((cores) => {
    const circles = cores.map((core) => core.getBoundingClientRect());
    return circles.some((a, i) => circles.slice(i + 1).some((b) =>
      Math.hypot(a.x + a.width / 2 - b.x - b.width / 2, a.y + a.height / 2 - b.y - b.height / 2) < (a.width + b.width) / 2,
    ));
  });
  const covered = () => live.evaluateAll((nodes) => nodes.filter((node) => {
    const { x, y, width, height } = node.querySelector(".node-core").getBoundingClientRect();
    return document.elementFromPoint(x + width / 2, y + height / 2)?.closest(".node") !== node;
  }).map((node) => node.dataset.key));

  await page.locator("#show-ring").click();
  await settled(page);

  for (const width of [320, 390, 1440]) {
    await page.setViewportSize({ width, height: width === 1440 ? 1000 : 844 });
    await settled(page);
    expect(await overlaps(), `node overlap at ${width}px`).toBe(false);
    const misses = await live.evaluateAll((nodes) => nodes.filter((node) => {
      const hit = node.querySelector(".node-hit");
      const matrix = hit.getScreenCTM();
      return [-28, 28].some((x) => {
        const point = new DOMPoint(x, 0).matrixTransform(matrix);
        return document.elementFromPoint(point.x, point.y)?.closest(".node") !== node;
      });
    }).map((node) => node.dataset.key));
    expect(misses, `tap targets at ${width}px`).toEqual([]);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    if (process.env.CAPTURE === "1" && width !== 320) {
      await page.locator('.node[data-key="1"]').click();
      await page.waitForTimeout(1200);
      const view = width === 1440 ? "desktop" : "mobile";
      await page.screenshot({ path: `docs/playground-32-${view}.png`, fullPage: true });
      await page.locator('.node[data-key="1"]').click();
      await settled(page);
    }
  }

  for (const width of [320, 390, 1440]) {
    await page.setViewportSize({ width, height: 844 });
    // Node 17 has a neighbor on the innermost ring.
    for (const [key, rings] of [[1, 5], [17, 6]]) {
      await settled(page);
      await page.locator(`.node[data-key="${key}"]`).click();
      await expect(page.locator(".band.is-filled").first()).toBeVisible();
      await expect(page.locator(".band")).toHaveCount(rings);
      for (let index = 0; index < rings; index += 1) {
        expect(await pointOnBand(page, index), `bucket ${index} of node ${key} at ${width}px`).not.toBeNull();
      }
      expect(await overlaps(), `overlap around node ${key} at ${width}px`).toBe(false);
      expect(await covered(), `tap targets around node ${key} at ${width}px`).toEqual([]);
      await page.locator(`.node[data-key="${key}"]`).click();
    }
    await settled(page);
  }

  for (const width of [320, 430, 480]) {
    await page.setViewportSize({ width, height: 800 });
    await settled(page);
    await page.locator("#toggle-settings").click();
    const panel = await page.locator("#cluster-settings").boundingBox();
    const top = await live.locator(".node-core").evaluateAll((cores) =>
      Math.min(...cores.map((core) => core.getBoundingClientRect().top)),
    );
    expect(panel.y + panel.height, `settings over the ring at ${width}px`).toBeLessThan(top);
    await page.locator("#toggle-settings").click();
  }

  await page.setViewportSize({ width: 320, height: 800 });
  const first = page.locator('.node[data-key="1"]');
  const original = await nodeId(page, 1);
  for (const key of [1, 2, 3]) {
    await settled(page);
    await page.locator(`.node[data-key="${key}"]`).click();
    await page.locator("#stop-node").click();
    await add.click();
  }
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(first).toHaveCount(0);
  await expect(live).toHaveCount(32);
  const replacement = await nodeId(page, 35);
  expect(replacement.slice(0, 2)).toBe(original.slice(0, 2));
  expect(replacement).not.toBe(original);
  // The nodes that took over a position still differ from the stopped ones.
  await page.locator('.node[data-key="5"]').click();
  await expect(page.locator(".node.is-ghost")).not.toHaveCount(0);
  await expect(page.locator('.node.is-contact.is-ghost[data-key="1"]')).toBeVisible();
  const labels = await page.locator(".node-label").allTextContents();
  expect(new Set(labels).size).toBe(labels.length);
  await expect(page.locator("#playground")).not.toContainText("undefined");
});
