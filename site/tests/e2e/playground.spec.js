import { test, expect } from "@playwright/test";

test("playground runs real Kadex nodes", async ({ page }) => {
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  page.on("console", (message) => {
    if (message.type() === "error") errors.push(message.text());
  });

  // Exercise the Clipboard API without changing the host clipboard.
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "clipboard", {
      value: {
        async writeText(text) {
          if (window.copiedId) throw new DOMException("Permission denied", "NotAllowedError");
          window.copiedId = text;
        },
      },
    });
  });
  await page.goto("./", { waitUntil: "commit" });
  await expect(page.locator("#run")).toBeEnabled({ timeout: 90_000 });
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
  const checkAfter = page.locator("#cluster-check-after");
  const latency = page.locator("#cluster-latency");
  const toggleSettings = page.locator("#toggle-settings");
  const settings = page.locator("#settings-note");
  await expect(refresh).toBeVisible();
  await expect(refresh).toHaveValue("30000");
  await expect(repair).toHaveValue("15000");
  await expect(page.locator("#cluster-stale-after")).toHaveValue("2");
  await expect(checkAfter).toHaveValue("7500");
  await expect(toggleSettings).toBeHidden();
  await expect(latency).toHaveValue("500");
  await expect(k).toHaveValue("20");
  await expect(replicas).toHaveValue("3");
  await expect(replicas.locator("option")).toHaveCount(20);
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#boot-message")).toBeHidden();
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#log")).toContainText("join_lookup", { timeout: 30_000 });
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(page.locator("#log .log-row")).toHaveCount(6);

  const firstNode = page.locator('.node[data-key="1"]');
  await firstNode.click();
  await expect(page.getByRole("table", { name: "Live routing table" })).toBeVisible();
  await expect(page.locator("#inspector")).toBeVisible();
  const inspectorId = page.locator("#inspector-id");
  const id = await inspectorId.getAttribute("title");
  expect(id).toMatch(/^[a-f0-9]{40}$/);
  await expect(firstNode.locator(".node-label")).toHaveText(id.slice(0, 2));
  await expect(inspectorId).toHaveText(`${id.slice(0, 8)}…`);
  const copy = page.getByRole("button", { name: "Copy full node ID" });
  await copy.click();
  await expect(page.locator("#copy-status")).toHaveText("Node ID copied");
  expect(await page.evaluate(() => window.copiedId)).toBe(id);
  await copy.click();
  await expect(page.locator("#full-id")).toHaveValue(id);
  await expect(page.locator("#full-id")).toBeFocused();
  await page.locator("#close-inspector").click();
  await firstNode.click();
  await expect(page.locator("#full-id")).toBeHidden();
  await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  await expect(page.locator(".route").first()).toBeVisible();

  await page.locator("#add-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(6);
  const sixthId = (await page.locator('.node[data-key="6"] title').textContent()).split(" · ")[1];
  await expect(page.locator("#routing-table .contact-chip").getByText(sixthId.slice(0, 4), { exact: true })).toBeVisible();
  await expect(page.locator("[data-request] .log-route").first()).toHaveText(/^[0-9a-f]{4} → [0-9a-f]{4}$/);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(inspectorId).toHaveAttribute("title", id);

  async function choose(action) {
    await page.locator("#choose-action").click();
    await page.locator(`[data-action="${action}"]`).click();
  }

  async function run(action, value) {
    await choose(action);
    if (value) await page.locator("#store-value").fill(value);
    await page.locator("#run").click();
    await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
  }

  await expect(page.locator("#action-status")).toHaveCount(0);
  const result = page.locator("#log .is-result, #log .is-error").first();
  await run("put");
  await expect(result.locator(".log-kind")).toHaveText("put");
  await expect(result.locator(".log-detail")).toHaveText("city · 3 copies");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  const holderIds = () => page.locator(".node.has-copy").evaluateAll((nodes) => nodes.map((node) => node.dataset.key));
  const cityHolders = await holderIds();
  await expect(page.locator(".node-count:visible")).toHaveCount(3);
  await expect(page.locator("#inspector")).toBeHidden();
  const holder = page.locator(`.node[data-key="${cityHolders[0]}"]`);
  await holder.click();
  await expect(page.locator("#node-keys .value")).toHaveText("city");
  await expect(page.locator("#inspector")).toBeVisible();
  if (process.env.CAPTURE === "1") {
    await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-inspector.png", fullPage: true });
  }
  await page.locator("#node-keys .value").click();
  await expect(page.locator("#run")).toHaveText("Get");
  await expect(page.locator("#store-key")).toHaveValue("city");
  await expect(page.locator("#inspector")).toBeHidden();
  await firstNode.click();
  await firstNode.click();
  await expect(page.locator("#inspector")).toBeHidden();
  await firstNode.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator("#close-inspector")).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(firstNode).toBeFocused();
  await expect(page.locator("#inspector")).toBeHidden();

  await page.locator("#store-key").fill("language");
  await run("put", "Elixir");
  await expect(page.locator(".key-marker, .replica-link")).toHaveCount(0);
  const totalCopies = () => page.locator(".node-count:visible").evaluateAll((badges) =>
    badges.reduce((sum, badge) => sum + Number(badge.textContent), 0),
  );
  expect(await totalCopies()).toBe(6);
  await expect(page.locator("#keys-panel")).toHaveCount(0);
  const desktop = page.viewportSize();
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.locator("#cluster-settings")).toBeHidden();
  await toggleSettings.click();
  await expect(page.locator("#cluster-settings select:visible")).toHaveCount(7);
  const valueSize = await k.evaluate((select) => parseFloat(getComputedStyle(select).fontSize));
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-settings.png", fullPage: true });
  }
  await toggleSettings.click();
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
    await page.screenshot({ path: "docs/playground-mobile.png", fullPage: true });
  }
  await page.setViewportSize(desktop);
  await run("get");
  await expect(result).toContainText("language = Elixir");
  await expect(page.locator("#announcement")).toContainText("language = Elixir");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(600);
    await page.screenshot({ path: "docs/playground.png", fullPage: true });
  }

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByRole("button", { name: "Show all" })).toHaveCount(0);
  await expect(page.locator("#cluster-settings select:visible")).toHaveCount(0);
  await toggleSettings.click();
  await expect(toggleSettings).toHaveAttribute("aria-expanded", "true");
  await replicas.selectOption("12");
  await k.selectOption("10");
  await expect(replicas).toHaveValue("10");
  await expect(replicas.locator("option")).toHaveCount(10);
  await expect(page.locator(".settings-hint")).toBeVisible();
  const pendingRing = await page.locator(".stage-canvas").boundingBox();
  await page.locator(".site-header").click();
  await expect(k).toBeHidden();
  expect(await page.locator(".stage-canvas").boundingBox()).toEqual(pendingRing);
  await expect(toggleSettings).toHaveClass(/is-pending/);
  await toggleSettings.click();
  await expect(k).toHaveValue("10");
  await k.selectOption("20");
  await expect(replicas).toHaveValue("10");
  await expect(settings).toContainText("Active Replicas 3");
  await replicas.selectOption("3");
  await refresh.selectOption("off");
  await checkAfter.selectOption("0");
  await expect(settings).toContainText("Active Refresh 30s · Check after 7.5s");
  await toggleSettings.click();
  await expect(checkAfter).toBeHidden();
  await expect(toggleSettings).toHaveClass(/is-pending/);
  await toggleSettings.click();
  await refresh.selectOption("30000");
  await checkAfter.selectOption("7500");
  await expect(settings).toBeEmpty();
  await expect(toggleSettings).not.toHaveClass(/is-pending/);
  await toggleSettings.click();
  const longValue = "a".repeat(250);
  await page.locator("#store-key").fill("long");
  await run("put", longValue);
  await run("get");
  await expect(result).toContainText(longValue);
  const text = result.locator(".log-detail");
  expect(await text.evaluate((el) => el.scrollWidth <= el.clientWidth && el.scrollHeight <= el.clientHeight)).toBe(true);
  await page.locator("#store-key").fill("city");
  await expect(page.locator("#run")).toHaveText("Get");
  await expect(page.locator("#store-key")).toHaveValue("city");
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
    const events = await page.locator(".log-panel").boundingBox();
    const list = await page.locator("#log").boundingBox();
    const canvas = await page.locator(".stage-canvas").boundingBox();
    if (width === 1440) expect(canvas.width).toBeGreaterThan(700);
    if (width > 800) expect((await page.locator("#store-key").boundingBox()).width).toBeGreaterThan(200);
    expect(list.y + 26).toBeLessThanOrEqual(height);
    const legend = await page.locator(".legend").boundingBox();
    expect(legend.height).toBeLessThan(24);
    expect(events.y).toBeGreaterThanOrEqual(ring.y + ring.height);
    for (const box of [events, list]) {
      expect(box.x).toBe(bar.x);
      expect(box.width).toBe(bar.width);
    }
    const heights = await page.locator(".stage-bar .button:visible, .metrics select:visible").evaluateAll((buttons) =>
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
    const table = await page.locator("#inspector").boundingBox();
    const inspectedCanvas = await page.locator(".stage-canvas").boundingBox();
    const track = await page.locator(".ring-track").boundingBox();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    if (width > 1100) {
      expect(table.x + table.width).toBeLessThan(track.x);
      expect((await page.locator(".log-panel").boundingBox()).y - inspectedCanvas.y).toBe(events.y - canvas.y);
    } else {
      expect(table.y, `inspector at ${width}px`).toBeGreaterThanOrEqual(inspectedCanvas.y + inspectedCanvas.height);
    }
    await page.locator("#close-inspector").click();
  }
  await k.selectOption("2");
  await expect(replicas).toHaveValue("2");
  await expect(replicas.locator("option")).toHaveCount(2);
  await refresh.selectOption("off");
  await checkAfter.selectOption("900000");
  await latency.selectOption("0");
  await expect(settings).toContainText("Active K 20 · Replicas 3 · Refresh 30s · Check after 7.5s · Latency 500ms");
  await run("get");
  await expect(result).toContainText("city = Madrid");
  expect(await holderIds()).toEqual(cityHolders);
  await expect(page.locator("[data-request] .log-duration").first()).toHaveText("500 ms");
  await expect(page.locator("#value-field")).toBeHidden();
  await expect(ttl).toBeHidden();
  await run("put", "London");
  await expect(result).toContainText("Another value already exists");
  const held = await totalCopies();
  await run("delete");
  await expect(result.locator(".log-kind")).toHaveText("delete");
  await expect(result.locator(".log-detail")).toHaveText("city · 3 nodes");
  await expect(page.locator("#announcement")).toContainText("marked as deleted on 3 nodes");
  expect(await totalCopies()).toBe(held - 3);
  await expect(page.locator(".node.has-tombstone")).toHaveCount(3);
  await run("get");
  await expect(result).toContainText("not found");
  await holder.click();
  await expect(page.locator("#node-keys .tombstone")).toHaveText("city · deleted");
  await page.locator("#remove-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(5);
  await expect(page.locator("#inspector")).toBeHidden();
  await expect(page.locator(".node:not(.is-ghost):focus")).toHaveCount(1);

  // Leave one live node so fresh replies cannot push timeouts out of the feed.
  for (let remaining = 5; remaining > 1; remaining--) {
    await page.locator(".node:not(.is-ghost)").last().click();
    await page.locator("#remove-node").click();
    await expect(page.locator("#inspector")).toBeHidden();
  }
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(1);
  await page.locator("#store-key").fill("unknown");
  await run("get");
  await expect(result.locator(".log-detail")).toHaveText("unknown · not found");
  const timeout = page.locator("#log .is-lost").first();
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  await expect(page.locator("#log .log-row")).toHaveCount(6);
  await choose("delete");
  await ttl.selectOption("5");
  await choose("put");
  await ttl.selectOption("15");
  await page.locator("#reset").click();
  await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
  await expect(ttl).toHaveValue("86400");
  await choose("delete");
  await expect(ttl).toHaveValue("86400");
  await choose("put");
  await expect(settings).toBeEmpty();
  await expect(k).toHaveValue("2");
  await expect(replicas).toHaveValue("2");
  await expect(refresh).toHaveValue("off");
  await expect(checkAfter).toHaveValue("900000");
  await expect(latency).toHaveValue("0");
  await expect(page.locator("[data-request] .log-duration").first()).toHaveText("0 ms");
  await expect(page.locator(".packet")).toHaveCount(0);
  await refresh.selectOption("15000");
  await expect(settings).toContainText("Active Refresh Off");
  await refresh.selectOption("off");
  await expect(settings).toBeEmpty();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(5);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(page.locator(".node-count:visible")).toHaveCount(0);
  await expect(page.locator(".node.has-copy, .node.has-tombstone")).toHaveCount(0);
  await firstNode.click();
  await expect(page.locator(".bucket-slots").first().locator(".contact-chip, .slot-empty")).toHaveCount(2);
  await page.locator("#close-inspector").click();
  await ttl.selectOption("5");
  await choose("delete");
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#ttl-field")).toHaveAttribute("title", /key stays blocked/);
  await choose("put");
  await expect(ttl).toHaveValue("5");
  await run("put", "Lisbon");
  await expect(page.locator(".node.has-copy")).toHaveCount(2);
  await expect(page.locator(".node-count:visible")).toHaveCount(0, { timeout: 8_000 });
  await run("get");
  await expect(result).toContainText("not found");
  expect(errors).toEqual([]);
});

