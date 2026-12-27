// JOIN-A-ROOM.md and read-data/join-a-room.json tell strangers how to join. This keeps both true: the worked examples are
// checked with the code the rooms run, the limits and lanes with the page's own, and the requests with a real room.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { decryptDataEnvelope, deriveRoomKeys, verifySdpMessage } from '../do-work/e2ee_crypto.mjs';
import { checkConnectionProof } from '../do-work/person_key.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';
import { openCore } from '../../play-moments/do-work/moments.mjs';

const read = (path) => fs.readFileSync(new URL(path, import.meta.url), 'utf8');
const spec = JSON.parse(read('../read-data/join-a-room.json'));
const { examples } = spec;
const hex = (bytes) => Buffer.from(bytes).toString('hex');

test('the worked keys, signatures and sealed message are what the rooms make', async () => {
  const keys = await deriveRoomKeys(examples.room_key, examples.room_id);
  assert.deepEqual({ sign: hex(keys.k_sdp_sign_raw), data: hex(keys.k_data_raw) }, examples.derived_keys_hex);
  for (const [one, waitingOn] of [[examples.offer, null], [examples.answer, examples.offer.sdp_sig]]) {
    await verifySdpMessage({
      keys, direction: one.direction, fromActor: one.from_actor, toActor: one.to_actor, selfActor: one.to_actor, kind: one.conn_kind,
      connId: one.conn_id, offerSig: one.offer_sig, expectOfferSig: waitingOn, sdp: one.sdp, sdpSig: one.sdp_sig,
    });
  }
  const { f, room_id: roomId, signed_by: person_key, sdp_sig, person_sig } = examples.host_proof;
  assert.equal(await checkConnectionProof({ roomId, message: { from_actor: 'ana', person_key, sdp_sig, person_sig }, hostId: 'ana', hostFingerprint: f }), f);
  assert.deepEqual(await decryptDataEnvelope({ keys, envelope: examples.sealed.wire.envelope, asJson: true }), examples.sealed.opens_to);
});

test('the moment in the spec really plays: a friend is asked about it, says yes, and sees and hears it', async () => {
  const { message } = spec.messages.moment_ask;
  const told = read('../JOIN-A-ROOM.md').match(/\{"type":"moment","say":"ask"[\s\S]*?\}\]\}\}/)[0];
  assert.deepEqual(JSON.parse(told).row, message.row, 'the guide shows the same one');

  const core = await openCore();
  assert.deepEqual(core.check(message.row).problems.filter((problem) => problem.weight !== 'note'), []);
  const { friends } = core.friends('open', { kept: null });
  const ask = (what, more) => core.friends(what, { friends, now: 1_000_000, midnight: 2_000_000, state: { busy: [] }, ...more }).out;
  ask('people', { people: [{ id: 'ben', name: 'Ben', may: true }], may_send: true });
  const [card] = ask('hear', { from: 'ben', message: { ...message, id: 'one' } });
  assert.equal(card?.c, 'card', JSON.stringify(card));
  const play = ask('answer', { from: 'ben', shown: card.shown, choice: 'once' }).find((one) => one.c === 'play');
  const stage = core.open({ wide: 1440, tall: 900, seed: 7 });
  const said = [...core.start(stage, play.row, { event: play.event, by: play.by }).out, ...core.step(stage, 500).out];
  assert.equal(said.filter((one) => one.c === 'show').length, message.row.do[0].with.many, 'every coin falls');
  assert.equal(said.filter((one) => one.c === 'sound').length, 1);
});

test('the limits and the two lanes are the page\'s own', () => {
  const page = read('../show/viewer.js');
  const number = (name) => Number(page.match(new RegExp(`const ${name} = (\\d+);`))[1]);
  assert.deepEqual(spec.limits, {
    channel_safe_bytes: number('ROOM_CHANNEL_SAFE_BYTES'),
    part_max_count: number('ROOM_PART_MAX_COUNT'),
    join_max_unfinished: number('ROOM_JOIN_MAX_UNFINISHED'),
    join_max_bytes: number('ROOM_JOIN_MAX_BYTES'),
    join_timeout_ms: number('ROOM_JOIN_TIMEOUT_MS'),
    max_wire_chars: 4 * Math.ceil((number('ROOM_MESSAGE_BYTES') + 16) / 3) + 1024,
  });
  for (const lane of Object.values(spec.lanes)) assert.ok(page.includes(`label: '${lane.label}', ordered: ${lane.ordered}`), lane.label);
});

test('every request in the spec is one the server takes, and gives back what the spec says', async () => {
  const signal = createSignalServer({ port: 0, host: '127.0.0.1' });
  const origin = (await signal.listen()).url;
  try {
    const { room } = signal.createRoom({ host_actor: 'ana', host_computer_id: 'ana-mac', display_name: 'Ana' }, origin);
    const { token: pass } = room.mintToken({ actor_id: 'ben', actor_kind: 'person', display_name: 'Ben', acl_mode: 'draw' });
    const ask = async (name, { body, surface } = {}) => {
      const { method, path } = spec.requests[name];
      const res = await fetch(origin + path.replace('<room id>', encodeURIComponent(room.room_id)).replace('<surface id>', surface), {
        method, headers: { authorization: `Bearer ${pass}`, 'content-type': 'application/json' }, body: body && JSON.stringify(body),
      });
      assert.ok(res.ok, `${name}: ${res.status}`);
      return res;
    };
    const has = (name, got, wanted = spec.requests[name].get) => {
      for (const field of Object.keys(wanted)) assert.ok(field in got, `${name} gives back ${field}`);
    };
    const joined = await (await ask('join', { body: spec.requests.join.send })).json();
    has('join', joined);
    has('join', joined.peer, spec.requests.join.get.peer);
    has('join', joined.snapshot, spec.requests.join.get.snapshot);
    has('join', joined.snapshot.peers.find((one) => one.actor_id === 'ben'), spec.a_person);
    for (const [name, lane] of Object.entries(spec.lanes)) assert.equal(joined.snapshot.transport.data_channels[name].label, lane.label);
    has('ice_credentials', await (await ask('ice_credentials')).json());
    const events = await ask('events');
    assert.match(events.headers.get('content-type'), /text\/event-stream/);
    const reader = events.body.getReader();
    assert.match(new TextDecoder().decode((await reader.read()).value), /^event: room\.snapshot\ndata: \{/);
    for (const name of ['offer', 'answer', 'ice']) {
      has(name, await (await ask(name, { body: { ...spec.requests[name].send, to_actor: 'ana' } })).json());
    }
    const shared = await (await ask('share_a_screen', { body: { ...spec.requests.share_a_screen.send, surface_id: 's1', kind: 'display' } })).json();
    has('share_a_screen', shared);
    has('share_a_screen', shared.surface, spec.a_surface);
    has('stop_a_screen', await (await ask('stop_a_screen', { surface: 's1' })).json());
    await reader.cancel();
  } finally {
    await signal.close();
  }
});
