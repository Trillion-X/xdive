// tools/share-live-screens-and-surfaces/test/one_link_many_devices.test.mjs
//
// One shared invite link ("Anyone with the link", actor_id: "link") opened by many devices.
// Each visitor gets their own unguessable identity and pass on join, while the host's
// rules for "link" continue to govern everyone who came by it.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { createSignalServer } from '../do-work/signal_server.mjs';
import { DEFAULT_POLICIES } from '../do-work/surface_room.mjs';
import { newPersonKey, signAsPerson } from '../do-work/person_key.mjs';

const START_MS = Date.UTC(2026, 11, 28, 12, 0, 0);

async function withClock(run) {
  const realNow = Date.now;
  let now = START_MS;
  Date.now = () => now;
  const clock = {
    advance(ms) { now += ms; },
    set(ms) { now = ms; },
  };
  try {
    return await run(clock);
  } finally {
    Date.now = realNow;
  }
}

async function withServer(opts, run) {
  if (typeof opts === 'function') {
    run = opts;
    opts = {};
  }
  const signal = createSignalServer(opts);
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  const streams = [];
  try {
    return await run({ signal, url, streams });
  } finally {
    for (const s of streams) {
      try { s.req.destroy(); } catch {}
    }
    await signal.close();
  }
}

async function call(base, method, reqPath, { token = null, body = undefined, cookie = null } = {}) {
  const headers = { 'content-type': 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  if (cookie) headers.cookie = cookie;
  const res = await fetch(`${base}${reqPath}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  const setCookie = res.headers.getSetCookie ? res.headers.getSetCookie() : [];
  return { status: res.status, json, text, setCookie };
}

function cookiePair(setCookies) {
  const first = (setCookies || [])[0];
  return first ? first.split(';')[0] : null;
}

function claimsOf(token) {
  return JSON.parse(Buffer.from(String(token).split('.')[1], 'base64url').toString('utf8'));
}

function openStream(base, roomId, token, streams) {
  return new Promise((resolve) => {
    const req = http.request(
      `${base}/rooms/${encodeURIComponent(roomId)}/events`,
      { headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' } },
      (res) => {
        const events = [];
        let buf = '';
        const state = { status: res.statusCode, ended: false, events, req };
        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          buf += chunk;
          let idx;
          while ((idx = buf.indexOf('\n\n')) !== -1) {
            const block = buf.slice(0, idx);
            buf = buf.slice(idx + 2);
            let name = 'message';
            let dataStr = '';
            for (const line of block.split('\n')) {
              if (line.startsWith('event:')) name = line.slice(6).trim();
              else if (line.startsWith('data:')) dataStr += line.slice(5).trim();
            }
            if (dataStr) {
              try { events.push({ name, data: JSON.parse(dataStr) }); } catch {}
            }
          }
        });
        res.on('end', () => { state.ended = true; });
        res.on('close', () => { state.ended = true; });
        streams.push(state);
        resolve(state);
      },
    );
    req.on('error', () => {});
    req.end();
  });
}

async function waitFor(check, label, ms = 2500) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await check()) return;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error(`timed out waiting for: ${label}`);
}

async function createMacAppRoom(base, { acl = 'draw', ttl_seconds = 3600, shared_visitors = true } = {}) {
  // Mac apps create a room with one default invite whose actor_id is "link".
  // Updated Mac apps announce `shared_visitors: true` so the server knows the host understands `link~...` ids.
  const created = await call(base, 'POST', '/rooms', {
    body: {
      host_actor: 'host-mac',
      display_name: 'Host',
      ttl_seconds,
      ...(shared_visitors ? { shared_visitors: true } : {}),
      invites: [{ actor_id: 'link', acl_mode: acl, ttl_seconds }],
    },
  });
  assert.equal(created.status, 201);
  const { room_id: roomId, host_token: hostToken } = created.json;
  const linkToken = created.json.invites.link.token;
  await call(base, 'POST', `/rooms/${roomId}/surfaces`, {
    token: hostToken,
    body: { surface_id: 'surf-1', kind: 'display', title: 'Main screen', width: 1920, height: 1080, acl_mode: 'draw' },
  });
  return { roomId, hostToken, linkToken };
}

test('three joins with one shared pass are three distinct people beside the host, with plain names and unguessable ids', async () => {
  await withServer(async ({ url }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);

    const j1 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: {} });
    const j2 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: {} });
    const j3 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: {} });

    for (const [n, j] of [[1, j1], [2, j2], [3, j3]]) {
      assert.equal(j.status, 200, `join ${n} succeeds`);
      assert.ok(j.json.token, `join ${n} receives its own pass`);
      assert.notEqual(j.json.token, linkToken, `join ${n} pass is distinct from the shared pass`);
      assert.match(j.json.peer.actor_id, /^link~[A-Za-z0-9_-]{16,}$/, `join ${n} id says which pass it came from and is unguessable`);
      assert.equal(claimsOf(j.json.token).actor_id, j.json.peer.actor_id, `join ${n} pass matches peer.actor_id`);
      assert.equal(claimsOf(j.json.token).via_actor, 'link', `join ${n} pass records its shared pass`);
      assert.equal(claimsOf(j.json.token).is_host, false);
    }

    const ids = new Set([j1.json.peer.actor_id, j2.json.peer.actor_id, j3.json.peer.actor_id]);
    assert.equal(ids.size, 3, 'all three visitors have distinct actor ids');
    assert.deepEqual(
      [j1.json.peer.display_name, j2.json.peer.display_name, j3.json.peer.display_name],
      ['Guest', 'Guest 2', 'Guest 3'],
      'plain guest names tell visitors apart without showing raw ids',
    );

    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    assert.equal(snap.status, 200);
    assert.equal(snap.json.snapshot.peers.length, 4, 'host plus three visitors are all in the room');
  });
});

test('signals (offer, answer, ice) reach only the visitor they are meant for', async () => {
  await withServer(async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);

    const v1 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const v2 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const v3 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;

    const s1 = await openStream(url, roomId, v1.token, streams);
    const s2 = await openStream(url, roomId, v2.token, streams);
    const s3 = await openStream(url, roomId, v3.token, streams);
    await waitFor(
      () => [s1, s2, s3].every((s) => s.events.some((e) => e.name === 'room.snapshot')),
      'all three visitor streams receive initial snapshot',
    );

    const offerTo2 = await call(url, 'POST', `/rooms/${roomId}/offer`, {
      token: hostToken,
      body: { to_actor: v2.peer.actor_id, sdp: { type: 'offer', sdp: 'v=0\r\n' }, conn_id: 'c2', conn_kind: 'p2p' },
    });
    assert.equal(offerTo2.status, 200);
    assert.equal(offerTo2.json.delivered, 1, 'offer for visitor 2 is delivered to exactly one stream');

    const iceFrom1To3 = await call(url, 'POST', `/rooms/${roomId}/ice`, {
      token: v1.token,
      body: { to_actor: v3.peer.actor_id, candidate: { candidate: 'candidate:1 1 UDP 1 127.0.0.1 9999 typ host' } },
    });
    assert.equal(iceFrom1To3.status, 200);
    assert.equal(iceFrom1To3.json.delivered, 1);

    await waitFor(() => s2.events.some((e) => e.name === 'webrtc.offer'), 'visitor 2 receives offer');
    await waitFor(() => s3.events.some((e) => e.name === 'webrtc.ice'), 'visitor 3 receives ice');

    assert.equal(s1.events.filter((e) => e.name === 'webrtc.offer').length, 0, 'visitor 1 did not receive visitor 2 offer');
    assert.equal(s3.events.filter((e) => e.name === 'webrtc.offer').length, 0, 'visitor 3 did not receive visitor 2 offer');
    assert.equal(s2.events.filter((e) => e.name === 'webrtc.ice').length, 0, 'visitor 2 did not receive visitor 3 ice');
    const iceEv = s3.events.find((e) => e.name === 'webrtc.ice');
    assert.equal(iceEv.data.from_actor, v1.peer.actor_id, 'signal carries the sender visitor id');
  });
});

test('a reload with the visitor pass is the same person again, not a second one', async () => {
  await withServer(async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);

    const first = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const second = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const stream1 = await openStream(url, roomId, first.token, streams);
    await waitFor(() => stream1.events.some((e) => e.name === 'room.snapshot'), 'stream1 open');

    // Reload: tab closes stream and calls /join with its saved visitor pass.
    stream1.req.destroy();
    const reloaded = await call(url, 'POST', `/rooms/${roomId}/join`, { token: first.token, body: {} });
    assert.equal(reloaded.status, 200);
    assert.equal(reloaded.json.peer.actor_id, first.peer.actor_id, 'reload keeps the same actor id');
    assert.equal(reloaded.json.peer.display_name, first.peer.display_name, 'reload keeps the same display name');
    assert.notEqual(reloaded.json.peer.session_id, first.peer.session_id, 'reload gets a fresh session id');
    assert.equal(reloaded.json.token, undefined, 'reload does not mint a duplicate visitor pass');

    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    assert.equal(snap.json.snapshot.peers.length, 3, 'still host + 2 visitors, not 3 visitors');
    assert.ok(snap.json.snapshot.peers.some((p) => p.actor_id === second.peer.actor_id));
  });
});

test('host ACL changes for "link" reach all visitors at once, and a visitor cannot exceed or outlive the shared pass', async () => {
  await withClock(async (clock) => {
    await withServer(async ({ url, streams }) => {
      const { roomId, hostToken, linkToken } = await createMacAppRoom(url, { acl: 'draw', ttl_seconds: 300 });
      const linkExp = claimsOf(linkToken).exp;

      clock.advance(120_000);
      const v1 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
      const v2 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
      assert.ok(claimsOf(v1.token).exp <= linkExp, 'visitor pass never outlives the shared pass');

      const s1 = await openStream(url, roomId, v1.token, streams);
      const s2 = await openStream(url, roomId, v2.token, streams);
      await waitFor(() => s1.events.length > 0 && s2.events.length > 0, 'both streams open');

      // Both can draw initially.
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/draw`, {
        token: v1.token, body: { kind: 'circle', surface_id: 'surf-1', u: 0.5, v: 0.5, radius_norm: 0.05 },
      })).status, 200);

      // Host changes "link" to view-only: reaches all visitors already inside at once.
      const downgrade = await call(url, 'POST', `/rooms/${roomId}/acl`, {
        token: hostToken,
        body: { actor_id: 'link', acl_mode: 'view' },
      });
      assert.equal(downgrade.status, 200);

      await waitFor(
        () => s1.events.some((e) => e.name === 'acl.updated' && e.data.actor_id === v1.peer.actor_id && e.data.acl_mode === 'view')
          && s2.events.some((e) => e.name === 'acl.updated' && e.data.actor_id === v2.peer.actor_id && e.data.acl_mode === 'view'),
        'both visitors notified of view-only downgrade',
      );

      for (const v of [v1, v2]) {
        const res = await call(url, 'POST', `/rooms/${roomId}/draw`, {
          token: v.token, body: { kind: 'circle', surface_id: 'surf-1', u: 0.4, v: 0.4, radius_norm: 0.05 },
        });
        assert.equal(res.status, 403, 'visitor cannot draw after link downgraded to view');
      }

      // A visitor joining after the downgrade also gets view.
      const v3 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
      assert.equal(v3.peer.acl_mode, 'view');

      // Even if host tries to grant v1 higher rights than "link", v1 cannot exceed "link".
      const tryEscalate = await call(url, 'POST', `/rooms/${roomId}/acl`, {
        token: hostToken,
        body: { actor_id: v1.peer.actor_id, acl_mode: 'draw' },
      });
      assert.equal(tryEscalate.status, 200);
      assert.equal(tryEscalate.json.acl_mode, 'view', 'visitor rights are capped at the shared pass');
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/draw`, {
        token: v1.token, body: { kind: 'circle', surface_id: 'surf-1', u: 0.3, v: 0.3, radius_norm: 0.05 },
      })).status, 403);

      // Host upgrades "link" back to draw: all visitors regain draw.
      const upgrade = await call(url, 'POST', `/rooms/${roomId}/acl`, {
        token: hostToken,
        body: { actor_id: 'link', acl_mode: 'draw' },
      });
      assert.equal(upgrade.status, 200);
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/draw`, {
        token: v2.token, body: { kind: 'circle', surface_id: 'surf-1', u: 0.5, v: 0.5, radius_norm: 0.05 },
      })).status, 200);

      // Once the shared pass expires, the visitor pass is expired too (past clock skew).
      clock.set((linkExp + 120) * 1000);
      const afterExp = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v1.token });
      assert.ok([403, 410].includes(afterExp.status), `visitor pass refused after shared pass expiry (got ${afterExp.status})`);
    });
  });
});