test("a local read produces one operation row without a network request", async ({ page }) => {
  await page.goto("./", { waitUntil: "commit" });
  const run = page.locator("#run");
  await expect(run).toBeEnabled({ timeout: 90_000 });
  await page.locator("#cluster-k").selectOption("5");
  await page.locator("#cluster-replicas").selectOption("5");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(run).toBeEnabled();
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await run.click();
  await expect(page.locator(".node.has-copy")).toHaveCount(5);
  const rows = page.locator("#log .log-row");
  await expect(rows.first().locator(".log-detail")).toHaveText("city · 5 copies");
  await page.locator("#choose-action").click();
  await page.locator('[data-action="get"]').click();
  await run.click();
  await expect(rows.first().locator(".log-detail")).toHaveText("city = Madrid");
  await expect(rows.first().locator(".log-kind")).toHaveText("get");
  await expect(rows.first().locator(".log-route")).toHaveText(/^[0-9a-f]{4}$/);
  await expect(rows.first().locator(".log-duration")).toHaveCount(0);
  await expect(rows.nth(1).locator(".log-kind")).toHaveText("put");
  await expect(page.locator("#log .is-pending")).toHaveCount(0);
  await expect(rows).toHaveCount(6);
});

test("repair replaces the copy of a stopped node", async ({ page }) => {
  await page.goto("./", { waitUntil: "commit" });
  const run = page.locator("#run");
  await expect(run).toBeEnabled({ timeout: 90_000 });
  await page.locator("#cluster-refresh").selectOption("15000");
  await page.locator("#cluster-stale-after").selectOption("1");
  await expect(page.locator("#settings-note")).toContainText("Active Refresh 30s · Stale after 2");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(run).toBeEnabled();
  await expect(page.locator("#cluster-repair")).toHaveValue("15000");
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await run.click();
  const copies = page.locator(".node.has-copy:not(.is-ghost)");
  await expect(copies).toHaveCount(3);
  await copies.first().click();
  await page.locator("#remove-node").click();
  await expect(copies).toHaveCount(2);
  await expect(page.locator(".node.is-ghost")).toHaveCount(1);
  await expect(copies).toHaveCount(3, { timeout: 40_000 });
  await expect(page.locator("#log")).toContainText("repair", { timeout: 40_000 });
  await expect(page.locator("#log .log-row", { hasText: "repair" }).first()).toContainText("city · 3 copies");
  // Its former contacts still ping it, but it leaves the ring.
  await expect(page.locator(".node.is-ghost")).toHaveCount(0, { timeout: 30_000 });
});

