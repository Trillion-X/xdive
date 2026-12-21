import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  CloudSyncTransport,
  DEFAULT_SYNC_POLICIES,
  EnvelopeVerificationError,
  HeavyComputePolicyError,
  HttpRelayStoreAdapter,
  HybridSyncTransport,
  InMemoryCloudStoreAdapter,
  LocalOnlyPrivacyError,
  PostgresRelayStoreAdapter,
  TailscaleP2PTransport,
  TransportAddressError,
  assertNoHeavyComputeLeak,
  classifyPeerAddress,
  createSyncTransport,
  getHeavyComputePolicy,
  hmacSha256Hex,
  issueRoomCapabilityToken,
  sha256Hex,
  signLayerSnapshot,
  signSyncEnvelope,
  validateLocalMeshAddress,
  verifyLayerSnapshot,
  verifyRoomCapabilityToken,
  verifySyncEnvelope,
} from '../do-work/sync_transports.mjs';

import {
  CursorInterpolator,
  buildCursorBezierCurve,
  evaluateCubicBezier,
  mountXdiveLayer,
} from '../show/embed-sdk/xdive-embed.mjs';

import { runEthosLiveCoachingSession } from '../show/embed-sdk/examples/ethos-live-coaching.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const POLICY_JSON_PATH = path.resolve(__dirname, '../read-data/sync-policies.json');

// ---------------------------------------------------------------------------
// Minimal Mock DOM + Canvas 2D Context for Headless Browser Verification
// ---------------------------------------------------------------------------

function createMockDom() {
  const drawCalls = [];

  class MockElement {
    constructor(tagName) {
      this.tagName = tagName.toUpperCase();
      this.style = {};
      this.attributes = new Map();
      this.children = [];
      this.parentNode = null;
      this.textContent = '';
      this.clientWidth = 1280;
      this.clientHeight = 720;
      this.width = 1280;
      this.height = 720;
      this._listeners = new Map();
      this.ownerDocument = doc;
    }

    get firstChild() {
      return this.children[0] || null;
    }

    setAttribute(name, val) {
      this.attributes.set(name, String(val));
    }

    getAttribute(name) {
      return this.attributes.get(name) ?? null;
    }

    appendChild(child) {
      child.parentNode = this;
      this.children.push(child);
      return child;
    }

    removeChild(child) {
      const idx = this.children.indexOf(child);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        child.parentNode = null;
      }
      return child;
    }

    addEventListener(event, fn) {
      if (!this._listeners.has(event)) this._listeners.set(event, []);
      this._listeners.get(event).push(fn);
    }

    click() {
      for (const fn of this._listeners.get('click') || []) fn({ type: 'click', target: this });
    }

    getContext(kind) {
      if (this.tagName !== 'CANVAS' || kind !== '2d') return null;
      return {
        strokeStyle: '',
        fillStyle: '',
        lineWidth: 1,
        globalAlpha: 1,
        font: '',
        save: () => drawCalls.push(['save']),
        restore: () => drawCalls.push(['restore']),
        clearRect: (...a) => drawCalls.push(['clearRect', ...a]),
        beginPath: () => drawCalls.push(['beginPath']),
        moveTo: (...a) => drawCalls.push(['moveTo', ...a]),
        lineTo: (...a) => drawCalls.push(['lineTo', ...a]),
        arc: (...a) => drawCalls.push(['arc', ...a]),
        stroke: () => drawCalls.push(['stroke']),
        fill: () => drawCalls.push(['fill']),
        fillText: (...a) => drawCalls.push(['fillText', ...a]),
      };
    }
  }

  const doc = {
    createElement: (tag) => new MockElement(tag),
  };
  const body = new MockElement('body');
  doc.body = body;
  return { doc, body, drawCalls };
}

// ---------------------------------------------------------------------------
// 1. Crypto & Policy Data Parity
// ---------------------------------------------------------------------------