test('removing one visitor keeps the others and blocks rejoin; removing "link" ends every visitor at once', async () => {
  await withServer(async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const key1 = await newPersonKey();
    const joinSig1 = await signAsPerson(key1, 'join', [roomId, claimsOf(linkToken).jti]);

    const r1 = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, person_key: key1.publicKey, person_sig: joinSig1 },
    });
    const v1 = r1.json;
    const v1Cookie = cookiePair(r1.setCookie);
    assert.ok(v1Cookie, 'server sets a per-room visitor cookie on shared-link join');

    const v2 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const v3 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;

    const s1 = await openStream(url, roomId, v1.token, streams);
    const s2 = await openStream(url, roomId, v2.token, streams);
    const s3 = await openStream(url, roomId, v3.token, streams);
    await waitFor(() => [s1, s2, s3].every((s) => s.events.length > 0), 'all streams open');

    // Remove only visitor 1.
    const kick1 = await call(url, 'POST', `/rooms/${roomId}/acl`, {
      token: hostToken,
      body: { actor_id: v1.peer.actor_id, revoke: true },
    });
    assert.equal(kick1.status, 200);
    await waitFor(() => s1.ended, 'visitor 1 stream closes');
    await waitFor(
      () => s2.events.some((e) => e.name === 'acl.updated' && e.data.actor_id === v1.peer.actor_id && e.data.revoked === true),
      'visitor 2 hears visitor 1 was removed',
    );
    assert.equal(s2.ended, false, 'visitor 2 stays in the room');
    assert.equal(s3.ended, false, 'visitor 3 stays in the room');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v1.token })).status, 403, 'visitor 1 pass is refused');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v2.token })).status, 200, 'visitor 2 still works');

    // Visitor 1 cannot just rejoin with the same link via their cookie or their person key.
    const rejoinByCookie = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      cookie: v1Cookie,
      body: { visitor_pass: true },
    });
    assert.equal(rejoinByCookie.status, 403, 'removed visitor cannot rejoin with same cookie');

    const rejoinByKey = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, person_key: key1.publicKey, person_sig: joinSig1 },
    });
    assert.equal(rejoinByKey.status, 403, 'removed visitor cannot rejoin with same person key');

    // A brand-new visitor 4 can still join via "link".
    const v4 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(v4.status, 200, 'another person can still join with the link');

    // Now host revokes "link": everyone who came by it is removed at once.
    const kickAll = await call(url, 'POST', `/rooms/${roomId}/acl`, {
      token: hostToken,
      body: { actor_id: 'link', revoke: true },
    });
    assert.equal(kickAll.status, 200);
    await waitFor(() => s2.ended && s3.ended, 'all remaining visitor streams close');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v2.token })).status, 403);
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v3.token })).status, 403);
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v4.json.token })).status, 403);
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: {} })).status, 403);
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken })).status, 200, 'host is unaffected');
  });
});

