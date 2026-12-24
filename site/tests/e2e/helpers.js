import { expect } from "@playwright/test";

// Joins and operations take a few round trips each, so tests that don't depend
// on the default latency use a shorter one. The screenshots show the defaults.
const QUICK = process.env.CAPTURE === "1" ? {} : { latency: "50" };

// Settings are named after their controls, and apply without a reset. K and the
// replicas can't be set here, since the page fills in their options.
export async function boot(page, settings = QUICK) {
  await page.addInitScript((values) => {
    // The document is parsed, but the page's script has not read the settings yet.
    document.addEventListener("readystatechange", () => {
      for (const [name, value] of Object.entries(values)) {
        const select = document.getElementById(`cluster-${name}`);
        if (select) select.value = value;
      }
    }, { once: true });
  }, settings);
  await page.goto("./", { waitUntil: "commit" });
  await ready(page, 90_000);
  for (const [name, value] of Object.entries(settings)) {
    await expect(page.locator(`#cluster-${name}`)).toHaveValue(value);
  }
}

// The VM has started and no reset is running.
export function ready(page, timeout = 20_000) {
  return expect(page.locator("#reset")).toBeEnabled({ timeout });
}

// The network starts empty, so most tests add some nodes first.
export async function bootSettled(page, settings) {
  await boot(page, settings);
  await addNodes(page);
}

export async function addNodes(page, count = 5) {
  const live = page.locator(".node:not(.is-ghost)");
  const before = await live.count();
  for (let added = 0; added < count; added += 1) await page.locator("#add-node").click();
  await expect(live).toHaveCount(before + count);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
}

// Opens an operation of the selected node. Without one, selects a node first.
export async function choose(page, action) {
  if (await page.locator(".node.is-selected").count() === 0) {
    await page.locator(".node:not(.is-ghost, .is-joining)").first().click();
  }
  const button = page.locator(`#node-actions [data-action="${action}"]`);
  if (await button.getAttribute("aria-expanded") === "false") await button.click();
  await expect(page.locator("#store-form")).toBeVisible();
}

export async function run(page, action, { key, value } = {}) {
  await choose(page, action);
  if (key) await page.locator("#store-key").fill(key);
  if (value) await page.locator("#store-value").fill(value);
  const name = await page.locator("#store-key").inputValue();
  // An earlier toast can have the same text, so wait for a new one.
  const result = await page.evaluateHandle((name) => ({
    shown: new Promise((resolve) => {
      new MutationObserver((changes, observer) => {
        const added = changes.flatMap(({ addedNodes }) => [...addedNodes]);
        if (!added.some(({ textContent }) => textContent.includes(name))) return;
        observer.disconnect();
        resolve();
      }).observe(document.getElementById("toasts"), { childList: true });
    }),
  }), name.trim());
  await page.locator("#run").click();
  await result.evaluate(({ shown }) => shown);
}

// Opens a key from a node that holds it.
export async function openKey(page, name) {
  const holder = page.locator(".node:not(.is-ghost)", { hasText: name }).first();
  if (await holder.getAttribute("aria-pressed") === "false") await holder.click();
  await page.getByRole("button", { name: `Show key ${name}`, exact: true }).click();
  await expect(page.locator("#focus-title")).toHaveText(name);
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

// Nodes are in place and transitions are over. Messages that arrive meanwhile don't count.
export async function capture(page, name) {
  await settled(page);
  await page.evaluate(() => Promise.allSettled(document.getAnimations().map(({ finished }) => finished)));
  await page.screenshot({ path: `docs/${name}.png`, fullPage: true });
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

// Stopped nodes fade after 25 seconds. Call page.clock.install() before booting.
export function skipFade(page) {
  return page.clock.fastForward(26_000);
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
