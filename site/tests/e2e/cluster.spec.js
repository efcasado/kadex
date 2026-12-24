import { test, expect } from "@playwright/test";
import { addNodes, boot, bootSettled, nodeId, run, skipFade } from "./helpers.js";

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
  await expect(message.locator(".log-time")).toHaveText(/^\d{2}:\d{2}:\d{2}\.\d{3}$/);
  await expect(message.locator(".log-source")).toHaveText(/^[0-9a-f]{4}$/);
  await expect(message.locator(".log-target")).toHaveText(/^[0-9a-f]{4}$/);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await expect(firstNode).toHaveAttribute("aria-pressed", "true");
});

test("removing nodes down to one causes operation timeouts", async ({ page }) => {
  await bootSettled(page, { latency: "50", refresh: "off" });

  await run(page, "put");
  await page.keyboard.press("Escape");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);

  await page.locator(".node.has-copy").first().click();
  await page.locator("#stop-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(4);
  await expect(page.locator(".band")).toHaveCount(0);
  // Another press must not stop a second node.
  await expect(page.locator(".node:not(.is-ghost):focus")).toHaveCount(1);

  for (let remaining = 4; remaining > 1; remaining--) {
    await page.locator(".node:not(.is-ghost)").last().click();
    await page.locator("#stop-node").click();
    await expect(page.locator(".band")).toHaveCount(0);
  }
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(1);
  await run(page, "get", { key: "unknown" });
  const result = page.locator(".toast").last();
  await expect(result).toContainText("Couldn’t get “unknown”. No other node answered.");
  const timeout = page.locator("#log .is-lost").first();
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  await expect(timeout.getByRole("button", { name: /timed out after \d+ ms/ })).toBeVisible();
  const colors = await timeout.locator("td, button").evaluateAll((cells) => cells.map((cell) => getComputedStyle(cell).color));
  expect(new Set(colors)).toEqual(new Set(["rgb(251, 113, 133)"]));
  // The cross still shows when the system replaces the colors.
  await page.emulateMedia({ forcedColors: "active" });
  const cross = await timeout.locator("button").evaluate((button) => {
    const { clipPath, backgroundColor } = getComputedStyle(button, "::before");
    return { clipPath, visible: backgroundColor !== getComputedStyle(document.body).backgroundColor };
  });
  expect(cross).toEqual({ clipPath: expect.stringMatching(/^polygon/), visible: true });
});

test("repair replaces the copy of a stopped node", async ({ page }) => {
  await page.clock.install();
  await bootSettled(page, { latency: "50", refresh: "15000", repair: "15000", "stale-after": "1" });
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
  await skipFade(page);
  await expect(page.locator(".node.is-ghost")).toHaveCount(0);
});

test("stop node picks random nodes until the ring is empty", async ({ page }) => {
  await bootSettled(page);
  const stop = page.locator("#stop-random-node");
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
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
});

test("joins overlap, respect the cap and cannot leak across reset", async ({ page }) => {
  // At the default latency, joins take long enough to overlap.
  await bootSettled(page, {});
  const add = page.locator("#add-node");
  const live = page.locator(".node:not(.is-ghost)");
  const joining = page.locator(".node.is-joining");
  const reset = page.locator("#reset");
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
  await expect(page.locator(".node")).toHaveCount(0);
  await add.click();
  await add.click();
  await expect(page.locator("#log .log-row").first()).toHaveAttribute("title", /, 2000 ms in flight/);
  await expect(page.locator(".packet").first()).toBeVisible();
  await expect(page.locator("#log")).toContainText("pong");
  await page.locator("#toggle-settings").click();
  await latency.selectOption("50");
  await page.locator("#cluster-refresh").selectOption("15000");
  await reset.click();
  await expect(page.locator("#settings-note")).toBeEmpty();
  await expect(page.locator(".node")).toHaveCount(0);
  await expect(page.locator(".toast")).toHaveCount(0);
  await expect(page.locator("#announcement")).toBeEmpty();
  await addNodes(page);
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#log .log-row").first()).toHaveAttribute("title", /, 50 ms in flight/);
  await expect(page.locator('#log [data-context="refresh"]').first()).toBeAttached({ timeout: 45_000 });
  await expect(page.locator("#announcement")).toHaveText(/^Node [0-9a-f]{4} joined through [0-9a-f]{4}$/);
  await expect(page.locator(".node")).toHaveCount(5);
});

test("the header counts the nodes, and its stop button spares the one in the center", async ({ page }) => {
  await bootSettled(page);
  const total = page.locator(".node-total");
  const selected = page.locator(".node.is-selected");
  await expect(total).toHaveText("5 nodes");
  await page.locator('.node[data-key="1"]').click();
  for (let remaining = 4; remaining >= 1; remaining -= 1) {
    await page.getByRole("button", { name: "Stop a random node" }).click();
    await expect(total).toHaveText(remaining === 1 ? "1 node" : `${remaining} nodes`);
    await expect(selected).toHaveAttribute("data-key", "1");
  }
  await page.getByRole("button", { name: "Stop a random node" }).click();
  await expect(total).toHaveText("0 nodes");
  await expect(selected).toHaveCount(0);
});

test("the random stop doesn't wait for nodes to join, and spares the one in the center", async ({ page }) => {
  await boot(page, { latency: "1000" });
  const add = page.locator("#add-node");
  const stopRandom = page.locator("#stop-random-node");
  const node = page.locator('.node[data-key="1"]');
  await add.click();
  await node.click();
  await add.click();
  await add.click();
  await expect(page.locator(".node.is-joining")).toHaveCount(2);
  for (const total of ["2 nodes", "1 node"]) {
    await expect(stopRandom).toBeEnabled({ timeout: 500 });
    await stopRandom.click();
    await expect(page.locator(".node-total")).toHaveText(total);
  }
  await expect(node).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator(".toast.is-error")).toHaveCount(0);

  // Without another node to go to, the keyboard focus goes to the add button.
  await page.locator("#stop-node").click();
  await expect(page.locator(".node-total")).toHaveText("0 nodes");
  await expect(add).toBeFocused();
});

test("a double click on Stop stops only the selected node", async ({ page }) => {
  await bootSettled(page);
  await page.locator('.node[data-key="1"]').click();
  await page.locator("#stop-node").dblclick();
  await expect(page.locator('.node.is-ghost[data-key="1"]')).toBeVisible();
  await expect(page.locator("#stop-node")).toBeHidden();
  await run(page, "put");
  await expect(page.locator(".node-total")).toHaveText("4 nodes");
});
