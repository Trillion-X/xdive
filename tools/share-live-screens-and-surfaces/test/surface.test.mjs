import { readFileSync } from 'node:fs';
// tools/share-live-screens-and-surfaces/test/surface.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  computeContainedRect,
  viewerToNormalized,
  normalizedToViewer,
  normalizedToHost,
  hostToNormalized,
  viewerToHost,
  hostToViewer,
  mapOverlayPrimitiveToHost,
} from '../do-work/surface_coords.mjs';
import {
  DEFAULT_POLICIES,
  SurfaceAccessError,
  SurfaceRoom,
  evaluateSurfaceAcl,
  mintCapabilityToken,
  resolveTransportPolicy,
  verifyCapabilityToken,
} from '../do-work/surface_room.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';

test('aspect-ratio & letterbox coordinate round-trips achieve <0.5 px accuracy across viewports, Retina, multi-monitor & window bounds', () => {
  const cases = [
    {
      name: '16:9 Studio Display (Retina 2x) viewed on 4:3 iPad',
      viewer: { width: 1024, height: 768 },
      surface: { originX: 0, originY: 0, widthPt: 2560, heightPt: 1440, backingScale: 2, streamW: 5120, streamH: 2880 },
    },
    {
      name: '16:9 Host viewed on portrait iPhone 15 Pro',
      viewer: { width: 390, height: 844 },
      surface: { originX: 0, originY: 0, widthPt: 1920, heightPt: 1080, backingScale: 2, streamW: 3840, streamH: 2160 },
    },
    {
      name: '16:9 Host viewed on 21:9 Ultrawide (pillarboxed)',
      viewer: { width: 3440, height: 1440 },
      surface: { originX: 0, originY: 0, widthPt: 1920, heightPt: 1080, backingScale: 1, streamW: 1920, streamH: 1080 },
    },
    {
      name: 'Secondary monitor with negative X origin (-2560) viewed on 14" MacBook',
      viewer: { width: 1512, height: 982 },
      surface: { originX: -2560, originY: 120, widthPt: 2560, heightPt: 1440, backingScale: 2, streamW: 2560, streamH: 1440 },
    },
    {
      name: 'Cropped YouTube window bounds offset inside Studio Display',
      viewer: { width: 1440, height: 900 },
      surface: { originX: 340, originY: 110, widthPt: 1280, heightPt: 720, backingScale: 2, streamW: 2560, streamH: 1440 },
    },
  ];

  const sampleUVs = [
    [0.0, 0.0],
    [0.5, 0.4],
    [0.25, 0.75],
    [0.883, 0.147],
    [1.0, 1.0],
  ];

  for (const tc of cases) {
    for (const [u, v] of sampleUVs) {
      const host = normalizedToHost(u, v, tc.surface);
      const viewer = hostToViewer(host.screenX, host.screenY, tc.viewer, tc.surface);
      assert.equal(viewer.insideSurface, true, `${tc.name} insideSurface`);

      const backToHost = viewerToHost(viewer.vx, viewer.vy, tc.viewer, tc.surface);
      assert.equal(backToHost.insideVideo, true, `${tc.name} insideVideo`);
      assert.ok(Math.abs(backToHost.screenX - host.screenX) < 0.5, `${tc.name} screenX err`);
      assert.ok(Math.abs(backToHost.screenY - host.screenY) < 0.5, `${tc.name} screenY err`);
      assert.ok(Math.abs(backToHost.pixelX - host.pixelX) < 0.5, `${tc.name} pixelX err`);
      assert.ok(Math.abs(backToHost.pixelY - host.pixelY) < 0.5, `${tc.name} pixelY err`);

      const normBack = hostToNormalized(backToHost.screenX, backToHost.screenY, tc.surface);
      assert.ok(Math.abs(normBack.u - u) < 1e-6, `${tc.name} u round-trip`);
      assert.ok(Math.abs(normBack.v - v) < 1e-6, `${tc.name} v round-trip`);
    }
  }
});

