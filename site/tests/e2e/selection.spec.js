import { test, expect } from "@playwright/test";
import { bootSettled, choose, mockClipboard, nodeId, openKey, pointOnBand, ready, run, settled, skipFade } from "./helpers.js";

// The page ignores a click this soon after another one.
const DOUBLE_CLICK_MS = 450;

test("selecting a node shows its buckets and copies the full ID", async ({ page }) => {
  await mockClipboard(page);
  await bootSettled(page);

  const node = page.locator('.node[data-key="1"]');
  const id = await nodeId(page, 1);
  await node.click();
  await expect(node).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator("#focus-title")).toHaveText(`Node ${id.slice(0, 4)}`);
  await expect(page.locator("#focus-caption")).toHaveText("No keys");
  await expect(page.locator("#stop-node")).toContainText(`Stop ${id.slice(0, 4)}`);
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  await settled(page);
  await expect(node).toHaveAttribute("transform", "translate(320 320)");
  // The pointer is still where the node was, which selects no bucket.
  await expect(page.locator(".band.is-hot")).toHaveCount(0);
  const contacts = page.getByRole("list", { name: "Contacts of the selected node" });
  await expect(contacts.getByRole("listitem").first()).toHaveText(/^Bucket 0: [0-9a-f]{4}/);

  const copy = page.getByRole("button", { name: `Copy ID of node ${id.slice(0, 4)}` });
  await copy.click();
  await expect(page.locator("#copy-status")).toHaveText("Node ID copied");
  await expect(page.locator("#focus-caption")).toHaveText("ID copied");
  expect(await page.evaluate(() => window.copiedId)).toBe(id);
  await copy.click();
  await expect(page.locator("#announcement")).toContainText(id);
  await expect(page.locator("#focus-caption")).toHaveText("No keys");

  await node.click();
  await expect(node).toHaveAttribute("aria-pressed", "false");
  await expect(page.locator(".band")).toHaveCount(0);
  await expect(copy).toBeHidden();
  await expect(contacts).toBeHidden();
  await expect(page.locator("#stop-node")).toContainText("Stop node");
});

test("nodes and buckets work from the keyboard", async ({ page }) => {
  await bootSettled(page);
  const node = page.locator('.node[data-key="1"]');

  await node.focus();
  await page.keyboard.press("Enter");
  await expect(node).toHaveAttribute("aria-pressed", "true");
  await expect(node).toBeFocused();

  const bucket = page.getByRole("button", { name: /^Bucket 0: / });
  await bucket.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator("#focus-caption")).toHaveText(/^Bucket 0 · /);
  await expect(page.locator(".node.is-hot")).not.toHaveCount(0);
  await expect(bucket).toBeFocused();
  await expect(page.locator("#focus-caption")).toHaveText("No keys", { timeout: 4000 });

  await page.keyboard.press("Escape");
  await expect(node).toHaveAttribute("aria-pressed", "false");
  await expect(node).toBeFocused();
});

test("a stopped contact stays in red while the selected node lists it", async ({ page }) => {
  await page.clock.install();
  await bootSettled(page);
  await page.locator('.node[data-key="2"]').click();
  await page.locator("#stop-node").click();
  const stopped = page.locator('.node.is-ghost[data-key="2"]');
  await expect(stopped).toBeVisible();

  const node = page.locator('.node[data-key="1"]');
  await node.click();
  await expect(page.locator("#routing-summary")).toContainText("stopped");
  await skipFade(page);
  await expect(stopped).toBeVisible();
  await node.click();
  await expect(stopped).toHaveCount(0);
  await node.click();
  await expect(stopped).toBeVisible();
});

test("rings tell a node's contacts from waiting and unknown nodes", async ({ page }) => {
  await bootSettled(page);
  // With two contacts per bucket, a node cannot know everyone.
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-k").selectOption("2");
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#reset").click();
  const live = page.locator(".node:not(.is-ghost)");
  await expect(live).toHaveCount(5);
  await expect(page.locator("#add-node")).toBeEnabled();
  for (let count = 6; count <= 12; count += 1) {
    await page.locator("#add-node").click();
    await expect(live).toHaveCount(count);
  }
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  await page.locator('.node[data-key="1"]').click();
  await expect(page.locator(".node.is-contact").first()).toBeVisible();
  await expect(page.locator(".node.is-unknown")).not.toHaveCount(0);
  await expect(page.locator(".node.is-waiting")).not.toHaveCount(0, { timeout: 30_000 });
  const waiting = page.locator(".node.is-waiting").first();
  await expect(waiting.locator(".node-clock")).toBeVisible();
  await expect(waiting).toHaveAccessibleName(/, waiting for a slot in bucket \d+, /);
  await expect(page.locator(".node.is-unknown").first()).toHaveAccessibleName(/, not a contact of [0-9a-f]{2}, /);
  await expect(page.locator(".node.is-contact .node-clock:visible")).toHaveCount(0);

  const { x, y } = await pointOnBand(page, 0);
  await page.mouse.move(x, y);
  await expect(page.locator("#focus-caption")).toContainText("Bucket 0 · 2 of 2");
  await page.mouse.move(5, 5);
  await expect(page.locator("#focus-caption")).toHaveText("No keys");

  await page.keyboard.press("Escape");
  await expect(page.locator(".node-clock:visible")).toHaveCount(0);
  await expect(page.getByRole("button", { name: /waiting for a slot|not a contact/ })).toHaveCount(0);
});

