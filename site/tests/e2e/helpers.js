import { expect } from "@playwright/test";

export async function boot(page) {
  await page.goto("./", { waitUntil: "commit" });
  await expect(page.locator("#run")).toBeEnabled({ timeout: 90_000 });
}

export async function bootSettled(page) {
  await boot(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
}

export async function choose(page, action) {
  await page.locator("#choose-action").click();
  await page.locator(`[data-action="${action}"]`).click();
}

export async function run(page, action, value) {
  await choose(page, action);
  if (value) await page.locator("#store-value").fill(value);
  await page.locator("#run").click();
  await expect(page.locator("#run")).toBeEnabled({ timeout: 20_000 });
}

export async function nodeId(page, key) {
  const title = await page.locator(`.node[data-key="${key}"] title`).textContent();
  return title.match(/[0-9a-f]{40}/)[0];
}

// The middle of a curved band is not the middle of its bounding box.
export function pointOnBand(page, index) {
  return page.locator(`.band[data-index="${index}"] .band-hit`).evaluate((path) => {
    const { x, y } = path.getPointAtLength(path.getTotalLength() / 2).matrixTransform(path.getScreenCTM());
    return { x, y };
  });
}

export function collectErrors(page) {
  const errors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  page.on("console", (message) => {
    if (message.type() === "error") errors.push(message.text());
  });
  return errors;
}

export function mockClipboard(page) {
  return page.addInitScript(() => {
    Object.defineProperty(navigator, "clipboard", {
      value: {
        async writeText(text) {
          if (window.copiedId) throw new DOMException("Permission denied", "NotAllowedError");
          window.copiedId = text;
        },
      },
    });
  });
}
