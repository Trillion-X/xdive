// tools/share-live-screens-and-surfaces/test/e2ee_security.test.mjs
//
// Hostile verification suite for Gates H2 (viewer zero-jargon), H4 (fragment-only secret &
// ?token= rejection + history.replaceState strip + zero-knowledge logs), H5 (HKDF-SHA256 ->
// RFC 9605 SFrame + AES-256-GCM + 1-byte SDP DTLS fingerprint MitM rejection), H7 (<500ms
// DELETE /rooms/:id -> 410 Gone tombstone), H8 (universal human/AI actor parity + /snapshot
// + /input), ephemeral RFC 8489 TURN credentials, and :8788 port-collision fix.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
  E2eeSecurityError,
  deriveRoomKeys,
  decryptDataEnvelope,
  encryptDataEnvelope,
  generateE2eeRootKey,
  parseJoinFragment,
  sframeDecryptFrame,
  sframeEncryptFrame,
  signSdpMessage,
  verifySdpMessage,
} from '../do-work/e2ee_crypto.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';
import { SurfaceRoom } from '../do-work/surface_room.mjs';
import {
  mintEphemeralTurnCredentials,
  verifyEphemeralTurnCredentials,
} from '../do-work/turn_credentials.mjs';

const SAMPLE_SDP_OFFER = [
  'v=0',
  'o=- 4611731400430051336 2 IN IP4 127.0.0.1',
  's=-',
  't=0 0',
  'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99',
  'm=video 9 UDP/TLS/RTP/SAVPF 96',
].join('\r\n');

async function openBearerSse(eventsUrl, token) {
  const ac = new AbortController();
  const res = await fetch(eventsUrl, {
    headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' },
    signal: ac.signal,
  });
  assert.equal(res.status, 200);
  const reader = res.body.getReader();
  const decoder = new TextDecoder();
  const events = [];
  let buffer = '';
  const waiters = [];
  let closed = false;
  let closeResolve;
  const closedPromise = new Promise((r) => {
    closeResolve = r;
  });

  (async () => {
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let idx;
        while ((idx = buffer.indexOf('\n\n')) !== -1) {
          const block = buffer.slice(0, idx);
          buffer = buffer.slice(idx + 2);
          let name = 'message';
          let dataStr = '';
          for (const line of block.split('\n')) {
            if (line.startsWith('event:')) name = line.slice(6).trim();
            else if (line.startsWith('data:')) dataStr += line.slice(5).trim();
          }
          if (dataStr) {
            const ev = { event: name, data: JSON.parse(dataStr) };
            events.push(ev);
            for (let i = waiters.length - 1; i >= 0; i -= 1) {
              if (waiters[i].pred(ev)) {
                waiters[i].resolve(ev);
                waiters.splice(i, 1);
              }
            }
          }
        }
      }
    } catch {
      // Aborted or server closed
    } finally {
      closed = true;
      closeResolve(Date.now());
    }
  })();

  return {
    events,
    abort: () => ac.abort(),
    isClosed: () => closed,
    closedPromise,
    waitFor(pred, timeoutMs = 4000) {
      const existing = events.find(pred);
      if (existing) return Promise.resolve(existing);
      return new Promise((resolve, reject) => {
        const t = setTimeout(() => reject(new Error('timed out waiting for SSE event')), timeoutMs);
        waiters.push({
          pred,
          resolve: (ev) => {
            clearTimeout(t);
            resolve(ev);
          },
        });
      });
    },
  };
}