test('compatibility: an older page that ignores the new pass works as today, even alongside a newer page', async () => {
  await withServer(async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const hostStream = await openStream(url, roomId, hostToken, streams);
    await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');

    // Older page opens /events with raw linkToken before /join, calls /join with {}, and ignores joined.token.
    const oldStream = await openStream(url, roomId, linkToken, streams);
    await waitFor(() => oldStream.events.some((e) => e.name === 'room.snapshot'), 'old page stream open');
    const oldJoin = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: {} });
    assert.equal(oldJoin.status, 200);
    const oldActorId = oldJoin.json.peer.actor_id;

    // A newer page joins the same room with the same link and uses its own visitor pass.
    const newJoin = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const newStream = await openStream(url, roomId, newJoin.token, streams);
    await waitFor(() => newStream.events.some((e) => e.name === 'room.snapshot'), 'new page stream open');
    assert.notEqual(newJoin.peer.actor_id, oldActorId);

    // Older page sends an offer using the original linkToken (ignoring joined.token): from_actor matches oldActorId!
    const offerFromOld = await call(url, 'POST', `/rooms/${roomId}/offer`, {
      token: linkToken,
      body: { to_actor: 'host-mac', sdp: { type: 'offer', sdp: 'v=0\r\n' }, conn_id: 'old-c1', conn_kind: 'p2p' },
    });
    assert.equal(offerFromOld.status, 200);
    assert.equal(offerFromOld.json.delivered, 1);
    await waitFor(() => hostStream.events.some((e) => e.name === 'webrtc.offer' && e.data.conn_id === 'old-c1'), 'host gets old page offer');
    const received = hostStream.events.find((e) => e.name === 'webrtc.offer' && e.data.conn_id === 'old-c1');
    assert.equal(received.data.from_actor, oldActorId, 'older page signal carries the same actor_id it received from join');

    // Host sends answer back to oldActorId: reaches oldStream, NOT newStream.
    const ansToOld = await call(url, 'POST', `/rooms/${roomId}/answer`, {
      token: hostToken,
      body: { to_actor: oldActorId, sdp: { type: 'answer', sdp: 'v=0\r\n' }, conn_id: 'old-c1', conn_kind: 'p2p' },
    });
    assert.equal(ansToOld.status, 200);
    assert.equal(ansToOld.json.delivered, 1, 'answer for older page is delivered to its stream');
    await waitFor(() => oldStream.events.some((e) => e.name === 'webrtc.answer' && e.data.conn_id === 'old-c1'), 'old page receives answer');
    assert.equal(newStream.events.filter((e) => e.name === 'webrtc.answer').length, 0, 'new page did not receive old page answer');

    // Older page can draw using the original linkToken.
    const oldDraw = await call(url, 'POST', `/rooms/${roomId}/draw`, {
      token: linkToken,
      body: { kind: 'circle', surface_id: 'surf-1', u: 0.2, v: 0.2, radius_norm: 0.05 },
    });
    assert.equal(oldDraw.status, 200);
    assert.equal(oldDraw.json.event.actor_id, oldActorId);
  });
});

