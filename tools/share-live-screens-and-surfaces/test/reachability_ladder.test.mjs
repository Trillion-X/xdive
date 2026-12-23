// tools/share-live-screens-and-surfaces/test/reachability_ladder.test.mjs
//
// Hostile verification suite for Gates H1, H3, H9, H10 + zero HOME-path leak check.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  DEFAULT_SHARE_TRANSPORTS,
  ReachabilityLadder,
  classifyOriginReachScope,
} from '../do-work/reachability_ladder.mjs';
import { SurfaceRoom, SurfaceValidationError } from '../do-work/surface_room.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';

const TOOL_ROOT = fileURLToPath(new URL('..', import.meta.url));

test('H1: classifyOriginReachScope hard-refuses loopback, classifies LAN, rejects plaintext public HTTP, and accepts public HTTPS', () => {
  const loopbackCases = [
    'http://127.0.0.1:8765',
    'https://127.0.0.1:8791',
    'http://127.0.0.2:9000',
    'http://127.255.255.254:80',
    'http://localhost:8791',
    'https://sub.localhost:443',
    'http://0.0.0.0:8791',
    'http://[::1]:8791',
    'https://[::1]/r/room-1',
    'http://[::ffff:127.0.0.1]:8791',
    'http://2130706433:8791', // decimal 127.0.0.1 normalized by WHATWG URL
  ];
  for (const url of loopbackCases) {
    const cls = classifyOriginReachScope(url);
    assert.equal(cls.reach_scope, 'loopback', `expected loopback for ${url}, got ${JSON.stringify(cls)}`);
    assert.equal(cls.allowed_for_remote, false, `expected allowed_for_remote=false for ${url}`);
    assert.equal(cls.allow_default_copy_link, false, `expected allow_default_copy_link=false for ${url}`);
  }

  const lanCases = [
    'http://192.168.1.42:8791',
    'https://10.0.0.5:8443',
    'http://172.16.4.12:8791',
    'http://169.254.10.2:8791',
    'http://macbook.local:8791',
    'http://[fd00::1234]:8791',
    'http://[fe80::1]:8791',
  ];
  for (const url of lanCases) {
    const cls = classifyOriginReachScope(url);
    assert.equal(cls.reach_scope, 'lan', `expected lan for ${url}, got ${JSON.stringify(cls)}`);
    assert.equal(cls.allowed_for_remote, false);
    assert.equal(cls.allow_default_copy_link, true);
  }

  // Plaintext public HTTP must be refused fail-closed (no WebCrypto/RTCRtpScriptTransform outside Secure Context)
  const insecurePublic = classifyOriginReachScope('http://join.goxdive.com');
  assert.equal(insecurePublic.reach_scope, 'insecure_public_http');
  assert.equal(insecurePublic.allowed_for_remote, false);
  assert.equal(insecurePublic.allow_default_copy_link, false);

  // Public HTTPS -> global
  const globalOrigin = classifyOriginReachScope('https://join.goxdive.com');
  assert.equal(globalOrigin.reach_scope, 'global');
  assert.equal(globalOrigin.allowed_for_remote, true);
  assert.equal(globalOrigin.allow_default_copy_link, true);
});

test('H1: blackholed global & LAN probes hard-refuse remote sharing with loopback scope and allow_default_copy_link=false', async () => {
  const ladder = new ReachabilityLadder({
    config: DEFAULT_SHARE_TRANSPORTS,
    env: {},
    probeFn: async () => ({ ok: false, status: 0, latency_ms: 5, reason: 'NETWORK_BLACKHOLED' }),
  });

  const verdict = await ladder.resolve({
    loopbackOrigin: 'http://127.0.0.1:49152',
  });
  assert.equal(verdict.reach_scope, 'loopback');
  assert.equal(verdict.allowed_for_remote, false);
  assert.equal(verdict.allow_default_copy_link, false);
  assert.match(verdict.plain_status, /This Mac only/i);
  assert.equal(verdict.primary_action, 'Retry internet connection');

  // Even if a user supplies a custom URL claiming to be a relay, 127.0.0.1 is forced to loopback!
  const customLoopback = await ladder.resolve({
    force: true,
    customOrigin: 'http://127.0.0.1:8791',
  });
  assert.equal(customLoopback.reach_scope, 'loopback');
  assert.equal(customLoopback.allow_default_copy_link, false);
});