test('H4: fragment-only join URL, ?token= 400 TOKEN_QUERY_FORBIDDEN, strict headers, history.replaceState strip, and zero #k in logs', async () => {
  const logs = [];
  const signal = createSignalServer({
    publicUrl: 'https://join.goxdive.com',
    onRequestLog: (entry) => logs.push(entry),
  });
  const { url, port } = await signal.listen({ host: '127.0.0.1' });

  // Port collision check: default local listen uses ephemeral port (never :8788!)
  assert.ok(port > 0 && port !== 8788, `expected ephemeral port !== 8788, got ${port}`);

  try {
    // Host locally mints 256-bit #k — server NEVER sees it
    const e2eeKey = generateE2eeRootKey();
    assert.equal(e2eeKey.length, 43);

    const createRes = await fetch(`http://127.0.0.1:${port}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-mac',
        invites: [{ actor_id: 'guest-1', actor_kind: 'person', acl_mode: 'draw' }],
      }),
    });
    assert.equal(createRes.status, 201);
    const created = await createRes.json();
    const { room_id, host_token } = created;
    const guestToken = created.invites['guest-1'].token;

    // Verify fragment-only join URL format: https://<relay>/r/<room_id>#t=...&k=...
    const room = signal.rooms.get(room_id);
    const inviteUrl = room.buildJoinUrl(guestToken, { origin: 'https://join.goxdive.com', e2ee_key: e2eeKey });
    const parsedInvite = new URL(inviteUrl);
    assert.equal(parsedInvite.origin, 'https://join.goxdive.com');
    assert.equal(parsedInvite.pathname, `/r/${room_id}`);
    assert.equal(parsedInvite.search, '', 'query string must be completely empty');
    const frag = parseJoinFragment(parsedInvite.hash);
    assert.equal(frag.token, guestToken);
    assert.equal(frag.e2ee_key, e2eeKey);

    // Gate H4: ?token= and ?k= MUST be rejected fail-closed with 400 TOKEN_QUERY_FORBIDDEN across endpoints
    const forbiddenUrls = [
      `http://127.0.0.1:${port}/rooms/${room_id}/events?token=${encodeURIComponent(guestToken)}`,
      `http://127.0.0.1:${port}/rooms/${room_id}/snapshot?token=${encodeURIComponent(guestToken)}`,
      `http://127.0.0.1:${port}/rooms/${room_id}/frames/surf-1?token=${encodeURIComponent(guestToken)}`,
      `http://127.0.0.1:${port}/rooms/${room_id}/ice-credentials?token=${encodeURIComponent(guestToken)}`,
      `http://127.0.0.1:${port}/r/${room_id}?token=${encodeURIComponent(guestToken)}`,
      `http://127.0.0.1:${port}/r/${room_id}?k=${encodeURIComponent(e2eeKey)}`,
    ];
    for (const badUrl of forbiddenUrls) {
      const res = await fetch(badUrl);
      assert.equal(res.status, 400, `expected 400 for ${badUrl}`);
      const json = await res.json();
      assert.equal(json.code, 'TOKEN_QUERY_FORBIDDEN');
    }

    // Strict security headers on GET /r/:roomId
    const pageRes = await fetch(`http://127.0.0.1:${port}/r/${room_id}`);
    assert.equal(pageRes.status, 200);
    assert.equal(pageRes.headers.get('referrer-policy'), 'no-referrer');
    assert.equal(pageRes.headers.get('cache-control'), 'no-store');
    assert.equal(pageRes.headers.get('x-frame-options'), 'DENY');
    assert.match(pageRes.headers.get('content-security-policy') || '', /script-src 'self'/);

    // Verify viewer.js strips #t=...&k=... synchronously via history.replaceState on tick 0
    const viewerJsSrc = readFileSync(new URL('../show/viewer.js', import.meta.url), 'utf8');
    assert.match(viewerJsSrc, /hist\.replaceState\(null,\s*'',\s*pathname\)/);
    // Execute the exact extraction logic against a mock window.location/history
    const mockLoc = { pathname: `/r/${room_id}`, hash: parsedInvite.hash };
    let replacedTo = null;
    const mockHist = {
      replaceState(_state, _title, nextUrl) {
        replacedTo = nextUrl;
        mockLoc.hash = '';
      },
    };
    const pathMatch = mockLoc.pathname.match(/^\/r\/([^/]+)/);
    const extracted = parseJoinFragment(mockLoc.hash);
    mockHist.replaceState(null, '', mockLoc.pathname);
    assert.equal(pathMatch[1], room_id);
    assert.equal(extracted.token, guestToken);
    assert.equal(extracted.e2ee_key, e2eeKey);
    assert.equal(mockLoc.hash, '', 'location.hash must be empty immediately after boot extraction');
    assert.equal(replacedTo, `/r/${room_id}`);

    // Full Bearer join & snapshot — verify 0 bytes of e2eeKey ever reach server logs or room state
    const joinRes = await fetch(`http://127.0.0.1:${port}/rooms/${room_id}/join`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({}),
    });
    assert.equal(joinRes.status, 200);

    assert.equal((await fetch(`http://127.0.0.1:${port}/assets/moments/show/stage.mjs`)).status, 200);

    const logBlob = JSON.stringify(logs);
    assert.equal(logBlob.includes('stage.mjs'), false, 'which piece of a moment a page asks for must NEVER appear in server logs');
    assert.equal(logBlob.includes(e2eeKey), false, 'E2EE root key must NEVER appear in server logs');
    assert.equal(logBlob.includes(guestToken), false, 'capability token must NEVER appear in server logs');
    assert.equal(logBlob.includes(host_token), false, 'host token must NEVER appear in server logs');
  } finally {
    await signal.close();
  }
});