test('pure-JS SHA-256 and HMAC-SHA256 match node:crypto bit-for-bit', () => {
  const samples = [
    ['secret-key', ''],
    ['secret-key', 'hello world'],
    ['a'.repeat(100), 'long-key-over-64-bytes-rfc2104-test-payload-{"a":1,"b":"🎾"}'],
  ];
  for (const [secret, msg] of samples) {
    const expectedSha = crypto.createHash('sha256').update(msg, 'utf8').digest('hex');
    assert.equal(sha256Hex(msg), expectedSha);

    const expectedHmac = crypto.createHmac('sha256', secret).update(msg, 'utf8').digest('hex');
    assert.equal(hmacSha256Hex(secret, msg), expectedHmac);
  }
});

test('read-data/sync-policies.json keeps heavy compute strictly on local_device and aligns with runtime defaults', () => {
  const filePolicy = JSON.parse(fs.readFileSync(POLICY_JSON_PATH, 'utf8'));
  assert.equal(filePolicy.schema_version, DEFAULT_SYNC_POLICIES.schema_version);
  assert.deepEqual(filePolicy.allowed_delta_operations, [...DEFAULT_SYNC_POLICIES.allowed_delta_operations]);
  assert.deepEqual(filePolicy.forbidden_operations, [...DEFAULT_SYNC_POLICIES.forbidden_operations]);
  assert.deepEqual(filePolicy.forbidden_payload_keys, [...DEFAULT_SYNC_POLICIES.forbidden_payload_keys]);

  for (const workload of ['stt', 'tts', 'vision', 'local_llm']) {
    assert.equal(filePolicy.heavy_compute_workloads[workload].execution, 'local_device');
    assert.equal(filePolicy.heavy_compute_workloads[workload].never_over_transport, true);
    assert.equal(getHeavyComputePolicy(workload).execution, 'local_device');
  }
});

// ---------------------------------------------------------------------------
// 2. Tailscale CGNAT / MagicDNS / RFC1918 LAN / Loopback Validation
// ---------------------------------------------------------------------------

test('Tailscale CGNAT (100.64.0.0/10), MagicDNS, IPv6, RFC1918 LAN, and loopback pass; public & spoofed hosts fail closed', () => {
  const validCases = [
    ['100.64.0.1', 'tailscale_cgnat'],
    ['100.127.255.254:7777', 'tailscale_cgnat'],
    ['ws://100.100.42.9:8080/sync', 'tailscale_cgnat'],
    ['macbook-pro.tail42abc.ts.net', 'tailscale_magicdns'],
    ['wss://coach-ipad.ethos.ts.net:9443', 'tailscale_magicdns'],
    ['[fd7a:115c:a1e0::42]:7777', 'tailscale_ipv6'],
    ['10.0.0.5', 'lan_rfc1918'],
    ['172.16.0.1', 'lan_rfc1918'],
    ['172.31.255.254', 'lan_rfc1918'],
    ['192.168.1.42:5000', 'lan_rfc1918'],
    ['studio-mac.local', 'lan_mdns'],
    ['127.0.0.1:7777', 'loopback'],
    ['[::1]:7777', 'loopback'],
    ['localhost:3000', 'loopback'],
  ];

  for (const [addr, expectedNetwork] of validCases) {
    const res = validateLocalMeshAddress(addr);
    assert.equal(res.ok, true, `Expected ${addr} to pass`);
    assert.equal(res.network, expectedNetwork, `Wrong network class for ${addr}`);
  }

  const invalidCases = [
    '',
    '   ',
    '8.8.8.8',
    '1.1.1.1:443',
    '100.63.255.255', // just below 100.64.0.0/10
    '100.128.0.0', // just above 100.64.0.0/10
    '172.15.255.255', // just below 172.16.0.0/12
    '172.32.0.1', // just above 172.16.0.0/12
    '192.169.0.1',
    '203.0.113.10',
    'evil.example.com',
    'fake.ts.net.attacker.com',
    'user:pass@100.64.1.2',
    '0100.64.0.1', // octal leading-zero spoofing
    '2001:4860:4860::8888',
  ];

  for (const addr of invalidCases) {
    const cls = classifyPeerAddress(addr);
    assert.equal(cls.ok, false, `Expected ${addr} to fail closed`);
    assert.throws(() => validateLocalMeshAddress(addr), TransportAddressError);
  }
});

