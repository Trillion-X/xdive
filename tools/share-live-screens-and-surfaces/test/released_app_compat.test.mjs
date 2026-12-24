// tools/share-live-screens-and-surfaces/test/released_app_compat.test.mjs
//
// The requests the RELEASED app and the RELEASED page (commit 20298e8) make to a room server, replayed
// against today's signal server on its own port. Each one states what the released client expects, and
// what this server answers. The released client is Swift (app/Sources/XdiveRoomKit/RoomTransportClient.swift);
// the released page is show/viewer.js at 20298e8. Their request shapes are copied from those files.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import http from 'node:http';

import { decryptDataEnvelope, deriveRoomKeys } from '../do-work/e2ee_crypto.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';

const PORT = 8898;

async function call(base, method, path, { token = null, body = undefined } = {}) {
  const headers = { 'content-type': 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  const res = await fetch(`${base}${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  return { status: res.status, json, text };
}

// Opens the room's event stream. `ready` resolves once the stream is open; `event` resolves with the data
// of the first event with this name.
function listenForEvent(base, roomId, token, name) {
  let markReady;
  const ready = new Promise((resolve) => { markReady = resolve; });
  const event = new Promise((resolve, reject) => {
    const req = http.request(`${base}/rooms/${roomId}/events`, { headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' } }, (res) => {
      markReady();
      let buf = '';
      res.setEncoding('utf8');
      res.on('data', (chunk) => {
        buf += chunk;
        const parts = buf.split('\n\n');
        buf = parts.pop();
        for (const part of parts) {
          const ev = /^event: (.+)$/m.exec(part)?.[1];
          const data = /^data: (.+)$/m.exec(part)?.[1];
          if (ev === name && data) {
            req.destroy();
            resolve(JSON.parse(data));
          }
        }
      });
    });
    req.on('error', () => {});
    req.setTimeout(5000, () => { req.destroy(); reject(new Error(`no ${name} event within 5 s`)); });
    req.end();
  });
  return { ready, event };
}

test('the released app and released page replay against today\'s server', async () => {
  const signal = createSignalServer();
  const { url: base } = await signal.listen({ host: '127.0.0.1', port: PORT });
  const report = [];
  const note = (request, released, today, verdict) => report.push({ request, released, today, verdict });
  try {
    // The released page creates a room, then shares a screen (viewer.js btnShareSurface).
    const created = await call(base, 'POST', '/rooms', { body: { host_actor: 'host', ttl_seconds: 3600 } });
    assert.equal(created.status, 201);
    const { room_id: roomId, host_token: hostToken } = created.json;
    const surface = await call(base, 'POST', `/rooms/${roomId}/surfaces`, {
      token: hostToken,
      body: { surface_id: 'surf-compat', kind: 'display', title: 'Screen', width: 1920, height: 1080, fps: 30, acl_mode: 'draw' },
    });
    note('POST /rooms/:id/surfaces', '201 expected', surface.status, surface.status === 201 ? 'works' : 'breaks');
    assert.equal(surface.status, 201);

    // The released app probes health, then reads the snapshot (RoomTransportClient.probe, viewer.js).
    const health = await call(base, 'GET', '/healthz', { token: hostToken });
    note('GET /healthz (bearer)', '200 expected', health.status, health.status === 200 ? 'works' : 'breaks');
    assert.equal(health.status, 200);
    const snapshot = await call(base, 'GET', `/rooms/${roomId}/snapshot`, { token: hostToken });
    note('GET /rooms/:id/snapshot', '200, snapshot.surfaces', snapshot.status, snapshot.status === 200 && snapshot.json?.snapshot?.surfaces ? 'works' : 'breaks');
    assert.equal(snapshot.status, 200);

    // The released app reads the peer catalog opportunistically and tolerates a miss (fetchPeerCatalogOpportunistically).
    const catalog = await call(base, 'GET', '/api/peer-catalog', { token: hostToken });
    note('GET /api/peer-catalog', 'non-200 is tolerated', catalog.status, catalog.status === 200 ? 'works' : 'looks different: not on the relay; the app ignores it');

    // Released app stroke: SpatialStroke JSON with no `kind` (RoomTransportClient.sendStroke). The server
    // needs `kind` and refuses it: the same on the released server (applyOverlayEvent, line 817 at 20298e8).
    const stroke = {
      id: 'stroke-compat-1', actor_id: 'host', surface_id: 'surf-compat', color_css: '#ff0000',
      line_width_norm: 0.008, points: [{ x: 0.1, y: 0.2 }, { x: 0.3, y: 0.4 }], pinned: false, created_at_ms: 1,
    };
    const draw = await call(base, 'POST', `/rooms/${roomId}/draw`, { token: hostToken, body: stroke });
    note('POST /rooms/:id/draw (released stroke, no kind)', 'refused with 400 (released server does the same)', draw.status,
      draw.status === 400 ? 'same as released: already refused, the app keeps it queued' : 'changed');
    assert.equal(draw.status, 400);
    assert.match(draw.text, /kind/);

    // Released app ping: PointPing JSON, also with no `kind`.
    const ping = await call(base, 'POST', `/rooms/${roomId}/draw`, { token: hostToken, body: { id: 'ping-1', actor_id: 'host', surface_id: 'surf-compat', point: { x: 0.5, y: 0.5 }, created_at_ms: 1 } });
    note('POST /rooms/:id/draw (released ping, no kind)', 'refused with 400', ping.status, ping.status === 400 ? 'same as released' : 'changed');
    assert.equal(ping.status, 400);

    // Released app voice steer (RoomTransportClient, voice_steer): body {type, text, from_device_id}.
    const steer = await call(base, 'POST', `/rooms/${roomId}/signal`, { token: hostToken, body: { type: 'voice_steer', text: 'hello', from_device_id: 'iphone-compat' } });
    note('POST /rooms/:id/signal (voice_steer)', '200', steer.status, steer.status === 200 ? 'works' : 'breaks');
    assert.equal(steer.status, 200);

    // Released app confirm: POST /rooms/:id/confirm. No route on the released server either.
    const confirm = await call(base, 'POST', `/rooms/${roomId}/confirm`, { token: hostToken, body: {} });
    note('POST /rooms/:id/confirm', 'no route on released server', confirm.status, confirm.status === 404 ? 'same as released: not served here' : 'changed');

    // Released page offer: it still carries the key-based MAC `sdp_mac`, which released pages check
    // before setRemoteDescription (viewer.js at 20298e8, line 1541). The server must pass it on.
    const listening = listenForEvent(base, roomId, hostToken, 'webrtc.offer');
    await listening.ready;
    const offer = await call(base, 'POST', `/rooms/${roomId}/offer`, {
      token: hostToken,
      body: { to_actor: 'host', sdp: 'v=0\r\n', sdp_mac: 'mac-compat-1' },
    });
    note('POST /rooms/:id/offer (released sdp_mac)', 'sdp_mac passed through unchanged', offer.status, offer.status === 200 ? 'works' : 'breaks');
    assert.equal(offer.status, 200);
    const seen = await listening.event;
    assert.equal(seen.sdp_mac, 'mac-compat-1', 'released pages read sdp_mac from the offer');
    note('webrtc.offer event carries sdp_mac', 'sdp_mac: mac-compat-1', seen.sdp_mac, seen.sdp_mac === 'mac-compat-1' ? 'works' : 'breaks');

    // The released app ends the room: DELETE /rooms/:id (RoomTransportClient, line 363).
    const end = await call(base, 'DELETE', `/rooms/${roomId}`, { token: hostToken });
    note('DELETE /rooms/:id', '2xx', end.status, end.status >= 200 && end.status < 300 ? 'works' : 'breaks');
    assert.ok(end.status >= 200 && end.status < 300, `end room: ${end.status}`);
  } finally {
    await signal.close();
    console.log(JSON.stringify(report, null, 2));
  }
});

// The released Mac app shares its screen as locked pictures. The locking is written again here with Node's own
// crypto, from LiveShareE2EECrypto.encryptFrameEnvelope at 20298e8, so our page's code is not checking itself.
test('a picture the released Mac app locks and sends is opened by today\'s page', async () => {
  const signal = createSignalServer();
  const { url: base } = await signal.listen({ host: '127.0.0.1', port: 0 });
  try {
    const created = (await call(base, 'POST', '/rooms', { body: { host_actor: 'host' } })).json;
    const { room_id, host_token } = created;
    const surface_id = 'surf-main-display';
    await call(base, 'POST', `/rooms/${room_id}/surfaces`, {
      token: host_token,
      body: { surface_id, kind: 'display', title: 'Screen', width: 1920, height: 1080, fps: 4, acl_mode: 'view' },
    });
    const root = crypto.randomBytes(32);
    const key = Buffer.from(crypto.hkdfSync('sha256', root, Buffer.from(room_id), 'xdive-data-aead-v1', 32));
    const lock = (seq, picture) => {
      const iv = Buffer.alloc(12);
      crypto.randomFillSync(iv, 0, 4);
      iv.writeBigUInt64BE(BigInt(seq), 4);
      const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
      cipher.setAAD(Buffer.from(`${room_id}|${surface_id}|host|${seq}`));
      const sealed = Buffer.concat([cipher.update(picture), cipher.final(), cipher.getAuthTag()]);
      return { v: 1, alg: 'A256GCM', room_id, surface_id, actor_id: 'host', seq, content_type: 'image/jpeg', iv_b64: iv.toString('base64url'), ct_b64: sealed.toString('base64url') };
    };
    const invite = await call(base, 'POST', `/rooms/${room_id}/invite`, { token: host_token, body: { actor_id: 'friend', acl_mode: 'view' } });
    const friend = invite.json.token;
    const keys = await deriveRoomKeys(root.toString('base64url'), room_id);
    for (const seq of [1, 2]) {
      const picture = crypto.randomBytes(60_000);
      const stream = listenForEvent(base, room_id, friend, 'frame.updated');
      await stream.ready;
      const sent = await fetch(`${base}/rooms/${room_id}/frames/${surface_id}`, {
        method: 'POST',
        headers: { 'content-type': 'application/vnd.xdive.e2ee-frame+json', authorization: `Bearer ${host_token}`, 'x-xdive-e2ee': 'A256GCM' },
        body: JSON.stringify({ encrypted: true, envelope: lock(seq, picture) }),
      });
      assert.ok(sent.ok, `${sent.status}`);
      assert.equal((await stream.event).surface_id, surface_id, 'the page is told there is a new picture');
      const got = await fetch(`${base}/rooms/${room_id}/frames/${surface_id}`, { headers: { authorization: `Bearer ${friend}` } });
      assert.match(got.headers.get('content-type'), /application\/json/, 'the page opens a locked picture only from JSON');
      const { encrypted, envelope } = await got.json();
      assert.equal(encrypted, true);
      const opened = await decryptDataEnvelope({ keys, roomId: room_id, envelope, expectedSurfaceId: surface_id });
      assert.deepEqual(Buffer.from(opened), picture);
    }
  } finally {
    await signal.close();
  }
});