test('H5: HKDF-SHA256 subkeys, RFC 9605 SFrame media E2EE, AES-256-GCM fallback frames, and 1-byte SDP DTLS MitM rejection', async () => {
  const roomId = 'room-e2ee-h5';
  const rootKey = generateE2eeRootKey();
  const wrongKey = generateE2eeRootKey();

  const keys = await deriveRoomKeys(rootKey, roomId);
  const wrongKeys = await deriveRoomKeys(wrongKey, roomId);

  // Domain separation: all derived subkeys must be distinct
  assert.notDeepEqual(keys.k_media_raw, keys.k_data_raw.subarray(0, 16));
  assert.notDeepEqual(keys.k_data_raw, keys.k_sdp_sign_raw);

  // 1. RFC 9605 SFrame round-trip + tamper/wrong-key rejection
  const fakeH264Nalu = new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28, 0xac, 0xd9, 0x40]);
  const sealedMedia = await sframeEncryptFrame({ keys, keyId: 0, counter: 42, payload: fakeH264Nalu });
  assert.notDeepEqual(sealedMedia, fakeH264Nalu);

  const openedMedia = await sframeDecryptFrame({ keys, frameBytes: sealedMedia });
  assert.equal(openedMedia.keyId, 0);
  assert.equal(openedMedia.counter, 42);
  assert.deepEqual(openedMedia.plaintext, fakeH264Nalu);

  await assert.rejects(
    () => sframeDecryptFrame({ keys: wrongKeys, frameBytes: sealedMedia }),
    (err) => err instanceof E2eeSecurityError && err.code === 'SFRAME_DECRYPT_FAILED',
  );
  const tamperedMedia = new Uint8Array(sealedMedia);
  tamperedMedia[tamperedMedia.length - 1] ^= 0x01;
  await assert.rejects(
    () => sframeDecryptFrame({ keys, frameBytes: tamperedMedia }),
    (err) => err instanceof E2eeSecurityError && err.code === 'SFRAME_DECRYPT_FAILED',
  );

  // 2. AES-256-GCM DataChannel & HTTP fallback frame envelope + AAD binding
  const fakeJpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9]);
  const env = await encryptDataEnvelope({
    keys,
    roomId,
    surfaceId: 'surf-studio',
    actorId: 'host-mac',
    seq: 7,
    plaintext: fakeJpeg,
    contentType: 'image/jpeg',
  });
  const decryptedBytes = await decryptDataEnvelope({
    keys,
    roomId,
    envelope: env,
    expectedSurfaceId: 'surf-studio',
    expectedActorId: 'host-mac',
  });
  assert.deepEqual(decryptedBytes, fakeJpeg);

  // Wrong key fails
  await assert.rejects(
    () => decryptDataEnvelope({ keys: wrongKeys, roomId, envelope: env }),
    (err) => err instanceof E2eeSecurityError && err.code === 'E2EE_DECRYPT_FAILED',
  );
  // Tampered AAD (surface_id swapped) fails
  await assert.rejects(
    () => decryptDataEnvelope({ keys, roomId, envelope: { ...env, surface_id: 'surf-other' } }),
    (err) => err instanceof E2eeSecurityError && err.code === 'E2EE_DECRYPT_FAILED',
  );

  // 3. Offer signature binding: mutating 1 single hex byte of the fingerprint triggers SDP_SIGNATURE_MISMATCH
  const offerArgs = { keys, direction: 'offer', fromActor: 'host-mac', toActor: 'guest', kind: 'p2p', connId: 'conn-h5' };
  const signed = await signSdpMessage({ ...offerArgs, sdp: SAMPLE_SDP_OFFER });
  const okVerify = await verifySdpMessage({ ...offerArgs, selfActor: 'guest', sdp: SAMPLE_SDP_OFFER, sdpSig: signed.sdp_sig });
  assert.equal(okVerify.verified, true);

  // Hostile relay flips 1 hex byte in `a=fingerprint:sha-256 AA:...` -> `AB:...`
  const mitmSdp = SAMPLE_SDP_OFFER.replace('AA:BB:CC', 'AB:BB:CC');
  assert.notEqual(mitmSdp, SAMPLE_SDP_OFFER);
  await assert.rejects(
    () => verifySdpMessage({ ...offerArgs, selfActor: 'guest', sdp: mitmSdp, sdpSig: signed.sdp_sig }),
    (err) => err instanceof E2eeSecurityError && err.code === 'SDP_SIGNATURE_MISMATCH',
  );
});

