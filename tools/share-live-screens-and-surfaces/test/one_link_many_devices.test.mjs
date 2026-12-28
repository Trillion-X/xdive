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

async function createMacAppRoom(base, { acl = 'draw', ttl_seconds = 3600 } = {}) {
  // Released Mac apps create a room with one default invite whose actor_id is "link" and nothing else.
  const created = await call(base, 'POST', '/rooms', {
    body: {
      host_actor: 'host-mac',
      display_name: 'Host',
      ttl_seconds,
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

test('in-place upgrade: a room persisted by an older server keeps its existing "link" guest and admits new visitors beside them', async () => {
  await withServer(async ({ signal, url, streams }) => {
    const { roomId, hostToken, linkToken } = await createMacAppRoom(url);
    const room = signal.rooms.get(roomId);
    // Simulate a room restored from an older server: no shared-visitor maps, and a guest already inside as "link".
    const oldKept = room.toKeep();
    for (const key of ['shared_visitors', 'shared_guest_seq', 'shared_base_acl', 'visitor_parents', 'visitor_clients', 'visitor_person_keys', 'revoked_clients', 'revoked_person_keys', 'legacy_shared_actor', 'unbound_visitors']) {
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

    // A new visitor joins after upgrade with the same linkToken: does not displace the existing "link" guest.
    const newcomer = (await call(url, 'POST', `/rooms/${roomId}/join`, { token: linkToken, body: { visitor_pass: true } })).json;
    assert.match(newcomer.peer.actor_id, /^link~/);
    const snap = await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    const ids = snap.json.snapshot.peers.map((p) => p.actor_id);
    assert.ok(ids.includes('link'), 'existing guest stayed in the room');
    assert.ok(ids.includes(newcomer.peer.actor_id), 'new visitor joined beside them');

    // Revoking "link" removes both the pre-upgrade guest and the post-upgrade visitor.
    assert.equal((await call(url, 'POST', `/rooms/${roomId}/acl`, { token: hostToken, body: { actor_id: 'link', revoke: true } })).status, 200);
    await waitFor(() => existingStream.ended, 'pre-upgrade guest stream closed on link revoke');
    assert.equal((await call(url, 'GET', `/rooms/${roomId}/snapshot`, { token: newcomer.token })).status, 403);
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
    const tampered = `${r2.json.token.slice(0, -1)}${r2.json.token.endsWith('A') ? 'B' : 'A'}`;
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