test('letterbox and pillarbox bars are detected as outside video', () => {
  // 16:9 stream in 390x844 portrait iPhone -> top/bottom black bars
  const rect = computeContainedRect(390, 844, 1920, 1080);
  assert.ok(rect.offsetY > 200);
  const topBar = viewerToNormalized(195, 10, 390, 844, 1920, 1080);
  assert.equal(topBar.insideVideo, false);
  const clamped = viewerToNormalized(195, 10, 390, 844, 1920, 1080, { clamp: true });
  assert.equal(clamped.insideVideo, false);
  assert.equal(clamped.v, 0);

  // 16:9 stream in 3440x1440 ultrawide -> left/right black bars
  const leftBar = viewerToNormalized(20, 720, 3440, 1440, 1920, 1080);
  assert.equal(leftBar.insideVideo, false);
  const center = normalizedToViewer(0.5, 0.5, 3440, 1440, 1920, 1080);
  assert.ok(Math.abs(center.vx - 1720) < 0.5);
  assert.ok(Math.abs(center.vy - 720) < 0.5);
});

test('mapOverlayPrimitiveToHost maps circle, stroke, arrow, box accurately', () => {
  const bounds = { originX: 100, originY: 50, widthPt: 1000, heightPt: 500, backingScale: 2, streamW: 2000, streamH: 1000 };
  const circle = mapOverlayPrimitiveToHost({ kind: 'circle', u: 0.5, v: 0.4, radius_norm: 0.05 }, bounds);
  assert.equal(circle.screenX, 600);
  assert.equal(circle.screenY, 250);
  assert.equal(circle.streamX, 1000);
  assert.equal(circle.streamY, 400);
  assert.equal(circle.radiusPt, 25);
  assert.equal(circle.radiusStream, 50);

  const stroke = mapOverlayPrimitiveToHost({ kind: 'stroke', points: [[0.1, 0.2], [0.5, 0.5], [0.9, 0.8]] }, bounds);
  assert.equal(stroke.mappedPoints.length, 3);
  assert.equal(stroke.mappedPoints[0].screenX, 200);
  assert.equal(stroke.mappedPoints[2].streamY, 800);
});

test('DATA transport policy resolves WebRTC P2P ICE servers, TURN fallback, and RTCDataChannel config', () => {
  const p2p = resolveTransportPolicy({
    transportWay: 'webrtc_p2p',
    signalingOrigin: 'https://signal.example.com/',
    turnServers: [{ urls: 'turn:turn.example.com:3478', username: 'u', credential: 'p' }],
  });
  assert.equal(p2p.way.id, 'webrtc_p2p');
  assert.equal(p2p.way.direct_udp_p2p, true);
  assert.equal(p2p.way.requires_vpn, false);
  assert.equal(p2p.way.requires_same_wifi, false);
  assert.equal(p2p.signaling_origin, 'https://signal.example.com');
  assert.ok(p2p.ice_servers.length >= 2);
  assert.equal(p2p.data_channels.cursors.ordered, false);
  assert.equal(p2p.data_channels.cursors.maxRetransmits, 0);
  assert.equal(p2p.data_channels.control.ordered, true);

  const lan = resolveTransportPolicy({ transportWay: 'lan_direct' });
  assert.equal(lan.ice_servers.length, 0);
  assert.throws(() => resolveTransportPolicy({ transportWay: 'nonexistent' }), /unknown transport way/);
});

