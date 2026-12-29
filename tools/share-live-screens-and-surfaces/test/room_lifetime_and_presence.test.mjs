// tools/share-live-screens-and-surfaces/test/room_lifetime_and_presence.test.mjs
//
// Room lifetime (one `ttl_seconds` sets both the room's end and its host key's end, up to 24 hours)
// and presence (`snapshot.inside_now`: who has an open event stream right now).
// Time is moved with a fake Date.now, so nothing here waits for a real hour.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';

import { createSignalServer } from '../do-work/signal_server.mjs';

const HOUR_MS = 3600_000;
const DAY_S = 86400;
const START_MS = Date.UTC(2026, 11, 23, 12, 0, 0);

// Each test takes a free OS-assigned port so nothing collides with local services.
const PORT = { day: 0, sweep: 0, defaults: 0, invalid: 0, presence: 0, end: 0, guest: 0, removal: 0, times: 0, silence: 0, screens: 0, leaving: 0 };

async function withClock(run) {
  const realNow = Date.now;
  let now = START_MS;
  Date.now = () => now;
  const clock = {
    advance(ms) {
      now += ms;
    },
    set(ms) {
      now = ms;
    },
  };
  try {
    return await run(clock);
  } finally {
    Date.now = realNow;
  }
}

async function call(base, method, path, { token = null, body = undefined } = {}) {
  const headers = { 'content-type': 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  const res = await fetch(`${base}${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: res.status, json };
}

/** Opens an event stream as a real client would. The returned state says when the server ends it. */
function openStream(base, roomId, token, streams) {
  return new Promise((resolve) => {
    const req = http.request(
      `${base}/rooms/${roomId}/events`,
      { headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' } },
      (res) => {
        let heard = '';
        const state = { status: res.statusCode, ended: false, req, socket: res.socket, text: () => heard };
        res.on('data', (chunk) => (heard += chunk));
        res.on('end', () => (state.ended = true));
        res.on('close', () => (state.ended = true));
        streams.push(state);
        resolve(state);
      },
    );
    req.on('error', () => {});
    req.end();
  });
}

async function waitFor(check, label, ms = 2000) {
  for (let i = 0; i < ms / 10; i += 1) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for: ${label}`);
}

function keyLifetimeSeconds(token) {
  const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8'));
  return claims.exp - claims.iat;
}

function keyClaims(token) {
  return JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8'));
}

async function withServer(port, run) {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1', port });
  const streams = [];
  try {
    return await run({ signal, url, streams });
  } finally {
    for (const s of streams) {
      try {
        s.req.destroy();
      } catch {}
    }
    await signal.close();
  }
}

test('a 24-hour room: the host can invite at hour 3 and at hour 23, and can end it at hour 23', async () => {
  await withClock((clock) =>
    withServer(PORT.day, async ({ url }) => {
      const created = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: DAY_S } });
      assert.equal(created.status, 201);
      const { room_id, host_token } = created.json;
      assert.equal(keyLifetimeSeconds(host_token), DAY_S);

      clock.advance(3 * HOUR_MS);
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).status, 200);
      const inviteAt3 = await call(url, 'POST', `/rooms/${room_id}/invite`, {
        token: host_token,
        body: { actor_id: 'late-at-3', acl_mode: 'draw' },
      });
      assert.equal(inviteAt3.status, 201, 'invite at hour 3');

      clock.advance(20 * HOUR_MS);
      const inviteAt23 = await call(url, 'POST', `/rooms/${room_id}/invite`, {
        token: host_token,
        body: { actor_id: 'late-at-23', acl_mode: 'draw' },
      });
      assert.equal(inviteAt23.status, 201, 'invite at hour 23');

      const ended = await call(url, 'DELETE', `/rooms/${room_id}`, { token: host_token });
      assert.equal(ended.status, 200, 'end at hour 23');
    }),
  );
});

