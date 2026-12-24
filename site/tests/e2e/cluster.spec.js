import { test, expect } from "@playwright/test";
import { boot, bootSettled, nodeId, ready, run } from "./helpers.js";

test("add node joins the ring and receives copies", async ({ page }) => {
  await bootSettled(page);
  await expect(page.locator(".node")).toHaveCount(5);

  const firstNode = page.locator('.node[data-key="1"]');
  await firstNode.click();

  await page.locator("#add-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(6);
  await expect(page.locator('.node.is-contact[data-key="6"]')).toBeVisible();
  await expect(page.locator("#routing-summary")).toContainText((await nodeId(page, 6)).slice(0, 4));
  const message = page.locator("#log .log-row").first();
  await expect(message.locator(".log-source")).toHaveText(/^[0-9a-f]{4}$/);
  await expect(message.locator(".log-target")).toHaveText(/^[0-9a-f]{4}$/);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(firstNode).toHaveAttribute("aria-pressed", "true");
});

test("removing nodes down to one causes operation timeouts", async ({ page }) => {
  await boot(page);
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await run(page, "put");
  await page.keyboard.press("Escape");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);

  await page.locator(".node.has-copy").first().click();
  await page.locator("#stop-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(4);
  await expect(page.locator(".band")).toHaveCount(0);
  await expect(page.locator("#stop-node")).toBeFocused();

  for (let remaining = 4; remaining > 1; remaining--) {
    await page.locator(".node:not(.is-ghost)").last().click();
    await page.locator("#stop-node").click();
    await expect(page.locator(".band")).toHaveCount(0);
  }
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(1);
  await run(page, "get", { key: "unknown" });
  const result = page.locator("#log .log-note").first();
  await expect(result).toContainText("“unknown” failed. No other node answered.");
  const timeout = page.locator("#log .is-lost").first();
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  await expect(timeout.locator(".log-latency")).toHaveText("timeout");
});

test("repair replaces the copy of a stopped node", async ({ page }) => {
  await boot(page);
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-refresh").selectOption("15000");
  await page.locator("#cluster-stale-after").selectOption("1");
  await expect(page.locator("#settings-note")).toContainText("Active Refresh 30s · Stale after 2");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator("#cluster-repair")).toHaveValue("15000");
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await run(page, "put");
  await page.keyboard.press("Escape");
  const copies = page.locator(".node.has-copy:not(.is-ghost)");
  await expect(copies).toHaveCount(3);
  await copies.first().click();
  await page.locator("#stop-node").click();
  await expect(copies).toHaveCount(2);
  await expect(page.locator(".node.is-ghost")).toHaveCount(1);
  await expect(copies).toHaveCount(3, { timeout: 40_000 });
  await expect(page.locator("#log .log-row.kind-store", { hasText: "repair city" }).first()).toBeAttached();
  await expect(page.locator(".node.is-ghost")).toHaveCount(0, { timeout: 30_000 });
});

test("stop node picks random nodes until the ring is empty", async ({ page }) => {
  await boot(page);
  const stop = page.locator("#stop-node");
  const add = page.locator("#add-node");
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
  await expect(page.locator("#node-actions")).toBeHidden();
  await expect(page.locator(".center-title")).toHaveText("No nodes");

  await add.click();
  await expect(live).toHaveCount(1);
  await run(page, "put");
  await expect(page.locator("#announcement")).toContainText("“city” stored on 1 node.");
  await page.getByRole("button", { name: "Show key city" }).click();
  await expect(page.locator("#ring")).toHaveClass(/is-centered/);
  await stop.click();
  await expect(live).toHaveCount(0);
  // The hint to add a node takes the place of the key.
  await expect(page.locator("#ring")).not.toHaveClass(/is-centered/);
  await expect(page.locator(".center-caption")).toHaveText("Add a node to start");
  await page.locator("#toggle-settings").click();
  await page.locator("#reset").click();
  await expect(live).toHaveCount(5);
  await expect(stop).toBeEnabled();
});

test("joins overlap, respect the cap and cannot leak across reset", async ({ page }) => {
  await boot(page);
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  const reset = page.locator("#reset");
  await expect(add).toBeEnabled({ timeout: 90_000 });
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await add.click();
  await add.click();
  await expect(live).toHaveCount(7);
  await expect(joining).toHaveCount(2);
  await expect(reset).toBeEnabled();
  await expect(page.locator("#cluster-k")).toBeEnabled();
  // Only a node that has joined can start an operation.
  await joining.first().click();
  await expect(page.locator("#focus-caption")).toHaveText("Joining…");
  await expect(page.locator('#node-actions [data-action="put"]')).toBeDisabled();
  await page.locator('.node[data-key="1"]').click();
  await run(page, "put");
  await expect(page.locator("#announcement")).toContainText("“city” stored");
  await page.keyboard.press("Escape");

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
  await page.locator("#stop-node").click();
  await expect(live).toHaveCount(31);
  await expect(add).toBeEnabled();
  await page.locator("#toggle-settings").click();
  const latency = page.locator("#cluster-latency");
  await latency.selectOption("2000");
  await reset.click();
  await expect(latency).toBeHidden();
  await expect(reset).toBeEnabled();
  await expect(page.locator("#log .log-row .log-latency").first()).toHaveText("2000 ms");
  await expect(page.locator(".packet").first()).toBeVisible();
  await expect(page.locator("#log")).toContainText("pong");
  await page.locator("#toggle-settings").click();
  await latency.selectOption("50");
  await page.locator("#cluster-refresh").selectOption("15000");
  await reset.click();
  await expect(page.locator("#settings-note")).toBeEmpty();
  await expect(live).toHaveCount(5);
  await expect(joining).toHaveCount(0, { timeout: 30_000 });
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#log .log-row .log-latency").first()).toHaveText("50 ms");
  await expect(page.locator('#log [data-context="refresh"]').first()).toBeAttached({ timeout: 45_000 });
  await expect(page.locator("#announcement")).toBeEmpty();
  await expect(page.locator(".node")).toHaveCount(5);
});
