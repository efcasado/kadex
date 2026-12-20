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
  await expect(page.locator("#log .log-row.kind-lookup").first()).toBeVisible();
  await expect(page.locator("#log .log-system").first()).toContainText("Node A started");

  await page.locator('.node[data-key="1"]').click();
  await expect(page.locator("#inspector-content")).toBeVisible();
  await expect(page.locator("#inspector-node-label")).toHaveText("A");
  await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  await expect(page.locator(".route").first()).toBeVisible();

  await page.locator("#add-node").click();
  await expect(page.locator("#node-count")).toHaveText("6");
  await expect(page.locator("#routing-table .contact-chip").getByText("F", { exact: true })).toBeVisible();
  await expect(page.locator("#log").getByText("Node F joined through Node A")).toBeVisible({ timeout: 20_000 });
  await expect(page.locator("#inspector-node-label")).toHaveText("A");

  await page.locator("#lookup-target").selectOption("random");
  await page.locator("#lookup").click();
  await expect(page.locator("#lookup-result")).toBeVisible();
  await expect(page.locator("#action-status")).toContainText("Lookup complete", { timeout: 20_000 });
  await expect(page.getByText(/Node A looked up .* · \d+ quer(y|ies) · \d+ ms/).last()).toBeVisible();

  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(1_200);
    await page.screenshot({ path: "docs/playground.png" });
  }

  await page.locator("#remove-node").click();
  await expect(page.locator("#node-count")).toHaveText("5");
  await expect(page.locator("#inspector-empty")).toBeVisible();

  // Leave fewer than k live peers so a lookup must try a stopped contact.
  await page.locator('.node[data-key="6"]').click();
  await page.locator("#remove-node").click();
  await expect(page.locator("#node-count")).toHaveText("4");
  await page.locator('.node[data-key="2"]').click();
  await page.locator("#lookup").click();
  const timeout = page.locator("#log .is-lost").filter({ hasText: "B →" }).first();
  await expect(timeout).toContainText("timed out", { timeout: 15_000 });
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  const failed = page.locator("#routing-table .contact-chip.is-offline[title*='failed'], #routing-table .is-stale");
  await expect(failed.first()).toBeVisible();
  expect(errors).toEqual([]);
});