test('a visitor cannot choose somebody else\'s id, impersonate the host, or reuse a visitor pass as a shared pass', async () => {
  await withServer(async ({ url }) => {
    const { roomId, linkToken } = await createMacAppRoom(url, { acl: 'view' });

    const hostile = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: {
        actor_id: 'host-mac',
        peer_actor: 'host-mac',
        via_actor: 'host-mac',
        is_host: true,
        acl_mode: 'control',
        display_name: 'host@example.com',
      },
    });
    assert.equal(hostile.status, 200);
    assert.notEqual(hostile.json.peer.actor_id, 'host-mac');
    assert.match(hostile.json.peer.actor_id, /^link~/);
    assert.equal(hostile.json.peer.is_host, false);
    assert.equal(hostile.json.peer.acl_mode, 'view');
    assert.equal(hostile.json.peer.display_name, 'Guest', 'email-like display_name is dropped');

    // A visitor pass cannot mint another visitor.
    const again = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: hostile.json.token,
      body: { actor_id: 'someone-else' },
    });
    assert.equal(again.status, 200);
    assert.equal(again.json.peer.actor_id, hostile.json.peer.actor_id, 'visitor pass cannot spawn a new identity');
    assert.equal(again.json.token, undefined);

    // Forged person_sig on join is refused.
    const key = await newPersonKey();
    const badSig = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { person_key: key.publicKey, person_sig: 'A'.repeat(86) },
    });
    assert.equal(badSig.status, 403);
  });
});

test('a shared link enforces a per-room visitor limit while reloads of existing visitors still succeed', async () => {
  assert.ok(Number.isInteger(DEFAULT_POLICIES.token_defaults.max_visitors_per_shared_link) && DEFAULT_POLICIES.token_defaults.max_visitors_per_shared_link > 0,
    'surface-policies.json defines max_visitors_per_shared_link');

  const tightPolicy = structuredClone(DEFAULT_POLICIES);
  tightPolicy.token_defaults.max_visitors_per_shared_link = 3;

  await withServer({ policy: tightPolicy }, async ({ url }) => {
    const { roomId, linkToken } = await createMacAppRoom(url);
    const visitors = [];
    for (let i = 0; i < 3; i += 1) {
      const r = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
      assert.equal(r.status, 200, `visitor ${i + 1} admitted`);
      visitors.push(r.json);
    }
    const fourth = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(fourth.status, 429, '4th visitor refused at the link limit');
    assert.equal(fourth.json.code, 'VISITOR_LIMIT');

    // Existing visitor reloading does not count as a new visitor.
    const reload = await call(url, 'POST', `/rooms/${roomId}/join`, { token: visitors[0].token, body: {} });
    assert.equal(reload.status, 200, 'existing visitor can still reload at the limit');
    assert.equal(reload.json.peer.actor_id, visitors[0].peer.actor_id);
  });
});

test('server restart preserves shared-link visitors, numbering, and removals', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-one-link-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  let roomId;
  let hostToken;
  let linkToken;
  let v1;
  let v1Cookie;
  let v2;

  await withServer({ env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url }) => {
    ({ roomId, hostToken, linkToken } = await createMacAppRoom(url));
    const r1 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    v1 = r1.json;
    v1Cookie = cookiePair(r1.setCookie);
    v2 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/acl`, {
      token: hostToken, body: { actor_id: v1.peer.actor_id, revoke: true },
    })).status, 200);
  });

  // Fresh server loading the kept room from disk.
  await withServer({ env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url }) => {
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v1.token })).status, 403, 'removed visitor stays out');
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken, cookie: v1Cookie, body: { visitor_pass: true },
    })).status, 403, 'removed visitor cookie stays banned after restart');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: v2.token })).status, 200, 'kept visitor still works');
    const v3 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(v3.status, 200);
    assert.equal(v3.json.peer.display_name, 'Guest 3', 'guest numbering continues after restart');
  });
});

test('in-place upgrade: a room persisted by an older server keeps its existing "link" guest and behaves as before for older hosts', async () => {
  await withServer(async ({ signal, url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url, { shared_visitors: false });
    const room = signal.rooms.get(roomId);
    // Simulate a room restored from an older server: no shared-visitor fields, and a guest already inside as "link".
    const oldKept = room.toKeep();
    for (const key of ['shared_visitors_enabled', 'shared_visitors', 'shared_guest_seq', 'shared_base_acl', 'visitor_parents', 'visitor_clients', 'visitor_person_keys', 'visitor_by_visit', 'revoked_clients', 'revoked_person_keys', 'legacy_shared_actor', 'unbound_visitors']) {
      delete oldKept[key];
    }
    oldKept.peers.set('link', {
      actor_id: 'link', actor_kind: 'person', computer_id: 'old-device', display_name: null,
      session_id: 'old-sess', acl_mode: 'draw', is_host: false, active_surface_id: 'surf-1', joined_at: Date.now(),
    });
    const restored = room.constructor.fromKept(oldKept, room.policy);
    signal.rooms.set(roomId, restored);

    // Existing guest reconnects their event stream with the old linkToken (no new join).
    const existingStream = await openStream(url, roomId, linkToken, streams);
    await waitFor(() => existingStream.events.some((e) => e.name === 'room.snapshot'), 'existing guest reconnects');

    // Because this room was opened by an older host without shared_visitors, a new join stays "link" (no link~... id).
    const newcomer = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    assert.equal(newcomer.peer.actor_id, 'link', 'older-host room keeps actor_id "link" as before');
    assert.equal(newcomer.token, undefined, 'older-host room does not mint a visitor pass');
    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    assert.deepEqual(snap.json.snapshot.peers.map((p) => p.actor_id).sort(), ['host-mac', 'link']);

    // Revoking "link" removes the guest and closes their stream.
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/acl`, { token: hostToken, body: { actor_id: 'link', revoke: true } })).status, 200);
    await waitFor(() => existingStream.ended, 'pre-upgrade guest stream closed on link revoke');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: linkToken })).status, 403);
  });
});

