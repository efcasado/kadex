import { test, expect } from "@playwright/test";
import { bootSettled, mockClipboard } from "./helpers.js";

test("node inspector shows routing table and copies the full ID", async ({ page }) => {
  await mockClipboard(page);
  await bootSettled(page);

  const firstNode = page.locator('.node[data-key="1"]');
  await firstNode.click();
  await expect(page.getByRole("table", { name: "Live routing table" })).toBeVisible();
  await expect(page.locator("#inspector")).toBeVisible();
  const inspectorId = page.locator("#inspector-id");
  const id = await inspectorId.getAttribute("title");
  expect(id).toMatch(/^[a-f0-9]{40}$/);
  await expect(firstNode.locator(".node-label")).toHaveText(id.slice(0, 2));
  await expect(inspectorId).toHaveText(`${id.slice(0, 8)}…`);
  await expect(page.locator("#remove-node")).toHaveText(`Stop ${id.slice(0, 4)}`);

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
});

test("inspector supports keyboard navigation and focus management", async ({ page }) => {
  await bootSettled(page);
  const firstNode = page.locator('.node[data-key="1"]');

  await firstNode.click();
  await expect(page.locator("#inspector")).toBeVisible();
  await firstNode.click();
  await expect(page.locator("#inspector")).toBeHidden();

  await firstNode.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator("#close-inspector")).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(firstNode).toBeFocused();
  await expect(page.locator("#inspector")).toBeHidden();
});

test("selecting a key in the inspector prepares a get operation", async ({ page }) => {
  await bootSettled(page);
  await page.locator("#run").click();
  await expect(page.locator(".node.has-copy")).toHaveCount(3);
  const holderIds = await page.locator(".node.has-copy").evaluateAll((nodes) => nodes.map((node) => node.dataset.key));
  const holder = page.locator(`.node[data-key="${holderIds[0]}"]`);

  await holder.click();
  await expect(page.locator("#node-keys .value")).toHaveText("city");
  await expect(page.locator("#inspector")).toBeVisible();
  await expect(page.locator("#run")).toBeEnabled();
  await page.locator("#node-keys .value").click();
  await expect(page.locator("#run")).toHaveText("Get");
  await expect(page.locator("#store-key")).toHaveValue("city");
  await expect(page.locator("#inspector")).toBeHidden();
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
});
