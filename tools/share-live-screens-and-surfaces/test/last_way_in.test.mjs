// The last way in for strict networks: only when it is set up, only when somebody's connection failed, never past the free amount.
import { test } from 'node:test'; import assert from 'node:assert/strict';
import { createSignalServer } from '../do-work/signal_server.mjs';
import { LAST_WAY_STOPS_AT_BYTES, makeLastWayIn } from '../do-work/turn_credentials.mjs';

const KEYS = { CF_ACCOUNT_ID: 'acc', CF_USAGE_API_TOKEN: 'read', CF_TURN_KEY_ID: 'key', CF_TURN_API_TOKEN: 'main-key' };
function cloudflare(bytes) {
  const it = { bytes, pictures: 0, broken: false, calls: [], made: 0 };
  it.fetch = async (url, { body, headers }) => {
    const what = url.includes('graphql') ? 'count' : url.split('/').pop();
    it.calls.push(what === 'revoke' ? `revoke ${url.split('/').at(-2)}` : what);
    if (what === 'count') {
      assert.equal(headers.authorization, 'Bearer read');
      if (it.broken) return new Response('{"data":null,"errors":[{"message":"no"}]}');
      return Response.json({ data: { viewer: { accounts: [{ callsTurnUsageAdaptiveGroups: it.bytes === null ? [] : [{ sum: { egressBytes: it.bytes, ingressBytes: 0 } }],
        ...(it.pictures !== null && { callsUsageAdaptiveGroups: [{ sum: { egressBytes: it.pictures, ingressBytes: 0 } }] }) }] } }, errors: null });
    }
    if (what === 'revoke') return new Response(null, { status: 204 });
    assert.ok(JSON.parse(body).ttl <= 14400);
    it.made += 1;
    return Response.json({ iceServers: [{ urls: ['stun:stun.cloudflare.com:3478'] }, { urls: ['turn:turn.cloudflare.com:3478?transport=udp', 'turns:turn.cloudflare.com:443?transport=tcp'], username: `u${it.made}`, credential: 'c' }] });
  };
  return it;
}

test('without all four keys it is off and asks nobody', async () => {
  for (const missing of Object.keys(KEYS)) {
    const cf = cloudflare(0), way = makeLastWayIn({ env: { ...KEYS, [missing]: '' }, fetchImpl: cf.fetch });
    assert.deepEqual([way.isOn, await way.ask('r'), cf.calls], [false, [], []]);
  }
});

test('below the limit it gives port 443 only; at the limit, or when the count cannot be read, nothing', async () => {
  for (const [bytes, gives] of [[null, true], [LAST_WAY_STOPS_AT_BYTES - 1, true], [LAST_WAY_STOPS_AT_BYTES, false]]) {
    const cf = cloudflare(bytes), got = await makeLastWayIn({ env: KEYS, fetchImpl: cf.fetch }).ask('r');
    assert.deepEqual(got.map((s) => s.urls), gives ? [['turns:turn.cloudflare.com:443?transport=tcp']] : [], `${bytes}`);
    assert.equal(cf.made, gives ? 1 : 0);
  }
  // The relay and the picture server share the free amount. A count that names only one of them is no count.
  for (const [pictures, gives] of [[LAST_WAY_STOPS_AT_BYTES - 2, 1], [LAST_WAY_STOPS_AT_BYTES - 1, 0], [null, 0]]) {
    const both = Object.assign(cloudflare(1), { pictures });
    assert.equal((await makeLastWayIn({ env: KEYS, fetchImpl: both.fetch }).ask('r')).length, gives, `${pictures}`);
  }
  const cf = cloudflare(0); cf.broken = true;
  assert.deepEqual(await makeLastWayIn({ env: KEYS, fetchImpl: cf.fetch }).ask('r'), []);
  const away = async () => { throw new Error('no network'); };
  assert.deepEqual(await makeLastWayIn({ env: KEYS, fetchImpl: away }).ask('r'), []);
});

test('at the limit, or after five minutes without a count, the keys already given stop too', async () => {
  for (const broken of [false, true]) {
    let at = Date.UTC(2026, 11, 24);
    const cf = cloudflare(0), way = makeLastWayIn({ env: KEYS, fetchImpl: cf.fetch, now: () => at });
    await way.ask('one'); await way.ask('two');
    Object.assign(cf, broken ? { broken } : { bytes: LAST_WAY_STOPS_AT_BYTES });
    for (let minute = 1; minute <= 5; minute += 1) {
      at += 61_000; await way.look();
      const stopped = cf.calls.filter((c) => c.startsWith('revoke'));
      assert.deepEqual(stopped, broken && minute < 5 ? [] : ['revoke u1', 'revoke u2'], `${broken} minute ${minute}`);
    }
  }
});

test('on the server: the usual answer never names it, only a member may ask, and its keys stop with the room', async () => {
  const cf = cloudflare(0), signal = createSignalServer({ env: { ...KEYS, TURN_SHARED_SECRET: 's' }, fetchImpl: cf.fetch });
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  try {
    const made = signal.createRoom({ host_actor: 'ana' }, url), id = made.room.room_id;
    const ask = (query, token) => fetch(`${url}/rooms/${id}/ice-credentials${query}`, { headers: { authorization: `Bearer ${token}` } });
    const usual = await (await ask('', made.host_token)).json();
    assert.ok(usual.turn_provisioned && !JSON.stringify(usual).includes('turn.cloudflare.com'));
    assert.equal((await ask('?last_way=1', 'made-up')).status >= 400, true);
    assert.deepEqual(cf.calls, []);
    assert.equal((await (await ask('?last_way=1', made.host_token)).json()).ice_servers.length, 1);
    await fetch(`${url}/rooms/${id}`, { method: 'DELETE', headers: { authorization: `Bearer ${made.host_token}` } });
    await new Promise((done) => { setTimeout(done, 50); });
    assert.equal(cf.calls.at(-1), 'revoke u1');
  } finally { await signal.close?.(); }
});
