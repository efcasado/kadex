import { test, expect } from "@playwright/test";
import { bootSettled, choose, ready } from "./helpers.js";

// A put takes about three seconds, enough for the clicks that follow.
const SLOW = { latency: "500", refresh: "off", repair: "off" };

// Starts an operation without waiting for its result.
async function start(page, action, key, value) {
  await choose(page, action);
  await page.locator("#store-key").fill(key);
  if (value) await page.locator("#store-value").fill(value);
  await page.locator("#run").click();
}

test("operations and changes to the network don't wait for each other", async ({ page }) => {
  await bootSettled(page, SLOW);
  const results = page.locator(".toast", { hasText: "stored on 3 nodes" });
  await start(page, "put", "city");
  await start(page, "put", "language", "Elixir");
  await expect(results).toHaveCount(0);
  await expect(page.locator('#node-actions [data-action="put"]')).toBeFocused();
  await page.locator("#add-node").click();
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(6);
  await expect(results).toHaveCount(0);
  await expect(results).toHaveCount(2);
  // The ring shows the copies of both.
  const copies = () => page.locator(".node-count:visible text").evaluateAll((counts) =>
    counts.reduce((sum, { textContent }) => sum + Number(textContent), 0));
  await expect.poll(copies).toBe(6);
});

test("stopping a node ends its operations", async ({ page }) => {
  await bootSettled(page, SLOW);
  await start(page, "put", "city");
  await page.locator("#stop-node").click();
  await expect(page.locator(".toast.is-error")).toHaveText("Couldn’t put “city”. The starting node stopped responding.");
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(4);
});

test("a reset drops the results of the network it replaces", async ({ page }) => {
  await bootSettled(page, SLOW);
  const shown = await page.evaluateHandle(() => {
    const texts = [];
    new MutationObserver((changes) => {
      for (const { addedNodes } of changes) texts.push(...[...addedNodes].map(({ textContent }) => textContent));
    }).observe(document.getElementById("toasts"), { childList: true });
    return texts;
  });
  await start(page, "put", "city");
  await page.locator("#toggle-settings").click();
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator(".node")).toHaveCount(0);
  await page.locator("#add-node").click();
  await expect(page.locator(".toast")).toHaveText([/^Node [0-9a-f]{4} started$/]);
  expect(await shown.jsonValue()).toEqual([expect.stringMatching(/^Node [0-9a-f]{4} started$/)]);
});

test("fast clicks each add or stop a node", async ({ page }) => {
  await bootSettled(page);
  const live = page.locator(".node:not(.is-ghost)");
  const clicks = (id, count) => page.locator(id).evaluate((button, count) => {
    for (let click = 0; click < count; click += 1) button.click();
  }, count);
  await clicks("#stop-random-node", 3);
  await expect(live).toHaveCount(2);
  await clicks("#add-node", 4);
  await expect(live).toHaveCount(6);
  await expect(page.locator(".toast.is-error")).toHaveCount(0);
});

test("holding Enter runs an action once", async ({ page }) => {
  await bootSettled(page);
  const live = page.locator(".node:not(.is-ghost)");
  const hold = async () => {
    for (let press = 0; press < 5; press += 1) await page.keyboard.down("Enter");
    await page.keyboard.up("Enter");
  };
  await page.locator("#add-node").focus();
  await hold();
  await expect(live).toHaveCount(6);
  await page.locator('.node[data-key="1"]').click();
  await choose(page, "put");
  await page.locator("#store-key").focus();
  await hold();
  await expect(page.locator(".toast", { hasText: "city" })).toHaveText("“city” stored on 3 nodes.");
  await expect(page.locator("#store-form")).toBeHidden();
  await expect(live).toHaveCount(6);
});

test("keyboard focus leaves Add node at the limit without reaching Stop node", async ({ page }) => {
  await bootSettled(page);
  const add = page.locator("#add-node");
  await add.focus();
  await add.evaluate((button) => {
    for (let click = 0; click < 27; click += 1) button.click();
  });
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(32);
  await expect(add).toBeDisabled();
  await expect(page.locator("#toggle-settings")).toBeFocused();
});