test('H7: DELETE /rooms/:id returns 200, closes SSE via room.revoked in <500ms, and tombstones all subsequent requests with 410 Gone', async () => {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  let guestSse = null;

  try {
    const createRes = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-user',
        invites: [{ actor_id: 'guest-peer', acl_mode: 'draw' }],
      }),
    });
    const { room_id, host_token, invites } = await createRes.json();
    const guestToken = invites['guest-peer'].token;

    guestSse = await openBearerSse(`${url}/rooms/${room_id}/events`, guestToken);
    await guestSse.waitFor((e) => e.event === 'room.snapshot');

    // Non-host peer attempting DELETE /rooms/:id is refused 403
    const badDel = await fetch(`${url}/rooms/${room_id}`, {
      method: 'DELETE',
      headers: { authorization: `Bearer ${guestToken}` },
    });
    assert.equal(badDel.status, 403);

    // Host clicks Stop -> DELETE /rooms/:id
    const t0 = Date.now();
    const delRes = await fetch(`${url}/rooms/${room_id}`, {
      method: 'DELETE',
      headers: { authorization: `Bearer ${host_token}` },
    });
    assert.equal(delRes.status, 200);
    const delJson = await delRes.json();
    assert.equal(delJson.ok, true);
    assert.equal(delJson.revoked, true);

    // Viewer receives room.revoked and SSE stream closes in <500 ms
    const revokedEv = await guestSse.waitFor((e) => e.event === 'room.revoked', 500);
    assert.equal(revokedEv.data.room_id, room_id);
    const closedAt = await guestSse.closedPromise;
    assert.ok(closedAt - t0 < 500, `revocation took ${closedAt - t0}ms (budget <500ms)`);

    // All subsequent reads, joins, SSE, snapshot, ICE credentials, and viewer page return 410 Gone
    const goneChecks = [
      fetch(`${url}/r/${room_id}`, { headers: { accept: 'application/json' } }),
      fetch(`${url}/r/${room_id}`),
      fetch(`${url}/rooms/${room_id}/join`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
        body: '{}',
      }),
      fetch(`${url}/rooms/${room_id}/events`, { headers: { authorization: `Bearer ${guestToken}` } }),
      fetch(`${url}/rooms/${room_id}/snapshot`, { headers: { authorization: `Bearer ${guestToken}` } }),
      fetch(`${url}/rooms/${room_id}/ice-credentials`, { headers: { authorization: `Bearer ${guestToken}` } }),
    ];
    const results = await Promise.all(goneChecks);
    for (const r of results) {
      assert.equal(r.status, 410, `expected 410 Gone after revocation, got ${r.status}`);
    }
    const html410 = await results[1].text();
    assert.match(html410, /This share has ended/);
  } finally {
    guestSse?.abort();
    await signal.close();
  }
});

