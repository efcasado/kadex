import test from "node:test";
import assert from "node:assert/strict";
import {
  ID_SPACE,
  bucketIndex,
  centeredLayout,
  curvePath,
  idFraction,
  nodePrefixes,
  normalizeId,
  pointForId,
  ringRadius,
  shortId,
} from "../src/ring.js";

const ZERO_ID = "0".repeat(40);
const MAX_ID = "f".repeat(40);

test("normalizes and shortens 160-bit identifiers", () => {
  const id = "AB".repeat(20);
  assert.equal(normalizeId(id), "ab".repeat(20));
  assert.equal(shortId(id), "abababab");
  assert.throws(() => normalizeId("1234"), /40 hexadecimal/);
});

test("maps identifiers onto the ring without precision loss at the boundaries", () => {
  assert.equal(idFraction(ZERO_ID), 0);
  assert.equal(idFraction(MAX_ID), 0.999999);
  assert.ok(idFraction(MAX_ID) < 1);
  assert.equal(BigInt(`0x${MAX_ID}`) + 1n, ID_SPACE);

  const top = pointForId(ZERO_ID);
  assert.ok(Math.abs(top.x - 320) < 1e-9);
  assert.ok(Math.abs(top.y - 106) < 1e-9);
});

test("draws requests and replies on different curves", () => {
  const from = { x: 100, y: 100 };
  const to = { x: 400, y: 300 };
  const request = curvePath(from, to, "FIND_NODE");
  const reply = curvePath(from, to, "NODES");
  assert.match(request, /^M /);
  assert.match(reply, /^M /);
  assert.notEqual(request, reply);
  assert.throws(() => curvePath(from, from, "PING"), /identical points/);
});

test("hex labels extend only for identifiers that share a prefix", () => {
  const nodes = ["00aaf0", "9e3779", "00ab00", "00aaf1"].map((id, key) => ({
    key, id: id.padEnd(40, "0"),
  }));
  const ring = nodePrefixes(nodes, 2);
  const events = nodePrefixes(nodes, 4);
  assert.deepEqual(nodes.map(({ key }) => ring.get(key)), ["00aaf0", "9e", "00ab", "00aaf1"]);
  assert.deepEqual(nodes.map(({ key }) => events.get(key)), ["00aaf0", "9e37", "00ab", "00aaf1"]);
  assert.equal(nodePrefixes(nodes.slice(0, 2), 2).get(0), "00");
});

const id = (prefix) => prefix.padEnd(40, "0");
const fromCenter = ({ x, y }) => Math.hypot(x - 320, y - 320);

test("a bucket is the number of leading bits two IDs share", () => {
  assert.equal(bucketIndex(ZERO_ID, MAX_ID), 0);
  assert.equal(bucketIndex(id("9e"), id("da")), 1);
  assert.equal(bucketIndex(id("9e"), id("8f")), 3);
  assert.equal(bucketIndex(ZERO_ID, id("0").slice(0, 39) + "1"), 159);
  assert.equal(bucketIndex(MAX_ID, MAX_ID), 160);
});

test("closer nodes sit on inner rings around the center", () => {
  const { points } = centeredLayout(id("9e"), ["3c", "da", "8f"].map(id));
  for (const [prefix, ring] of [["3c", 0], ["da", 1], ["8f", 3]]) {
    assert.equal(points.get(id(prefix)).ring, ring);
    assert.ok(Math.abs(fromCenter(points.get(id(prefix))) - ringRadius(ring)) < 1e-9);
  }
  assert.ok(ringRadius(3) < ringRadius(1));
});

test("the closest buckets share the inner ring", () => {
  const { points } = centeredLayout(ZERO_ID, [id("04"), id("001")]);
  assert.equal(points.get(id("04")).ring, 5);
  assert.equal(points.get(id("001")).ring, 5);
});

test("nodes on a ring are evenly spaced, with the label between two of them", () => {
  const { points, gaps } = centeredLayout(ZERO_ID, ["80", "81", "82", "f0"].map(id));
  const angles = [...points.values()].map(({ angle }) => angle);
  for (let i = 1; i < angles.length; i += 1) {
    assert.ok(Math.abs(angles[i] - angles[i - 1] - Math.PI / 2) < 1e-9);
  }
  const label = gaps.get(0) * Math.PI * 2 - Math.PI / 2;
  for (const angle of angles) assert.ok(Math.cos(label - angle) < Math.cos(Math.PI / 4) + 1e-9);
  assert.ok(Math.abs(gaps.get(0)) <= 1 / 8 + 1e-9);
});
