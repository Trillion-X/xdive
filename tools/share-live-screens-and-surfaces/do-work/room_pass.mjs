// Who may open a room on this server. Joining a room never asks.
//
// Anyone's own server needs nothing here: with no keys set, everyone may open rooms. A server that serves only some
// people lists the public keys of whoever may vouch for them, and the day from which a room needs a pass:
//   XDIVE_ROOM_PASS_KEYS   a JSON list of public keys (JWK, P-256), each with its `kid`. Not secret.
//   XDIVE_ROOM_PASS_FROM   an ISO time. Before it, or without it, a room opens with no pass too.
//
// A pass is a compact JWS (RFC 7515, ES256) signed for one host:
//   header  { alg: 'ES256', kid }
//   claims  { aud: this server's origin, sub: the room's host_actor, exp: seconds }
// It is checked with the public key alone: no database, and no call to whoever signed it.

import crypto from 'node:crypto';

const CLOCK_SKEW_S = 60;

const readPart = (part) => JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));

export function readRoomPassRules(env = process.env) {
  const jwks = JSON.parse(env.XDIVE_ROOM_PASS_KEYS || '[]');
  const from = env.XDIVE_ROOM_PASS_FROM ? Date.parse(env.XDIVE_ROOM_PASS_FROM) : null;
  // A setting that cannot be read stops the server at start, so it never runs with the door open by mistake.
  if (Number.isNaN(from)) throw new Error('XDIVE_ROOM_PASS_FROM is not a time');
  if (from !== null && jwks.length === 0) throw new Error('XDIVE_ROOM_PASS_FROM needs XDIVE_ROOM_PASS_KEYS');
  const keys = new Map(jwks.map((jwk) => {
    if (!jwk.kid || jwk.crv !== 'P-256' || jwk.d) throw new Error('XDIVE_ROOM_PASS_KEYS takes public P-256 keys, each with a kid');
    return [jwk.kid, crypto.createPublicKey({ key: jwk, format: 'jwk' })];
  }));
  return { keys, from };
}

/** 'good', 'none', or the reason the pass is not good. */
export function checkRoomPass(pass, { keys, host, audience, now_ms = Date.now() }) {
  if (pass == null || pass === '') return 'none';
  try {
    const [head, body, signature, extra] = String(pass).split('.');
    const { alg, kid } = readPart(head);
    if (extra !== undefined || alg !== 'ES256') return 'unreadable';
    const key = keys.get(kid);
    if (!key) return 'unknown signer';
    const signed = crypto.verify('sha256', Buffer.from(`${head}.${body}`), { key, dsaEncoding: 'ieee-p1363' }, Buffer.from(signature, 'base64url'));
    if (!signed) return 'wrong signature';
    const claims = readPart(body);
    if (claims.aud !== audience) return 'for another server';
    if (claims.sub !== host) return 'for another host';
    if (!Number.isFinite(claims.exp) || now_ms / 1000 > claims.exp + CLOCK_SKEW_S) return 'run out';
    return 'good';
  } catch {
    return 'unreadable';
  }
}

/** True when a room may open now with this answer from checkRoomPass. */
export function mayOpenRoom(answer, { from }, now_ms = Date.now()) {
  return answer === 'good' || from === null || now_ms < from;
}
