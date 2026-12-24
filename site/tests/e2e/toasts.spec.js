import { test, expect } from "@playwright/test";
import { addNodes, boot, bootSettled, choose, nodeId, run } from "./helpers.js";

// Keeps every toast, however slow the machine is.
function holdToasts(page) {
  return page.evaluate(() => {
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(".toast { animation: none !important; }");
    document.adoptedStyleSheets = [sheet];
  });
}

test("each change to the network gets one toast, and the table only lists messages", async ({ page }) => {
  await boot(page);
  await holdToasts(page);
  const toasts = page.locator(".toast");
  const add = page.locator("#add-node");
  await add.click();
  const first = (await nodeId(page, 1)).slice(0, 4);
  await expect(toasts).toHaveText([`Node ${first} started`]);
  await add.click();
  const second = (await nodeId(page, 2)).slice(0, 4);
  await expect(toasts).toHaveText([`Node ${first} started`, `Node ${second} joined through ${first}`]);
  await expect(page.locator("#announcement")).toHaveText(`Node ${second} joined through ${first}`);
  await page.locator('.node[data-key="2"]').click();
  await page.locator("#stop-node").click();
  await expect(toasts.last()).toHaveText(`Node ${second} stopped`);
  await expect(page.locator("#log tr:not(.log-row)")).toHaveCount(0);
});

test("results leave on their own or with a click, unless someone reads them", async ({ page }) => {
  await bootSettled(page);
  const toasts = page.locator(".toast");
  const countdown = () => toasts.last().evaluate((toast) =>
    toast.getAnimations().find(({ animationName }) => animationName === "toast-out").playState);
  await run(page, "put", { value: "New   York" });
  await expect.poll(countdown).toBe("running");
  await toasts.last().hover();
  await expect.poll(countdown).toBe("paused");
  await expect(toasts.last()).toHaveText("“city” stored on 3 nodes.");
  // A toast that arrives in the meantime shows too.
  await page.locator("#add-node").dispatchEvent("click");
  await expect(toasts.last()).toHaveText(/joined through/);
  await expect(toasts.last()).toHaveCSS("opacity", "1");
  await page.mouse.move(5, 5);
  await expect(toasts).toHaveCount(0, { timeout: 8000 });

  await run(page, "get");
  await expect(toasts).toHaveText("city = New   York", { useInnerText: true });
  await toasts.last().click();
  await expect(toasts).toHaveCount(0);

  // Selecting the text holds it without a pointer over it.
  await run(page, "get");
  await page.locator(".toast-text").selectText();
  await page.mouse.move(5, 5);
  await expect.poll(countdown).toBe("paused");
  await page.evaluate(() => window.getSelection().removeAllRanges());
  await expect.poll(countdown).toBe("running");
});

test("three toasts show at most, and a result doesn't push out a failure", async ({ page }) => {
  await boot(page);
  await holdToasts(page);
  await addNodes(page);
  const toasts = page.locator(".toast");
  const failures = page.locator(".toast.is-error");
  await expect(toasts).toHaveCount(3);
  await run(page, "put");
  for (const value of ["London", "Paris", "Rome"]) await run(page, "put", { value });
  await expect(failures).toHaveCount(3);
  await expect(toasts).toHaveCount(3);
  // The newest result still shows.
  await run(page, "get");
  await expect(failures).toHaveCount(3);
  await expect(toasts.last()).toHaveText("city = Madrid");
  await run(page, "get", { key: "missing" });
  await expect(toasts).toHaveCount(4);
  await expect(toasts.last()).toHaveText("“missing” was not found.");
  await run(page, "put", { key: "city", value: "Oslo" });
  await expect(failures).toHaveCount(3);
  await expect(toasts).toHaveCount(3);

  // The mouse leaves the focus in the form.
  await choose(page, "put");
  await page.locator("#store-value").focus();
  await failures.first().getByRole("button").click();
  await expect(failures).toHaveCount(2);
  await expect(page.locator("#store-value")).toBeFocused();
});

test("failures stay until closed, and results don't push them out", async ({ page }) => {
  await bootSettled(page);
  const failure = page.locator(".toast.is-error");
  await run(page, "put");
  await run(page, "put", { value: "London" });
  await expect(failure).toHaveText("“city” already has another value. Try a new key.");
  await addNodes(page, 4);
  await expect(page.locator(".toast:not(.is-error)")).toHaveCount(0, { timeout: 10_000 });
  // Its text can be selected, so a click on it does nothing.
  await failure.locator(".toast-text").click();
  await expect(failure).toHaveCount(1);

  // An open form stays open, and the keyboard returns to it.
  await choose(page, "put");
  await page.locator("#store-value").focus();
  const close = failure.getByRole("button", { name: /^Close: “city” already/ });
  await close.focus();
  await page.keyboard.press("Enter");
  await expect(failure).toHaveCount(0);
  await expect(page.locator("#store-form")).toBeVisible();
  await expect(page.locator("#store-value")).toBeFocused();
});

