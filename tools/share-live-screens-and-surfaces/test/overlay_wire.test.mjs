// tools/share-live-screens-and-surfaces/test/overlay_wire.test.mjs
//
// What the page takes from the room's messages: a sealed stroke from the Mac or iPhone app must open,
// a plain overlay is refused in a room with a key, and a removed person's items are found by who made them.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
  E2eeSecurityError,
  decryptDataEnvelope,
  deriveRoomKeys,
  itemsMadeBy,
  overlayWireAccepted,
} from '../do-work/e2ee_crypto.mjs';

// Made by test/fixtures (see the note in that file): the envelope layout the Swift client writes.
const fixture = JSON.parse(readFileSync(new URL('./fixtures/sealed-stroke.json', import.meta.url), 'utf8'));

test('a stroke sealed the Swift way opens on the page, with the fields the page reads', async () => {
  const keys = await deriveRoomKeys(fixture.root_key, fixture.room_id);
  const plain = await decryptDataEnvelope({ keys, roomId: fixture.room_id, envelope: fixture.envelope, asJson: true });
  assert.equal(plain.type, 'overlay.event');
  assert.equal(plain.event.kind, 'stroke');
  assert.equal(plain.event.actor_id, 'maya-phone');
  assert.equal(plain.event.item_id, '6F1D2C3B-0000-4000-8000-000000000001');
  assert.deepEqual(plain.event.points[1], { u: 0.5, v: 0.4 });
});

test('the sealed stroke does not open with another key or for another room', async () => {
  const other = await deriveRoomKeys(fixture.root_key.replace(/^./, 'A'), fixture.room_id);
  await assert.rejects(
    () => decryptDataEnvelope({ keys: other, roomId: fixture.room_id, envelope: fixture.envelope, asJson: true }),
    (err) => err instanceof E2eeSecurityError && err.code === 'E2EE_DECRYPT_FAILED',
  );
  const keys = await deriveRoomKeys(fixture.root_key, 'room-someone-else');
  await assert.rejects(
    () => decryptDataEnvelope({ keys, roomId: 'room-someone-else', envelope: fixture.envelope, asJson: true }),
    (err) => err instanceof E2eeSecurityError && err.code === 'E2EE_DECRYPT_FAILED',
  );
});

test('in a room with a key, a plain overlay is refused; a sealed one is taken; without a key a plain one is taken', () => {
  assert.equal(overlayWireAccepted({ keyed: true, sealed: false }), false, 'plain, keyed room: refused');
  assert.equal(overlayWireAccepted({ keyed: true, sealed: true }), true, 'sealed, keyed room: taken');
  assert.equal(overlayWireAccepted({ keyed: false, sealed: false }), true, 'plain, room without a key: as today');
  assert.equal(overlayWireAccepted({ keyed: false, sealed: true }), true);
});

test("a removed person's items are the ones they made, found by made_by", () => {
  // Shaped as screen-layer-host index.ts putItem builds them (PlacedItemRecord, types.ts 228).
  const sticker = (id, madeBy, layerPath) => ({
    id,
    kind: 'sticker',
    layer_path: layerPath,
    made_by: madeBy,
    title: 'Sticker',
    x: 120,
    y: 120,
    width: 160,
    height: 160,
    rotation_deg: 0,
    crop: null,
    locked: false,
    locked_by: null,
    z_index: 1,
    selected: false,
    created_at: '2026-12-23T18:00:00.000Z',
    updated_at: '2026-12-23T18:00:00.000Z',
    data: { src: 'https://example.invalid/s.png', transparent: true },
  });
  const items = [
    sticker('s-maya-1', 'maya-phone', '/workspace/default'),
    sticker('s-ana-1', 'ana-host', '/workspace/default'),
    // An item on a layer named for Maya is not hers unless she made it.
    sticker('s-layer-named-for-maya', 'ana-host', '/actors/maya-phone'),
  ];
  assert.deepEqual(itemsMadeBy(items, 'maya-phone').map((i) => i.id), ['s-maya-1']);
  assert.deepEqual(itemsMadeBy(items, 'nobody'), []);
  assert.deepEqual(itemsMadeBy(undefined, 'maya-phone'), []);
});