test("stop node picks random nodes until the ring is empty", async ({ page }) => {
  await page.goto("./", { waitUntil: "commit" });
  const stop = page.locator("#stop-node");
  const add = page.locator("#add-node");
  const run = page.locator("#run");
  const live = page.locator(".node:not(.is-ghost)");
  await expect(stop).toBeEnabled({ timeout: 90_000 });
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  for (let remaining = 4; remaining >= 0; remaining -= 1) {
    await stop.click();
    await expect(live).toHaveCount(remaining);
    await expect(page.locator(".node.is-ghost")).toHaveCount(5 - remaining);
    await expect(page.locator("#announcement")).toHaveText(/^Node [0-9a-f]{4} stopped$/);
    await expect(remaining > 0 ? stop : add).toBeFocused();
  }
  await expect(stop).toBeDisabled();
  await expect(run).toBeDisabled();
  await expect(page.locator(".center-title")).toHaveText("No nodes");

  await add.click();
  await expect(live).toHaveCount(1);
  await run.click();
  await expect(page.locator("#log .is-result").first()).toContainText("city · 1 copy");
  await stop.click();
  await expect(live).toHaveCount(0);
  await page.locator("#reset").click();
  await expect(live).toHaveCount(5);
  await expect(stop).toBeEnabled();
});

