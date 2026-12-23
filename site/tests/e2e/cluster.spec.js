import { test, expect } from "@playwright/test";
import { boot, bootSettled, run } from "./helpers.js";

test("add node joins the ring and receives copies", async ({ page }) => {
  await bootSettled(page);
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#log")).toContainText("join_lookup", { timeout: 30_000 });
  await expect(page.locator("#log .log-row")).toHaveCount(6);

  const firstNode = page.locator('.node[data-key="1"]');
  await firstNode.click();
  await expect(page.getByRole("table", { name: "Live routing table" })).toBeVisible();
  const inspectorId = page.locator("#inspector-id");
  const id = await inspectorId.getAttribute("title");

  await page.locator("#add-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(6);
  const sixthId = (await page.locator('.node[data-key="6"] title').textContent()).split(" · ")[1];
  await expect(page.locator("#routing-table .contact-chip").getByText(sixthId.slice(0, 4), { exact: true })).toBeVisible();
  await expect(page.locator("[data-request] .log-route").first()).toHaveText(/^[0-9a-f]{4} → [0-9a-f]{4}$/);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(inspectorId).toHaveAttribute("title", id);
});

test("removing nodes down to one causes operation timeouts", async ({ page }) => {
  await boot(page);
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#reset").click();
  await expect(page.locator("#run")).toBeEnabled();
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await run(page, "put");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);

  await page.locator(".node.has-copy").first().click();
  await page.locator("#remove-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(5);
  await expect(page.locator("#inspector")).toBeHidden();
  await expect(page.locator(".node:not(.is-ghost):focus")).toHaveCount(1);

  for (let remaining = 5; remaining > 1; remaining--) {
    await page.locator(".node:not(.is-ghost)").last().click();
    await page.locator("#remove-node").click();
    await expect(page.locator("#inspector")).toBeHidden();
  }
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(1);
  await page.locator("#store-key").fill("unknown");
  await run(page, "get");
  const result = page.locator("#log .is-result, #log .is-error").first();
  await expect(result.locator(".log-detail")).toHaveText("unknown · not found");
  const timeout = page.locator("#log .is-lost").first();
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  await expect(page.locator("#log .log-row")).toHaveCount(6);
});

test("repair replaces the copy of a stopped node", async ({ page }) => {
  await boot(page);
  const runButton = page.locator("#run");
  await page.locator("#cluster-refresh").selectOption("15000");
  await page.locator("#cluster-stale-after").selectOption("1");
  await expect(page.locator("#settings-note")).toContainText("Active Refresh 30s · Stale after 2");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await expect(runButton).toBeEnabled();
  await expect(page.locator("#cluster-repair")).toHaveValue("15000");
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await runButton.click();
  const copies = page.locator(".node.has-copy:not(.is-ghost)");
  await expect(copies).toHaveCount(3);
  await copies.first().click();
  await page.locator("#remove-node").click();
  await expect(copies).toHaveCount(2);
  await expect(page.locator(".node.is-ghost")).toHaveCount(1);
  await expect(copies).toHaveCount(3, { timeout: 40_000 });
  await expect(page.locator("#log")).toContainText("repair", { timeout: 40_000 });
  await expect(page.locator("#log .log-row", { hasText: "repair" }).first()).toContainText("city · 3 copies");
  await expect(page.locator(".node.is-ghost")).toHaveCount(0, { timeout: 30_000 });
});

test("stop node picks random nodes until the ring is empty", async ({ page }) => {
  await boot(page);
  const stop = page.locator("#stop-node");
  const add = page.locator("#add-node");
  const runButton = page.locator("#run");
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
  await expect(runButton).toBeDisabled();
  await expect(page.locator(".center-title")).toHaveText("No nodes");

  await add.click();
  await expect(live).toHaveCount(1);
  await runButton.click();
  await expect(page.locator("#log .is-result").first()).toContainText("city · 1 copy");
  await stop.click();
  await expect(live).toHaveCount(0);
  await page.locator("#reset").click();
  await expect(live).toHaveCount(5);
  await expect(stop).toBeEnabled();
});

test("joins overlap, respect the cap and cannot leak across reset", async ({ page }) => {
  await boot(page);
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  const runButton = page.locator("#run");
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
  await expect(runButton).toBeEnabled();
  await runButton.click();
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
