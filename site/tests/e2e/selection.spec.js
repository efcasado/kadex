import { test, expect } from "@playwright/test";
import { bootSettled, mockClipboard, nodeId, pointOnBand } from "./helpers.js";

test("selecting a node shows its buckets and copies the full ID", async ({ page }) => {
  await mockClipboard(page);
  await bootSettled(page);

  const node = page.locator('.node[data-key="1"]');
  const id = await nodeId(page, 1);
  await node.click();
  await expect(node).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator(".center-title")).toHaveText(`Node ${id.slice(0, 4)}`);
  await expect(page.locator(".center-caption")).toHaveText("No keys");
  await expect(page.locator("#stop-node")).toContainText(`Stop ${id.slice(0, 4)}`);
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  const contacts = page.getByRole("list", { name: "Contacts of the selected node" });
  await expect(contacts.getByRole("listitem").first()).toHaveText(/^Bucket 0: [0-9a-f]{4}/);

  const copy = page.getByRole("button", { name: `Copy the full ID of node ${id.slice(0, 4)}` });
  await copy.click();
  await expect(page.locator("#copy-status")).toHaveText("Node ID copied");
  await expect(page.locator(".center-caption")).toHaveText("ID copied");
  expect(await page.evaluate(() => window.copiedId)).toBe(id);
  await copy.click();
  await expect(page.locator("#announcement")).toContainText(id);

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
  await expect(page.locator(".center-title")).toHaveText("Bucket 0");
  await expect(page.locator(".branch.is-hot")).not.toHaveCount(0);
  await expect(bucket).toBeFocused();
  await expect(page.locator(".center-title")).toHaveText(/^Node /, { timeout: 4000 });

  await page.keyboard.press("Escape");
  await expect(node).toHaveAttribute("aria-pressed", "false");
  await expect(node).toBeFocused();
});

test("a stopped contact stays in red while the selected node lists it", async ({ page }) => {
  await bootSettled(page);
  await page.locator('.node[data-key="2"]').click();
  await page.locator("#stop-node").click();
  const stopped = page.locator('.node.is-ghost[data-key="2"]');
  await expect(stopped).toBeVisible();

  const node = page.locator('.node[data-key="1"]');
  await node.click();
  await expect(page.locator(".branch.is-lost")).not.toHaveCount(0);
  await expect(page.locator("#routing-summary")).toContainText("stopped");
  // Stopped nodes otherwise fade after 25 seconds.
  await page.waitForTimeout(26_000);
  await expect(stopped).toBeVisible();
  await node.click();
  await expect(stopped).toHaveCount(0);
  await node.click();
  await expect(stopped).toBeVisible();
});

test("only the branches to a node's contacts take a bucket color", async ({ page }) => {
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

  const branches = await page.evaluate(() => {
    const toBits = (id) => BigInt(`0x${id}`).toString(2).padStart(160, "0");
    const contacts = [...document.querySelectorAll(".node.is-contact:not(.is-ghost) title")]
      .map((title) => toBits(title.textContent.match(/[0-9a-f]{40}/)[0]));
    return [...document.querySelectorAll(".branch:not(.is-path)")].map((branch) => ({
      colored: branch.classList.contains("is-contact"),
      leadsToContact: contacts.some((bits) => bits.startsWith(branch.dataset.prefix)),
    }));
  });
  for (const { colored, leadsToContact } of branches) expect(colored).toBe(leadsToContact);
  expect(branches.some(({ colored }) => colored)).toBe(true);
  expect(branches.some(({ colored }) => !colored)).toBe(true);

  await expect(page.locator(".branch.is-waiting")).not.toHaveCount(0, { timeout: 30_000 });
  const { x, y } = await pointOnBand(page, 0);
  await page.mouse.move(x, y);
  await expect(page.locator(".center-title")).toHaveText("Bucket 0");
  await expect(page.locator(".center-caption")).toContainText("2 of 2");
  await page.mouse.move(5, 5);
  await expect(page.locator(".center-title")).toHaveText(/^Node /);
});