test('H3: open-DATA synthetic custom transport route is selected with zero code changes (zero closed enums)', async () => {
  const customConfig = structuredClone(DEFAULT_SHARE_TRANSPORTS);
  assert.equal(customConfig.schema, 'trillion.share-transports.v1');

  // Inject a brand-new route kind that does not exist anywhere in source code
  customConfig.routes.push({
    id: 'synthetic_corp_relay',
    priority: 5,
    enabled: true,
    default_visible: false,
    reach_scope: 'global',
    kind: 'enterprise_zero_trust_relay_v99',
    origin: 'https://relay.acme-corp.example',
    ice_profile: 'self_hosted_eturnal_ice',
    label: 'Acme Corp Private Relay',
    description: 'Synthetic test route verifying zero closed transport enums.',
  });

  const probed = [];
  const ladder = new ReachabilityLadder({
    config: customConfig,
    env: {},
    probeFn: async (origin) => {
      probed.push(origin);
      return { ok: true, status: 200, latency_ms: 12, body: { ok: true } };
    },
  });

  const verdict = await ladder.resolve();
  assert.equal(verdict.route_id, 'synthetic_corp_relay');
  assert.equal(verdict.route_kind, 'enterprise_zero_trust_relay_v99');
  assert.equal(verdict.origin, 'https://relay.acme-corp.example');
  assert.equal(verdict.reach_scope, 'global');
  assert.equal(verdict.allow_default_copy_link, true);
  assert.ok(verdict.available_routes.some((r) => r.id === 'synthetic_corp_relay'));
  assert.ok(probed.includes('https://relay.acme-corp.example'));
});

test('H10: Decide-Once reachability cache serves 100 consecutive reads with exactly 1 probe until invalidated or TTL expires', async () => {
  let now = 1_797_000_000_000;
  let probeHits = 0;

  const singleRouteConfig = {
    ...structuredClone(DEFAULT_SHARE_TRANSPORTS),
    routes: [
      {
        id: 'managed_goxdive_rendezvous',
        priority: 10,
        enabled: true,
        reach_scope: 'global',
        kind: 'https_rendezvous',
        origin: 'https://join.goxdive.com',
        ice_profile: 'managed_goxdive_ice',
        label: 'Managed global relay',
      },
    ],
  };

  const ladder = new ReachabilityLadder({
    config: singleRouteConfig,
    env: {},
    nowFn: () => now,
    probeFn: async () => {
      probeHits += 1;
      return { ok: true, status: 200, latency_ms: 8, body: { ok: true } };
    },
  });

  // 100 tight-loop reads -> exactly 1 probe!
  for (let i = 0; i < 100; i += 1) {
    const v = await ladder.resolve();
    assert.equal(v.route_id, 'managed_goxdive_rendezvous');
    assert.equal(v.from_cache, i > 0);
  }
  assert.equal(probeHits, 1, 'expected exactly 1 probe across 100 reads');
  assert.equal(ladder.totalProbesExecuted, 1);

  // Network-change invalidation triggers 1 fresh probe
  ladder.invalidate('network_change');
  const afterInvalidation = await ladder.resolve();
  assert.equal(afterInvalidation.from_cache, false);
  assert.equal(probeHits, 2);

  // Advancing past TTL triggers 1 fresh probe
  now += DEFAULT_SHARE_TRANSPORTS.probe_policy.decide_once_cache_ttl_ms + 1;
  const afterTtl = await ladder.resolve();
  assert.equal(afterTtl.from_cache, false);
  assert.equal(probeHits, 3);
});