test('after 24 hours the host key is refused and the room is ended; open streams close (lazily and by the sweep)', async () => {
  await withClock((clock) =>
    withServer(PORT.sweep, async ({ signal, url, streams }) => {
      const lazy = await call(url, 'POST', '/rooms', {
        body: { host_actor: 'host', ttl_seconds: DAY_S, invites: [{ actor_id: 'ana', acl_mode: 'draw', display_name: 'Ana' }] },
      });
      const swept = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: DAY_S } });
      assert.equal(lazy.status, 201);
      assert.equal(swept.status, 201);
      const lazyStream = await openStream(url, lazy.json.room_id, lazy.json.invites.ana.token, streams);
      const sweptStream = await openStream(url, swept.json.room_id, swept.json.host_token, streams);
      assert.equal(lazyStream.status, 200);
      assert.equal(sweptStream.status, 200);

      clock.set(START_MS + DAY_S * 1000 - 1000);
      assert.equal(
        (await call(url, 'POST', `/rooms/${lazy.json.room_id}/invite`, { token: lazy.json.host_token, body: { actor_id: 'x' } })).status,
        201,
        'one second before 24 hours the key still works',
      );

      clock.set(START_MS + DAY_S * 1000);
      const refused = await call(url, 'POST', `/rooms/${lazy.json.room_id}/invite`, {
        token: lazy.json.host_token,
        body: { actor_id: 'x' },
      });
      assert.equal(refused.status, 410, 'at 24 hours the host key is refused');
      assert.equal(refused.json.code, 'ROOM_REVOKED');
      await waitFor(() => lazyStream.ended, 'stream of the room ended lazily to close');
      assert.equal((await call(url, 'GET', `/rooms/${lazy.json.room_id}/snapshot`, { token: lazy.json.host_token })).status, 410);
      assert.equal((await call(url, 'GET', `/rooms/${lazy.json.room_id}/snapshot`, { token: lazy.json.invites.ana.token })).status, 410);

      assert.equal(signal.sweepExpiredRooms(), 1, 'the sweep ends the one room no request touched');
      await waitFor(() => sweptStream.ended, 'stream of the swept room to close');
      const sweptKey = await call(url, 'GET', `/rooms/${swept.json.room_id}/snapshot`, { token: swept.json.host_token });
      assert.equal(sweptKey.status, 410);
    }),
  );
});

test('with no lifetime asked for, the host key lasts 2 hours and the room stays open, with everyone in it', async () => {
  await withClock((clock) =>
    withServer(PORT.defaults, async ({ url, signal, streams }) => {
      for (const body of [{ host_actor: 'host' }, { host_actor: 'host', ttl_seconds: null }]) {
        const created = await call(url, 'POST', '/rooms', { body });
        assert.equal(created.status, 201);
        const { room_id, host_token } = created.json;
        assert.equal(keyLifetimeSeconds(host_token), 7200);
        const stream = await openStream(url, room_id, host_token, streams);
        clock.advance(5 * HOUR_MS);
        assert.equal(signal.sweepExpiredRooms(), 0, 'no end was asked for, so nothing ends it');
        assert.ok(signal.rooms.has(room_id));
        await new Promise((resolve) => setTimeout(resolve, 50));
        assert.equal(stream.ended, false, 'people inside stay inside');
        const refused = await call(url, 'POST', `/rooms/${room_id}/invite`, { token: host_token, body: { actor_id: 'b' } });
        assert.ok([401, 403].includes(refused.status), `the old key is refused, was ${refused.status}`);
      }
    }),
  );
});

test('an invalid lifetime is refused with 400 INVALID_TTL and leaves no room behind; 24 hours exactly is accepted', async () => {
  await withClock(() =>
    withServer(PORT.invalid, async ({ signal, url }) => {
      const refused = [
        ['25 hours', 25 * 3600],
        ['zero', 0],
        ['negative', -3600],
        ['words', 'forever'],
        ['numeric string', '86400'],
        ['fraction', 3600.5],
        ['boolean', true],
        ['object', { hours: 1 }],
      ];
      for (const [label, value] of refused) {
        const res = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: value } });
        assert.equal(res.status, 400, `${label} is refused`);
        assert.equal(res.json.code, 'INVALID_TTL', `${label} gets INVALID_TTL`);
      }
      assert.equal(signal.rooms.size, 0, 'no refused ask leaves a room open');

      const cap = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: DAY_S } });
      assert.equal(cap.status, 201, 'exactly 24 hours is accepted');
      assert.equal(keyLifetimeSeconds(cap.json.host_token), DAY_S);
    }),
  );
});