test("reduced motion doesn't cut toasts short", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await boot(page);
  await page.locator("#add-node").click();
  const time = await page.locator(".toast").evaluate((toast) =>
    toast.getAnimations().find(({ animationName }) => animationName === "toast-out").effect.getComputedTiming().endTime);
  expect(time).toBeGreaterThan(5000);
});

test("three toasts stay clear of the controls on a phone", async ({ page }) => {
  // The height that a browser's own bars leave on a common phone.
  await page.setViewportSize({ width: 390, height: 664 });
  await boot(page);
  await holdToasts(page);
  await addNodes(page);
  await page.locator('.node[data-key="1"]').click();
  const toasts = page.locator(".toast");
  await expect(toasts).toHaveCount(3);
  const oldest = await toasts.first().boundingBox();
  const controls = await page.locator("#node-actions").boundingBox();
  expect(oldest.y).toBeGreaterThan(controls.y + controls.height);
  expect(oldest.x).toBe(16);
  expect(oldest.width).toBe(358);

  // An open form takes the place of the older ones.
  await choose(page, "put");
  await expect(toasts.first()).toBeHidden();
  await expect(toasts.last()).toBeVisible();
  const newest = await toasts.last().boundingBox();
  const form = await page.locator("#store-form").boundingBox();
  expect(newest.y).toBeGreaterThan(form.y + form.height);
  await page.keyboard.press("Escape");
  await expect(toasts.first()).toBeVisible();
  if (process.env.CAPTURE === "1") {
    await page.setViewportSize({ width: 390, height: 844 });
    await run(page, "put");
    await page.screenshot({ path: "docs/playground-toast-mobile.png" });
  }
});

test("on a phone, failures leave the controls free and keep the keyboard focus", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 664 });
  await boot(page);
  await holdToasts(page);
  await addNodes(page);
  await run(page, "put");
  for (const value of ["London", "Paris", "Rome"]) await run(page, "put", { value });
  await run(page, "get");
  const toasts = page.locator(".toast");
  const visible = page.locator(".toast:visible");
  const controls = await page.locator("#node-actions").boundingBox();
  const isClear = async () => {
    const boxes = await visible.evaluateAll((all) => all.map((toast) => toast.getBoundingClientRect().top));
    expect(Math.min(...boxes)).toBeGreaterThan(controls.y + controls.height);
  };
  // The oldest failure waits for its turn.
  await expect(toasts).toHaveCount(4);
  await expect(visible).toHaveCount(3);
  await isClear();
  await toasts.last().getByRole("button").click();
  await expect(page.locator(".toast.is-error:visible")).toHaveCount(3);
  await isClear();

  // The form hides the older ones, but never the one with the focus.
  await choose(page, "put");
  await expect(visible).toHaveCount(1);
  await toasts.last().getByRole("button").focus();
  await page.keyboard.press("Enter");
  await expect(toasts).toHaveCount(2);
  await expect(toasts.last().getByRole("button")).toBeFocused();
  await page.locator("#add-node").dispatchEvent("click");
  await expect(toasts).toHaveCount(3);
  await expect(toasts.nth(1).getByRole("button")).toBeFocused();
  await expect(visible).toHaveCount(2);

  await page.setViewportSize({ width: 375, height: 553 });
  await page.locator("#store-key").focus();
  await page.keyboard.press("Escape");
  await expect(visible).toHaveCount(1);
});

test("a result and a failure look different", async ({ page }) => {
  await bootSettled(page);
  await run(page, "put");
  await run(page, "put", { value: "London" });
  await run(page, "get");
  await expect(page.locator(".toast.is-error")).toHaveText("“city” already has another value. Try a new key.");
  const toast = await page.locator(".toast").last().boundingBox();
  const table = await page.locator(".log-panel").boundingBox();
  expect(toast.x + toast.width).toBeCloseTo(table.x + table.width, 0);
  if (process.env.CAPTURE === "1") {
    await page.mouse.move(5, 5);
    await expect(page.locator(".toast").last()).toHaveCSS("opacity", "1");
    await page.screenshot({ path: "docs/playground-toasts.png" });
  }
});
