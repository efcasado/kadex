import test from "node:test";
import assert from "node:assert/strict";
import { describeCopies, describeHoldings, describeResult, liveKeysByNode } from "../src/store.js";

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
    "“city” failed. No node accepted the write.",
  );
});

test("badges count each live key on its holders and exclude deletion markers", () => {
  const records = [
    { name: "city", holders: new Map([[1, "value"], [2, "tombstone"], [3, "tombstone"]]) },
    { name: "language", holders: new Map([[1, "value"], [2, "value"]]) },
  ];
  assert.deepEqual(liveKeysByNode(records.values()), new Map([[1, ["city", "language"]], [2, ["language"]]]));
});

test("a node's holdings fit in the line below the ring", () => {
  const record = (name, kind = "value") => ({ name, holders: new Map([[1, kind]]) });
  assert.equal(describeHoldings([], 1), "No keys");
  assert.equal(describeHoldings([record("city"), record("language")], 2), "No keys");
  assert.equal(describeHoldings([record("city"), record("language")], 1), "city · language");
  assert.equal(describeHoldings([record("a"), record("b"), record("c")], 1), "a · b +1");
  assert.equal(describeHoldings([record("a"), record("b"), record("c", "tombstone")], 1), "a +1 · 1 tombstone");
  assert.equal(describeHoldings([record("c", "tombstone")], 1), "1 tombstone");
});
