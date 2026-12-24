import { test, expect } from "@playwright/test";
import { ready, run } from "./helpers.js";

test.beforeEach(async ({ page }) => {
  await page.addInitScript(() => {
    document.addEventListener("DOMContentLoaded", () => {
      if (window === top && location.pathname === "/kadex/") sessionStorage.visits = Number(sessionStorage.visits || 0) + 1;
    });
  });
});

test("boots from plain static hosting and reuses the project worker", async ({ page, baseURL }) => {
  const initial = await page.goto("./", { waitUntil: "commit" });
  expect(initial.headers()["cross-origin-opener-policy"]).toBeUndefined();
  await ready(page, 60_000);
  await expect(page.locator(".node:not(.is-ghost)")).toHaveCount(5);
  await expect(page.locator(".brand")).toHaveAttribute("href", "/kadex/");
  expect(await page.evaluate(() => sessionStorage.visits)).toBe("2");
  expect(await page.evaluate(() => window.crossOriginIsolated)).toBe(true);
  expect(await page.evaluate(async () => (await navigator.serviceWorker.ready).scope)).toBe(baseURL);

  for (const [action, result] of [
    ["put", "stored"],
    ["get", "city = Madrid"],
    ["delete", "marked as deleted"],
  ]) {
    await run(page, action);
    await expect(page.locator("#announcement")).toContainText(result);
  }

  await page.reload();
  await ready(page, 30_000);
  expect(await page.evaluate(() => sessionStorage.visits)).toBe("3");
  expect(await page.evaluate(() => window.crossOriginIsolated)).toBe(true);
});

test("shows a recovery message when service workers are unavailable", async ({ page }) => {
  await page.addInitScript(() => Object.defineProperty(navigator, "serviceWorker", { value: undefined }));
  await page.goto("./");
  await expect(page.locator("#boot-message")).toContainText("Allow service workers");
  await expect(page.locator("#add-node")).toBeDisabled();
});

test("stops after one reload if isolation is still unavailable", async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(window, "crossOriginIsolated", { value: false });
  });
  await page.goto("./", { waitUntil: "commit" });
  await expect(page.locator("#boot-message")).toContainText("could not enable cross-origin isolation");
  await expect(page.locator("#add-node")).toBeDisabled();
  expect(await page.evaluate(() => sessionStorage.visits)).toBe("2");
});
