import test from "node:test";
import assert from "node:assert/strict";
import { branchBucket, prefixFraction, prefixTree, toBits } from "../src/tree.js";

const id = (prefix) => prefix.padEnd(40, "0");

test("reads identifiers as 160 bits, keeping leading zeros", () => {
  assert.equal(toBits(id("0")), "0".repeat(160));
  assert.equal(toBits(id("3")).slice(0, 4), "0011");
});

test("ends each branch at the shortest prefix that is unique", () => {
  // 0x0 is 0000, 0x4 is 0100 and 0x8 is 1000.
  const edges = prefixTree([id("0"), id("4"), id("8")]);
  assert.deepEqual(edges, [
    { prefix: "0", leaf: null },
    { prefix: "00", leaf: id("0") },
    { prefix: "01", leaf: id("4") },
    { prefix: "1", leaf: id("8") },
  ]);
});

test("keeps a level for every shared bit, even without a sibling", () => {
  // 0xc is 1100 and 0xe is 1110, so nothing starts with 10.
  const prefixes = prefixTree([id("c"), id("e")]).map(({ prefix }) => prefix);
  assert.deepEqual(prefixes, ["1", "11", "110", "111"]);
});

test("ignores repeated identifiers", () => {
  assert.deepEqual(prefixTree([id("8"), id("8")]), [{ prefix: "1", leaf: id("8") }]);
  assert.deepEqual(prefixTree([]), []);
});

test("centers a branch on the arc its identifiers share", () => {
  assert.equal(prefixFraction(""), 0.5);
  assert.equal(prefixFraction("0"), 0.25);
  assert.equal(prefixFraction("1"), 0.75);
  assert.equal(prefixFraction("01"), 0.375);
});

test("ring neighbors either side of 0x80 are in each other's farthest bucket", () => {
  const below = toBits(id("7f"));
  const above = toBits(id("80"));
  assert.equal(branchBucket(above, below), 0);
  assert.equal(branchBucket("01", below), null);
  assert.equal(branchBucket("00", below), 1);
});
