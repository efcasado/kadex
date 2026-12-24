import test from "node:test";
import assert from "node:assert/strict";
import { createRequestTracker, isReply, messageClass, isShown } from "../src/messages.js";

test("replies are told apart from requests", () => {
  assert.ok(isReply("NODES"));
  assert.ok(!isReply("PING"));
  // DELETE asks for a deletion marker, DELETED reports one.
  assert.ok(!isReply("DELETE"));
  assert.ok(isReply("DELETED"));
});

test("a reply takes the color and context of the request it answers", () => {
  const withRequest = createRequestTracker();
  withRequest({ kind: "FIND_NODE", request_id: "a", context: "put" });
  withRequest({ kind: "FIND_VALUE", request_id: "b", context: "get" });

  const toFindNode = withRequest({ kind: "NODES", request_id: "a" });
  const toFindValue = withRequest({ kind: "NODES", request_id: "b" });
  assert.equal(toFindNode.request.context, "put");
  assert.equal(messageClass(toFindNode), "kind-find_node is-reply");
  assert.equal(messageClass(toFindValue), "kind-find_value is-reply");
});

test("a request has its own color, and an unmatched reply a neutral one", () => {
  const withRequest = createRequestTracker();
  assert.equal(messageClass(withRequest({ kind: "STORE", request_id: "a" })), "kind-store");
  assert.equal(messageClass(withRequest({ kind: "ACCEPTED", request_id: "b" })), "kind-other is-reply");
});

test("a node's changes show without a filter or with that node in the center", () => {
  const joined = { change: "joined", node: { key: 1 }, bootstrap: 2 };
  assert.ok(isShown(joined, {}));
  assert.ok(isShown(joined, { node: 1 }));
  assert.ok(isShown(joined, { node: 1, kind: "ping" }));
  assert.ok(!isShown(joined, { node: 2 }));
  assert.ok(!isShown(joined, { key: "aa" }));
  assert.ok(!isShown(joined, { kind: "ping" }));
});

test("a filter keeps the messages about one node or key, of one kind", () => {
  const request = { kind: "FIND_NODE", from: 1, to: 2, target_id: "aa" };
  const message = { ...request, request };
  const reply = { kind: "NODES", from: 2, to: 1, request };
  for (const shown of [message, reply]) {
    assert.ok(isShown(shown, {}));
    assert.ok(isShown(shown, { node: 1 }));
    assert.ok(!isShown(shown, { node: 3 }));
    assert.ok(isShown(shown, { key: "aa", kind: "find_node" }));
    assert.ok(!isShown(shown, { key: "bb" }));
    assert.ok(!isShown(shown, { node: 1, kind: "ping" }));
  }
  // Without its request, nothing ties a reply to a key or a kind.
  const unmatched = { kind: "NODES", from: 2, to: 1 };
  assert.ok(isShown(unmatched, { node: 1 }));
  assert.ok(!isShown(unmatched, { key: "aa" }));
});