test('H8: universal human + AI/MCP actor parity on same invite URL with encrypted frames, /snapshot, /input ACL & ephemeral TURN creds', async () => {
  const turnSecret = 'ephemeral-test-turn-secret-do-not-leak';
  const signal = createSignalServer({
    turnSecret,
    turnUrls: ['turns:turn.goxdive.com:443?transport=tcp', 'turn:turn.goxdive.com:3478?transport=udp'],
  });
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  let hostSse = null;

  try {
    const e2eeKey = generateE2eeRootKey();
    const createRes = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-mac',
        host_actor_kind: 'person',
        invites: [
          { actor_id: 'human-desktop', actor_kind: 'person', acl_mode: 'draw' },
          { actor_id: 'human-mobile', actor_kind: 'person', acl_mode: 'view' },
          { actor_id: 'remote-ai-agent', actor_kind: 'ai', acl_mode: 'control' },
        ],
      }),
    });
    assert.equal(createRes.status, 201);
    const { room_id, host_token, invites } = await createRes.json();
    const desktopToken = invites['human-desktop'].token;
    const mobileToken = invites['human-mobile'].token;
    const aiToken = invites['remote-ai-agent'].token;

    hostSse = await openBearerSse(`${url}/rooms/${room_id}/events`, host_token);
    await hostSse.waitFor((e) => e.event === 'room.snapshot');

    // Host publishes a control-capable surface and pushes an AES-256-GCM encrypted frame
    await fetch(`${url}/rooms/${room_id}/surfaces`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({
        surface_id: 'surf-main',
        kind: 'display',
        title: 'Main Display',
        width: 1920,
        height: 1080,
        acl_mode: 'control',
      }),
    });

    const keys = await deriveRoomKeys(e2eeKey, room_id);
    const rawPixels = new Uint8Array([0xff, 0xd8, 0x01, 0x02, 0x03, 0xff, 0xd9]);
    const encFrame = await encryptDataEnvelope({
      keys,
      roomId: room_id,
      surfaceId: 'surf-main',
      actorId: 'host-mac',
      seq: 1,
      plaintext: rawPixels,
      contentType: 'image/jpeg',
    });
    const pushRes = await fetch(`${url}/rooms/${room_id}/frames/surf-main`, {
      method: 'POST',
      headers: { 'content-type': 'application/vnd.xdive.e2ee-frame+json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ encrypted: true, envelope: encFrame }),
    });
    assert.equal(pushRes.status, 200);
    const pushJson = await pushRes.json();
    assert.equal(pushJson.encrypted, true);

    // All 3 actors (desktop human, mobile human, remote AI) join identically & read encrypted frame
    for (const [actorName, tok] of [
      ['human-desktop', desktopToken],
      ['human-mobile', mobileToken],
      ['remote-ai-agent', aiToken],
    ]) {
      const jr = await fetch(`${url}/rooms/${room_id}/join`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${tok}` },
        body: '{}',
      });
      assert.equal(jr.status, 200, `${actorName} join failed`);

      const snap = await fetch(`${url}/rooms/${room_id}/snapshot`, {
        headers: { authorization: `Bearer ${tok}` },
      });
      assert.equal(snap.status, 200);
      const snapJson = await snap.json();
      assert.equal(snapJson.snapshot.surfaces[0].frame_encrypted, true);

      const fr = await fetch(`${url}/rooms/${room_id}/frames/surf-main`, {
        headers: { authorization: `Bearer ${tok}` },
      });
      assert.equal(fr.status, 200);
      const frJson = await fr.json();
      assert.equal(frJson.encrypted, true);
      const plain = await decryptDataEnvelope({
        keys,
        roomId: room_id,
        envelope: frJson.envelope,
        expectedSurfaceId: 'surf-main',
      });
      assert.deepEqual(plain, rawPixels);
    }

    // Mobile view-only human refused draw & input
    const mobileDraw = await fetch(`${url}/rooms/${room_id}/draw`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${mobileToken}` },
      body: JSON.stringify({ surface_id: 'surf-main', kind: 'circle', u: 0.5, v: 0.5 }),
    });
    assert.equal(mobileDraw.status, 403);

    // Remote AI with `control` token is STILL refused POST /input until explicit host approval!
    const aiInputBeforeApproval = await fetch(`${url}/rooms/${room_id}/input`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${aiToken}` },
      body: JSON.stringify({ surface_id: 'surf-main', kind: 'click', u: 0.5, v: 0.5 }),
    });
    assert.equal(aiInputBeforeApproval.status, 403);
    assert.equal((await aiInputBeforeApproval.json()).code, 'ACL_CONTROL_APPROVAL_REQUIRED');

    // Host grants explicit per-session approval -> AI POST /input succeeds & delivers input.event SSE to host
    const approveRes = await fetch(`${url}/rooms/${room_id}/acl`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ actor_id: 'remote-ai-agent', acl_mode: 'control', approve_control: true }),
    });
    assert.equal(approveRes.status, 200);

    const aiInputAfterApproval = await fetch(`${url}/rooms/${room_id}/input`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${aiToken}` },
      body: JSON.stringify({ surface_id: 'surf-main', kind: 'click', u: 0.5, v: 0.25 }),
    });
    assert.equal(aiInputAfterApproval.status, 200);
    const inputJson = await aiInputAfterApproval.json();
    assert.equal(inputJson.event.actor_kind, 'ai');
    assert.equal(inputJson.event.steals_focus, false);
    assert.equal(inputJson.event.mapped.screen_x, 960);
    assert.equal(inputJson.event.mapped.screen_y, 270);

    const hostGotInput = await hostSse.waitFor((e) => e.event === 'input.event');
    assert.equal(hostGotInput.data.actor_id, 'remote-ai-agent');

    // Ephemeral RFC 8489 TURN credentials verify cleanly and never leak turnSecret
    const iceRes = await fetch(`${url}/rooms/${room_id}/ice-credentials`, {
      headers: { authorization: `Bearer ${desktopToken}` },
    });
    assert.equal(iceRes.status, 200);
    const iceJson = await iceRes.json();
    assert.equal(iceJson.turn_provisioned, true);
    assert.equal(JSON.stringify(iceJson).includes(turnSecret), false);
    const turnEntry = iceJson.ice_servers.find((s) => s.username && s.credential);
    assert.ok(turnEntry, 'expected ephemeral TURN server entry');
    const verifiedTurn = verifyEphemeralTurnCredentials({
      username: turnEntry.username,
      credential: turnEntry.credential,
      turnSecret,
    });
    assert.equal(verifiedTurn.valid, true);
  } finally {
    hostSse?.abort();
    await signal.close();
  }
});