// ---------------------------------------------------------------------------
// 3. Signed Envelopes, Capability Tokens, Tamper Rejection & Zero Leakage
// ---------------------------------------------------------------------------

test('signed capability tokens and envelopes verify cleanly and reject 1-byte tampering, wrong rooms, expired tokens, and read-only writes', () => {
  const secret = 'room-secret-key-2026';
  const now = 1_797_640_000_000;

  const token = issueRoomCapabilityToken({
    roomId: 'room:court-1',
    spaceId: 'space:ethos',
    actorId: 'coach:jibran',
    actorKind: 'person',
    role: 'member',
    capabilities: ['read', 'write'],
    secret,
    issuedAt: now,
    expiresAt: now + 60_000,
  });

  const claims = verifyRoomCapabilityToken(token, {
    secret,
    expectedRoomId: 'room:court-1',
    requiredCapability: 'write',
    now: now + 1000,
  });
  assert.equal(claims.actorId, 'coach:jibran');

  // Expired token rejected
  assert.throws(
    () => verifyRoomCapabilityToken(token, { secret, expectedRoomId: 'room:court-1', now: now + 120_000 }),
    EnvelopeVerificationError
  );

  // Tampered token rejected
  const tamperedToken = `${token.slice(0, -1)}${token.endsWith('a') ? 'b' : 'a'}`;
  assert.throws(
    () => verifyRoomCapabilityToken(tamperedToken, { secret, expectedRoomId: 'room:court-1', now }),
    EnvelopeVerificationError
  );

  // Valid signed envelope
  const env = signSyncEnvelope(
    { op: 'update_cursor', payload: { x: 412, y: 220, pinched: false } },
    { secret, roomId: 'room:court-1', spaceId: 'space:ethos', actorId: 'coach:jibran', seq: 1, sentAt: now, capabilityToken: token }
  );
  assert.equal(verifySyncEnvelope(env, { secret, expectedRoomId: 'room:court-1', requireCapabilityToken: true, now }).ok, true);

  // 1-byte payload tamper rejected
  const tamperedPayload = structuredClone(env);
  tamperedPayload.payload.x = 413;
  assert.throws(
    () => verifySyncEnvelope(tamperedPayload, { secret, expectedRoomId: 'room:court-1', now }),
    EnvelopeVerificationError
  );

  // Room mismatch rejected
  assert.throws(
    () => verifySyncEnvelope(env, { secret, expectedRoomId: 'room:other', now }),
    EnvelopeVerificationError
  );

  // Read-only capability token cannot send write deltas
  const roToken = issueRoomCapabilityToken({
    roomId: 'room:court-1',
    spaceId: 'space:ethos',
    actorId: 'viewer:1',
    role: 'read-only',
    capabilities: ['read'],
    secret,
    issuedAt: now,
    expiresAt: now + 60_000,
  });
  const roEnv = signSyncEnvelope(
    { op: 'pin_card', payload: { cardId: 'c1', title: 'Hijack' } },
    { secret, roomId: 'room:court-1', spaceId: 'space:ethos', actorId: 'viewer:1', seq: 1, sentAt: now, capabilityToken: roToken }
  );
  assert.throws(
    () => verifySyncEnvelope(roEnv, { secret, expectedRoomId: 'room:court-1', requireCapabilityToken: true, now }),
    EnvelopeVerificationError
  );
});