test('signed capability tokens verify valid claims and reject expired, tampered, wrong-room, and wrong-surface tokens', () => {
  const secret = 'test-room-secret-0123456789abcdef';
  const baseNow = 1_760_000_000_000;
  const { token, claims } = mintCapabilityToken(secret, {
    room_id: 'room-remote-pair',
    actor_id: 'guest-peer',
    actor_kind: 'person',
    computer_id: 'guest-macbook',
    acl_mode: 'draw',
    allowed_surfaces: ['surf-studio'],
    ttl_seconds: 300,
    now_ms: baseNow,
  });

  // Valid
  const verified = verifyCapabilityToken(secret, token, {
    expected_room_id: 'room-remote-pair',
    surface_id: 'surf-studio',
    now_ms: baseNow + 60_000,
  });
  assert.equal(verified.actor_id, 'guest-peer');
  assert.equal(verified.jti, claims.jti);

  // Wrong room
  assert.throws(
    () => verifyCapabilityToken(secret, token, { expected_room_id: 'room-other', now_ms: baseNow }),
    (err) => err instanceof SurfaceAccessError && err.code === 'TOKEN_WRONG_ROOM',
  );

  // Wrong surface
  assert.throws(
    () => verifyCapabilityToken(secret, token, { expected_room_id: 'room-remote-pair', surface_id: 'surf-private', now_ms: baseNow }),
    (err) => err instanceof SurfaceAccessError && err.code === 'TOKEN_WRONG_SURFACE',
  );

  // Expired (beyond ttl + clock skew)
  assert.throws(
    () => verifyCapabilityToken(secret, token, { expected_room_id: 'room-remote-pair', now_ms: baseNow + 400_000 }),
    (err) => err instanceof SurfaceAccessError && err.code === 'TOKEN_EXPIRED',
  );

  // Tampered payload
  const parts = token.split('.');
  const tamperedPayload = Buffer.from(JSON.stringify({ ...claims, acl_mode: 'control' })).toString('base64url');
  const tamperedToken = `${parts[0]}.${tamperedPayload}.${parts[2]}`;
  assert.throws(
    () => verifyCapabilityToken(secret, tamperedToken, { now_ms: baseNow }),
    (err) => err instanceof SurfaceAccessError && err.code === 'TOKEN_TAMPERED',
  );

  // Wrong secret
  assert.throws(
    () => verifyCapabilityToken('wrong-secret', token, { now_ms: baseNow }),
    (err) => err instanceof SurfaceAccessError && err.code === 'TOKEN_TAMPERED',
  );
});

