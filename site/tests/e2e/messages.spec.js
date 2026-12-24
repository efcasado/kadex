import { test, expect } from "@playwright/test";
import { boot, bootSettled, nodeId, openKey, ready, run, settled } from "./helpers.js";

test("a reply shares its request's color and context", async ({ page }) => {
  await bootSettled(page);
  await run(page, "get", { key: "missing" });
  await expect(page.locator("#log .log-note").first()).toContainText("“missing” was not found.");

  const rows = page.locator('#log [data-context="get"]');
  const request = rows.filter({ hasText: "find_value" }).first();
  await expect(request).toHaveClass(/kind-find_value/);
  await expect(request.locator(".log-context")).toHaveText("get missing");

  const id = await request.getAttribute("data-request");
  const reply = page.locator(`#log .is-reply[data-request="${id}"]`);
  await expect(reply.locator(".log-kind")).toHaveText("nodes");
  await expect(reply).toHaveClass(/kind-find_value/);
  await expect(reply.locator(".log-context")).toHaveText("get missing");
  await expect(reply.locator(".log-source")).toHaveText(await request.locator(".log-target").textContent());

  await request.locator(".log-highlight").focus();
  await page.keyboard.press("Enter");
  await expect(reply).toHaveClass(/is-paired/);
});

test("a sending node flashes in its message's color and keeps its label readable", async ({ page }) => {
  await boot(page);
  // Without maintenance, the put is the last thing its node sends.
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  await run(page, "put");
  const source = await page.locator("#log .log-row", { hasText: "store" }).first().locator(".log-source").textContent();
  const sender = page.locator(".node", { has: page.locator(".is-sending .kind-store:not(.is-reply)") });
  await expect(sender.locator(".node-label")).toHaveText(source.slice(0, 2));

  const flashes = await page.locator(".node:not(.is-selected)").first().evaluate((node) => {
    const canvas = document.createElement("canvas").getContext("2d");
    const luminance = (color) => {
      canvas.fillStyle = color;
      canvas.fillRect(0, 0, 1, 1);
      const [r, g, b] = [...canvas.getImageData(0, 0, 1, 1).data].map((value) => {
        const channel = value / 255;
        return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
      });
      return 0.2126 * r + 0.7152 * g + 0.0722 * b;
    };
    const label = luminance(getComputedStyle(node.querySelector(".node-label")).fill);
    const core = node.querySelector(".node-core");
    const body = node.querySelector(".node-body");
    // Joining already made this node flash, so start over.
    body.classList.remove("is-sending");
    body.getBoundingClientRect();
    body.classList.add("is-sending");
    const flash = core.getAnimations().find((animation) => animation.animationName === "send");
    flash.pause();
    flash.currentTime = 0;
    const results = ["ping", "find_node", "find_value", "store", "delete", "other"].map((kind) => {
      core.setAttribute("class", `node-core kind-${kind}`);
      const { fill } = getComputedStyle(core);
      return { kind, fill, contrast: (label + 0.05) / (luminance(fill) + 0.05) };
    });
    flash.cancel();
    return results;
  });
  expect(new Set(flashes.map(({ fill }) => fill)).size).toBe(flashes.length);
  for (const { kind, contrast } of flashes) expect(contrast, kind).toBeGreaterThan(4.5);
});