test('zero inference payload leakage: heavy compute ops, raw audio/video/tensors, and oversized payloads are refused fail-closed', () => {
  // Valid lightweight deltas pass
  for (const op of ['add_layer', 'update_cursor', 'pin_card', 'voice_state', 'dissolve_actor']) {
    const res = assertNoHeavyComputeLeak({ op, payload: { x: 10, y: 20, cue: 'ready' } });
    assert.equal(res.ok, true);
  }

  // Heavy compute operations refused
  for (const op of ['stt', 'tts', 'vision', 'local_llm', 'raw_audio', 'inference_request']) {
    assert.throws(() => assertNoHeavyComputeLeak({ op, payload: {} }), HeavyComputePolicyError);
  }

  // Forbidden nested keys refused
  const leakPayloads = [
    { op: 'voice_state', payload: { state: 'speaking', audioBuffer: 'base64...' } },
    { op: 'voice_state', payload: { nested: { pcmFrame: [1, 2, 3] } } },
    { op: 'pin_card', payload: { title: 'x', meta: { videoFrame: 'frame0' } } },
    { op: 'pin_card', payload: { llmPrompt: 'secret local prompt' } },
    { op: 'pin_card', payload: { raw: new Uint8Array([1, 2, 3]) } },
    { op: 'voice_state', payload: { clip: 'data:audio/wav;base64,UklGRg==' } },
    { op: 'pin_card', payload: { workload: 'vision', execution: 'remote' } },
    { op: 'pin_card', payload: { huge: 'x'.repeat(20_000) } },
  ];

  for (const badDelta of leakPayloads) {
    assert.throws(() => assertNoHeavyComputeLeak(badDelta), HeavyComputePolicyError);
  }
});

// ---------------------------------------------------------------------------
// 4. Tailscale P2P, Provider-Agnostic Cloud Sync, Hybrid Failover & Local-Only
// ---------------------------------------------------------------------------

test('tailscale_p2p delivers signed deltas over Tailscale mesh, tracks peer RTT, deduplicates replays, and refuses public peers', async () => {
  const secret = 'mesh-secret';
  const received = [];

  const peerA = new TailscaleP2PTransport({
    roomId: 'room:mesh',
    actorId: 'jibran',
    secret,
    localAddress: '100.64.1.10:7777',
  });
  const peerB = new TailscaleP2PTransport({
    roomId: 'room:mesh',
    actorId: 'alec',
    secret,
    localAddress: '100.64.1.20:7777',
  });
  peerB.on('delta', (env) => received.push(env));

  // Public peer rejected
  assert.throws(
    () => peerA.addPeer({ peerId: 'public-evil', address: '8.8.8.8:7777' }),
    TransportAddressError
  );

  // Tailscale peer added and pinged
  peerA.addPeer({
    peerId: 'alec-mac',
    actorId: 'alec',
    address: '100.64.1.20:7777',
    sendFn: (env) => peerB.receiveEnvelope(env, { fromAddress: '100.64.1.10:7777', fromPeerId: 'jibran-mac' }),
    pingFn: async () => 4.2,
  });

  const pinged = await peerA.pingPeer('alec-mac');
  assert.equal(pinged.status, 'connected');
  assert.equal(pinged.rttMs, 4.2);

  const sendRes = await peerA.sendDelta({
    op: 'update_cursor',
    payload: { x: 120, y: 340, pinched: true },
  });
  assert.equal(sendRes.ok, true);
  assert.equal(sendRes.zeroCogs, true);
  assert.deepEqual(sendRes.deliveredTo, ['alec-mac']);
  assert.equal(received.length, 1);
  assert.equal(received[0].payload.x, 120);

  // Replaying same signed envelope is deduplicated
  const dup = peerB.receiveEnvelope(sendRes.envelope, { fromAddress: '100.64.1.10:7777' });
  assert.equal(dup.duplicate, true);
  assert.equal(received.length, 1);
});

