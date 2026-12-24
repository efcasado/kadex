import { test, expect } from "@playwright/test";
import { boot, bootSettled, choose, openKey, ready, run, collectErrors, mockClipboard } from "./helpers.js";

const totalCopies = (page) => page.locator(".node-count:visible").evaluateAll((badges) =>
  badges.reduce((sum, badge) => sum + Number(badge.querySelector("text").textContent), 0),
);

test("put stores copies on the closest nodes and get retrieves them", async ({ page }) => {
  const errors = collectErrors(page);
  await mockClipboard(page);
  await bootSettled(page);
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#boot-message")).toBeHidden();
  // Operations belong to a node.
  await expect(page.locator("#node-actions")).toBeHidden();
  await expect(page.locator("#focus-caption")).toHaveText("Select a node to store or read a value");

  const node = page.locator('.node[data-key="1"]');
  const result = page.locator("#log .log-note").first();
  await node.click();
  const title = await page.locator("#focus-title").textContent();
  await run(page, "put");
  await expect(result).toContainText(`put via ${title} · “city” stored on 3 nodes.`);
  await expect(page.locator(".node-count:visible")).toHaveCount(3);
  // The node stays, and none of its keys open by themselves.
  await expect(node).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator(".key-marker")).toHaveCount(0);

  await run(page, "put", { key: "language", value: "Elixir" });
  expect(await totalCopies(page)).toBe(6);
  await run(page, "get");
  await expect(result).toContainText("language = Elixir");
  await expect(page.locator("#announcement")).toContainText("language = Elixir");

  // The page fills a node's line with the keys it holds.
  const holder = page.locator(".node", { hasText: "city, language" }).first();
  if (await holder.getAttribute("aria-pressed") === "false") await holder.click();
  await expect(page.locator(".key-badge")).toHaveText(["language", "city"]);
  if (process.env.CAPTURE === "1") {
    await expect(page.locator(".band.is-filled").first()).toBeVisible();
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-selected.png", fullPage: true });
  }

  await openKey(page, "language");
  await expect(page.locator("#focus-caption")).toHaveText("3 copies");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  await expect(page.locator("#node-actions")).toBeHidden();
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground.png", fullPage: true });
  }

  expect(errors).toEqual([]);
});

test("delete leaves tombstones and get reports not found", async ({ page }) => {
  await bootSettled(page);
  const result = page.locator("#log .log-note").first();

  await run(page, "put");
  await expect(page.locator(".node-count:visible")).toHaveCount(3);
  const holder = await page.locator(".node", { hasText: "city" }).first().getAttribute("data-key");

  await run(page, "put", { value: "London" });
  await expect(result).toContainText("“city” already has another value");
  const held = await totalCopies(page);

  await run(page, "delete");
  await expect(result).toHaveText(/delete via Node [0-9a-f]{4} · “city” marked as deleted on 3 nodes\.$/);
  expect(await totalCopies(page)).toBe(held - 3);
  await run(page, "get");
  await expect(result).toContainText("not found");

  await page.locator(`.node[data-key="${holder}"]`).click();
  const deleted = page.getByRole("button", { name: "Show key city · deleted" });
  await expect(deleted).toHaveClass(/is-deleted/);
  await deleted.click();
  await expect(page.locator(".node.has-tombstone")).toHaveCount(3);
  await expect(page.locator("#focus-caption")).toContainText("3 tombstones");
});

test("a local read sends no messages", async ({ page }) => {
  await boot(page);
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-k").selectOption("5");
  await page.locator("#cluster-replicas").selectOption("5");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await run(page, "put");
  await expect(page.locator(".node-count:visible")).toHaveCount(5);
  const result = page.locator("#log .log-note").first();
  const rows = page.locator("#log .log-row");
  // The writer keeps the fifth copy without sending a message.
  await expect(result).toContainText("stored on 5 nodes");
  await expect(rows.filter({ has: page.getByRole("button", { name: /^Highlight STORE / }) })).toHaveCount(4);
  const sent = await rows.count();
  await run(page, "get");
  await expect(result).toHaveText(/get via Node [0-9a-f]{4} · city = Madrid$/);
  await expect(rows).toHaveCount(sent);
});

test("TTL expires values and unblocks keys", async ({ page }) => {
  await bootSettled(page);
  const result = page.locator("#log .log-note").first();
  const ttl = page.locator("#store-ttl");

  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-k").selectOption("2");
  await expect(page.locator("#cluster-replicas")).toHaveValue("2");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-latency").selectOption("0");
  await page.locator("#reset").click();
  await ready(page);
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await choose(page, "put");
  await ttl.selectOption("5");
  await choose(page, "delete");
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#ttl-field")).toHaveAttribute("title", /key stays blocked/);
  await choose(page, "put");
  await expect(ttl).toHaveValue("5");
  await run(page, "put", { value: "Lisbon" });
  await expect(page.locator(".node-count:visible")).toHaveCount(2);
  await expect(page.locator(".node-count:visible")).toHaveCount(0, { timeout: 8_000 });
  await run(page, "get");
  await expect(result).toContainText("not found");
});

test("long values fit in the log without overflow", async ({ page }) => {
  await bootSettled(page);
  const result = page.locator("#log .log-note").first();
  const longValue = "a".repeat(250);
  await run(page, "put", { key: "long", value: longValue });
  await run(page, "get");
  await expect(result).toContainText(longValue);
  expect(await result.locator("button").evaluate((el) => el.scrollWidth <= el.clientWidth && el.scrollHeight <= el.clientHeight)).toBe(true);
});

test("reset restores default settings and clears stored data", async ({ page }) => {
  await bootSettled(page);
  const ttl = page.locator("#store-ttl");
  const k = page.locator("#cluster-k");
  const replicas = page.locator("#cluster-replicas");
  const refresh = page.locator("#cluster-refresh");
  const staleAfter = page.locator("#cluster-stale-after");
  const latency = page.locator("#cluster-latency");
  const settings = page.locator("#settings-note");

  await page.locator("#toggle-settings").click();
  await k.selectOption("2");
  await expect(replicas).toHaveValue("2");
  await expect(replicas.locator("option")).toHaveCount(2);
  await refresh.selectOption("off");
  await staleAfter.selectOption("5");
  await latency.selectOption("0");
  await expect(settings).toContainText("Active K 20 · Replicas 3 · Refresh 30s · Stale after 2 · Latency 500ms");

  await choose(page, "delete");
  await ttl.selectOption("5");
  await choose(page, "put");
  await ttl.selectOption("15");
  await page.locator("#toggle-settings").click();
  await page.locator("#reset").click();
  await ready(page);
  await expect(ttl).toHaveValue("86400");
  await choose(page, "delete");
  await expect(ttl).toHaveValue("86400");
  await choose(page, "put");
  await expect(settings).toBeEmpty();
  await expect(k).toHaveValue("2");
  await expect(replicas).toHaveValue("2");
  await expect(refresh).toHaveValue("off");
  await expect(staleAfter).toHaveValue("5");
  await expect(latency).toHaveValue("0");
  await expect(page.locator("#log .log-row .log-latency").first()).toHaveText("0 ms");
  await expect(page.locator(".packet")).toHaveCount(0);

  await page.locator("#toggle-settings").click();
  await refresh.selectOption("15000");
  await expect(settings).toContainText("Active Refresh Off");
  await refresh.selectOption("off");
  await expect(settings).toBeEmpty();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(5);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(page.locator(".node-count:visible")).toHaveCount(0);
  await expect(page.locator(".node.has-copy, .node.has-tombstone")).toHaveCount(0);
});
