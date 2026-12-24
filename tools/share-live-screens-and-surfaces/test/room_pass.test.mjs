// Who may open a room: the pass is optional until the server's own date, and joining never asks for one.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';

import { createSignalServer } from '../do-work/signal_server.mjs';
import { readRoomPassRules } from '../do-work/room_pass.mjs';

const ORIGIN = 'https://rooms.example';
const pair = () => crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
const signer = pair();
const jwk = { ...signer.publicKey.export({ format: 'jwk' }), kid: 'k1' };
const part = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');

function pass(claims = {}, { key = signer.privateKey, header = {} } = {}) {
  const text = `${part({ alg: 'ES256', kid: 'k1', ...header })}.${part({ aud: ORIGIN, sub: 'ada', exp: Date.now() / 1000 + 300, ...claims })}`;
  return `${text}.${crypto.sign('sha256', Buffer.from(text), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url')}`;
}

async function withServer(env, run) {
  const server = createSignalServer({ host: '127.0.0.1', port: 0, publicUrl: ORIGIN, env });
  const { port } = await server.listen();
  const url = `http://127.0.0.1:${port}`;
  const post = async (path, body, token) => {
    const res = await fetch(`${url}${path}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', ...(token && { authorization: `Bearer ${token}` }) },
      body: JSON.stringify(body),
    });
    return { status: res.status, body: await res.json() };
  };
  try { await run(post); } finally { await server.close(); }
}

const keys = JSON.stringify([jwk]);
const past = '2026-01-01T00:00:00Z';
const future = '2999-01-01T00:00:00Z';

const BAD = [
  ['none', undefined],
  ['unreadable', 'hello'],
  ['unreadable', pass({}, { header: { alg: 'none' } })],
  ['unreadable', `${pass()}.x`],
  ['unknown signer', pass({}, { header: { kid: 'k2' } })],
  ['wrong signature', pass({}, { key: pair().privateKey })],
  ['wrong signature', pass().replace(/\.[^.]+\./, `.${part({ aud: ORIGIN, sub: 'ada', exp: 9e9 })}.`)],
  ['for another server', pass({ aud: 'https://other.example' })],
  ['for another host', pass({ sub: 'bo' })],
  ['run out', pass({ exp: Date.now() / 1000 - 61 })],
  ['run out', pass({ exp: undefined })],
];

test('your own server, with nothing set, opens rooms for everyone', () => withServer({}, async (post) => {
  assert.equal((await post('/rooms', { host_actor: 'ada' })).status, 201);
}));

test('before the date every room opens, and the answer says what the pass was', () => withServer({ XDIVE_ROOM_PASS_KEYS: keys, XDIVE_ROOM_PASS_FROM: future }, async (post) => {
  for (const [why, value] of [...BAD, ['good', pass()]]) {
    const made = await post('/rooms', { host_actor: 'ada', pass: value });
    assert.deepEqual([made.status, made.body.pass], [201, why]);
  }
}));

test('from the date only a good pass opens a room, and a friend joins with none', () => withServer({ XDIVE_ROOM_PASS_KEYS: keys, XDIVE_ROOM_PASS_FROM: past }, async (post) => {
  for (const [why, value] of BAD) {
    const made = await post('/rooms', { host_actor: 'ada', pass: value });
    assert.deepEqual([made.status, made.body.code], [403, 'ROOM_PASS_NEEDED'], why);
  }
  const made = await post('/rooms', { host_actor: 'ada', pass: pass() });
  assert.equal(made.status, 201);
  const invite = await post(`/rooms/${made.body.room_id}/invite`, { actor_id: 'bo', acl_mode: 'draw' }, made.body.host_token);
  assert.equal(invite.status, 201);
  assert.equal((await post(`/rooms/${made.body.room_id}/join`, {}, invite.body.token)).status, 200);
}));

test('a setting that cannot be read stops the server at start', () => {
  for (const env of [
    { XDIVE_ROOM_PASS_KEYS: '{' },
    { XDIVE_ROOM_PASS_FROM: past },
    { XDIVE_ROOM_PASS_KEYS: keys, XDIVE_ROOM_PASS_FROM: 'soon' },
    { XDIVE_ROOM_PASS_KEYS: JSON.stringify([{ ...signer.privateKey.export({ format: 'jwk' }), kid: 'k1' }]) },
    { XDIVE_ROOM_PASS_KEYS: JSON.stringify([{ ...jwk, kid: undefined }]) },
  ]) assert.throws(() => readRoomPassRules(env));
});