test('cloud_sync supports provider-agnostic InMemory, HTTP Relay, and Postgres (Elestio/self-hosted) adapters and rejects tampered cloud rows', async () => {
  const secret = 'cloud-secret';
  const store = new InMemoryCloudStoreAdapter();

  const alice = new CloudSyncTransport({ roomId: 'room:locket', actorId: 'alice', secret, storeAdapter: store });
  const bob = new CloudSyncTransport({ roomId: 'room:locket', actorId: 'bob', secret, storeAdapter: store });

  await alice.sendDelta({ op: 'pin_card', payload: { cardId: 'note-1', title: 'Morning Note', body: 'On court at 8am' } });
  const snapReceipt = await alice.saveSnapshot({ cards: [{ cardId: 'note-1', title: 'Morning Note' }] });
  assert.equal(snapReceipt.ok, true);

  const pulled = await bob.pullDeltas();
  assert.equal(pulled.count, 1);
  assert.equal(pulled.deltas[0].payload.cardId, 'note-1');

  const loadedSnap = await bob.loadLatestSnapshot();
  assert.equal(loadedSnap.state.cards[0].cardId, 'note-1');

  // Tampered snapshot rejected fail-closed
  const tamperedSnap = structuredClone(loadedSnap);
  tamperedSnap.state.cards[0].title = 'Forged by relay';
  assert.throws(() => verifyLayerSnapshot(tamperedSnap, { secret, expectedRoomId: 'room:locket' }), EnvelopeVerificationError);

  // PostgresRelayStoreAdapter generates parameterized queries & DDL without vendor lock-in
  const pgQueries = [];
  const pgAdapter = new PostgresRelayStoreAdapter({
    tablePrefix: 'ethos_sync',
    query: async (sql, params) => {
      pgQueries.push({ sql, params });
      if (sql.startsWith('INSERT INTO ethos_sync_deltas')) {
        return { rows: [{ seq: 7, stored_at: 123456 }] };
      }
      if (sql.startsWith('SELECT seq')) {
        return { rows: [] };
      }
      return { rows: [] };
    },
  });
  const ddl = pgAdapter.ensureSchemaSql();
  assert.match(ddl, /CREATE TABLE IF NOT EXISTS ethos_sync_deltas/);
  assert.match(ddl, /CREATE TABLE IF NOT EXISTS ethos_sync_snapshots/);
  const pgCloud = new CloudSyncTransport({ roomId: 'room:pg', actorId: 'coach', secret, storeAdapter: pgAdapter });
  const pgRes = await pgCloud.sendDelta({ op: 'add_layer', payload: { layerId: 'l1', title: 'Court' } });
  assert.equal(pgRes.seq, 7);
  assert.equal(pgQueries[0].params[0], 'room:pg');

  // HttpRelayStoreAdapter calls standard REST endpoints with custom fetch
  const httpCalls = [];
  const httpAdapter = new HttpRelayStoreAdapter({
    baseUrl: 'https://relay.example.invalid/v1/',
    headers: { authorization: 'Bearer test-token' },
    fetchImpl: async (url, init) => {
      httpCalls.push({ url, method: init.method });
      return { ok: true, status: 200, json: async () => ({ seq: 11, storedAt: 999 }) };
    },
  });
  const httpCloud = new CloudSyncTransport({ roomId: 'room:http', actorId: 'coach', secret, storeAdapter: httpAdapter });
  const httpRes = await httpCloud.sendDelta({ op: 'voice_state', payload: { state: 'cue', cue: 'Nice topspin' } });
  assert.equal(httpRes.seq, 11);
  assert.equal(httpCalls[0].url, 'https://relay.example.invalid/v1/rooms/room%3Ahttp/deltas');
});