test("joins overlap, respect the cap and cannot leak across reset", async ({ page }) => {
  await page.goto("./", { waitUntil: "commit" });
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  const run = page.locator("#run");
  const reset = page.locator("#reset");
  await expect(add).toBeEnabled({ timeout: 90_000 });
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  const sources = await page.locator(".node title").evaluateAll((titles) =>
    titles.map((title) => title.textContent.split(" · ")[1].slice(0, 4)),
  );
  await add.click();
  await add.click();
  await expect(live).toHaveCount(7);
  await expect(joining).toHaveCount(2);
  await expect(reset).toBeEnabled();
  await expect(page.locator("#cluster-k")).toBeEnabled();
  await expect(run).toBeEnabled();
  await run.click();
  await expect(page.locator("#announcement")).toContainText(new RegExp(`PUT via Node (${sources.join("|")}) `));
  const pending = page.locator("#log .is-pending");
  await expect(pending.locator(".log-detail")).toHaveText("city · pending");
  const original = await pending.elementHandle();
  await expect(page.locator("#announcement")).toContainText("stored", { timeout: 20_000 });
  await expect(pending).toHaveCount(0);
  await expect(page.locator("#log .is-result")).toHaveCount(1);
  expect(await original.evaluate((row) => row.isConnected && row.classList.contains("is-result"))).toBe(true);

  await page.setViewportSize({ width: 390, height: 844 });
  for (let n = 8; n <= 32; n += 1) {
    await add.click();
    await expect(live).toHaveCount(n);
  }
  await expect(add).toBeDisabled();
  await expect(page.locator(".node")).toHaveCount(32);
  const labels = await page.locator(".node-label").allTextContents();
  expect(new Set(labels).size).toBe(32);
  expect(labels.every((label) => /^[0-9a-f]{2}$/.test(label))).toBe(true);
  await expect(page.locator("#ring")).toHaveClass(/is-dense/);
  await expect(joining.first()).toBeVisible();
  await page.locator('.node[data-key="32"]').click();
  await page.locator("#remove-node").click();
  await expect(live).toHaveCount(31);
  await expect(add).toBeEnabled();
  await page.locator("#toggle-settings").click();
  const latency = page.locator("#cluster-latency");
  await latency.selectOption("2000");
  await reset.click();
  await expect(latency).toBeHidden();
  await expect(reset).toBeEnabled();
  await expect(page.locator("[data-request] .log-duration").first()).toHaveText("2000 ms");
  await expect(page.locator(".packet").first()).toBeVisible();
  await expect(page.locator("#log")).toContainText("pong");
  await page.locator("#toggle-settings").click();
  await latency.selectOption("50");
  await page.locator("#cluster-refresh").selectOption("15000");
  await page.locator("#cluster-check-after").selectOption("3750");
  await reset.click();
  await expect(page.locator("#settings-note")).toBeEmpty();
  await expect(live).toHaveCount(5);
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("[data-request] .log-duration").first()).toHaveText("50 ms");
  await expect(page.locator("#log")).toContainText("refresh", { timeout: 45_000 });
  await expect(page.locator("#announcement")).toBeEmpty();
  await expect(page.locator(".node")).toHaveCount(5);
});

