import test from "node:test";
import assert from "node:assert/strict";
import { createRequestTracker, isReply, messageClass } from "../src/messages.js";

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
