import test from "node:test";
import assert from "node:assert/strict";
import {
  ID_SPACE,
  curvePath,
  idFraction,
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
