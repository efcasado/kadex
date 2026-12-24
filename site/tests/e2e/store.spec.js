import { test, expect } from "@playwright/test";
import { boot, bootSettled, choose, run, collectErrors, mockClipboard } from "./helpers.js";

test("put stores copies on the closest nodes and get retrieves them", async ({ page }) => {
  const errors = collectErrors(page);
  await mockClipboard(page);
  await bootSettled(page);
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#boot-message")).toBeHidden();

  const firstNode = page.locator('.node[data-key="1"]');
  const result = page.locator("#log .log-note").first();
  await expect(page.locator("#action-status")).toHaveCount(0);

  await run(page, "put");
  await expect(result).toHaveText(/put via Node [0-9a-f]{4} · “city” stored on 3 nodes\.$/);
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  const holderIds = () => page.locator(".node.has-copy").evaluateAll((nodes) => nodes.map((node) => node.dataset.key));
  const cityHolders = await holderIds();
  await expect(page.locator(".center-title")).toHaveText("5 nodes");
  await expect(page.locator(".center-caption")).toHaveText("city · 3 copies");
  await expect(page.locator(".node-count:visible")).toHaveCount(3);
  await expect(page.locator("#inspector")).toBeHidden();

  const holder = page.locator(`.node[data-key="${cityHolders[0]}"]`);
  await holder.click();
  await expect(page.locator("#node-keys .value")).toHaveText("city");
  await expect(page.locator("#inspector")).toBeVisible();
  // The branches now show the node's buckets instead of the key.
  await expect(page.locator(".key-marker")).toBeHidden();
  await expect(page.locator(".branch.is-key, .branch.is-copy")).toHaveCount(0);
  await expect(page.locator(".branch.is-path")).not.toHaveCount(0);
  if (process.env.CAPTURE === "1") {
    await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
    await page.waitForTimeout(800);
    await page.screenshot({ path: "docs/playground-inspector.png", fullPage: true });
  }
  await page.locator("#node-keys .value").click();
  await expect(page.locator("#run")).toHaveText("Get");
  await expect(page.locator("#store-key")).toHaveValue("city");
  await expect(page.locator("#inspector")).toBeHidden();

  await page.locator("#store-key").fill("language");
  await run(page, "put", "Elixir");
  await expect(page.locator(".key-marker")).toBeVisible();
  const totalCopies = () => page.locator(".node-count:visible").evaluateAll((badges) =>
    badges.reduce((sum, badge) => sum + Number(badge.textContent), 0),
  );
  expect(await totalCopies()).toBe(6);
  await expect(page.locator("#keys-panel")).toHaveCount(0);

  await run(page, "get");
  await expect(result).toContainText("language = Elixir");
  await expect(page.locator("#announcement")).toContainText("language = Elixir");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(600);
    await page.screenshot({ path: "docs/playground.png", fullPage: true });
  }

  expect(errors).toEqual([]);
});

test("delete leaves tombstones and get reports not found", async ({ page }) => {
  await bootSettled(page);
  const result = page.locator("#log .log-note").first();

  await run(page, "put");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  const holderIds = await page.locator(".node.has-copy").evaluateAll((nodes) => nodes.map((node) => node.dataset.key));
  const holder = page.locator(`.node[data-key="${holderIds[0]}"]`);
  const totalCopies = () => page.locator(".node-count:visible").evaluateAll((badges) =>
    badges.reduce((sum, badge) => sum + Number(badge.textContent), 0),
  );

  await run(page, "put", "London");
  await expect(result).toContainText("“city” already has another value");
  const held = await totalCopies();

  await run(page, "delete");
  await expect(result).toHaveText(/delete via Node [0-9a-f]{4} · “city” marked as deleted on 3 nodes\.$/);
  expect(await totalCopies()).toBe(held - 3);
  await expect(page.locator(".node.has-tombstone")).toHaveCount(3);

  await run(page, "get");
  await expect(result).toContainText("not found");
  await holder.click();
  await expect(page.locator("#node-keys .tombstone")).toHaveText("city · deleted");
});

test("a local read sends no messages", async ({ page }) => {
  await boot(page);
  const runButton = page.locator("#run");
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-k").selectOption("5");
  await page.locator("#cluster-replicas").selectOption("5");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(runButton).toBeEnabled();
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await runButton.click();
  await expect(page.locator(".node.has-copy")).toHaveCount(5);
  const result = page.locator("#log .log-note").first();
  const rows = page.locator("#log .log-row");
  // The writer keeps the fifth copy without sending a message.
  await expect(result).toContainText("stored on 5 nodes");
  await expect(rows.filter({ has: page.getByRole("button", { name: /^Highlight STORE / }) })).toHaveCount(4);
  const sent = await rows.count();
  await page.locator("#choose-action").click();
  await page.locator('[data-action="get"]').click();
  await runButton.click();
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
  await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await ttl.selectOption("5");
  await choose(page, "delete");
  await expect(ttl).toHaveValue("86400");
  await expect(page.locator("#ttl-field")).toHaveAttribute("title", /key stays blocked/);
  await choose(page, "put");
  await expect(ttl).toHaveValue("5");
  await run(page, "put", "Lisbon");
  await expect(page.locator(".node.has-copy")).toHaveCount(2);
  await expect(page.locator(".node-count:visible")).toHaveCount(0, { timeout: 8_000 });
  await run(page, "get");
  await expect(result).toContainText("not found");
});

test("long values fit in the log without overflow", async ({ page }) => {
  await bootSettled(page);
  const result = page.locator("#log .log-note").first();
  const longValue = "a".repeat(250);
  await page.locator("#store-key").fill("long");
  await run(page, "put", longValue);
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
  await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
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
