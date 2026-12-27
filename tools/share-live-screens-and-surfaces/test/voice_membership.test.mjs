import { test } from 'node:test';
import assert from 'node:assert/strict';
import { setTimeout as sleep } from 'node:timers/promises';
import { createSignalServer } from '../do-work/signal_server.mjs';
import { SurfaceRoom } from '../do-work/surface_room.mjs';

async function fixture(t) {
  const signal = createSignalServer({ env: {} });
  const { url } = await signal.listen();
  const { room, host_token } = signal.createRoom();
  const tokens = { host: host_token };
  const headers = id => ({ authorization: 'Bearer ' + tokens[id], 'content-type': 'application/json' });
  const base = url + '/rooms/' + room.room_id + '/';
  const streams = new Map();
  t.after(async () => {
    for (const stream of streams.values()) stream.abort.abort();
    await signal.close();
  });
  async function request(id, route, body, status = 200) {
    const res = await fetch(base + route, { headers: headers(id), method: body ? 'POST' : 'GET', body: JSON.stringify(body) });
    const json = await res.json();
    assert.equal(res.status, status, id + ' ' + route + ' ' + (json.error || ''));
    return json;
  }
  async function open(id) {
    const abort = new AbortController();
    const res = await fetch(base + 'events', { headers: headers(id), signal: abort.signal });
    assert.equal(res.status, 200);
    const events = [];
    streams.set(id, { abort, events });
    const sink = new WritableStream({write(s) { events.push(s); }});
    res.body.pipeThrough(new TextDecoderStream()).pipeTo(sink).catch(() => {});
  }
  for (const id of ['host', 'a', 'b']) {
    if (id !== 'host') tokens[id] = room.mintToken({ actor_id: id, acl_mode: 'view' }).token;
    await request(id, 'join', {});
    await open(id);
  }
  const voice = async (id, action, args = {}, status = 200) => (await request(id, 'voice', { action, ...args }, status)).voice;
  const snapshot = async id => (await request(id, 'snapshot')).snapshot;
  async function event(id, revision) {
    for (let i = 0; i < 100; i++) {
      const blocks = streams.get(id).events.join('').split('\n\n').slice(0, -1);
      for (const block of blocks) {
        if (!block.startsWith('event: voice.updated\n')) continue;
        const data = JSON.parse(block.split('data: ')[1]);
        if (data.revision === revision) return data;
      }
      await sleep(10);
    }
    assert.fail('missing voice.updated ' + revision + ' for ' + id);
  }
  return { voice, request, snapshot, event, room, open, disconnect: id => streams.get(id).abort.abort() };
}

test('voice requires host permission and a separate decision to join, leave and rejoin', async t => {
  const { voice, snapshot, event } = await fixture(t);
  assert.deepEqual((await snapshot('a')).voice, { revision: 0, allowed: ['host'], members: [], recipients: [] });
  await voice('a', 'allow', { actor_id: 'a' }, 403);
  await voice('a', 'join', {}, 403);
  await voice('host', 'allow', { actor_id: 'absent' }, 400);
  const permission = await voice('host', 'allow', { actor_id: 'a' });
  assert.deepEqual(permission, { revision: 1, allowed: ['host', 'a'], members: [], recipients: [] });
  assert.deepEqual(await event('a', 1), permission);
  assert.deepEqual(await voice('a', 'join'), { ...permission, revision: 2, members: ['a'] });
  assert.equal((await voice('a', 'join')).revision, 2);
  assert.deepEqual((await voice('a', 'leave')).members, []);
  assert.deepEqual((await voice('a', 'join')).members, ['a']);
  await voice('b', 'remove', { actor_id: 'a' }, 403);
  assert.deepEqual(await voice('host', 'remove', { actor_id: 'a' }), { revision: 5, allowed: ['host'], members: [], recipients: [] });
  await voice('a', 'join', {}, 403);
  const a = (await snapshot('a')).peers.find(p => p.actor_id === 'a');
  assert.equal(a.acl_mode, 'view');
});

