// A restart of the room server must not break a link somebody already has.
import { test } from 'node:test'; import assert from 'node:assert/strict'; import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path';
import { createSignalServer } from '../do-work/signal_server.mjs';

test('after a restart open rooms are there, ended ones stay ended, and a removed person stays out', { timeout: 20000 }, async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-rooms-')), env = { STATE_DIRECTORY: dir }, file = path.join(dir, 'rooms');
  let signal, url;
  // A room on this computer's own address gets no invite link, so the server has a made-up name.
  const start = async () => { signal = createSignalServer({ env, publicUrl: 'https://rooms.example' }); const at = await signal.listen(); url = `http://${at.host}:${at.port}`; };
  t.after(async () => { signal.server.closeAllConnections(); await signal.close(); fs.rmSync(dir, { recursive: true }); });
  await start();
  const call = async (method, where, token, body) => {
    const res = await fetch(url + where, { method, headers: { 'content-type': 'application/json', ...(token && { authorization: `Bearer ${token}` }) }, ...(body && { body: JSON.stringify(body) }) });
    return { status: res.status, ...(await res.json()) };
  };
  const invite = async (room, id) => new URL((await call('POST', `/rooms/${room.id}/invite`, room.host, { actor_id: id, display_name: id, acl_mode: 'draw' })).join_url).hash.match(/t=([^&]+)/)[1];
  const open = async (spec) => { const made = await call('POST', '/rooms', null, { host_actor: 'ana', ...spec }); return { id: made.room_id ?? made.room.room_id, host: made.host_token }; };
  const kept = await open({}), over = await open({}), short = await open({ ttl_seconds: 2 });
  const ben = await invite(kept, 'ben'), cara = await invite(kept, 'cara');
  assert.equal((await call('POST', `/rooms/${kept.id}/join`, cara)).status, 200);
  assert.equal((await call('POST', `/rooms/${kept.id}/surfaces`, kept.host, { surface_id: 's1', kind: 'display', title: 'Plan', width: 10, height: 10 })).status, 201);
  const picture = await fetch(`${url}/rooms/${kept.id}/frames/s1`, { method: 'POST', headers: { authorization: `Bearer ${kept.host}`, 'content-type': 'image/jpeg' }, body: Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from('A-PICTURE'), Buffer.from([0xff, 0xd9])]) });
  assert.ok(picture.ok, `the old way of sending a picture answers ${picture.status}`);
  assert.equal((await call('POST', `/rooms/${kept.id}/acl`, kept.host, { actor_id: 'cara', revoke: true })).status, 200);
  await call('DELETE', `/rooms/${over.id}`, over.host);
  await signal.close();

  const written = fs.readFileSync(file);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.ok(written.includes(kept.id) && !written.includes('A-PICTURE'), 'the rooms are written down, the pictures are not');
  await new Promise((done) => { setTimeout(done, 2100); });
  await start();
  assert.equal(fs.existsSync(file), false, 'read once, then gone');
  assert.equal((await call('POST', `/rooms/${kept.id}/join`, ben)).status, 200, 'a link nobody had used yet opens');
  assert.equal((await call('POST', `/rooms/${kept.id}/join`, cara)).status, 403, 'the removed person stays out');
  const snap = await call('GET', `/rooms/${kept.id}/snapshot`, kept.host);
  assert.equal(snap.status, 200, 'the host key works');
  assert.ok(JSON.stringify(snap).includes('Plan'), 'the shared screen is known');
  assert.equal((await call('GET', `/rooms/${over.id}/snapshot`, over.host)).status, 410, 'an ended room stays ended');
  signal.sweepExpiredRooms();
  assert.equal((await call('GET', `/rooms/${short.id}/snapshot`, short.host)).status, 410, 'a room whose time ran out meanwhile is over');
});
