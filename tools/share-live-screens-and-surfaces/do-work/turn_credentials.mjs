// tools/share-live-screens-and-surfaces/do-work/turn_credentials.mjs
//
// Ephemeral 600-second TURN credential minter (zero static TURN secrets in clients or repos).
// Supports:
//   1. RFC 8489 / TURN REST HMAC-SHA1 (`eturnal` Apache-2.0 & `coturn` `use-auth-secret`)
//   2. Optional Cloudflare Realtime global anycast TURN API (when configured via env/vault)

import crypto from 'node:crypto';
import { DEFAULT_SHARE_TRANSPORTS } from './reachability_ladder.mjs';

export const DEFAULT_TURN_TTL_SECONDS = 600;

/**
 * Mint short-lived RFC 8489 HMAC-SHA1 TURN REST credentials (`eturnal` & `coturn`).
 */
export function mintEphemeralTurnCredentials({
  roomId,
  actorId,
  turnSecret,
  turnUrls,
  ttlSeconds = DEFAULT_TURN_TTL_SECONDS,
  nowSec = Math.floor(Date.now() / 1000),
}) {
  if (typeof turnSecret !== 'string' || !turnSecret.trim()) {
    throw new Error('turnSecret is required to mint ephemeral TURN credentials');
  }
  const urls = Array.isArray(turnUrls) ? turnUrls.filter((u) => typeof u === 'string' && u.trim()) : [];
  if (urls.length === 0) {
    throw new Error('at least one TURN URL is required');
  }
  const ttl = Math.max(60, Math.min(3600, Math.floor(Number(ttlSeconds) || DEFAULT_TURN_TTL_SECONDS)));
  const expirySec = Math.floor(nowSec) + ttl;
  // The relay writes this in its log, so it names neither the room nor the person. It is the same for one person in one room.
  const who = crypto.createHmac('sha256', turnSecret).update(JSON.stringify([roomId, actorId])).digest('base64url').slice(0, 16);
  const username = `${expirySec}:${who}`;
  const credential = crypto.createHmac('sha1', turnSecret).update(username).digest('base64');

  return {
    urls,
    username,
    credential,
    credentialType: 'password',
    ttl_seconds: ttl,
    expires_at: expirySec * 1000,
  };
}

/**
 * Verify an RFC 8489 HMAC-SHA1 TURN REST credential (constant-time comparison + expiry check).
 */
export function verifyEphemeralTurnCredentials({
  username,
  credential,
  turnSecret,
  nowSec = Math.floor(Date.now() / 1000),
}) {
  if (typeof username !== 'string' || typeof credential !== 'string' || typeof turnSecret !== 'string') {
    return { valid: false, reason: 'INVALID_INPUT' };
  }
  const firstColon = username.indexOf(':');
  const expirySec = Number(firstColon > 0 ? username.slice(0, firstColon) : username);
  if (!Number.isInteger(expirySec) || expirySec <= nowSec) {
    return { valid: false, reason: 'EXPIRED' };
  }
  const expected = crypto.createHmac('sha1', turnSecret).update(username).digest();
  let presented;
  try {
    presented = Buffer.from(credential, 'base64');
  } catch {
    return { valid: false, reason: 'MALFORMED_CREDENTIAL' };
  }
  if (presented.length !== expected.length || !crypto.timingSafeEqual(presented, expected)) {
    return { valid: false, reason: 'SIGNATURE_MISMATCH' };
  }
  return { valid: true, expires_at: expirySec * 1000 };
}

const CLOUDFLARE_KEYS = 'https://rtc.live.cloudflare.com/v1/turn/keys';
const LAST_WAY = 'turns:turn.cloudflare.com:443?transport=tcp';
/** Cloudflare gives this much a month for free, its relay and its picture server together. We stop at 70% of it, so it can
 *  never cost anything. */
export const LAST_WAY_FREE_BYTES = 1000e9;
export const LAST_WAY_STOPS_AT_BYTES = 0.7 * LAST_WAY_FREE_BYTES;
const COUNTS = ['callsTurnUsageAdaptiveGroups', 'callsUsageAdaptiveGroups']; // the relay, the picture server
const USED_THIS_MONTH = `query ($account: string!, $from: Date!) { viewer { accounts(filter: { accountTag: $account }) {
  ${COUNTS.map((count) => `${count}(limit: 1, filter: { date_geq: $from }) { sum { egressBytes ingressBytes } }`).join('\n  ')} } } }`;

/**
 * The last way in, for somebody whose network leaves only TLS on port 443 open: Cloudflare's relay. Our own server cannot
 * have that port, the websites on it do. Only a page whose connection already failed asks for it, so nobody's address goes
 * to Cloudflare while another way works. Off until all four keys are set. Closed when this month's use is at 70% of the
 * free amount, or when it cannot be read. Each key is for one person in one room, and stops with the room. While any is
 * out, the use is looked at every minute, and at the limit all of them stop.
 */