test('a guest key is not a host key and is not made longer by the room', async () => {
  await withClock(() =>
    withServer(PORT.guest, async ({ url }) => {
      const created = await call(url, 'POST', '/rooms', {
        body: {
          host_actor: 'host',
          ttl_seconds: DAY_S,
          invites: [{ actor_id: 'guest-ana', acl_mode: 'draw', display_name: 'Ana' }],
        },
      });
      assert.equal(created.status, 201);
      const { room_id, host_token } = created.json;
      const guest = created.json.invites['guest-ana'].token;

      assert.equal(keyLifetimeSeconds(guest), 7200, 'guest key keeps the 2-hour default inside a 24-hour room');
      assert.equal(keyClaims(guest).is_host, false);
      assert.equal(keyClaims(host_token).is_host, true);

      assert.equal((await call(url, 'POST', `/rooms/${room_id}/invite`, { token: guest, body: { actor_id: 'x' } })).status, 403);
      const guestEnd = await call(url, 'DELETE', `/rooms/${room_id}`, { token: guest });
      assert.equal(guestEnd.status, 403);
      assert.equal(guestEnd.json.code, 'ACL_HOST_REQUIRED');
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: guest })).status, 200, 'guest still reads the room');
    }),
  );
});

test('inside now: one joins, two join, one leaves, one drops without saying goodbye', async () => {
  await withClock(() =>
    withServer(PORT.presence, async ({ url, streams }) => {
      const created = await call(url, 'POST', '/rooms', {
        body: {
          host_actor: 'host',
          invites: [
            { actor_id: 'guest-ana', acl_mode: 'draw', display_name: 'Ana' },
            { actor_id: 'guest-ben', acl_mode: 'draw', display_name: 'Ben' },
          ],
        },
      });
      const { room_id, host_token } = created.json;
      const ana = created.json.invites['guest-ana'].token;
      const ben = created.json.invites['guest-ben'].token;

      const inside = async () => (await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).json.snapshot.inside_now;
      // The number for all rooms together, which anyone may ask for. It names nobody.
      const everywhere = async () => (await call(url, 'GET', '/healthz', {})).json.people_inside;

      assert.deepEqual(await inside(), { count: 0, names: [] }, 'nobody yet');
      assert.equal(await everywhere(), 0);

      const anaJoin = await call(url, 'POST', `/rooms/${room_id}/join`, { token: ana, body: {} });
      assert.equal(anaJoin.status, 200);
      const anaTab1 = await openStream(url, room_id, ana, streams);
      assert.equal(anaTab1.status, 200);
      await waitFor(async () => (await inside()).count === 1, 'one joined');
      assert.deepEqual(await inside(), { count: 1, names: ['Ana'] }, 'one joins');

      await call(url, 'POST', `/rooms/${room_id}/join`, { token: ben, body: {} });
      const benStream = await openStream(url, room_id, ben, streams);
      assert.equal(benStream.status, 200);
      await waitFor(async () => (await inside()).count === 2, 'two joined');
      assert.deepEqual(await inside(), { count: 2, names: ['Ana', 'Ben'] }, 'two join');
      assert.equal(await everywhere(), 2);

      const anaTab2 = await openStream(url, room_id, ana, streams);
      assert.equal(anaTab2.status, 200);
      await new Promise((resolve) => setTimeout(resolve, 50));
      assert.equal((await inside()).count, 2, 'one person in two tabs is counted once');

      anaTab1.req.destroy();
      anaTab2.req.destroy();
      await waitFor(async () => (await inside()).count === 1, 'Ana left');
      assert.deepEqual(await inside(), { count: 1, names: ['Ben'] }, 'one leaves');
      assert.equal(await everywhere(), 1);

      benStream.socket.destroy();
      await waitFor(async () => (await inside()).count === 0, 'Ben dropped');
      assert.deepEqual(await inside(), { count: 0, names: [] }, 'one drops without goodbye');
      assert.equal(await everywhere(), 0);

      const noToken = await call(url, 'GET', `/rooms/${room_id}/snapshot`);
      assert.equal(noToken.status, 403, 'no token, no status');
      assert.equal(noToken.json.snapshot, undefined, 'the presence answer goes only to a caller who may read the status');
    }),
  );
});

