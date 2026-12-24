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

// Nodes move once per frame, so compare frames. On a slow machine, a timer can
// fire twice before the first one is drawn.
export function settled(page) {
  return page.evaluate(async () => {
    const frame = () => new Promise(requestAnimationFrame);
    const positions = () => [...document.querySelectorAll(".node-hit")].map((hit) => {
      const { x, y } = hit.getBoundingClientRect();
      return `${x},${y}`;
    }).join();
    let still = 0;
    let before = "";
    while (still < 5) {
      await frame();
      const now = positions();
      still = now === before ? still + 1 : 0;
      before = now;
    }
  });
}

// Any point where the ring is not covered by a node.
export async function pointOnBand(page, index) {
  await settled(page);
  return page.locator(`.band[data-index="${index}"] .band-hit`).evaluate((circle) => {
    const length = circle.getTotalLength();
    for (let step = 0; step < 72; step += 1) {
      const { x, y } = circle.getPointAtLength(length * step / 72).matrixTransform(circle.getScreenCTM());
      if (document.elementFromPoint(x, y)?.closest(".band") === circle.parentNode) return { x, y };
    }
    return null;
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