test('only the sender sees their audience and losing the last recipient never broadens it', async t => {
  const { voice, request, snapshot, event, disconnect, open, room } = await fixture(t);
  await voice('host', 'join');
  for (const id of ['a', 'b']) {
    await voice('host', 'allow', { actor_id: id });
    await voice(id, 'join');
  }
  await voice('host', 'target', { recipients: ['absent'] }, 403);
  const only = await voice('host', 'target', { recipients: ['a', 'a'] });
  assert.deepEqual(only.recipients, ['a']);
  assert.deepEqual(await event('host', only.revision), only);
  assert.deepEqual((await event('a', only.revision)).recipients, ['host', 'b']);
  assert.deepEqual((await snapshot('b')).voice.recipients, ['host', 'a']);
  disconnect('a');
  const dropped = await event('host', only.revision + 1);
  assert.deepEqual(dropped.members, ['host', 'b']);
  assert.deepEqual(dropped.recipients, []);
  await voice('a', 'join', {}, 403);
  await open('a');
  assert.deepEqual((await snapshot('a')).voice.members, ['host', 'b']);
  await voice('a', 'join');
  assert.deepEqual((await snapshot('host')).voice.recipients, []);
  assert.deepEqual((await voice('host', 'target', { recipients: null })).recipients, ['b', 'a']);
  await request('host', 'acl', { actor_id: 'a', revoke: true });
  const current = (await snapshot('host')).voice;
  assert.deepEqual(current.recipients, ['b']);
  assert.deepEqual(current.allowed, ['host', 'b']);
  const restored = SurfaceRoom.fromKept(room.toKeep()).voiceFor('host');
  assert.deepEqual(restored.members, []);
  assert.deepEqual(restored.allowed, current.allowed);
  assert.ok(restored.revision > current.revision);
});

test('the host rings one friend or the room without connecting a microphone', async t => {
  const { voice, event } = await fixture(t);
  const initial = await voice('host', 'join');
  const first = await voice('host', 'ring', { actor_id: 'a', revision: initial.revision });
  assert.deepEqual(first.ringing, ['a']);
  assert.deepEqual(first.recipients, []);
  assert.deepEqual((await event('a', first.revision)).members, ['host']);
  await voice('b', 'ring', {}, 403);
  const a = await voice('a', 'join');
  assert.deepEqual(a.recipients, ['host']);
  assert.deepEqual(a.ringing || [], []);
  await voice('host', 'target', { recipients: [], revision: initial.revision }, 400);
  const group = await voice('host', 'ring');
  assert.deepEqual(group.ringing, ['b']);
  assert.deepEqual(group.recipients, ['a']);
  assert.deepEqual((await voice('b', 'join')).recipients, ['host', 'a']);
  await voice('host', 'leave');
  assert.deepEqual((await voice('a', 'join')).recipients, []);
  assert.deepEqual((await voice('a', 'target', { recipients: null })).recipients, ['b']);
  assert.deepEqual((await voice('host', 'join')).recipients, ['a', 'b']);
});

test('calling one friend in a busy room selects only that friend before they answer', async t => {
  const { voice, snapshot } = await fixture(t);
  await voice('host', 'join');
  await voice('host', 'allow', { actor_id: 'a' });
  await voice('a', 'join');
  const privateRing = await voice('host', 'ring', { actor_id: 'b' });
  assert.deepEqual(privateRing.recipients, []);
  assert.deepEqual((await voice('b', 'join')).recipients, ['host']);
  assert.deepEqual((await snapshot('host')).voice.recipients, ['b']);
  await voice('b', 'leave');
  assert.deepEqual((await snapshot('host')).voice.recipients, []);
  assert.deepEqual((await voice('host', 'ring')).recipients, ['a']);
});
