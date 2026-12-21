import test from "node:test";
import assert from "node:assert/strict";
import {
  ID_SPACE,
  bucketRange,
  curvePath,
  idFraction,
  isReply,
  keyPoint,
  labelForKey,
  messageFamily,
  normalizeId,
  pointForId,
  randomId,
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

test("keys share the node track and leave space for nearby nodes and keys", () => {
  const node = pointForId(ZERO_ID);
  assert.deepEqual(keyPoint(ZERO_ID, [], []), node);
  const first = keyPoint(ZERO_ID, [node], []);
  const second = keyPoint(ZERO_ID, [node], [first]);
  for (const point of [first, second]) {
    assert.ok(Math.abs(Math.hypot(point.x - 320, point.y - 320) - 214) < 1e-8);
    assert.ok(Math.hypot(point.x - node.x, point.y - node.y) >= 41);
  }
  assert.notDeepEqual(first, second);
});

test("creates random 20-byte identifiers", () => {
  const fakeRandom = {
    getRandomValues(bytes) {
      bytes.forEach((_, index) => { bytes[index] = index; });
      return bytes;
    },
  };

  assert.equal(randomId(fakeRandom), "000102030405060708090a0b0c0d0e0f10111213");
  assert.equal(randomId(fakeRandom).length, 40);
});

test("partitions the ring into buckets that halve towards the node", () => {
  assert.deepEqual(bucketRange(ZERO_ID, 0), { start: 0.5, size: 0.5 });
  assert.deepEqual(bucketRange(ZERO_ID, 1), { start: 0.25, size: 0.25 });
  assert.deepEqual(bucketRange(MAX_ID, 0), { start: 0, size: 0.5 });
  assert.deepEqual(bucketRange(MAX_ID, 2), { start: 0.75, size: 0.125 });
});

test("labels nodes like the network does", () => {
  assert.equal(labelForKey(1), "A");
  assert.equal(labelForKey(26), "Z");
  assert.equal(labelForKey(27), "AA");
  assert.equal(labelForKey(53), "BA");
});

test("groups messages into lookup and liveness families", () => {
  assert.equal(messageFamily("FIND_NODE"), "lookup");
  assert.equal(messageFamily("NODES"), "lookup");
  assert.equal(messageFamily("PONG"), "liveness");
  assert.equal(messageFamily("STORE"), "data");
  assert.ok(isReply("NODES"));
  assert.ok(!isReply("PING"));
});
