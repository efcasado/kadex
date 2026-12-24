import test from "node:test";
import assert from "node:assert/strict";
import { describeCopies, describeResult, heldKeys, liveKeysByNode } from "../src/store.js";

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
  assert.match(result, /“city” already has another value/);
  assert.match(describeResult("put", "city", { conflict: "deleted", count: 0 }), /deletion marker blocks “city”/);
  assert.equal(
    describeResult("put", "city", { error: "No node accepted the write." }),
    "Couldn’t put “city”. No node accepted the write.",
  );
});

test("badges count each live key on its holders and exclude deletion markers", () => {
  const records = [
    { name: "city", holders: new Map([[1, "value"], [2, "tombstone"], [3, "tombstone"]]) },
    { name: "language", holders: new Map([[1, "value"], [2, "value"]]) },
  ];
  assert.deepEqual(liveKeysByNode(records.values()), new Map([[1, ["city", "language"]], [2, ["language"]]]));
});

test("a node lists its keys and deletion markers, starting with the newest", () => {
  const records = [
    { id: "a1", name: "city", holders: new Map([[1, "value"]]) },
    { id: "b2", name: "language", holders: new Map([[1, "tombstone"], [2, "value"]]) },
  ];
  assert.deepEqual(heldKeys(records.values(), 1), [
    { id: "b2", name: "language", deleted: true },
    { id: "a1", name: "city", deleted: false },
  ]);
  assert.deepEqual(heldKeys(records.values(), 3), []);
});
