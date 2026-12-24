import { test, expect } from "@playwright/test";
import { addNodes, boot, bootSettled, capture, nodeId, pointOnBand, run, settled } from "./helpers.js";

test("boots with an empty ring, the default settings and layout", async ({ page }) => {
  await boot(page, {});

  await expect(page.locator(".hero")).toHaveCount(0);
  await expect(page.locator(".library-strip")).toHaveCount(0);
  await expect(page.getByRole("link", { name: "View Kadex on GitHub" })).toBeVisible();
  await expect(page.locator(".nav-github svg")).toBeVisible();
  await expect(page.locator(".site-footer")).toHaveText(
    "Made with ❤️ by efcasado in 📍 Tarragona. Powered by Elixir & Popcorn VM.",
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
  await expect(refresh).toHaveValue("60000");
  await expect(repair).toHaveValue("15000");
  await expect(page.locator("#cluster-stale-after")).toHaveValue("2");
  await expect(latency).toHaveValue("250");
  await expect(k).toHaveValue("4");
  await expect(k.locator("option")).toHaveCount(20);
  await expect(replicas).toHaveValue("3");
  await expect(replicas.locator("option")).toHaveCount(4);
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#boot-message")).toBeHidden();
  await expect(page.locator(".node")).toHaveCount(0);
});

test("an empty ring says what to do next", async ({ page }) => {
  await boot(page);
  const add = page.locator("#add-node");
  const caption = page.locator("#focus-caption");
  const placeholder = page.locator(".log-empty");
  await expect(page.locator(".center-title")).toHaveText("No nodes");
  await expect(page.locator(".center-caption")).toHaveText("Add a node to start");
  await expect(page.locator("#ring-status")).toHaveText("No nodes. Add a node to start");
  await expect(caption).toBeEmpty();
  await expect(placeholder).toBeVisible();
  await expect(page.locator("#stop-random-node")).toBeDisabled();
  await expect(page.locator(".node-total")).toHaveText("0 nodes");
  await expect(add).toHaveClass("is-next");
  if (process.env.CAPTURE === "1") {
    const desktop = page.viewportSize();
    await page.mouse.move(5, 5);
    await capture(page, "playground-empty");
    await page.setViewportSize({ width: 390, height: 844 });
    await capture(page, "playground-empty-mobile");
    await page.setViewportSize(desktop);
  }

  await add.click();
  await expect(page.locator(".center-title")).toHaveText("1 node");
  await expect(add).not.toHaveClass("is-next");
  await expect(page.locator("#ring-status")).toBeEmpty();
  await expect(caption).toHaveText("Add another node to see them talk");
  await expect(placeholder).toBeVisible();
  await add.click();
  await expect(caption).toHaveText("Select a node to store or read a value");
  await expect(page.locator('#log .log-row[data-context="join"]').first()).toBeAttached();

  // A filter can leave the table empty too.
  const filter = page.getByRole("button", { name: "delete", exact: true });
  await filter.click();
  await expect(placeholder).toBeVisible();
  await filter.click();
  await expect(placeholder).toBeHidden();

  await page.locator("#toggle-settings").click();
  await page.locator("#reset").click();
  await expect(page.locator(".node")).toHaveCount(0);
  await expect(page.locator(".center-caption")).toHaveText("Add a node to start");
  await expect(placeholder).toBeVisible();
});

test("layout holds across viewport sizes", async ({ page }) => {
  // Nodes jump to the same places they would move to.
  await page.emulateMedia({ reducedMotion: "reduce" });
  await bootSettled(page);
  // Playwright can scroll to click a node.
  const placeOnPage = (selector) => page.locator(selector).evaluate((element) => {
    const { x, y, width, height } = element.getBoundingClientRect();
    return { x: x + window.scrollX, y: y + window.scrollY, width, height };
  });
  const firstNode = page.locator('.node[data-key="1"]');
  const toggleSettings = page.locator("#toggle-settings");

  const viewports = [
    [320, 640], [360, 800], [375, 740], [390, 844], [581, 940], [621, 960], [768, 1024],
    [1024, 768], [1152, 864], [1280, 800], [1440, 1000],
  ];
  for (const [width, height] of viewports) {
    await page.setViewportSize({ width, height });
    await settled(page);
    await page.evaluate(() => window.scrollTo(0, 0));
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    const ring = await page.locator(".stage").boundingBox();
    const bar = await page.locator(".site-header").boundingBox();
    const events = await placeOnPage(".log-panel");
    const list = await page.locator("#log").boundingBox();
    const canvas = await placeOnPage(".stage-canvas");
    if (width === 1440) expect(canvas.width).toBeGreaterThan(600);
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
    // The header fits on one line.
    const controls = await page.locator(".brand, .stepper, #toggle-settings, .nav-github").evaluateAll((items) =>
      items.map((item) => item.getBoundingClientRect()).map(({ left, right, top, bottom }) => ({ left, right, middle: (top + bottom) / 2 })));
    expect(controls).toHaveLength(4);
    for (const [index, { left, middle }] of controls.entries()) {
      if (index > 0) expect(left, `header at ${width}px`).toBeGreaterThan(controls[index - 1].right);
      expect(Math.abs(middle - controls[0].middle)).toBeLessThan(1);
    }
    expect(controls[3].right).toBeLessThanOrEqual(width);
    await firstNode.click();
    await expect(page.locator(".band").first()).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    // Selecting a node changes the ring and nothing around it.
    expect(await placeOnPage(".stage-canvas")).toEqual(canvas);
    expect(await placeOnPage(".log-panel")).toEqual(events);
    // The operations open below the ring, inside the page.
    await page.locator('#node-actions [data-action="put"]').click();
    const form = await placeOnPage("#store-form");
    expect(form.y, `form at ${width}px`).toBeGreaterThan(canvas.y + canvas.height);
    expect(form.x).toBeGreaterThanOrEqual(ring.x);
    expect(form.x + form.width).toBeLessThanOrEqual(ring.x + ring.width);
    await expect(page.locator("#run")).toBeInViewport({ ratio: 1 });
    expect(await placeOnPage(".log-panel")).toEqual(events);
    await page.keyboard.press("Escape");
    await settled(page);
    await firstNode.click();
    await settled(page);
  }
});

test("a full ring keeps IDs legible across screen sizes and node replacements", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await bootSettled(page, { latency: "50", refresh: "off" });
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  await addNodes(page, 27);
  await run(page, "put");

  const overlaps = () => live.locator(".node-core").evaluateAll((cores) => {
    const circles = cores.map((core) => core.getBoundingClientRect());
    return circles.some((a, i) => circles.slice(i + 1).some((b) =>
      Math.hypot(a.x + a.width / 2 - b.x - b.width / 2, a.y + a.height / 2 - b.y - b.height / 2) < (a.width + b.width) / 2,
    ));
  });
  const covered = () => live.evaluateAll((nodes) => {
    // A click can scroll the top of the ring out of view.
    window.scrollTo(0, 0);
    return nodes.filter((node) => {
      const { x, y, width, height } = node.querySelector(".node-core").getBoundingClientRect();
      return document.elementFromPoint(x + width / 2, y + height / 2)?.closest(".node") !== node;
    }).map((node) => node.dataset.key);
  });

  // Bucket numbers with a node or a key count over them.
  const hidden = () => page.locator(".band-label").evaluateAll((labels) => labels.filter((label) => {
    const text = label.getBoundingClientRect();
    return [...document.querySelectorAll(".node-core, .node-count:not([display]) circle")].some((circle) => {
      const { x, y, width } = circle.getBoundingClientRect();
      const dx = Math.max(text.left - x - width / 2, 0, x + width / 2 - text.right);
      const dy = Math.max(text.top - y - width / 2, 0, y + width / 2 - text.bottom);
      return Math.hypot(dx, dy) < width / 2;
    });
  }).map((label) => label.textContent));

  await page.keyboard.press("Escape");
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
      await expect(page.locator(".node.is-contact").first()).toBeVisible();
      await capture(page, `playground-32-${width === 1440 ? "desktop" : "mobile"}`);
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
      expect(await hidden(), `bucket numbers around node ${key} at ${width}px`).toEqual([]);
      await page.locator(`.node[data-key="${key}"]`).click();
    }
    await settled(page);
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
