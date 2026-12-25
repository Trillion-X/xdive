// Whatever stops the room server, a link somebody already has goes on working. The server is a program of its own here.
import { test } from 'node:test'; import assert from 'node:assert/strict'; import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path';
import { spawn } from 'node:child_process'; import { fileURLToPath } from 'node:url';
import { createSignalServer } from '../do-work/signal_server.mjs';
const SERVER = fileURLToPath(new URL('../do-work/signal_server.mjs', import.meta.url));

for (const [how, signal] of [['killed at once, as by a crash or a power cut', 'SIGKILL'], ['restarted', 'SIGTERM']]) {
  test(`${how}: open rooms are there, ended ones stay ended, and a removed person stays out`, { timeout: 30000 }, async (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-rooms-')), kept = path.join(dir, 'kept-rooms');
    let child, url;
    // A room on this computer's own address gets no invite link, so the server has a made-up name.
    const start = async () => {
      child = spawn(process.execPath, [SERVER], { env: { ...process.env, STATE_DIRECTORY: dir, XDIVE_SIGNAL_PUBLIC_URL: 'https://rooms.example', XDIVE_SIGNAL_PORT: '0' }, stdio: ['ignore', 'pipe', 'inherit'] });
      let said = '';
      url = await new Promise((done, fail) => {
        child.once('exit', () => fail(new Error('the server did not start')));
        child.stdout.on('data', (part) => { said += part; const port = said.match(/"port":\s*(\d+)/)?.[1]; if (port) done(`http://127.0.0.1:${port}`); });
      });
    };
    const stop = (by) => new Promise((done) => { child.removeAllListeners('exit'); child.once('exit', done); child.kill(by); });
    t.after(async () => { if (child.exitCode === null && !child.killed) await stop('SIGKILL'); fs.rmSync(dir, { recursive: true }); });
    const call = async (method, where, token, body) => {
      const res = await fetch(url + where, { method, headers: { 'content-type': 'application/json', connection: 'close', ...(token && { authorization: `Bearer ${token}` }) }, ...(body && { body: JSON.stringify(body) }) });
      return { status: res.status, ...(await res.json()) };
    };
    const open = async (spec) => { const made = await call('POST', '/rooms', null, { host_actor: 'ana', ...spec }); return { ...made, id: made.room_id, host: made.host_token }; };
    const invite = async (room, id) => (await call('POST', `/rooms/${room.id}/invite`, room.host, { actor_id: id, display_name: id, acl_mode: 'draw' })).token;

    await start();
    const room = await open({ invites: [{ actor_id: 'dan', acl_mode: 'draw' }] }), over = await open({}), short = await open({ ttl_seconds: 2 });
    const cara = await invite(room, 'cara'), ben = await invite(room, 'ben');
    assert.equal((await call('POST', `/rooms/${room.id}/join`, cara)).status, 200);
    assert.equal((await call('POST', `/rooms/${room.id}/surfaces`, room.host, { surface_id: 's1', kind: 'display', title: 'Plan', width: 10, height: 10 })).status, 201);
    assert.ok((await fetch(`${url}/rooms/${room.id}/frames/s1`, { method: 'POST', headers: { authorization: `Bearer ${room.host}`, 'content-type': 'image/jpeg', connection: 'close' }, body: Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from('A-PICTURE'), Buffer.from([0xff, 0xd9])]) })).ok);
    assert.equal((await call('POST', `/rooms/${room.id}/acl`, room.host, { actor_id: 'cara', revoke: true })).status, 200);
    await call('DELETE', `/rooms/${over.id}`, over.host);
    await stop(signal);

    const files = fs.readdirSync(kept).map((name) => path.join(kept, name));
    assert.equal(files.length, 3, 'one file for each room, and none beside them');
    for (const file of files) {
      assert.equal(fs.statSync(file).mode & 0o777, 0o600);
      assert.ok(!fs.readFileSync(file).includes('A-PICTURE'), 'no picture is written');
    }
    fs.writeFileSync(`${files[0]}.new`, 'cut off');
    await new Promise((done) => { setTimeout(done, 2100); });
    await start();
    for (const [who, key] of [['ben', ben], ['dan', room.invites.dan.token]]) assert.equal((await call('POST', `/rooms/${room.id}/join`, key)).status, 200, `${who}'s unused link opens`);
    assert.equal((await call('POST', `/rooms/${room.id}/join`, cara)).status, 403, 'the removed person stays out');
    const snap = await call('GET', `/rooms/${room.id}/snapshot`, room.host);
    assert.equal(snap.status, 200, 'the host key works');
    assert.ok(JSON.stringify(snap).includes('Plan'), 'the shared screen is known');
    for (const ended of [over, short]) assert.equal((await call('GET', `/rooms/${ended.id}/snapshot`, ended.host)).status, 410, 'an ended room stays ended');
    assert.deepEqual(fs.readdirSync(kept).filter((name) => name.endsWith('.new')), [], 'what was cut off is gone');
  });
}

test('an empty room without an end goes when its last key has run out, and leaves no file', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-rooms-')), signal = createSignalServer({ env: { STATE_DIRECTORY: dir } });
  const { room } = signal.createRoom({ host_actor: 'ana' }), files = () => fs.readdirSync(path.join(dir, 'kept-rooms')).length;
  room.mintToken({ actor_id: 'ben', ttl_seconds: 5 * 3600 });
  const at = (hours) => { signal.sweepExpiredRooms(Date.now() + hours * 3600e3); return [signal.rooms.size, files()]; };
  assert.deepEqual([at(4.9), at(5.1)], [[1, 1], [0, 0]]);
  await signal.listen(); await signal.close(); fs.rmSync(dir, { recursive: true });
});
