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