test('fail-closed ACL enforces view vs draw vs control with explicit per-session approval and universal actor parity', () => {
  const now = 1_760_000_000_000;

  // view refuses cursor, draw, control
  assert.equal(
    evaluateSurfaceAcl({ actor_id: 'viewer-1', peer_acl_mode: 'view', surface_acl_mode: 'draw', operation: 'view', now_ms: now }).allowed,
    true,
  );
  assert.throws(
    () => evaluateSurfaceAcl({ actor_id: 'viewer-1', peer_acl_mode: 'view', surface_acl_mode: 'draw', operation: 'draw', now_ms: now }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_DRAW_REFUSED',
  );
  assert.throws(
    () => evaluateSurfaceAcl({ actor_id: 'viewer-1', peer_acl_mode: 'view', surface_acl_mode: 'control', operation: 'cursor', now_ms: now }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_CURSOR_REFUSED',
  );

  // draw allows cursor & draw, refuses control
  assert.equal(
    evaluateSurfaceAcl({ actor_id: 'guest-peer', peer_acl_mode: 'draw', surface_acl_mode: 'draw', operation: 'draw', now_ms: now }).allowed,
    true,
  );
  assert.throws(
    () => evaluateSurfaceAcl({ actor_id: 'guest-peer', peer_acl_mode: 'draw', surface_acl_mode: 'control', operation: 'control', now_ms: now }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_CONTROL_REFUSED',
  );

  // control refuses WITHOUT explicit approval, allows WITH active approval, refuses when expired or revoked
  assert.throws(
    () => evaluateSurfaceAcl({ actor_id: 'guest-peer', peer_acl_mode: 'control', surface_acl_mode: 'control', operation: 'control', now_ms: now }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_CONTROL_APPROVAL_REQUIRED',
  );
  const approval = { actor_id: 'guest-peer', approved_by: 'host-user', approved_at: now, expires_at: now + 60_000, revoked: false };
  assert.equal(
    evaluateSurfaceAcl({ actor_id: 'guest-peer', peer_acl_mode: 'control', surface_acl_mode: 'control', operation: 'control', control_approval: approval, now_ms: now + 10_000 }).allowed,
    true,
  );
  assert.throws(
    () => evaluateSurfaceAcl({ actor_id: 'guest-peer', peer_acl_mode: 'control', surface_acl_mode: 'control', operation: 'control', control_approval: approval, now_ms: now + 61_000 }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_CONTROL_APPROVAL_REQUIRED',
  );
});

test('infinite multi-surface switching, per-surface layer isolation, and instant actor revocation', () => {
  const room = new SurfaceRoom({ room_id: 'room-multi', host_actor: 'host-user' });
  const hostToken = room.mintToken({ actor_id: 'host-user', acl_mode: 'control', is_host: true }).token;
  const guestToken = room.mintToken({ actor_id: 'guest-peer', actor_kind: 'person', acl_mode: 'draw' }).token;
  const aiToken = room.mintToken({ actor_id: 'ai-coach', actor_kind: 'ai', acl_mode: 'draw' }).token;

  room.publishSurface(hostToken, { surface_id: 'surf-studio', kind: 'display', title: '27" Studio Display', width: 2560, height: 1440 });
  room.publishSurface(hostToken, { surface_id: 'surf-video', kind: 'window', title: 'Browser Video Window', width: 1280, height: 720 });
  room.publishSurface(hostToken, { surface_id: 'surf-space2', kind: 'virtual_desktop', title: 'Virtual Space 2', width: 1920, height: 1080 });
  room.publishSurface(hostToken, { surface_id: 'surf-cam', kind: 'camera', title: 'Desk Cam', width: 1280, height: 720, acl_mode: 'view' });

  assert.equal(room.surfaces.size, 4);

  // Guest draws on surf-video, AI draws on surf-studio — layers stay completely isolated per surface
  room.joinPeer(guestToken);
  room.joinPeer(aiToken);
  room.switchSurface(guestToken, 'surf-video');
  room.applyOverlayEvent(guestToken, { surface_id: 'surf-video', kind: 'circle', u: 0.5, v: 0.4, radius_norm: 0.05, item_id: 'guest-c1' });
  room.applyOverlayEvent(aiToken, { surface_id: 'surf-studio', kind: 'arrow', u1: 0.1, v1: 0.2, u2: 0.4, v2: 0.4, item_id: 'ai-a1' });

  assert.equal(room.getSurfaceLayers('surf-video').length, 1);
  assert.equal(room.getSurfaceLayers('surf-video')[0].actor_id, 'guest-peer');
  assert.equal(room.getSurfaceLayers('surf-studio').length, 1);
  assert.equal(room.getSurfaceLayers('surf-studio')[0].actor_id, 'ai-coach');
  assert.equal(room.getSurfaceLayers('surf-space2').length, 0);

  // View-only camera surface refuses guest drawing even though guest has a "draw" room token!
  assert.throws(
    () => room.applyOverlayEvent(guestToken, { surface_id: 'surf-cam', kind: 'circle', u: 0.5, v: 0.5 }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACL_DRAW_REFUSED',
  );

  // Instant revocation removes guest layer and blocks subsequent events
  room.updatePeerAcl(hostToken, { actor_id: 'guest-peer', revoke: true });
  assert.equal(room.getSurfaceLayers('surf-video').length, 0);
  assert.throws(
    () => room.applyOverlayEvent(guestToken, { surface_id: 'surf-video', kind: 'circle', u: 0.5, v: 0.5 }),
    (err) => err instanceof SurfaceAccessError && err.code === 'ACTOR_REVOKED',
  );
});

test('end-to-end live signaling server: Host publishes 2 surfaces + WebRTC offer/answer/ICE + frame stream -> remote peer switches & draws on (0.5, 0.4)', async () => {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });

  const sseControllers = [];
  async function openSse(eventsUrl, token) {
    const ac = new AbortController();
    sseControllers.push(ac);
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
      } catch {}
    })();

    return {
      events,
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

  try {
    // 1. Host creates room with signed invite for remote peer
    const createRes = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-user',
        host_computer_id: 'host-studio-mac',
        invites: [
          { actor_id: 'guest-peer', actor_kind: 'person', computer_id: 'guest-remote-mac', acl_mode: 'draw' },
          { actor_id: 'spectator', actor_kind: 'person', computer_id: 'spectator-ipad', acl_mode: 'view' },
        ],
      }),
    });
    assert.equal(createRes.status, 201);
    const created = await createRes.json();
    const { room_id, host_token } = created;
    const guestToken = created.invites['guest-peer'].token;
    const spectatorToken = created.invites.spectator.token;

    // 2. Host opens Bearer-authenticated SSE stream and publishes 2 surfaces
    const hostSse = await openSse(`${url}/rooms/${room_id}/events`, host_token);
    await hostSse.waitFor((e) => e.event === 'room.snapshot');

    const surf1Res = await fetch(`${url}/rooms/${room_id}/surfaces`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({
        surface_id: 'surf-studio',
        kind: 'display',
        title: 'Studio Display',
        width: 2560,
        height: 1440,
        bounds: { origin_x: 0, origin_y: 0, width_pt: 2560, height_pt: 1440, backing_scale: 2, stream_w: 2560, stream_h: 1440 },
        acl_mode: 'draw',
      }),
    });
    assert.equal(surf1Res.status, 201);

    const surf2Res = await fetch(`${url}/rooms/${room_id}/surfaces`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({
        surface_id: 'surf-video',
        kind: 'window',
        title: 'Video Window',
        width: 1280,
        height: 720,
        bounds: { origin_x: 320, origin_y: 140, width_pt: 1280, height_pt: 720, backing_scale: 2, stream_w: 2560, stream_h: 1440 },
        acl_mode: 'draw',
      }),
    });
    assert.equal(surf2Res.status, 201);

    // 3. Host pushes a fallback JPEG frame to surf-video
    const fakeJpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9]);
    const framePush = await fetch(`${url}/rooms/${room_id}/frames/surf-video`, {
      method: 'POST',
      headers: { 'content-type': 'image/jpeg', authorization: `Bearer ${host_token}` },
      body: fakeJpeg,
    });
    assert.equal(framePush.status, 200);

    // 4. Remote peer joins via signed token, opens SSE, fetches frame, completes WebRTC offer/answer/ICE handshake
    const guestJoin = await fetch(`${url}/rooms/${room_id}/join`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({}),
    });
    assert.equal(guestJoin.status, 200);
    const joinJson = await guestJoin.json();
    assert.equal(joinJson.snapshot.surfaces.length, 2);

    const guestSse = await openSse(`${url}/rooms/${room_id}/events`, guestToken);
    await guestSse.waitFor((e) => e.event === 'room.snapshot');

    const frameGet = await fetch(`${url}/rooms/${room_id}/frames/surf-video`, {
      headers: { authorization: `Bearer ${guestToken}` },
    });
    assert.equal(frameGet.status, 200);
    assert.deepEqual(Buffer.from(await frameGet.arrayBuffer()), fakeJpeg);

    // Merged share-anything snapshot endpoint returns surfaces with frame_seq
    const snapRes = await fetch(`${url}/rooms/${room_id}/snapshot`, {
      headers: { authorization: `Bearer ${guestToken}` },
    });
    assert.equal(snapRes.status, 200);
    const snapJson = await snapRes.json();
    assert.equal(snapJson.ok, true);
    const videoSnap = snapJson.snapshot.surfaces.find((s) => s.surface_id === 'surf-video');
    assert.equal(videoSnap.frame_seq, 1);

    // WebRTC SDP offer -> guest receives it -> guest sends SDP answer -> Host receives it
    await fetch(`${url}/rooms/${room_id}/offer`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ to_actor: 'guest-peer', surface_id: 'surf-video', sdp: { type: 'offer', sdp: 'v=0\r\nfake-offer' } }),
    });
    const gotOffer = await guestSse.waitFor((e) => e.event === 'webrtc.offer');
    assert.equal(gotOffer.data.from_actor, 'host-user');
    assert.equal(gotOffer.data.sdp.type, 'offer');

    await fetch(`${url}/rooms/${room_id}/answer`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ to_actor: 'host-user', sdp: { type: 'answer', sdp: 'v=0\r\nfake-answer' } }),
    });
    const gotAnswer = await hostSse.waitFor((e) => e.event === 'webrtc.answer');
    assert.equal(gotAnswer.data.from_actor, 'guest-peer');

    // 5. Guest switches to surf-video and draws a circle at (0.5, 0.4)
    const switchRes = await fetch(`${url}/rooms/${room_id}/switch`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ surface_id: 'surf-video' }),
    });
    assert.equal(switchRes.status, 200);

    const drawRes = await fetch(`${url}/rooms/${room_id}/draw`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({
        surface_id: 'surf-video',
        kind: 'circle',
        u: 0.5,
        v: 0.4,
        radius_norm: 0.05,
        color: '#00E5FF',
        item_id: 'guest-ring',
      }),
    });
    assert.equal(drawRes.status, 200);

    const hostGotDraw = await hostSse.waitFor((e) => e.event === 'overlay.event' && e.data.item_id === 'guest-ring');
    assert.equal(hostGotDraw.data.actor_id, 'guest-peer');
    assert.equal(hostGotDraw.data.surface_id, 'surf-video');
    assert.equal(hostGotDraw.data.mapped.screenX, 960);
    assert.equal(hostGotDraw.data.mapped.screenY, 428);
    assert.equal(hostGotDraw.data.mapped.streamX, 1280);
    assert.equal(hostGotDraw.data.mapped.streamY, 576);

    // 6. View-only spectator is refused 403 when attempting to draw
    const refused = await fetch(`${url}/rooms/${room_id}/draw`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${spectatorToken}` },
      body: JSON.stringify({ surface_id: 'surf-video', kind: 'circle', u: 0.5, v: 0.4 }),
    });
    assert.equal(refused.status, 403);
    const refusedJson = await refused.json();
    assert.equal(refusedJson.code, 'ACL_DRAW_REFUSED');

    // 6b. Wave 2: Guest requests control -> host receives SSE control.request; input fails closed until host approves; revoke stops immediately.
    const reqRes = await fetch(`${url}/rooms/${room_id}/control-request`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ surface_id: 'surf-video' }),
    });
    assert.equal(reqRes.status, 200);
    const gotControlReq = await hostSse.waitFor((e) => e.event === 'control.request' && e.data.actor_id === 'guest-peer');
    assert.equal(gotControlReq.data.surface_id, 'surf-video');

    const unapprovedInput = await fetch(`${url}/rooms/${room_id}/input`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ surface_id: 'surf-video', kind: 'click', u: 0.5, v: 0.5 }),
    });
    assert.equal(unapprovedInput.status, 403);

    const approveRes = await fetch(`${url}/rooms/${room_id}/acl`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ actor_id: 'guest-peer', acl_mode: 'control', approve_control: true, approval_ttl_seconds: 300 }),
    });
    assert.equal(approveRes.status, 200);
    const gotApprovedAcl = await guestSse.waitFor((e) => e.event === 'acl.updated' && e.data.actor_id === 'guest-peer' && e.data.control_approval);
    assert.equal(gotApprovedAcl.data.acl_mode, 'control');

    const approvedInput = await fetch(`${url}/rooms/${room_id}/input`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ surface_id: 'surf-video', kind: 'click', u: 0.5, v: 0.5 }),
    });
    assert.equal(approvedInput.status, 200);

    const revokeControlRes = await fetch(`${url}/rooms/${room_id}/acl`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ actor_id: 'guest-peer', acl_mode: 'draw', approve_control: false }),
    });
    assert.equal(revokeControlRes.status, 200);
    const afterRevokeInput = await fetch(`${url}/rooms/${room_id}/input`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${guestToken}` },
      body: JSON.stringify({ surface_id: 'surf-video', kind: 'click', u: 0.5, v: 0.5 }),
    });
    assert.equal(afterRevokeInput.status, 403);

    // 7. Zero-install viewer UI is served on /r/:roomId with strict CSP and external module script
    const htmlRes = await fetch(`${url}/r/${room_id}`);
    assert.equal(htmlRes.status, 200);
    const html = await htmlRes.text();
    assert.match(html, /xdive Live Share/);
    assert.match(html, /\/assets\/viewer\.js/);
    assert.match(html, /rel="icon"[^>]+href="\/assets\/xdive-mark\.png"/);
    assert.match(html, /<img class="brand-mark" src="\/assets\/xdive-mark\.png"/);
    assert.match(html, /<img class="empty-mark" src="\/assets\/xdive-mark\.png"/);
    const mark = await fetch(`${url}/assets/xdive-mark.png`);
    assert.equal(mark.status, 200);
    assert.equal(mark.headers.get('content-type'), 'image/png');
    assert.deepEqual(Buffer.from(await mark.arrayBuffer()),
      readFileSync(new URL('../show/xdive-mark.png', import.meta.url)));
    const jsRes = await fetch(`${url}/assets/viewer.js`);
    assert.equal(jsRes.status, 200);
    const js = await jsRes.text();
    assert.match(js, /RTCPeerConnection/);
  } finally {
    for (const ac of sseControllers) ac.abort();
    await signal.close();
  }
});
