import test from "node:test";
import assert from "node:assert/strict";
import { describeCopies, describeResult } from "../src/store.js";

test("the ring distinguishes live copies from tombstones after a partial delete", () => {
  const holders = new Map();
  assert.equal(describeCopies({ holders }), "No copies");
  holders.set(1, "value");
  holders.set(2, "value");
  assert.equal(describeCopies({ holders }), "2 copies");
  holders.set(2, "tombstone");
  assert.equal(describeCopies({ holders }), "1 copy · 1 tombstone");
  holders.delete(1);
  assert.equal(describeCopies({ holders }), "1 tombstone");
});

test("a conflicting write can still have successful copies", () => {
  const result = describeResult("put", "city", { conflict: "exists", count: 1 });
  assert.match(result, /1 node accepted/);
  assert.match(result, /Another value/);
  assert.match(describeResult("put", "city", { conflict: "deleted", count: 0 }), /deletion marker/);
});