test('hybrid_failover prefers zero-COGS tailscale_p2p, fails over cleanly to cloud_sync on outage, and auto-recovers', async () => {
  const secret = 'hybrid-secret';
  const sharedCloud = new InMemoryCloudStoreAdapter();
  const events = [];
  let peerOnline = true;

  const hybrid = createSyncTransport({
    mode: 'hybrid_failover',
    roomId: 'room:hybrid-1',
    actorId: 'jibran',
    secret,
    localAddress: '100.64.2.1:7777',
    cloudStoreAdapter: sharedCloud,
  });

  hybrid.on('transport:failover', (e) => events.push({ kind: 'failover', ...e }));
  hybrid.on('transport:recovered', (e) => events.push({ kind: 'recovered', ...e }));

  const p2pDelivered = [];
  hybrid.addPeer({
    peerId: 'remote-mac',
    actorId: 'alec',
    address: 'alec-mac.tail99.ts.net',
    sendFn: async (env) => {
      if (!peerOnline) throw new Error('Tailscale peer unreachable');
      p2pDelivered.push(env);
    },
    pingFn: async () => {
      if (!peerOnline) throw new Error('Ping timeout');
      return 3.5;
    },
  });

  // 1. Healthy P2P path (zero COGS)
  const res1 = await hybrid.sendDelta({ op: 'update_cursor', payload: { x: 10, y: 20 } });
  assert.equal(res1.transport, 'tailscale_p2p');
  assert.equal(p2pDelivered.length, 1);
  assert.equal(hybrid.getStatus().zeroCogsActive, true);

  // 2. Peer drops -> seamless failover to cloud_sync
  peerOnline = false;
  const res2 = await hybrid.sendDelta({ op: 'pin_card', payload: { cardId: 'c-failover', title: 'Offline fallback' } });
  assert.equal(res2.transport, 'cloud_sync');
  assert.equal(res2.failoveredFrom, 'tailscale_p2p');
  assert.equal(hybrid.getStatus().activeTransport, 'cloud_sync');
  assert.equal(hybrid.getStatus().failoverCount, 1);
  assert.equal(events[0].kind, 'failover');

  // Verify delta actually landed in cloud store
  const cloudRows = await sharedCloud.pullDeltas('room:hybrid-1');
  assert.equal(cloudRows.length, 1);
  assert.equal(cloudRows[0].envelope.payload.cardId, 'c-failover');

  // 3. Peer returns -> probeP2PRecovery restores tailscale_p2p
  peerOnline = true;
  const recovery = await hybrid.probeP2PRecovery();
  assert.equal(recovery.recovered, true);
  assert.equal(recovery.activeTransport, 'tailscale_p2p');
  assert.equal(events[1].kind, 'recovered');

  const res3 = await hybrid.sendDelta({ op: 'update_cursor', payload: { x: 50, y: 60 } });
  assert.equal(res3.transport, 'tailscale_p2p');
  assert.equal(p2pDelivered.length, 2);
});

test('local_only privacy enforcement blocks peers, cloud adapters, and network egress while keeping heavy-compute guards active', async () => {
  assert.throws(
    () => createSyncTransport({ mode: 'local_only', peers: [{ peerId: 'p1', address: '127.0.0.1' }] }),
    LocalOnlyPrivacyError
  );
  assert.throws(
    () => createSyncTransport({ mode: 'local_only', cloudStoreAdapter: new InMemoryCloudStoreAdapter() }),
    LocalOnlyPrivacyError
  );

  const local = createSyncTransport({ mode: 'local_only', roomId: 'room:private', actorId: 'jibran' });
  assert.throws(() => local.addPeer({ peerId: 'p1', address: '100.64.0.2' }), LocalOnlyPrivacyError);
  await assert.rejects(() => local.pullCloudDeltas(), LocalOnlyPrivacyError);
  await assert.rejects(() => local.saveCloudSnapshot({}), LocalOnlyPrivacyError);

  const seen = [];
  local.on('delta', (env) => seen.push(env));
  const res = await local.sendDelta({ op: 'pin_card', payload: { cardId: 'priv-1', title: 'On-device only' } });
  assert.equal(res.transport, 'local_only');
  assert.equal(res.networkEgress, false);
  assert.equal(local.getStatus().networkEgressCount, 0);
  assert.equal(seen.length, 1);

  // Heavy compute payload still blocked even in local_only delta channel
  await assert.rejects(
    () => local.sendDelta({ op: 'voice_state', payload: { audioBuffer: 'raw-mic' } }),
    HeavyComputePolicyError
  );
});

// ---------------------------------------------------------------------------
// 5. Drop-In B2B Embeddable `xdive` SDK Lifecycle, Bézier, N x N Visibility & Approval Gate
// ---------------------------------------------------------------------------

