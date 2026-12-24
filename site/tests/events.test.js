import test from "node:test";
import assert from "node:assert/strict";
import { messageContext, messageDetail } from "../src/events.js";

const CITY = "11a62c23412b77477a71481aa2dc7323bcc61d07";
const nameOf = (id) => (id === CITY ? "city" : undefined);

test("store operations and repairs name their key", () => {
  assert.equal(messageContext({ context: "put", target_id: CITY }, nameOf), "put city");
  assert.equal(messageContext({ context: "repair", target_id: CITY }, nameOf), "repair city");
  assert.equal(messageContext({ context: "repair", target_id: "0".repeat(40) }, nameOf), "repair");
});

test("maintenance has no key, and an unknown request has no context", () => {
  assert.equal(messageContext({ context: "refresh", target_id: CITY }, nameOf), "refresh");
  assert.equal(messageContext({ context: "probe" }, nameOf), "probe");
  assert.equal(messageContext({ context: null, target_id: CITY }, nameOf), "");
  assert.equal(messageContext(undefined, nameOf), "");
});

test("details show the target of a request and the size of a reply", () => {
  assert.equal(messageDetail({ kind: "FIND_NODE", target_id: CITY }), "target 11a62c");
  assert.equal(messageDetail({ kind: "NODES", contact_count: 1 }), "1 contact");
  assert.equal(messageDetail({ kind: "NODES", contact_count: 3 }), "3 contacts");
  assert.equal(messageDetail({ kind: "PONG" }), "");
});
