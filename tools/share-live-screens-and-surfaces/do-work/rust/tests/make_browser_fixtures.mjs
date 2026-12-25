// Writes test data: the exact wire strings the browser's sealChannelMessage() produces, made with
// the browser's own encryptDataEnvelope() from do-work/e2ee_crypto.mjs. The Rust tests open them.
// Run: node tests/make_browser_fixtures.mjs   (writes tests/data/room-e2ee-browser.json; not committed)

import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { encryptDataEnvelope } from '../../e2ee_crypto.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const ROOM_ID = 'room-fixture';
const ROOT_KEY = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';

const cases = [
  {
    name: 'cursor from a friend',
    surface_id: 'surf-1',
    actor_id: 'friend',
    seq: 1,
    plaintext: { type: 'overlay.event', event: { kind: 'cursor', u: 0.25, v: 0.5, surface_id: 'surf-1', actor_id: 'friend' } },
  },
  {
    name: 'stroke from a friend (mark:operation)',
    surface_id: 'surf-1',
    actor_id: 'friend',
    seq: 2,
    plaintext: {
      channel: 'sl',
      event_type: 'mark:operation',
      payload: {
        operation: {
          id: 'op-1',
          tool_ref: 'tool:draw',
          made_by: 'friend',
          body: { coordinate_sets: [{ points: [{ values: [0.1, 0.1] }, { values: [0.2, 0.3] }] }], effects: {} },
        },
        coord_space: 'picture-norm-v1',
      },
      actor_id: 'friend',
      surface_id: 'surf-1',
      ts: 2,
    },
  },
  {
    name: 'erase of that stroke (mark:operation, hide_refs)',
    surface_id: 'surf-1',
    actor_id: 'friend',
    seq: 3,
    plaintext: {
      channel: 'sl',
      event_type: 'mark:operation',
      payload: {
        operation: { id: 'erase:op-1', tool_ref: 'tool:erase', made_by: 'friend', body: { coordinate_sets: [], effects: { hide_refs: ['op-1'] } } },
        coord_space: 'picture-norm-v1',
      },
      actor_id: 'friend',
      surface_id: 'surf-1',
      ts: 3,
    },
  },
  {
    name: 'style change (not a drawing, must be ignored)',
    surface_id: 'surf-1',
    actor_id: 'friend',
    seq: 4,
    plaintext: { channel: 'sl', event_type: 'mark:style', payload: { style: { color: '#ff0000' } }, actor_id: 'friend', surface_id: 'surf-1', ts: 4 },
  },
  {
    name: '60-second line from a friend (node)',
    surface_id: 'surf-1',
    actor_id: 'friend',
    seq: 9,
    plaintext: {
      type: 'overlay.event',
      event: {
        kind: 'stroke', surface_id: 'surf-1', actor_id: 'friend', item_id: 'node-60s',
        points: Array.from({ length: 3600 }, (_, i) => ({ u: 0.1 + (0.8 * i) / 3599, v: 0.5 + 0.3 * Math.sin((i / 3599) * Math.PI * 6) })),
      },
    },
  }
];

const out = { room_id: ROOM_ID, root_key: ROOT_KEY, cases: [] };
for (const c of cases) {
  const envelope = await encryptDataEnvelope({
    rootKey: ROOT_KEY,
    roomId: ROOM_ID,
    surfaceId: c.surface_id,
    actorId: c.actor_id,
    seq: c.seq,
    plaintext: c.plaintext,
  });
  // The same string sealChannelMessage() returns (show/viewer.js).
  const wire = JSON.stringify({ encrypted: true, envelope });
  out.cases.push({ name: c.name, from_actor: c.actor_id, wire, plaintext: c.plaintext });
}

mkdirSync(join(here, 'data'), { recursive: true });
writeFileSync(join(here, 'data', 'room-e2ee-browser.json'), JSON.stringify(out, null, 2) + '\n');
console.log(`wrote ${out.cases.length} browser-sealed cases`);