test('B2B SDK cubic Bezier cursor interpolation produces smooth C1 trajectories and endpoints', () => {
  const curve = buildCursorBezierCurve({ x: 0, y: 0 }, { x: 200, y: 100 }, { vx: 600, vy: -200 }, 64);
  const start = evaluateCubicBezier(curve.p0, curve.p1, curve.p2, curve.p3, 0);
  const mid = evaluateCubicBezier(curve.p0, curve.p1, curve.p2, curve.p3, 0.5);
  const end = evaluateCubicBezier(curve.p0, curve.p1, curve.p2, curve.p3, 1);

  assert.deepEqual(start, { x: 0, y: 0 });
  assert.deepEqual(end, { x: 200, y: 100 });
  // Non-linear curvature due to incoming velocity (linear midpoint would be (100, 50))
  assert.notEqual(Math.round(mid.y), 50);

  const interp = new CursorInterpolator({ interpolationMs: 64 });
  interp.upsertTarget('coach', { x: 100, y: 100, nowMs: 1000 });
  interp.upsertTarget('coach', { x: 300, y: 200, nowMs: 1016 });

  const frameHalf = interp.step(1048)[0];
  assert.ok(frameHalf.x > 100 && frameHalf.x < 300);
  assert.ok(frameHalf.y > 100 && frameHalf.y < 200);
  assert.ok(frameHalf.trail.length >= 2);

  const frameEnd = interp.step(1080)[0];
  assert.equal(Math.round(frameEnd.x), 300);
  assert.equal(Math.round(frameEnd.y), 200);
});

test('B2B SDK mount/unmount, pointer-events:none overlay, N x N visibility matrix, card pinning, voice/gesture bus, and Allow/Stop gate', async () => {
  const { doc, body, drawCalls } = createMockDom();
  let clock = 10_000;

  const events = [];
  const layer = mountXdiveLayer({
    container: body,
    document: doc,
    transport: 'local_only',
    localActor: { actorId: 'student:alex', actorKind: 'person', label: 'Alex', color: '#38bdf8' },
    actors: [
      { actorId: 'coach:jibran', actorKind: 'person', label: 'Coach', color: '#22c55e' },
      { actorId: 'ai:biomech', actorKind: 'ai', label: 'Swing AI', color: '#f59e0b' },
    ],
    autoStartLoop: false,
    nowFn: () => clock,
  });

  // Non-blocking pointer-events: none verified on overlay root & canvas
  assert.equal(layer.mounted, true);
  assert.equal(layer.overlayElement.style.pointerEvents, 'none');
  assert.equal(layer.canvasElement.style.pointerEvents, 'none');
  assert.equal(body.children.length, 1);

  layer.on('gesture', (g) => events.push(g));
  layer.on('voice:state', (v) => events.push(v));

  await layer.updateCursor({ actorId: 'coach:jibran', x: 200, y: 150, timestamp: clock });
  await layer.updateCursor({ actorId: 'ai:biomech', x: 400, y: 300, timestamp: clock });
  await layer.pinCard({
    cardId: 'card:coach',
    actorId: 'coach:jibran',
    title: 'Split Step',
    body: 'Land before opponent contact',
    x: 210,
    y: 160,
  });
  await layer.pinCard({
    cardId: 'card:ai',
    actorId: 'ai:biomech',
    title: 'Hip-Shoulder Separation',
    body: '42° peak torque',
    x: 410,
    y: 310,
  });

  assert.equal(layer.getCards('student:alex').length, 2);
  assert.equal(layer.getCursors('student:alex').length, 2);

  // N x N per-actor visibility matrix: student hides AI, while coach STILL sees AI!
  layer.setActorVisibility('student:alex', 'ai:biomech', false);
  assert.equal(layer.isActorVisible('student:alex', 'ai:biomech'), false);
  assert.equal(layer.isActorVisible('coach:jibran', 'ai:biomech'), true);
  assert.equal(layer.getCards('student:alex').length, 1);
  assert.equal(layer.getCards('student:alex')[0].cardId, 'card:coach');
  assert.equal(layer.getCards('coach:jibran').length, 2);
  assert.equal(layer.getCursors('student:alex').length, 1);

  const matrix = layer.getVisibilityMatrix();
  assert.equal(matrix['student:alex']['ai:biomech'], false);
  assert.equal(matrix['coach:jibran']['ai:biomech'], true);

  // Shorthand setActorVisibility(targetId, true) re-enables for localActor
  layer.setActorVisibility('ai:biomech', true);
  assert.equal(layer.getCards('student:alex').length, 2);

  // Voice & gesture event bus
  await layer.emitVoiceState({ actorId: 'coach:jibran', state: 'speaking', cue: 'Good recovery step!', level: 0.8 });
  layer.emitGesture({ actorId: 'student:alex', gesture: 'pinch_zoom', x: 300, y: 200 });
  assert.equal(events.length, 2);

  // Render frame exercises canvas draw commands
  clock += 32;
  const frame = layer.renderFrame(clock);
  assert.equal(frame.cursors.length, 2);
  assert.ok(drawCalls.some((c) => c[0] === 'clearRect'));
  assert.ok(drawCalls.some((c) => c[0] === 'arc'));

  // Inline Allow / Stop approval gate via rendered DOM button click (with pointer-events: auto on pill)
  const approvalPromise = layer.requestApproval({
    requestId: 'req-1',
    actorId: 'ai:biomech',
    action: 'overlay_slowmo',
    summary: 'Enable 0.5x swing overlay?',
  });
  assert.equal(layer.getPendingApprovals().length, 1);
  const approvalsContainer = layer.overlayElement.children[2];
  assert.equal(approvalsContainer.style.pointerEvents, 'none');
  const pill = approvalsContainer.children[0];
  assert.equal(pill.style.pointerEvents, 'auto');
  const allowBtn = pill.children[1];
  allowBtn.click();
  const approvalResult = await approvalPromise;
  assert.equal(approvalResult.decision, 'allow');
  assert.equal(layer.getPendingApprovals().length, 0);

  // Dissolve actor removes their cursor & cards immediately
  await layer.dissolveActor('ai:biomech', { reason: 'session_ended' });
  assert.equal(layer.isActorVisible('coach:jibran', 'ai:biomech'), false);
  assert.equal(layer.getCards('coach:jibran').length, 1);

  // Fail-closed: dangling approval resolves to 'stop' on unmount and DOM is cleaned up
  const danglingPromise = layer.requestApproval({
    requestId: 'req-dangling',
    actorId: 'coach:jibran',
    action: 'export_clip',
    summary: 'Export clip?',
  });
  assert.equal(layer.unmount(), true);
  const danglingRes = await danglingPromise;
  assert.equal(danglingRes.decision, 'stop');
  assert.equal(danglingRes.reason, 'unmounted');
  assert.equal(body.children.length, 0);
  assert.equal(layer.mounted, false);
  await assert.rejects(() => layer.pinCard({ title: 'After unmount' }), /unmounted/);
});

