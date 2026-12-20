import { test, expect } from "@playwright/test";

test("playground runs real Kadex nodes", async ({ page }) => {
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  page.on("console", (message) => {
    if (message.type() === "error") errors.push(message.text());
  });

  const response = await page.goto("/");
  await expect(page.locator(".hero")).toHaveCount(0);
  await expect(page.locator(".library-strip")).toHaveCount(0);
  await expect(page.getByRole("link", { name: "View Kadex on GitHub" })).toBeVisible();
  await expect(page.locator(".nav-github svg")).toBeVisible();
  await expect(page.locator(".site-footer")).toHaveText(
    "Made with ❤️ by @efcasado; Powered by Elixir & Popcorn VM.",
  );
  await expect(page.getByRole("img", { name: "love" })).toHaveText("❤️");
  await expect(page.getByRole("link", { name: "Elixir", exact: true })).toHaveAttribute(
    "href",
    "https://github.com/elixir-lang/elixir",
  );
  await expect(page.getByRole("link", { name: "Popcorn VM", exact: true })).toHaveAttribute(
    "href",
    "https://github.com/software-mansion/popcorn",
  );
  expect(response.headers()["cross-origin-opener-policy"]).toBe("same-origin");
  expect(response.headers()["cross-origin-embedder-policy"]).toBe("require-corp");
  expect(response.headers()["content-security-policy"]).toContain("unsafe-eval");
  expect(await page.evaluate(() => window.crossOriginIsolated)).toBe(true);
  await expect(page.locator("#vm-status")).toHaveAttribute("data-state", "ready", { timeout: 120_000 });
  await expect(page.locator("#node-count")).toHaveText("5");
  await expect(page.locator("#boot-message")).toBeHidden();
  await expect(page.locator(".node")).toHaveCount(5);
  await expect(page.locator("#feed .feed-item").first()).toBeVisible();
  await expect(page.locator("#ambient")).toHaveAttribute("aria-checked", "true");
  await page.locator("#ambient").click();
  await expect(page.locator("#ambient")).toHaveAttribute("aria-checked", "false");
  await page.locator("#ambient").click();

  await page.locator('.node[data-key="1"]').click();
  await expect(page.locator("#inspector-content")).toBeVisible();
  await expect(page.locator("#inspector-node-label")).toHaveText("A");
  await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  await expect(page.locator(".route").first()).toBeVisible();

  await page.locator("#add-node").click();
  await expect(page.locator("#node-count")).toHaveText("6");
  await expect(page.locator("#action-status")).toContainText("joined");
  await expect(page.locator("#inspector-node-label")).toHaveText("A");

  await page.locator("#lookup-target").selectOption("random");
  await page.locator("#lookup").click();
  await expect(page.locator("#lookup-result")).toBeVisible();
  await expect(page.locator("#action-status")).toContainText("Lookup complete");

  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(1_200);
    await page.screenshot({ path: "docs/playground.png" });
  }

  await page.locator("#remove-node").click();
  await expect(page.locator("#node-count")).toHaveText("5");
  await expect(page.locator("#inspector-empty")).toBeVisible();
  expect(errors).toEqual([]);
});