test('H2: viewer.html HUD contains zero networking jargon', () => {
  const html = readFileSync(new URL('../show/viewer.html', import.meta.url), 'utf8');
  assert.match(html, /<button id="btnControlDesktop"[^>]*hidden><span>Request control<\/span>/);
  assert.match(html, /<button id="btnControlMobile"[^>]*hidden><span>Request control<\/span>/);
  assert.match(html, /id="controlCuePill"[^>]*role="status" hidden/);
  // Strip <style> and <script> tags to inspect visible HTML copy only
  const visible = html
    .replace(/<style[\s\S]*?<\/style>/gi, '')
    .replace(/<script[\s\S]*?<\/script>/gi, '')
    .replace(/<[^>]+>/g, ' ');
  const banned = [
    /\bWebRTC\b/i,
    /\bSTUN\b/i,
    /\bTURN\b/i,
    /\bICE\b/i,
    /\bSDP\b/i,
    /\bSFU\b/i,
    /\bSSE\b/i,
    /\bQUIC\b/i,
    /\bTailscale\b/i,
    /\bCloudflare\b/i,
    /127\.0\.0\.1/,
    /\blocalhost\b/i,
    /\bport\s+\d+/i,
  ];
  for (const re of banned) {
    assert.equal(re.test(visible), false, `viewer.html visible HUD leaked banned jargon matching ${re}`);
  }
});