test('someone who closes the room is gone from it for everyone, and a reload is not leaving', async () => {
  await withServer(PORT.leaving, async ({ url, streams }) => {
    const created = await call(url, 'POST', '/rooms', {
      body: { host_actor: 'host', invites: ['ana', 'ben'].map((actor_id) => ({ actor_id, acl_mode: 'draw' })) },
    });
    const { room_id, host_token } = created.json;
    const [ana, ben] = ['ana', 'ben'].map((who) => created.json.invites[who].token);
    const listed = async () => (await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).json.snapshot.peers.map((peer) => peer.actor_id);
    const host = await openStream(url, room_id, host_token, streams);
    const told = () => host.text().split('event: ').filter((part) => part.startsWith('peer.left')).length;

    for (const token of [ana, ben]) await call(url, 'POST', `/rooms/${room_id}/join`, { token, body: {} });
    const anaTab = await openStream(url, room_id, ana, streams);
    const benTab = await openStream(url, room_id, ben, streams);
    benTab.req.destroy();
    await openStream(url, room_id, ben, streams); // Ben reloads
    anaTab.req.destroy(); // Ana closes the page

    await waitFor(async () => told() === 1, 'the host is told that Ana left', 9000);
    assert.deepEqual(await listed(), ['host', 'ben']);
    assert.match(host.text(), /peer\.left\ndata: \{"actor_id":"ana"/);

    await openStream(url, room_id, ana, streams);
    assert.deepEqual((await listed()).sort(), ['ana', 'ben', 'host'], 'the same link brings her back');
    assert.equal(told(), 1, 'Ben never left');
  });
});

test('a 24-hour host key stops at once when the host stops the share, and every key is refused after that', async () => {
  await withClock((clock) =>
    withServer(PORT.end, async ({ url, streams }) => {
      const created = await call(url, 'POST', '/rooms', {
        body: { host_actor: 'host', ttl_seconds: DAY_S, invites: [{ actor_id: 'ana', acl_mode: 'draw', display_name: 'Ana', ttl_seconds: DAY_S }] },
      });
      const { room_id, host_token } = created.json;
      const ana = created.json.invites.ana.token;
      const anaStream = await openStream(url, room_id, ana, streams);
      assert.equal(anaStream.status, 200);

      clock.advance(HOUR_MS);
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).status, 200);
      const ended = await call(url, 'DELETE', `/rooms/${room_id}`, { token: host_token });
      assert.equal(ended.status, 200, 'the host stops the share at hour 1');

      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).status, 410, 'host key refused');
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: ana })).status, 410, 'guest key refused');
      assert.equal((await call(url, 'POST', `/rooms/${room_id}/invite`, { token: host_token, body: { actor_id: 'x' } })).status, 410, 'no invites');
      const stream = await call(url, 'GET', `/rooms/${room_id}/events`, { token: ana });
      assert.equal(stream.status, 410, 'no new stream');
      await waitFor(() => anaStream.ended, 'open stream closed by the stop');
    }),
  );
});