test('older Mac apps that host: rooms without shared_visitors behave as before, rooms with shared_visitors admit three devices, both survive restart', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-older-host-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  let oldRoomId;
  let oldLinkToken;
  let newRoomId;
  let newLinkToken;

  await withServer({ env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url }) => {
    // Room opened by an older Mac app: omits shared_visitors.
    const oldRoom = await createMacAppRoom(url, { shared_visitors: false });
    oldRoomId = oldRoom.roomId;
    oldLinkToken = oldRoom.linkToken;

    const o1 = await call(url, 'POST', `/rooms/${oldRoomId}/join`, { token: oldLinkToken, body: { visitor_pass: true } });
    const o2 = await call(url, 'POST', `/rooms/${oldRoomId}/join`, { token: oldLinkToken, body: { visitor_pass: true } });
    assert.equal(o1.status, 200);
    assert.equal(o2.status, 200);
    assert.equal(o1.json.peer.actor_id, 'link', 'older host room keeps actor_id "link"');
    assert.equal(o2.json.peer.actor_id, 'link', 'second join in older host room stays "link"');
    assert.equal(o1.json.token, undefined, 'older host room hands back no visitor pass');
    assert.equal(o2.json.token, undefined);
    const oldSnap = await call(url, 'GET', `/rooms/${oldRoomId}/snapshot`, { token: oldRoom.hostToken });
    assert.equal(oldSnap.json.snapshot.peers.length, 2, 'older host room has only host + link');

    // Room opened by an updated Mac app: sets shared_visitors: true.
    const newRoom = await createMacAppRoom(url, { shared_visitors: true });
    newRoomId = newRoom.roomId;
    newLinkToken = newRoom.linkToken;

    const n1 = await call(url, 'POST', `/rooms/${newRoomId}/join`, { token: newLinkToken, body: { visitor_pass: true } });
    const n2 = await call(url, 'POST', `/rooms/${newRoomId}/join`, { token: newLinkToken, body: { visitor_pass: true } });
    const n3 = await call(url, 'POST', `/rooms/${newRoomId}/join`, { token: newLinkToken, body: { visitor_pass: true } });
    assert.equal(new Set([n1.json.peer.actor_id, n2.json.peer.actor_id, n3.json.peer.actor_id]).size, 3);
    assert.ok(n1.json.token && n2.json.token && n3.json.token);
  });

  // After a server restart, both rooms remember whether their host understands visitor ids.
  await withServer({ env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url }) => {
    const oldAfter = await call(url, 'POST', `/rooms/${oldRoomId}/join`, { token: oldLinkToken, body: { visitor_pass: true } });
    assert.equal(oldAfter.status, 200);
    assert.equal(oldAfter.json.peer.actor_id, 'link', 'older host room stays legacy after server restart');
    assert.equal(oldAfter.json.token, undefined);

    const newAfter = await call(url, 'POST', `/rooms/${newRoomId}/join`, { token: newLinkToken, body: { visitor_pass: true } });
    assert.equal(newAfter.status, 200);
    assert.match(newAfter.json.peer.actor_id, /^link~/, 'updated host room still mints visitor ids after server restart');
    assert.ok(newAfter.json.token);
  });
});

test('a lost answer to join: retrying with the same visit_id returns the same visitor, and a visitor whose stream never opens goes away and frees its place', async () => {
  const fastPolicy = structuredClone(DEFAULT_POLICIES);
  fastPolicy.token_defaults.max_visitors_per_shared_link = 2;
  fastPolicy.token_defaults.unattached_visitor_ms = 600;

  await withServer({ policy: fastPolicy }, async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const hostStream = await openStream(url, roomId, hostToken, streams);
    await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');

    const visitId = 'visit-id-lost-answer-0001';
    const first = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, visit_id: visitId },
    });
    assert.equal(first.status, 200);

    // The client never received the first answer (and therefore has no cookie yet) and retries with the same visit_id.
    const retry = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, visit_id: visitId },
    });
    assert.equal(retry.status, 200);
    assert.equal(retry.json.peer.actor_id, first.json.peer.actor_id, 'retry with same visit_id returns the same visitor');
    assert.equal(retry.json.peer.display_name, first.json.peer.display_name, 'retry keeps the same guest name');
    assert.ok(retry.json.token, 'retry still returns a working visitor pass');

    // Open a stream for this visitor so it stays.
    const s1 = await openStream(url, roomId, retry.json.token, streams);
    await waitFor(() => s1.events.some((e) => e.name === 'room.snapshot'), 'visitor 1 stream open');

    // A second visitor joins (fills the limit of 2) but NEVER opens its event stream.
    const ghost = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, visit_id: 'visit-id-ghost-never-opens' },
    });
    assert.equal(ghost.status, 200);

    // Immediately, a third visitor is refused because the room is at limit 2.
    const blocked = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, visit_id: 'visit-id-third-too-soon' },
    });
    assert.equal(blocked.status, 429);

    // After unattached_visitor_ms, the ghost goes away, host hears peer.left, and the place is free again.
    await waitFor(
      () => hostStream.events.some((e) => e.name === 'peer.left' && e.data.actor_id === ghost.json.peer.actor_id),
      'host hears unattached ghost visitor left',
    );
    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    assert.equal(snap.json.snapshot.peers.some((p) => p.actor_id === ghost.json.peer.actor_id), false, 'ghost removed from snapshot');
    assert.equal(snap.json.snapshot.peers.some((p) => p.actor_id === first.json.peer.actor_id), true, 'connected visitor stays');

    const third = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      body: { visitor_pass: true, visit_id: 'visit-id-third-after-cleanup' },
    });
    assert.equal(third.status, 200, 'freed place admits a new visitor');
  });
});

