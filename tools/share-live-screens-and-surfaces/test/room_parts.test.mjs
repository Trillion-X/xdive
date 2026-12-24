// The page's split and join (show/viewer.js, between // <room-parts> and // </room-parts>), run as it is.
// Run: node --test test/room_parts.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';
import { encryptDataEnvelope, decryptDataEnvelope, generateE2eeRootKey } from '../do-work/e2ee_crypto.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '..', '..', '..');
const viewer = readFileSync(join(here, '..', 'show', 'viewer.js'), 'utf8');
const start = viewer.indexOf('const ROOM_MESSAGE_BYTES');
const end = viewer.indexOf('// </room-parts>');
assert.ok(start > 0 && end > start, 'viewer.js has the room-parts block');
const ctx = {
  TextEncoder, JSON, Math, Date, Map, Number, String, Object, Array, Error,
  setTimeout: () => 0, clearTimeout: () => 0,
};
vm.createContext(ctx);
const api = vm.runInContext(
  `${viewer.slice(start, end)}\n({ ROOM_MESSAGE_BYTES, ROOM_MAX_WIRE_CHARS, ROOM_CHANNEL_SAFE_BYTES, ROOM_PART_MAX_COUNT,
    ROOM_JOIN_MAX_UNFINISHED, ROOM_JOIN_MAX_BYTES, ROOM_JOIN_TIMEOUT_MS, splitRoomWire, makeRoomJoiner })`,
  ctx,
);
const utf8 = (s) => new TextEncoder().encode(s).length;

test('the page reads the one size, and its wire cap is the protocol cap', () => {
  const rows = JSON.parse(readFileSync(join(root, 'crates', 'xdive-room', 'read-data', 'starting-rows.json'), 'utf8'));
  assert.equal(api.ROOM_MESSAGE_BYTES, rows.limits.message_bytes);
  const proto = JSON.parse(readFileSync(join(root, 'protocol', 'xdive-protocol.v1.json'), 'utf8'));
  for (const def of ['RoomMessageIn', 'RoomMessageOut']) {
    assert.equal(proto.$defs[def].properties.payload.maxLength, api.ROOM_MAX_WIRE_CHARS, def);
  }
});

test("the page's split and join limits are the shared parts block (starting-rows.json)", () => {
  const rows = JSON.parse(readFileSync(join(root, 'crates', 'xdive-room', 'read-data', 'starting-rows.json'), 'utf8'));
  const parts = rows.parts;
  assert.equal(api.ROOM_CHANNEL_SAFE_BYTES, parts.channel_safe_bytes);
  assert.equal(api.ROOM_PART_MAX_COUNT, parts.part_max_count);
  assert.equal(api.ROOM_JOIN_MAX_UNFINISHED, parts.join_max_unfinished);
  assert.equal(api.ROOM_JOIN_MAX_BYTES, parts.join_max_bytes);
  assert.equal(api.ROOM_JOIN_TIMEOUT_MS, parts.join_timeout_ms);
});

// A sealed 60-second line: 3,600 points, sealed by the browser's own encryptDataEnvelope.
async function sixtySecondWire() {
  const rootKey = generateE2eeRootKey();
  const points = Array.from({ length: 3600 }, (_, i) => {
    const f = i / 3599;
    return { u: 0.1 + 0.8 * f, v: 0.5 + 0.3 * Math.sin(f * Math.PI * 6) };
  });
  const plaintext = { type: 'overlay.event', event: { kind: 'stroke', surface_id: 's1', actor_id: 'friend', points } };
  const envelope = await encryptDataEnvelope({ rootKey, roomId: 'room-x', surfaceId: 's1', actorId: 'friend', seq: 1, plaintext });
  return { rootKey, plaintext, wire: JSON.stringify({ encrypted: true, envelope }) };
}

test('a 60-second line goes out in safe frames and comes back whole, in order and out of order', async () => {
  const { rootKey, plaintext, wire } = await sixtySecondWire();
  assert.ok(utf8(wire) > api.ROOM_CHANNEL_SAFE_BYTES, 'the line must need splitting');
  const frames = api.splitRoomWire(wire, 'line-1');
  assert.ok(frames.length > 1);
  for (const f of frames) assert.ok(utf8(f) <= 16384, `a frame is ${utf8(f)} bytes`);
  for (const order of ['in order', 'reversed']) {
    const seq = order === 'in order' ? frames : [...frames].reverse();
    const got = [];
    const joiner = api.makeRoomJoiner((whole) => got.push(whole));
    for (const f of seq) joiner.accept(f);
    assert.equal(got.length, 1, order);
    assert.equal(got[0], wire, order);
    const opened = await decryptDataEnvelope({ rootKey, roomId: 'room-x', envelope: JSON.parse(got[0]).envelope, asJson: true });
    assert.deepEqual(opened, plaintext, order);
    assert.equal(opened.event.points.length, 3600, 'no point was dropped');
  }
});

test('characters are never cut in half, even emoji and Arabic', () => {
  const wire = JSON.stringify({ t: '👨‍👩‍👧‍👦مرحبا'.repeat(2000) });
  const frames = api.splitRoomWire(wire, 'emoji');
  const got = [];
  const joiner = api.makeRoomJoiner((whole) => got.push(whole));
  for (const f of frames) joiner.accept(f);
  assert.equal(got[0], wire);
});

test('a joiner refuses to hold more than its limits', () => {
  let timers = [];
  const setTimer = (fn) => { timers.push(fn); return timers.length; };
  const clearTimer = () => {};
  const got = [];
  const joiner = api.makeRoomJoiner((w) => got.push(w), setTimer, clearTimer);
  // Only the first halves of 4 messages: they stay open.
  for (let k = 0; k < 4; k++) {
    joiner.accept(JSON.stringify({ chunk: { id: `m${k}`, i: 0, n: 2 }, data: 'x' }));
  }
  assert.equal(joiner.pending(), 4);
  // A fifth unfinished message is refused, and its second half does not complete anything.
  joiner.accept(JSON.stringify({ chunk: { id: 'm4', i: 0, n: 2 }, data: 'a' }));
  joiner.accept(JSON.stringify({ chunk: { id: 'm4', i: 1, n: 2 }, data: 'b' }));
  assert.equal(joiner.pending(), 4);
  assert.equal(got.length, 0);
  // Bad fields are ignored.
  joiner.accept(JSON.stringify({ chunk: { id: 'bad', i: 5, n: 2 }, data: 'x' }));
  joiner.accept(JSON.stringify({ chunk: { id: 'bad', i: 0, n: 1000 }, data: 'x' }));
  assert.equal(joiner.pending(), 4);
  // Unfinished messages expire: the timer frees them and their bytes.
  assert.equal(api.ROOM_JOIN_TIMEOUT_MS, 10000);
  for (const fn of timers) fn();
  assert.equal(joiner.pending(), 0);
  assert.equal(joiner.pendingBytes(), 0);
});

test('a message longer than the wire cap is dropped as it grows', () => {
  const got = [];
  const joiner = api.makeRoomJoiner((w) => got.push(w), () => 0, () => {});
  const big = 'y'.repeat(api.ROOM_MAX_WIRE_CHARS);
  joiner.accept(JSON.stringify({ chunk: { id: 'huge', i: 0, n: 2 }, data: big }));
  joiner.accept(JSON.stringify({ chunk: { id: 'huge', i: 1, n: 2 }, data: 'z' }));
  assert.equal(got.length, 0);
  assert.equal(joiner.pending(), 0);
});