test("the table and the ring only show messages about the node or key in the center", async ({ page }) => {
  await bootSettled(page);
  const visible = page.locator("#log .log-row:visible");
  const cells = (name) => visible.locator(`.log-${name}`).allTextContents();
  const scope = page.locator("#message-scope");
  const notes = page.locator("#log .log-note:visible");
  const changes = notes.filter({ hasText: /^[\d:.]+Node / });
  const result = notes.filter({ hasText: "“city” stored" });
  const allChanges = await changes.count();
  expect(allChanges).toBeGreaterThan(1);

  await run(page, "put");
  await openKey(page, "city");
  await expect(scope).toHaveText("city");
  await expect(visible.first()).toBeVisible();
  for (const context of await cells("context")) expect(context).toMatch(/ city$/);
  await expect(changes).toHaveCount(0);
  await expect(result).toHaveCount(1);

  const label = (await nodeId(page, 1)).slice(0, 4);
  await page.locator('.node[data-key="1"]').click();
  await expect(scope).toHaveText(label);
  // Count both at once, since messages keep arriving.
  const others = () => visible.evaluateAll((rows, own) => rows.filter((row) =>
    ![".log-source", ".log-target"].some((cell) => row.querySelector(cell).textContent === own)).length, label);
  await expect(visible.first()).toBeVisible();
  expect(await others()).toBe(0);
  // Of the notes, only its own changes and the results stay.
  for (const change of await changes.allTextContents()) expect(change).toContain(`Node ${label}`);
  expect(await changes.count()).toBeLessThan(allChanges);
  await expect(result).toHaveCount(1);
  // Until the node reaches the center, its messages start or end elsewhere.
  await settled(page);
  // Record the ends of every message drawn for the next few seconds.
  await page.evaluate(() => {
    window.strays = 0;
    window.drawn = 0;
    new MutationObserver((changes) => {
      for (const packet of changes.flatMap(({ addedNodes }) => [...addedNodes])) {
        const [x1, y1, , , x2, y2] = packet.querySelector(".packet-wire").getAttribute("d").match(/-?[\d.]+/g).map(Number);
        const near = Math.min(Math.hypot(x1 - 320, y1 - 320), Math.hypot(x2 - 320, y2 - 320));
        window.drawn += 1;
        if (near > 25) window.strays += 1;
      }
    }).observe(document.querySelector(".message-layer"), { childList: true });
  });
  // A repair sends messages between all of the nodes.
  await expect.poll(() => page.evaluate(() => window.drawn), { timeout: 40_000 }).toBeGreaterThan(3);
  expect(await page.evaluate(() => window.strays)).toBe(0);
  expect(await others()).toBe(0);

  await page.keyboard.press("Escape");
  await expect(scope).toBeEmpty();
  await expect(changes).toHaveCount(allChanges);
  // The other messages were only hidden.
  expect(await others()).toBeGreaterThan(0);
});

test("the legend filters by kind, together with the center", async ({ page }) => {
  await bootSettled(page);
  const visible = page.locator("#log .log-row:visible");
  const notes = page.locator("#log .log-note:visible");
  await run(page, "put");
  const label = (await nodeId(page, 1)).slice(0, 4);
  const noted = await notes.count();
  const store = page.getByRole("button", { name: "store", exact: true });

  await store.click();
  await expect(store).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator("#message-scope")).toHaveText(`${label} · store`);
  // Replies count as the request they answer, and the result stays.
  await expect(visible.filter({ hasText: "accepted" }).first()).toBeVisible();
  await expect(page.locator("#log .log-row:visible:not(.kind-store)")).toHaveCount(0);
  await expect(notes).toHaveCount(noted);

  await page.getByRole("button", { name: "find_node", exact: true }).click();
  await expect(store).toHaveAttribute("aria-pressed", "false");
  await expect(visible.first()).toHaveClass(/kind-find_node/);
  await expect(page.locator("#log .log-row:visible:not(.kind-find_node)")).toHaveCount(0);

  await page.keyboard.press("Enter");
  await expect(page.locator("#message-scope")).toHaveText(label);
  await expect(visible.filter({ hasText: "accepted" }).first()).toBeVisible();
});

test("new messages do not move the rows someone is reading", async ({ page }) => {
  await boot(page);
  await page.locator("#toggle-settings").click();
  await page.locator("#cluster-latency").selectOption("50");
  await page.locator("#cluster-refresh").selectOption("off");
  await page.locator("#cluster-repair").selectOption("off");
  await page.locator("#reset").click();
  await ready(page);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });

  const scroller = page.locator("#log-scroller");
  const row = page.locator("#log tr").nth(12);
  const handle = await row.elementHandle();
  await scroller.evaluate((el) => { el.scrollTop = 200; });
  const top = () => handle.evaluate((el) => Math.round(el.getBoundingClientRect().top));
  const before = await top();
  const count = await page.locator("#log tr").count();
  await page.locator("#add-node").click();
  await expect(page.locator(".node")).toHaveCount(6);
  await expect(page.locator(".node.is-joining")).toHaveCount(0, { timeout: 30_000 });
  expect(await page.locator("#log tr").count()).toBeGreaterThan(count);
  expect(Math.abs((await top()) - before)).toBeLessThanOrEqual(1);
});