export function makeLastWayIn({ env = process.env, fetchImpl = fetch, now = Date.now, stopsAtBytes = LAST_WAY_STOPS_AT_BYTES } = {}) {
  const { CF_ACCOUNT_ID: account, CF_USAGE_API_TOKEN: usageToken, CF_TURN_KEY_ID: keyId, CF_TURN_API_TOKEN: keyToken } = env || {};
  const isOn = Boolean(account && usageToken && keyId && keyToken);
  const given = new Map(); // room id -> the user names made for it
  let watch = null, unread = 0;
  let used = null; // { bytes, at }
  const post = (url, token, body) => fetchImpl(url, {
    method: 'POST', signal: AbortSignal.timeout(5000),
    headers: { authorization: `Bearer ${token}`, ...(body && { 'content-type': 'application/json' }) }, ...(body && { body: JSON.stringify(body) }),
  });

  /** Bytes both ways this month over the whole account, at most a minute old. Throws when it cannot be read. */
  async function usedThisMonth() {
    if (used && now() - used.at < 60_000) return used.bytes;
    used = null;
    const from = `${new Date(now()).toISOString().slice(0, 7)}-01`;
    const res = await post('https://api.cloudflare.com/client/v4/graphql', usageToken, { query: USED_THIS_MONTH, variables: { account, from } });
    const said = await res.json(), accounts = said?.data?.viewer?.accounts;
    if (!res.ok || said.errors?.length || accounts?.length !== 1 || !COUNTS.every((count) => Array.isArray(accounts[0][count]))) throw new Error('the use cannot be read');
    const bytes = COUNTS.flatMap((count) => accounts[0][count]).reduce((all, { sum }) => all + sum.egressBytes + sum.ingressBytes, 0);
    if (!Number.isFinite(bytes)) throw new Error('the use cannot be read');
    used = { bytes, at: now() };
    return bytes;
  }

  const stop = (name) => post(`${CLOUDFLARE_KEYS}/${encodeURIComponent(keyId)}/credentials/${encodeURIComponent(name)}/revoke`, keyToken).catch(() => {});
  async function end(roomId) {
    const names = given.get(roomId) ?? [];
    given.delete(roomId);
    if (!given.size) { clearInterval(watch); watch = null; }
    await Promise.all(names.map(stop));
  }
  /** Five minutes without an answer counts as over the limit. */
  async function look() {
    unread = await usedThisMonth().then((bytes) => (bytes >= stopsAtBytes ? 5 : 0), () => unread + 1);
    if (unread >= 5) await Promise.all([...given.keys()].map(end));
  }

  return {
    isOn,
    look,
    /** The servers to add, or an empty list. */
    async ask(roomId, ttlSeconds = 4 * 3600) {
      if (!isOn) return [];
      try {
        if (await usedThisMonth() >= stopsAtBytes) return [];
        const res = await post(`${CLOUDFLARE_KEYS}/${encodeURIComponent(keyId)}/credentials/generate-ice-servers`, keyToken, { ttl: ttlSeconds });
        const made = res.ok ? [(await res.json())?.iceServers].flat().find((s) => s?.username && s.credential) : null;
        if (!made) return [];
        given.set(roomId, [...(given.get(roomId) ?? []), made.username]);
        watch ??= setInterval(look, 61_000).unref();
        return [{ urls: [LAST_WAY], username: made.username, credential: made.credential }];
      } catch {
        return [];
      }
    },
    /** The room is over: its keys stop. */
    end,
  };
}

/**
 * Build the complete ephemeral `iceServers` list for an authenticated room participant.
 * Reads STUN/TURN URIs from `share-transports.json` and secrets strictly from runtime env / options.
 */
export async function resolveRoomIceCredentials({
  roomId,
  actorId,
  profileId = 'managed_goxdive_ice',
  transports = DEFAULT_SHARE_TRANSPORTS,
  env = process.env,
  turnSecret = null,
  turnUrls = null,
  extraIceServers = [],
  ttlSeconds = DEFAULT_TURN_TTL_SECONDS,
  nowSec = Math.floor(Date.now() / 1000),
} = {}) {
  const profiles = transports?.ice_server_profiles || {};
  const profile = profiles[profileId] || profiles.managed_goxdive_ice || { stun_urls: [], turn_urls: [] };

  const iceServers = [];
  if (Array.isArray(profile.stun_urls) && profile.stun_urls.length > 0) {
    iceServers.push({ urls: [...profile.stun_urls] });
  }

  const secretEnvName = profile.secret_env || 'TURN_SHARED_SECRET';
  const resolvedSecret =
    turnSecret ||
    (env && (env[secretEnvName] || env.XDIVE_TURN_SHARED_SECRET || env.TURN_SHARED_SECRET)) ||
    null;

  const envUrlsRaw = (profile.turn_urls_env && env?.[profile.turn_urls_env]) || env?.XDIVE_TURN_URLS || '';
  const envUrls = envUrlsRaw
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const resolvedTurnUrls =
    Array.isArray(turnUrls) && turnUrls.length > 0
      ? turnUrls
      : envUrls.length > 0
        ? envUrls
        : Array.isArray(profile.turn_urls)
          ? profile.turn_urls
          : [];

  let ttl = Math.max(60, Math.min(3600, Math.floor(Number(profile.credential_ttl_seconds ?? ttlSeconds) || DEFAULT_TURN_TTL_SECONDS)));
  let expiresAt = (Math.floor(nowSec) + ttl) * 1000;
  let turnProvisioned = false;

  if (resolvedSecret && resolvedTurnUrls.length > 0) {
    const minted = mintEphemeralTurnCredentials({
      roomId,
      actorId,
      turnSecret: resolvedSecret,
      turnUrls: resolvedTurnUrls,
      ttlSeconds: ttl,
      nowSec,
    });
    iceServers.push({
      urls: minted.urls,
      username: minted.username,
      credential: minted.credential,
      credentialType: 'password',
    });
    ttl = minted.ttl_seconds;
    expiresAt = minted.expires_at;
    turnProvisioned = true;
  }

  if (Array.isArray(extraIceServers) && extraIceServers.length > 0) {
    iceServers.push(...extraIceServers);
  }

  return {
    room_id: roomId,
    profile_id: profile.id || profileId,
    ice_servers: iceServers,
    ice_transport_policy: profile.ice_transport_policy || 'all',
    turn_provisioned: turnProvisioned,
    ttl_seconds: ttl,
    expires_at: expiresAt,
  };
}
