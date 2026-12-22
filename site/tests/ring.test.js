import test from "node:test";
import assert from "node:assert/strict";
import {
  ID_SPACE,
  bucketRange,
  curvePath,
  idFraction,
  isReply,
  nodePrefixes,
  messageFamily,
  normalizeId,
  pointForId,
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

test("partitions the ring into buckets that halve towards the node", () => {
  assert.deepEqual(bucketRange(ZERO_ID, 0), { start: 0.5, size: 0.5 });
  assert.deepEqual(bucketRange(ZERO_ID, 1), { start: 0.25, size: 0.25 });
  assert.deepEqual(bucketRange(MAX_ID, 0), { start: 0, size: 0.5 });
  assert.deepEqual(bucketRange(MAX_ID, 2), { start: 0.75, size: 0.125 });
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

test("groups messages into lookup and liveness families", () => {
  assert.equal(messageFamily("FIND_NODE"), "lookup");
  assert.equal(messageFamily("NODES"), "lookup");
  assert.equal(messageFamily("PONG"), "liveness");
  assert.equal(messageFamily("STORE"), "data");
  assert.ok(isReply("NODES"));
  assert.ok(!isReply("PING"));
});