test("mobile settings overlay the store without moving the ring or closing the inspector", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("./", { waitUntil: "commit" });
  const toggle = page.locator("#toggle-settings");
  const panel = page.locator("#cluster-settings");
  const ring = page.locator(".stage-canvas");
  const form = page.locator("#store-form");
  await expect(page.locator("#run")).toBeEnabled({ timeout: 90_000 });
  for (const width of [320, 390, 560, 561, 800, 1100]) {
    await page.setViewportSize({ width, height: 844 });
    const before = await ring.boundingBox();
    await toggle.click();
    await expect(form).toBeHidden();
    await expect(panel.locator("select:visible")).toHaveCount(7);
    expect(await ring.boundingBox()).toEqual(before);
    const box = await panel.boundingBox();
    expect(box.x).toBeGreaterThanOrEqual(0);
    expect(box.x + box.width).toBeLessThanOrEqual(width);
    await page.keyboard.press("Tab");
    await expect(page.locator("#cluster-k")).toBeFocused();
    await page.locator("#add-node").focus();
    await expect(panel).toBeHidden();
    await expect(form).toBeVisible();
  }

  await page.locator('.node[data-key="1"]').click();
  await toggle.click();
  await page.keyboard.press("Escape");
  await expect(panel).toBeHidden();
  await expect(toggle).toBeFocused();
  await expect(page.locator("#inspector")).toBeVisible();
  await toggle.click();
  await page.setViewportSize({ width: 1101, height: 844 });
  await expect(toggle).toBeHidden();
  await expect(panel).toBeVisible();
  await expect(form).toBeVisible();
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(panel).toBeHidden();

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
  await page.locator("#run").click();
  await expect(page.locator(".node.has-copy")).toHaveCount(1);
  await expect(page.locator("#log .is-result").first()).toContainText("city · 1 copy");
});

