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
  await expect(page.locator("#log .log-row")).toHaveCount(6);

  await page.locator('.node[data-key="1"]').click();
  await expect(page.locator("#inspector-content")).toBeVisible();
  await expect(page.locator("#keys-panel")).toBeHidden();
  await expect(page.locator("#inspector-node-label")).toHaveText("A");
  await expect(page.locator("#routing-table .bucket-row").first()).toBeVisible();
  await expect(page.locator(".band.is-filled").first()).toBeVisible();
  await expect(page.locator(".route").first()).toBeVisible();

  await page.locator("#add-node").click();
  await expect(page.locator("#node-count")).toHaveText("6");
  await expect(page.locator("#routing-table .contact-chip").getByText("F", { exact: true })).toBeVisible();
  await expect(page.locator("#action-status")).toContainText("Node F joined", { timeout: 20_000 });
  await expect(page.locator("#inspector-node-label")).toHaveText("A");

  async function run(action, value) {
    await page.locator("#choose-action").click();
    await page.locator(`[data-action="${action}"]`).click();
    if (value) await page.locator("#store-value").fill(value);
    await page.locator("#run").click();
    await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
  }

  const status = page.locator("#action-status");
  await run("put");
  await expect(status).toContainText("stored");
  await expect(page.locator(".node.has-copy")).toHaveCount(4);
  await expect(page.locator(".replica-link.value")).toHaveCount(4);
  await expect(page.locator("#keys .holders .value")).toHaveCount(4);
  const radius = await page.locator(".key-marker").evaluate((marker) => {
    const { e, f } = marker.transform.baseVal.getItem(0).matrix;
    return Math.hypot(e - 320, f - 320);
  });
  expect(radius).toBeCloseTo(214);
  await expect(page.locator("#keys-panel")).toBeVisible();
  await expect(page.locator("#inspector")).toBeHidden();
  const firstNode = page.locator('.node[data-key="1"]');
  await firstNode.click();
  await expect(page.locator("#keys-panel")).toBeHidden();
  await firstNode.click();
  await expect(page.locator("#keys-panel")).toBeVisible();
  await firstNode.click();
  await page.keyboard.press("Escape");
  await expect(page.locator("#keys-panel")).toBeVisible();

  await page.locator("#store-key").fill("language");
  await run("put", "Elixir");
  await expect(page.locator(".key-marker")).toHaveCount(2);
  if (process.env.CAPTURE === "1") {
    await page.waitForTimeout(600);
    await page.screenshot({ path: "docs/playground.png", fullPage: true });
  }

  await page.setViewportSize({ width: 390, height: 844 });
  if (process.env.CAPTURE === "1") {
    await page.screenshot({ path: "docs/playground-mobile.png", fullPage: true });
  }
  await expect(page.getByRole("button", { name: "Show all" })).toHaveCount(0);
  await page.getByRole("button", { name: "Show key city" }).click();
  await expect(page.locator("#run")).toHaveText("Get");
  await expect(page.locator("#store-key")).toHaveValue("city");
  await page.locator("#choose-action").click();
  await page.keyboard.press("Escape");
  await expect(page.locator("#operations")).toBeHidden();
  for (const width of [320, 390, 768, 1024, 1152, 1280, 1440]) {
    await page.setViewportSize({ width, height: width < 720 ? 844 : 1000 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
    const ring = await page.locator(".stage").boundingBox();
    const events = await page.locator(".log-panel").boundingBox();
    expect(events.y).toBeGreaterThanOrEqual(ring.y + ring.height);
    expect(Math.abs(events.x + events.width / 2 - ring.x - ring.width / 2)).toBeLessThan(1);
    const heights = await page.locator(".stage-bar .button").evaluateAll((buttons) =>
      buttons.map((button) => button.offsetHeight),
    );
    expect(new Set(heights).size).toBe(1);
  }
  await run("get");
  await expect(status).toContainText("city = Madrid");
  await expect(page.locator("#value-field")).toBeHidden();
  await run("put", "London");
  await expect(status).toContainText("Another value already exists");
  await run("delete");
  await expect(status).toContainText("marked");
  await expect(page.locator(".node.has-tombstone")).toHaveCount(4);
  await run("get");
  await expect(status).toContainText("not found");
  await page.locator('.node[data-key="1"]').click();
  await page.locator("#remove-node").click();
  await expect(page.locator("#node-count")).toHaveText("5");
  await expect(page.locator("#keys-panel")).toBeVisible();

  // Leave fewer than k live peers so a lookup must try a stopped contact.
  await page.locator('.node[data-key="6"]').click();
  await page.locator("#remove-node").click();
  await expect(page.locator("#node-count")).toHaveText("4");
  await page.locator("#store-key").fill("unknown");
  await run("get");
  await expect(status).toContainText("not found");
  const timeout = page.locator("#log .is-lost").first();
  await expect(timeout).toHaveAttribute("title", /timed out after \d+ ms/);
  await expect(page.locator("#log .log-row")).toHaveCount(6);
  await page.locator("#reset").click();
  await expect(page.locator("#keys-empty")).toBeVisible();
  await expect(page.locator(".key-marker")).toHaveCount(0);
  expect(errors).toEqual([]);
});