test('removing a person ends their long-lived key at once; the host key and the room carry on', async () => {
  await withClock((clock) =>
    withServer(PORT.removal, async ({ url, streams }) => {
      const created = await call(url, 'POST', '/rooms', {
        body: {
          host_actor: 'host',
          ttl_seconds: DAY_S,
          invites: [
            { actor_id: 'ana', acl_mode: 'draw', display_name: 'Ana', ttl_seconds: DAY_S },
            { actor_id: 'ben', acl_mode: 'draw', display_name: 'Ben', ttl_seconds: DAY_S },
          ],
        },
      });
      const { room_id, host_token } = created.json;
      const ana = created.json.invites.ana.token;
      const ben = created.json.invites.ben.token;
      const anaStream = await openStream(url, room_id, ana, streams);
      assert.equal(anaStream.status, 200);

      clock.advance(5 * HOUR_MS);
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: ana })).status, 200, 'Ana holds a key at hour 5');

      const removed = await call(url, 'POST', `/rooms/${room_id}/acl`, {
        token: host_token,
        body: { actor_id: 'ana', revoke: true },
      });
      assert.equal(removed.status, 200, 'host removes Ana');
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: ana })).status, 403, 'Ana is refused at once');
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/events`, { token: ana })).status, 403, 'Ana cannot reconnect');
      await waitFor(() => anaStream.ended, 'Ana stream closed');

      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: ben })).status, 200, 'Ben is unaffected');
      assert.equal((await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token })).status, 200, 'host is unaffected');
    }),
  );
});

/** Opens an event stream and keeps what it is sent, so a test can read the events. */
function openReadingStream(base, roomId, token, streams) {
  return new Promise((resolve) => {
    const req = http.request(
      `${base}/rooms/${roomId}/events`,
      { headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' } },
      (res) => {
        const state = { status: res.statusCode, ended: false, text: '', req };
        res.setEncoding('utf8');
        res.on('data', (chunk) => (state.text += chunk));
        res.on('end', () => (state.ended = true));
        res.on('close', () => (state.ended = true));
        streams.push(state);
        resolve(state);
      },
    );
    req.on('error', () => {});
    req.end();
  });
}

// Real time, not the fake clock: these tests measure how fast a removal takes effect.
async function waitWithin(check, label, ms) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`not true within ${ms} ms: ${label}`);
}

test('a removed person gets nothing after removal, within one second, and the others keep their streams', async () => {
  await withServer(PORT.silence, async ({ url, streams }) => {
    const created = await call(url, 'POST', '/rooms', {
      body: {
        host_actor: 'host',
        ttl_seconds: DAY_S,
        invites: [
          { actor_id: 'ana', acl_mode: 'draw', display_name: 'Ana' },
          { actor_id: 'ben', acl_mode: 'draw', display_name: 'Ben' },
        ],
      },
    });
    const { room_id, host_token } = created.json;
    const anaStream = await openReadingStream(url, room_id, created.json.invites.ana.token, streams);
    const benStream = await openReadingStream(url, room_id, created.json.invites.ben.token, streams);
    await waitWithin(() => anaStream.text.includes('room.snapshot') && benStream.text.includes('room.snapshot'), 'both streams open', 2000);

    const removedAt = Date.now();
    const removed = await call(url, 'POST', `/rooms/${room_id}/acl`, { token: host_token, body: { actor_id: 'ana', revoke: true } });
    assert.equal(removed.status, 200);
    await waitWithin(() => anaStream.ended, 'Ana stream closed by the server', 1000);
    assert.ok(Date.now() - removedAt < 1000, 'Ana stops within one second');

    const mark = anaStream.text.length;
    const published = await call(url, 'POST', `/rooms/${room_id}/surfaces`, {
      token: host_token,
      body: { surface_id: 'screen-1', kind: 'display', title: 'Screen', width: 1440, height: 900 },
    });
    assert.equal(published.status, 201);
    await waitWithin(() => benStream.text.includes('surface.published'), 'Ben gets the new screen', 2000);
    assert.equal(anaStream.text.slice(mark).includes('surface.published'), false, 'Ana is sent nothing after removal');
    assert.equal(benStream.ended, false, 'Ben keeps his stream');
  });
});

test('removing a person takes their screens off the room, and everyone else is told', async () => {
  await withServer(PORT.screens, async ({ url, streams }) => {
    const created = await call(url, 'POST', '/rooms', {
      body: {
        host_actor: 'host',
        ttl_seconds: DAY_S,
        invites: [
          { actor_id: 'ana', acl_mode: 'draw' },
          { actor_id: 'ben', acl_mode: 'draw' },
        ],
      },
    });
    const { room_id, host_token } = created.json;
    const ana = created.json.invites.ana.token;
    const ben = created.json.invites.ben.token;
    const benStream = await openReadingStream(url, room_id, ben, streams);
    await waitWithin(() => benStream.text.includes('room.snapshot'), 'Ben stream open', 2000);

    const shared = await call(url, 'POST', `/rooms/${room_id}/surfaces`, {
      token: ana,
      body: { surface_id: 'ana-screen', kind: 'display', title: 'Ana screen', width: 1440, height: 900 },
    });
    assert.equal(shared.status, 201);
    await waitWithin(() => benStream.text.includes('event: surface.published'), 'Ben sees Ana screen', 2000);

    const removed = await call(url, 'POST', `/rooms/${room_id}/acl`, { token: host_token, body: { actor_id: 'ana', revoke: true } });
    assert.equal(removed.status, 200);
    await waitWithin(() => benStream.text.includes('event: surface.removed\ndata: {"surface_id":"ana-screen"}'), 'Ben is told the screen is gone', 2000);

    const snap = await call(url, 'GET', `/rooms/${room_id}/snapshot`, { token: host_token });
    assert.equal(snap.status, 200);
    assert.equal(snap.json.snapshot.surfaces.some((s) => s.surface_id === 'ana-screen'), false, 'the screen is off the list');
  });
});

test('the app end times, one hour and eight hours, end on time, and the one-day cap holds', async () => {
  await withClock((clock) =>
    withServer(PORT.times, async ({ url }) => {
      const oneHour = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: 3600 } });
      assert.equal(oneHour.status, 201);
      assert.equal(keyLifetimeSeconds(oneHour.json.host_token), 3600);
      clock.advance(3600_000 - 1000);
      assert.equal((await call(url, 'POST', `/rooms/${oneHour.json.room_id}/invite`, { token: oneHour.json.host_token, body: { actor_id: 'a' } })).status, 201, 'one hour: still open at 59:59');
      clock.advance(1000);
      assert.equal((await call(url, 'POST', `/rooms/${oneHour.json.room_id}/invite`, { token: oneHour.json.host_token, body: { actor_id: 'b' } })).status, 410, 'one hour: ended at 1:00');

      clock.advance(HOUR_MS);
      const eightHours = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: 8 * 3600 } });
      assert.equal(eightHours.status, 201);
      assert.equal(keyLifetimeSeconds(eightHours.json.host_token), 8 * 3600);
      clock.advance(8 * HOUR_MS - 1000);
      assert.equal((await call(url, 'DELETE', `/rooms/${eightHours.json.room_id}`, { token: eightHours.json.host_token })).status, 200, 'eight hours: still open at 7:59:59');
      const day = await call(url, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: DAY_S } });
      assert.equal(day.status, 201, 'the one-day cap is accepted');
    }),
  );
});

test('signals accept only bounded single-line names and keep the event stream usable', async () => {
  await withServer(0, async ({ url, streams }) => {
    const created = await call(url, 'POST', '/rooms', {
      body: { host_actor: 'host', invites: [{ actor_id: 'guest', acl_mode: 'draw' }] },
    });
    assert.equal(created.status, 201);
    const { room_id, host_token, invites } = created.json;
    const host = await openStream(url, room_id, host_token, streams);
    const send = body => call(url, 'POST', `/rooms/${room_id}/signal`, { token: invites.guest.token, body });
    for (const field of ['type', 'event']) {
      for (const value of ['', null, 1, [], {}, 'UPPER', '.start', 'a b', 'a\r', 'a\n', 'a'.repeat(65)]) {
        const result = await send({ [field]: value });
        assert.equal(result.status, 400);
        assert.equal(result.json.code, 'INVALID_SIGNAL_TYPE');
      }
    }
    const longest = '0'.repeat(64);
    for (const body of [{ type: longest }, { event: 'voice_state' }, { type: 'video.ready-1' }]) {
      const result = await send(body);
      assert.equal(result.status, 200);
      assert.equal(result.json.delivered, 1);
    }
    await waitFor(() => host.text().includes('event: room.signal.video.ready-1\n'), 'last valid signal');
    const names = host.text().split('\n').filter(line => line.startsWith('event: room.signal.'));
    assert.deepEqual(names, [`event: room.signal.${longest}`, 'event: room.signal.voice_state', 'event: room.signal.video.ready-1']);
  });
});