test("a key badge moves its key to the center, and Back returns to the node", async ({ page }) => {
  await bootSettled(page);
  await run(page, "put");
  await openKey(page, "city");
  await expect(page.locator("#focus-caption")).toHaveText("3 copies");
  await expect(page.locator("#focus-hint")).toHaveText("Press Esc or click outside to go back");
  await expect(page.locator(".key-marker")).toBeVisible();
  await expect(page.locator(".band").first()).toHaveCSS("cursor", "auto");
  await settled(page);
  const distances = await page.locator(".node").evaluateAll((nodes) => nodes.map((node) => {
    const [x, y] = node.getAttribute("transform").match(/-?[\d.]+/g).map(Number);
    return { copy: node.classList.contains("has-copy"), distance: Math.hypot(x - 320, y - 320) };
  }));
  const furthest = Math.max(...distances.filter(({ copy }) => copy).map(({ distance }) => distance));
  for (const { copy, distance } of distances) if (!copy) expect(distance).toBeGreaterThan(furthest);

  const back = page.getByRole("button", { name: /^Back to node [0-9a-f]{4}$/ });
  await expect(back).toBeFocused();
  const origin = (await back.getAttribute("aria-label")).slice(-4);
  await page.keyboard.press("Enter");
  await expect(page.locator("#focus-title")).toHaveText(`Node ${origin}`);
  await expect(page.locator(".key-marker")).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Show key city" })).toBeFocused();

  // The empty page around the ring goes back, but a message or a control doesn't.
  await page.locator(".section-head h2").click();
  await expect(page.locator("#ring")).toHaveClass(/is-centered/);
  const stage = await page.locator(".stage").boundingBox();
  await page.waitForTimeout(DOUBLE_CLICK_MS);
  await page.mouse.click(stage.x + 2, stage.y + 40);
  await expect(page.locator("#ring")).not.toHaveClass(/is-centered/);
  await expect(page.locator(".center-caption")).toHaveText("city · 3 copies");
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
});

test("going back from a key whose node has stopped shows the ring", async ({ page }) => {
  await bootSettled(page);
  await run(page, "put");
  await openKey(page, "city");
  const back = page.locator("#show-ring");
  const origin = (await back.getAttribute("aria-label")).slice(-4);
  // Without a selection a random node stops. Make it the origin.
  await page.locator(".node").evaluateAll((nodes, label) => {
    const ids = nodes.map((node) => node.querySelector("title").textContent.split(" · ")[1]).sort();
    Math.random = () => ids.findIndex((id) => id.startsWith(label)) / ids.length;
  }, origin);
  await page.locator("#stop-node").click();
  await expect(page.locator(".node.is-ghost title")).toHaveText(`Node ${origin.slice(0, 2)} · stopped`);
  await expect(back).toHaveAttribute("aria-label", "Back to the ring");
  await expect(page.locator("#focus-title")).toHaveText("city");
  await page.keyboard.press("Escape");
  await expect(page.locator("#ring")).not.toHaveClass(/is-centered/);
});

test("a double click or a drag doesn't go back", async ({ page }) => {
  await bootSettled(page);
  const node = page.locator('.node[data-key="1"]');
  await node.click();
  await choose(page, "put");
  // The second click lands on the empty page behind the form.
  await page.locator("#run").dblclick();
  await expect(page.locator("#announcement")).toContainText("stored");
  await expect(node).toHaveAttribute("aria-pressed", "true");

  const stage = await page.locator(".stage").boundingBox();
  for (const start of ["#focus-title", "#stop-node", '[data-action="put"]', "#log .log-row >> nth=0"]) {
    await page.waitForTimeout(DOUBLE_CLICK_MS);
    const { x, y, width, height } = await page.locator(start).boundingBox();
    await page.mouse.move(x + width / 2, y + height / 2);
    await page.mouse.down();
    await page.mouse.move(stage.x + 2, stage.y + 40, { steps: 4 });
    await page.mouse.up();
    await expect(node, `from ${start}`).toHaveAttribute("aria-pressed", "true");
  }
  await page.waitForTimeout(DOUBLE_CLICK_MS);
  await page.mouse.click(stage.x + 2, stage.y + 40);
  await expect(node).toHaveAttribute("aria-pressed", "false");
});

test("a key opened as an operation starts stays in the center", async ({ page }) => {
  await bootSettled(page);
  await run(page, "put");
  await openKey(page, "city");
  await page.keyboard.press("Escape");
  await choose(page, "put");
  await page.locator("#store-key").fill("language");
  await page.evaluate(() => {
    document.getElementById("run").click();
    document.querySelector(".key-badge").click();
  });
  await expect(page.locator("#announcement")).toContainText("“language” stored");
  await expect(page.locator("#focus-title")).toHaveText("city");
});