test('H9: Free-Trillion self-host independence & zero /Users/<home> path leaks across tool files', async () => {
  // Pure self-hosted config with ZERO goxdive / cloudflare / tailscale entries
  const selfHostConfig = {
    schema: 'trillion.share-transports.v1',
    probe_policy: DEFAULT_SHARE_TRANSPORTS.probe_policy,
    reach_scopes: DEFAULT_SHARE_TRANSPORTS.reach_scopes,
    ice_server_profiles: {
      self_hosted_only: {
        id: 'self_hosted_only',
        stun_urls: ['stun:turn.my-vps.example:3478'],
        turn_urls: ['turns:turn.my-vps.example:443?transport=tcp'],
        credential_mode: 'ephemeral_hmac_sha1',
        credential_ttl_seconds: 600,
      },
    },
    routes: [
      {
        id: 'my_self_hosted_caddy',
        priority: 10,
        enabled: true,
        reach_scope: 'global',
        kind: 'https_rendezvous',
        origin: 'https://share.my-vps.example',
        ice_profile: 'self_hosted_only',
        label: 'My VPS',
      },
    ],
  };

  const ladder = new ReachabilityLadder({
    config: selfHostConfig,
    env: {},
    probeFn: async (origin) => {
      assert.equal(origin, 'https://share.my-vps.example');
      return { ok: true, status: 200, latency_ms: 5, body: { ok: true } };
    },
  });
  const verdict = await ladder.resolve();
  assert.equal(verdict.reach_scope, 'global');
  assert.equal(verdict.origin, 'https://share.my-vps.example');

  // Scan every file in tools/share-live-screens-and-surfaces for personal HOME path leaks
  const forbiddenNeedle = '/' + 'Users/' + 'brianakhtar';
  const leaks = [];
  function walk(dir) {
    for (const entry of readdirSync(dir)) {
      if (entry === '__pycache__' || entry === 'target' || entry === 'node_modules' || entry.startsWith('.')) continue;
      const full = join(dir, entry);
      const st = statSync(full);
      if (st.isDirectory()) walk(full);
      else if (st.isFile()) {
        const txt = readFileSync(full, 'utf8');
        if (txt.includes(forbiddenNeedle)) leaks.push(full);
      }
    }
  }
  walk(TOOL_ROOT);
  assert.deepEqual(leaks, [], `found personal HOME path leaks in: ${leaks.join(', ')}`);
});

test('H1+H4: SurfaceRoom.buildJoinUrl and signal_server refuse 127.0.0.1:8765 as a remote invite link', async () => {
  const room = new SurfaceRoom({ host_actor: 'host-mac', signaling_origin: 'http://127.0.0.1:8765' });
  const minted = room.mintToken({ actor_id: 'alec-ca', acl_mode: 'draw' });

  // Hard refusal by default on loopback
  assert.throws(
    () => room.buildJoinUrl(minted.token, { origin: 'http://127.0.0.1:8765', e2ee_key: 'k_test_123' }),
    (err) => err instanceof SurfaceValidationError && err.code === 'LOOPBACK_REFUSED_FOR_REMOTE',
  );

  // Safe wrapper returns honest structured status
  const safeBad = room.buildSafeJoinResult(minted.token, {
    origin: 'http://127.0.0.1:8765',
    e2ee_key: 'k_test_123',
  });
  assert.equal(safeBad.ok, false);
  assert.equal(safeBad.status, 'remote_relay_not_configured');
  assert.equal(safeBad.invite_url, null);
  assert.equal(safeBad.reach_scope, 'loopback');
  assert.equal(safeBad.allow_default_copy_link, false);

  // Valid remote HTTPS emits fragment-only #t=...&k=... with zero query string
  const safeGood = room.buildSafeJoinResult(minted.token, {
    origin: 'https://join.goxdive.com',
    e2ee_key: 'k_test_123',
  });
  assert.equal(safeGood.ok, true);
  assert.equal(safeGood.status, 'ok');
  assert.equal(safeGood.reach_scope, 'global');
  assert.equal(safeGood.allow_default_copy_link, true);
  assert.ok(!safeGood.invite_url.includes('?'));
  assert.ok(safeGood.invite_url.includes('#t='));
  assert.ok(safeGood.invite_url.includes('&k=k_test_123'));

  // signal_server running on loopback with no publicUrl refuses returning a loopback join_url
  const signal = createSignalServer({ env: {} });
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  try {
    const res = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-mac',
        invites: [{ actor_id: 'jen-ny', acl_mode: 'draw' }],
      }),
    });
    assert.equal(res.status, 201);
    const body = await res.json();
    assert.equal(body.status, 'remote_relay_not_configured');
    assert.equal(body.host_url, null);
    assert.equal(body.invites['jen-ny'].join_url, null);
    assert.equal(body.reach_scope, 'loopback');
    assert.equal(body.allow_default_copy_link, false);
  } finally {
    await signal.close();
  }
});

test('no route promises a link that browsers refuse: a plain Wi-Fi address has no encryption', () => {
  assert.deepEqual(DEFAULT_SHARE_TRANSPORTS.routes.filter((r) => r.reach_scope === 'lan').map((r) => r.id), []);
});