test('visitor limit counts active and recently-left visitors; long-gone and individually removed visitors free their places without letting removed ones back', async () => {
  await withClock(async (clock) => {
    const tightPolicy = structuredClone(DEFAULT_POLICIES);
    tightPolicy.token_defaults.max_visitors_per_shared_link = 2;
    tightPolicy.token_defaults.unattached_visitor_ms = 10_000;
    tightPolicy.token_defaults.left_visitor_grace_ms = 30_000;

    await withServer({ policy: tightPolicy }, async ({ signal, url, streams }) => {
      const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
      const key1 = await newPersonKey();
      const sig1 = await signAsPerson(key1, 'join', [roomId, claimsOf(linkToken).jti]);

      const r1 = await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken,
        body: { visitor_pass: true, person_key: key1.publicKey, person_sig: sig1 },
      });
      const v1 = r1.json;
      const v1Cookie = cookiePair(r1.setCookie);
      const s1 = await openStream(url, roomId, v1.token, streams);
      await waitFor(() => s1.events.some((e) => e.name === 'room.snapshot'), 's1 open');

      const v2 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
      const s2 = await openStream(url, roomId, v2.token, streams);
      await waitFor(() => s2.events.some((e) => e.name === 'room.snapshot'), 's2 open');

      // Full at 2.
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).status, 429);

      // Host removes visitor 1: frees a place immediately, while visitor 1 stays banned.
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/acl`, {
        token: hostToken, body: { actor_id: v1.peer.actor_id, revoke: true },
      })).status, 200);
      await waitFor(() => s1.ended, 'v1 stream ended');

      // Visitor 1 still cannot come back by token, cookie, or person key.
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: v1.token, body: {} })).status, 403);
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, cookie: v1Cookie, body: { visitor_pass: true } })).status, 403);
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken, body: { visitor_pass: true, person_key: key1.publicKey, person_sig: sig1 },
      })).status, 403);

      // A new visitor 3 takes the freed place.
      const v3 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
      assert.ok(v3.peer?.actor_id, 'new visitor takes place freed by removal');
      const s3 = await openStream(url, roomId, v3.token, streams);
      await waitFor(() => s3.events.some((e) => e.name === 'room.snapshot'), 's3 open');

      // Full again at 2 (v2 + v3).
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).status, 429);

      // Simulate visitor 2 leaving: markLeft transitions it to gone at now_ms.
      s2.req.destroy();
      const room = signal.rooms.get(roomId);
      room.markPeerGone(v2.peer.actor_id, { now_ms: Date.now() });

      // Within grace period (10s < 30s): v2's place is still held so v2 can come back, and a 4th visitor is still refused.
      clock.advance(10_000);
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).status, 429, 'recently left visitor still holds their place');

      // Past grace period (+25s -> 35s >= 30s): v2 is long gone, their place is freed for visitor 4.
      clock.advance(25_000);
      const v4 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
      assert.equal(v4.status, 200, 'long-gone visitor frees their place');
      // And visitor 1 is STILL banned even after time passes and slots free up.
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken, cookie: v1Cookie, body: { visitor_pass: true },
      })).status, 403, 'removed visitor stays banned even when places are free');
      assert.equal((await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken, body: { visitor_pass: true, person_key: key1.publicKey, person_sig: sig1 },
      })).status, 403, 'removed visitor person key stays banned even when places are free');
    });
  });
});

test('adversarial: two tabs sharing one browser cookie are two people; revoking one keeps the other; scope, tampering and log hygiene hold', async () => {
  const logs = [];
  await withServer({ onRequestLog: (entry) => logs.push(entry) }, async ({ url }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);

    // Tab 1 joins and receives a browser cookie; Tab 2 joins with that SAME cookie: still two distinct people.
    const r1 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    const browserCookie = cookiePair(r1.setCookie);
    assert.ok(browserCookie);
    const r2 = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: linkToken,
      cookie: browserCookie,
      body: { visitor_pass: true },
    });
    assert.equal(r2.status, 200);
    assert.notEqual(r1.json.peer.actor_id, r2.json.peer.actor_id, 'two tabs in one browser are two people');
    assert.deepEqual([r1.json.peer.display_name, r2.json.peer.display_name], ['Guest', 'Guest 2']);

    // Both publish surfaces; removing Tab 1 removes only Tab 1's surface and lets Tab 2 stay and reload.
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/surfaces`, {
      token: r1.json.token, body: { surface_id: 'surf-v1', kind: 'display', title: 'V1 screen', width: 1280, height: 720 },
    })).status, 201);
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/surfaces`, {
      token: r2.json.token, body: { surface_id: 'surf-v2', kind: 'display', title: 'V2 screen', width: 1280, height: 720 },
    })).status, 201);

    assert.equal((await call(url, 'POST', `/rooms/${roomId}/acl`, {
      token: hostToken, body: { actor_id: r1.json.peer.actor_id, revoke: true },
    })).status, 200);

    const snap = (await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken })).json.snapshot;
    assert.equal(snap.surfaces.some((s) => s.surface_id === 'surf-v1'), false, 'removed visitor surface is gone');
    assert.equal(snap.surfaces.some((s) => s.surface_id === 'surf-v2'), true, 'other visitor surface stays');

    // Tab 2 can reload with its own visitor pass even though the shared browser cookie was banned for new joins.
    const tab2Reload = await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: r2.json.token, cookie: browserCookie, body: {},
    });
    assert.equal(tab2Reload.status, 200, 'tab 2 can reload with its own visitor pass');
    assert.equal(tab2Reload.json.peer.actor_id, r2.json.peer.actor_id);

    // Tab 1 cannot escalate to host actions, and a 1-character tampered visitor token is refused.
    for (const [method, reqPath, body] of [
      ['POST', `/rooms/${roomId}/acl`, { actor_id: r2.json.peer.actor_id, revoke: true }],
      ['POST', `/rooms/${roomId}/invite`, { actor_id: 'evil', acl_mode: 'control' }],
      ['DELETE', `/rooms/${roomId}`, undefined],
    ]) {
      assert.equal((await call(url, method, reqPath, { token: r2.json.token, body })).status, 403, `visitor cannot ${method} ${reqPath}`);
    }
    // Not the last character: a signature leaves spare bits in it, and changing only those is the same pass.
    const at = r2.json.token.length - 10;
    const tampered = `${r2.json.token.slice(0, at)}${r2.json.token[at] === 'A' ? 'B' : 'A'}${r2.json.token.slice(at + 1)}`;
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: tampered })).status, 403, 'tampered visitor pass is refused');

    // Surface scope on a shared pass is inherited by its visitors and cannot be bypassed.
    const scopedInvite = await call(url, 'POST', `/rooms/${roomId}/invite`, {
      token: hostToken,
      body: { actor_id: 'scoped-team', shared: true, acl_mode: 'draw', allowed_surfaces: ['surf-1'] },
    });
    assert.equal(scopedInvite.status, 201);
    const scopedVisitor = (await call(url, 'POST', `/rooms/${roomId}/join`, {
      token: scopedInvite.json.token, body: { visitor_pass: true },
    })).json;
    assert.match(scopedVisitor.peer.actor_id, /^scoped-team~/);
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/draw`, {
      token: scopedVisitor.token, body: { kind: 'circle', surface_id: 'surf-1', u: 0.5, v: 0.5, radius_norm: 0.05 },
    })).status, 200);
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/draw`, {
      token: scopedVisitor.token, body: { kind: 'circle', surface_id: 'surf-v2', u: 0.5, v: 0.5, radius_norm: 0.05 },
    })).status, 403, 'visitor cannot access a surface outside the shared pass scope');

    // Zero secrets in request logs.
    const serializedLogs = JSON.stringify(logs);
    for (const secret of [linkToken, r1.json.token, r2.json.token, browserCookie]) {
      assert.equal(serializedLogs.includes(secret), false, 'no token or cookie ever appears in server request logs');
    }
  });
});

test('returning visitor whose new session never opens a stream is cleaned up and frees its place', async () => {
  const fastPolicy = structuredClone(DEFAULT_POLICIES);
  fastPolicy.token_defaults.max_visitors_per_shared_link = 1;
  fastPolicy.token_defaults.unattached_visitor_ms = 120;

  await withServer({ policy: fastPolicy }, async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const hostStream = await openStream(url, roomId, hostToken, streams);
    await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');

    // Visitor 1 joins and opens its stream (first visit was connected).
    const v1 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const s1 = await openStream(url, roomId, v1.token, streams);
    await waitFor(() => s1.events.some((e) => e.name === 'room.snapshot'), 'v1 stream open');

    // Visitor 1's old stream closes, then visitor 1 starts a new session via /join with its visitor pass,
    // and NEVER opens /events for this new session.
    s1.req.destroy();
    await new Promise((r) => setTimeout(r, 40));
    const rejoin = await call(url, 'POST', `/rooms/${roomId}/join`, { token: v1.token, body: {} });
    assert.equal(rejoin.status, 200);
    const newSessionId = rejoin.json.peer.session_id;
    assert.notEqual(newSessionId, v1.peer.session_id);

    // After unattached_visitor_ms, the unattached new session is cleaned up, host hears peer.left, and the slot frees.
    await waitFor(
      () => hostStream.events.some((e) => e.name === 'peer.left' && e.data.actor_id === v1.peer.actor_id && e.data.session_id === newSessionId),
      'host hears returning visitor new session left when its stream never opened',
      1500,
    );
    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    assert.equal(snap.json.snapshot.peers.some((p) => p.actor_id === v1.peer.actor_id), false, 'unattached returning visitor removed');

    const v2 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(v2.status, 200, 'freed place admits a new visitor');
  });
});

test('join retry window outlasts the page 20s timeout, and synchronous unattached cleanup notifies the room', async () => {
  assert.ok(
    DEFAULT_POLICIES.token_defaults.unattached_visitor_ms > 20_000,
    `unattached_visitor_ms (${DEFAULT_POLICIES.token_defaults.unattached_visitor_ms}) must exceed viewer.js 20s timeout`,
  );

  await withClock(async (clock) => {
    await withServer(async ({ url, streams }) => {
      const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
      const hostStream = await openStream(url, roomId, hostToken, streams);
      await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');

      // Retry after 21 s (past old 15 s and past the page's 20 s timeout) still returns the same guest.
      const visitId = 'visit-retry-past-20s-timeout';
      const first = await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken,
        body: { visitor_pass: true, visit_id: visitId },
      });
      assert.equal(first.status, 200);
      clock.advance(21_000);
      const retry = await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken,
        body: { visitor_pass: true, visit_id: visitId },
      });
      assert.equal(retry.status, 200);
      assert.equal(retry.json.peer.actor_id, first.json.peer.actor_id, 'retry at 21s gets the same visitor');
      assert.equal(retry.json.peer.display_name, first.json.peer.display_name);

      // Now advance past the full unattached_visitor_ms without any timer firing: the next join cleans up the first
      // synchronously and MUST emit peer.left for the first before/with the second arrival.
      clock.advance(DEFAULT_POLICIES.token_defaults.unattached_visitor_ms + 5_000);
      const second = await call(url, 'POST', `/rooms/${roomId}/join`, {
        token: linkToken,
        body: { visitor_pass: true, visit_id: visitId },
      });
      assert.equal(second.status, 200);
      assert.notEqual(second.json.peer.actor_id, first.json.peer.actor_id);

      await waitFor(
        () => hostStream.events.some((e) => e.name === 'peer.left' && e.data.actor_id === first.json.peer.actor_id),
        'host receives peer.left when join synchronously prunes an expired unattached visitor',
      );
    });
  });
});

test('server restart keeps a connected guest as opened and preserves its session_id during restart grace', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-restart-session-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  const fastPolicy = structuredClone(DEFAULT_POLICIES);
  fastPolicy.token_defaults.unattached_visitor_ms = 120;
  fastPolicy.token_defaults.max_visitors_per_shared_link = 2;

  let roomId;
  let hostToken;
  let linkToken;
  let v1;

  await withServer({ policy: fastPolicy, env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url, streams }) => {
    ({ roomId, hostToken, linkToken } = await createMacAppRoom(url));
    v1 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const s1 = await openStream(url, roomId, v1.token, streams);
    await waitFor(() => s1.events.some((e) => e.name === 'room.snapshot'), 'v1 stream opened before restart');
    // Wait longer than unattached_visitor_ms so an unpersisted stream_opened would look expired after restart.
    await new Promise((r) => setTimeout(r, 180));
  });

  // Server restarts from disk.
  await withServer({ policy: fastPolicy, env: { ...process.env, STATE_DIRECTORY: dir } }, async ({ url, streams }) => {
    // Another guest joins right after restart, BEFORE v1 has reconnected its stream: must not prune v1.
    const v2 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(v2.status, 200);

    // v1 reconnects its stream within the restart grace period: its session_id must NOT change.
    const s1After = await openStream(url, roomId, v1.token, streams);
    await waitFor(() => s1After.events.some((e) => e.name === 'room.snapshot'), 'v1 stream reopens after restart');
    const snap = s1After.events.find((e) => e.name === 'room.snapshot').data;
    const me = snap.peers.find((p) => p.actor_id === v1.peer.actor_id);
    assert.ok(me, 'v1 is still in the room after restart');
    assert.equal(me.session_id, v1.peer.session_id, 'v1 keeps the exact same session_id across server restart');

    // Room is still at limit 2 (v1 + v2), so a 3rd visitor is refused.
    const v3 = await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } });
    assert.equal(v3.status, 429, 'v1 slot was respected during restart grace');
    void hostToken;
  });
});

test('a stream that comes back cancels older disconnect timers so a later break gets the full 5s grace', { timeout: 20000 }, async () => {
  await withServer(async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const hostStream = await openStream(url, roomId, hostToken, streams);
    await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');

    const v1 = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    const s1 = await openStream(url, roomId, v1.token, streams);
    await waitFor(() => s1.events.some((e) => e.name === 'room.snapshot'), 'stream 1 open');

    // Break 1 at t = 0: arms a 5s disconnect timer.
    const tBreak1 = Date.now();
    s1.req.destroy();

    // Stream 2 comes back at t = 2.0s: must cancel Break 1's timer.
    await new Promise((r) => setTimeout(r, 2000));
    const s2 = await openStream(url, roomId, v1.token, streams);
    await waitFor(() => s2.events.some((e) => e.name === 'room.snapshot'), 'stream 2 open');

    // Break 2 at t = 3.7s: should get a fresh 5s grace (until ~8.7s), NOT fire at t = 5.0s (1.3s later).
    await new Promise((r) => setTimeout(r, 1700));
    const tBreak2 = Date.now();
    s2.req.destroy();

    // At t = 5.5s (1.8s after Break 2, 0.5s past Break 1's old 5s mark), v1 must NOT have been announced left.
    const waitPastOldTimer = Math.max(0, tBreak1 + 5600 - Date.now());
    await new Promise((r) => setTimeout(r, waitPastOldTimer));
    const earlyLeft = hostStream.events.filter((e) => e.name === 'peer.left' && e.data.actor_id === v1.peer.actor_id);
    assert.equal(earlyLeft.length, 0, 'earlier break timer must not announce peer.left 1.3s after a newer break');

    // After the full 5s from Break 2, peer.left arrives.
    await waitFor(
      () => hostStream.events.some((e) => e.name === 'peer.left' && e.data.actor_id === v1.peer.actor_id),
      'peer.left announced after full 5s grace from second break',
      6000,
    );
    const elapsedAfterBreak2 = Date.now() - tBreak2;
    assert.ok(elapsedAfterBreak2 >= 4500, `peer.left arrived after ${elapsedAfterBreak2}ms (expected ~5000ms after break 2)`);
  });
});

test('a visit number belongs to one visitor: the host and the other guests never receive it', async () => {
  await withServer({}, async ({ url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const hostStream = await openStream(url, roomId, hostToken, streams);
    await waitFor(() => hostStream.events.some((e) => e.name === 'room.snapshot'), 'host stream open');
    const visitId = 'visit-number-of-the-first-guest';
    const join = (body, token = linkToken) => call(url, 'POST', `/rooms/${roomId}/join`, { token, body: { visitor_pass: true, ...body } });
    const first = await join({ visit_id: visitId });
    const second = await join({ visit_id: 'visit-number-of-the-second-guest' });
    const again = await join({}, first.json.token);
    assert.equal(again.json.peer.actor_id, first.json.peer.actor_id);
    const guestStream = await openStream(url, roomId, second.json.token, streams);
    await waitFor(() => guestStream.events.some((e) => e.name === 'room.snapshot'), 'guest stream open');
    await waitFor(() => hostStream.events.filter((e) => e.name === 'peer.joined').length >= 2, 'the host hears of both');
    for (const [who, got] of [['the second guest', second.json], ['the host', hostStream.events], ['the guest stream', guestStream.events]]) {
      assert.ok(!JSON.stringify(got).includes(visitId), `${who} is not told the first guest's visit number`);
    }
  });
});