test("a full ring keeps IDs legible across screen sizes and node replacements", async ({ page }) => {
  await page.goto("./", { waitUntil: "commit" });
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  await expect(add).toBeEnabled({ timeout: 90_000 });
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(add).toBeEnabled();
  for (let i = 5; i < 32; i++) await add.click();
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(live).toHaveCount(32);
  await page.locator("#run").click();
  await expect(page.locator("#announcement")).toContainText("stored", { timeout: 15_000 });

  for (const width of [320, 390, 1440]) {
    await page.setViewportSize({ width, height: width === 1440 ? 1000 : 844 });
    const overlap = await live.locator(".node-core").evaluateAll((cores) => {
      const circles = cores.map((core) => core.getBoundingClientRect());
      return circles.some((a, i) => circles.slice(i + 1).some((b) =>
        Math.hypot(a.x - b.x, a.y - b.y) < (a.width + b.width) / 2,
      ));
    });
    expect(overlap, `node overlap at ${width}px`).toBe(false);
    // Sample both sides of each radial hit area, clear of the visible core.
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
      if (width === 1440) await page.locator('.node[data-key="1"]').click();
      await page.waitForTimeout(800);
      const view = width === 1440 ? "desktop" : "mobile";
      await page.screenshot({ path: `docs/playground-32-${view}.png`, fullPage: true });
      if (width === 1440) await page.locator("#close-inspector").click();
    }
  }

  for (const width of [320, 430, 480]) {
    await page.setViewportSize({ width, height: 800 });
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
  const original = (await first.locator("title").textContent()).split(" · ")[1];
  for (const key of [1, 2, 3]) {
    await page.locator(`.node[data-key="${key}"]`).click();
    await page.locator("#remove-node").click();
    await add.click();
  }
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(first).toHaveCount(0);
  await expect(live).toHaveCount(32);
  await page.locator('.node[data-key="35"]').click();
  const replacement = await page.locator("#inspector-id").getAttribute("title");
  expect(replacement.slice(0, 2)).toBe(original.slice(0, 2));
  expect(replacement).not.toBe(original);
  await expect(page.locator("#playground")).not.toContainText("undefined");
});

test.describe("phone interactions", () => {
  test.use({ hasTouch: true, viewport: { width: 375, height: 667 } });

  test("touch previews and inspector actions keep the next action accessible", async ({ page }) => {
    await page.goto("./", { waitUntil: "commit" });
    const run = page.locator("#run");
    const inspector = page.locator("#inspector");
    await expect(run).toBeEnabled({ timeout: 90_000 });
    await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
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