test("keyboard focus outlives an expired key, a bucket's description and an operation", async ({ page }) => {
  // The last operation has to outlast a key press.
  await bootSettled(page, { latency: "250" });
  await run(page, "put");
  await openKey(page, "city");
  await page.keyboard.press("Escape");
  const city = page.getByRole("button", { name: "Show key city" });
  await expect(city).toBeFocused();
  await settled(page);
  const { x, y } = await pointOnBand(page, 0);
  await page.mouse.move(x, y);
  await expect(page.locator("#focus-caption")).toContainText("Bucket 0");
  await expect(city).toBeFocused();
  await page.mouse.move(5, 5);
  await expect(page.locator("#focus-caption")).toBeEmpty();
  await expect(city).toBeFocused();

  await choose(page, "put");
  await page.locator("#store-key").fill("brief");
  await page.locator("#store-ttl").selectOption("5");
  await page.locator("#run").click();
  await openKey(page, "brief");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: "Show key brief" })).toBeFocused();
  await expect(page.getByRole("button", { name: "Show key brief" })).toHaveCount(0, { timeout: 15_000 });
  await expect(page.locator(".key-badge:focus, #copy-id:focus")).toHaveCount(1);

  const node = page.locator(".node.is-selected");
  const key = await node.getAttribute("data-key");
  await choose(page, "get");
  await page.keyboard.press("Enter");
  await page.keyboard.press("Escape");
  await expect(page.locator("#reset")).toBeDisabled();
  await expect(page.locator("#ring")).not.toHaveClass(/is-centered/);
  await ready(page);
  await expect(page.locator(`.node[data-key="${key}"]`)).toBeFocused();
});

test("going back clears the highlight of a bucket under the pointer", async ({ page }) => {
  await bootSettled(page);
  await page.locator('.node[data-key="1"]').click();
  const { x, y } = await pointOnBand(page, 0);
  await page.mouse.move(x, y);
  await expect(page.locator("#ring")).toHaveClass(/is-focusing/);
  await page.keyboard.press("Escape");
  await expect(page.locator("#ring")).not.toHaveClass(/is-focusing/);
  await expect(page.locator(".node.is-hot")).toHaveCount(0);
  await expect(page.locator("#focus-caption")).toHaveText("Select a node to store or read a value");
});

test("a node that moves away under a press is still selected", async ({ page }) => {
  await bootSettled(page);
  const box = await page.locator('.node[data-key="5"] .node-core').boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.locator('.node[data-key="1"]').press("Enter");
  await expect(page.locator('.node[data-key="1"]')).toHaveAttribute("aria-pressed", "true");
  await settled(page);
  await page.mouse.up();
  await expect(page.locator('.node[data-key="5"]')).toHaveAttribute("aria-pressed", "true");
});

test("operations keep their node in the center", async ({ page }) => {
  await bootSettled(page);
  const node = page.locator('.node[data-key="1"]');
  await node.click();
  await settled(page);
  await node.evaluate((group) => {
    window.positions = new Set();
    new MutationObserver(() => window.positions.add(group.getAttribute("transform"))).observe(group, { attributes: true });
  });
  await run(page, "put");
  await run(page, "get");
  await expect(page.locator('#node-actions [data-action="get"]')).toBeFocused();
  await settled(page);
  expect(await page.evaluate(() => [...window.positions].filter((at) => at !== "translate(320 320)"))).toEqual([]);

  // Escape closes the form before it goes back.
  await choose(page, "put");
  await expect(page.locator("#store-key")).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(page.locator("#store-form")).toBeHidden();
  await expect(page.locator('#node-actions [data-action="put"]')).toBeFocused();
  await expect(node).toHaveAttribute("aria-pressed", "true");

  // So does a press on the empty canvas.
  await choose(page, "delete");
  await expect(page.locator("#value-field")).toBeHidden();
  const { x, y, width, height } = await page.locator(".stage-canvas").boundingBox();
  await page.mouse.click(x + width - 4, y + height - 4);
  await expect(page.locator("#store-form")).toBeHidden();
  await expect(node).toHaveAttribute("aria-pressed", "true");

  // Or a press on the node itself.
  for (const open of [() => choose(page, "get"), () => page.locator("#toggle-settings").click()]) {
    await open();
    await node.click();
    await expect(page.locator("#store-form")).toBeHidden();
    await expect(page.locator("#cluster-settings")).toBeHidden();
    await expect(node).toHaveAttribute("aria-pressed", "true");
  }
  await page.waitForTimeout(DOUBLE_CLICK_MS);
  await page.mouse.click(x + width - 4, y + height - 4);
  await expect(page.locator("#ring")).not.toHaveClass(/is-centered/);
});

test("nodes jump to their places when motion is reduced", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await bootSettled(page);
  const node = page.locator('.node[data-key="1"]');
  await node.click();
  expect(await node.getAttribute("transform")).toBe("translate(320 320)");
});