test('Ethos School of Tennis live coaching embed example runs end-to-end on tailscale_p2p, cloud_sync, and hybrid_failover', async () => {
  for (const mode of ['tailscale_p2p', 'cloud_sync', 'hybrid_failover']) {
    const { doc, body } = createMockDom();
    const session = await runEthosLiveCoachingSession({
      container: body,
      document: doc,
      transportMode: mode,
    });

    try {
      assert.equal(session.studentLayer.mounted, true);
      assert.equal(session.studentLayer.overlayElement.style.pointerEvents, 'none');

      // Student received Coach's swing-plane annotation + AI's local contact-point ring
      const studentCards = session.studentLayer.getCards('student:alex');
      assert.equal(studentCards.length, 2, `Expected 2 cards in ${mode} mode`);
      const swingCard = studentCards.find((c) => c.cardId === 'card:swing-plane-1');
      assert.ok(swingCard, `Missing coach swing plane card in ${mode} mode`);
      assert.equal(swingCard.geometry.type, 'line');

      const contactCard = studentCards.find((c) => c.cardId === 'card:contact-zone-1');
      assert.ok(contactCard, `Missing AI contact point card in ${mode} mode`);
      assert.equal(contactCard.metadata.visionExecution, 'local_device');

      // Coach cursor & voice cue arrived on student's screen
      const voiceStates = session.studentLayer.getVoiceStates();
      assert.ok(voiceStates.some((v) => v.actorId === 'coach:jibran' && v.cue.includes('Unit turn')));

      // Approval gate approved slow-mo playback change cleanly
      assert.equal(session.approval.decision, 'allow');
      assert.equal(session.frame.cards.length, 2);
    } finally {
      session.cleanup();
    }
    assert.equal(body.children.length, 0);
  }
});
