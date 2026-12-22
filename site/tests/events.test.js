import test from "node:test";
import assert from "node:assert/strict";
import { operationDetail } from "../src/events.js";

test("store summaries distinguish copies from nodes accepting deletion markers", () => {
  assert.equal(operationDetail("put", "city", { count: 1 }), "city · 1 copy");
  assert.equal(operationDetail("put", "city", { count: 4 }), "city · 4 copies");
  assert.equal(operationDetail("delete", "city", { count: 1 }), "city · 1 node");
  assert.equal(operationDetail("delete", "city", { count: 4 }), "city · 4 nodes");
});

test("get summaries preserve values verbatim and distinguish misses", () => {
  const value = " Madrid · <b>city</b> ";
  assert.equal(operationDetail("get", "city", { value }), "city = " + value);
  assert.equal(operationDetail("get", "city", { missing: true }), "city · not found");
});

test("failed and partially accepted writes retain the key and failure reason", () => {
  const partial = operationDetail("put", "city", { count: 1, conflict: "exists" });
  assert.match(partial, /^city · 1 node accepted.*Another value/);
  assert.equal(operationDetail("put", "city", { error: "No node accepted the write." }), "city · No node accepted the write.");
});