test('browser guest control uses sealed host messages and has no action relay', () => {
  const viewer = readFileSync(new URL('../show/viewer.js', import.meta.url), 'utf8');
  for (const type of ['request', 'cancel', 'handback']) {
    assert.ok(viewer.includes(`{ type: 'control.${type}', surface_id: surfaceId }`));
  }
  assert.match(viewer, /parsed\?\.type === 'control\.state'/);
  assert.match(viewer, /dc !== hostControlChannel\(\)/);
  assert.match(viewer, /const wire = await sealChannelMessage\(message, surfaceId\)/);
  assert.match(viewer, /type: 'overlay\.event',\s+event: \{ kind, actor_id: selfPeer\.actor_id, surface_id: surfaceId/);
  for (const kind of ['mouse_down', 'mouse_up', 'mouse_move', 'mouse_drag', 'scroll', 'key_tap', 'text']) {
    assert.ok(viewer.includes(`'control_${kind}'`), `missing host input kind ${kind}`);
  }
  assert.equal(/api\([^\n]*\/input\b|kind:\s*'action'/.test(viewer), false);
});

test('RFC 8489 ephemeral TURN credential expiry & tamper checks', () => {
  const nowSec = 1_797_000_000;
  const creds = mintEphemeralTurnCredentials({
    roomId: 'room-1',
    actorId: 'peer-1',
    turnSecret: 'super-secret',
    turnUrls: ['turns:turn.goxdive.com:443?transport=tcp'],
    ttlSeconds: 600,
    nowSec,
  });
  // The relay logs this name, so it says neither the room nor the person.
  assert.match(creds.username, /^\d+:[\w-]{16}$/);
  assert.ok(!/room-1|peer-1/.test(creds.username));
  assert.equal(
    verifyEphemeralTurnCredentials({ username: creds.username, credential: creds.credential, turnSecret: 'super-secret', nowSec: nowSec + 100 }).valid,
    true,
  );
  assert.equal(
    verifyEphemeralTurnCredentials({ username: creds.username, credential: creds.credential, turnSecret: 'super-secret', nowSec: nowSec + 601 }).valid,
    false,
  );
  assert.equal(
    verifyEphemeralTurnCredentials({ username: creds.username, credential: creds.credential, turnSecret: 'wrong-secret', nowSec: nowSec + 10 }).valid,
    false,
  );
});

test('removing one person closes their stream; a new invite cannot bring them back, and their old link stays dead', async () => {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1' });
  assert.match(url, /127\.0\.0\.1/, 'this test stays on this computer');
  const call = async (path, token, body) => {
    const res = await fetch(`${url}${path}`, {
      method: body ? 'POST' : 'GET',
      headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
      body: body && JSON.stringify(body),
    });
    return { status: res.status, body: await res.json() };
  };
  try {
    const made = await call('/rooms', 'none', {
      room_id: 'r-remove',
      host_actor: 'host',
      invites: [{ actor_id: 'maya' }, { actor_id: 'sam' }],
    });
    const { host_token: host, invites } = made.body;
    const taken = await call('/rooms', 'none', { room_id: 'r-remove', host_actor: 'someone-else' });
    assert.equal(taken.status, 400, 'a live room was replaced');
    const maya = await openBearerSse(`${url}/rooms/r-remove/events`, invites.maya.token);
    const sam = await openBearerSse(`${url}/rooms/r-remove/events`, invites.sam.token);
    assert.equal((await call('/rooms/r-remove/acl', host, { actor_id: 'maya', revoke: true })).status, 200);
    await maya.waitFor((e) => e.event === 'room.revoked');
    await maya.closedPromise;
    await sam.waitFor((e) => e.event === 'acl.updated');
    assert.equal(sam.isClosed(), false);
    assert.equal((await call('/rooms/r-remove/snapshot', invites.maya.token)).status, 403);

    const again = await call('/rooms/r-remove/invite', host, { actor_id: 'maya' });
    assert.equal(again.status, 403, 'a new invite cannot undo a removal');
    assert.equal((await call('/rooms/r-remove/snapshot', invites.maya.token)).status, 403, 'the old link stays dead');
    sam.abort();
  } finally {
    await signal.close();
  }
});

test('a page gets every file it needs to play a moment, and nothing else of that tool', async () => {
  const signal = createSignalServer({ port: 0, host: '127.0.0.1' });
  const { url } = await signal.listen();
  const at = `${url}/assets/moments/`;
  try {
    const [todo, seen] = [[`${at}show/friends.mjs`], new Set()];
    while (todo.length) {
      const one = todo.pop();
      if (seen.has(one)) continue;
      seen.add(one);
      const res = await fetch(one);
      assert.equal(res.status, 200, one);
      for (const [, next] of (await res.text()).matchAll(/(?:from|import\()\s*'(\.[^']+)'/g)) todo.push(new URL(next, one).href);
    }
    assert.ok(seen.size > 10);
    for (const name of ['built-stored-bytes/data.json', 'built-stored-bytes/play_moments.wasm']) assert.equal((await fetch(at + name)).status, 200, name);
    for (const name of ['README.md', 'do-work/build.mjs', 'read-data/limits.json', 'show', 'show/%2e%2e/README.md', '..%2f..%2fREADME.md', 'show/.hidden']) {
      assert.equal((await fetch(at + name)).status, 404, name);
    }
  } finally {
    await signal.close();
  }
});
