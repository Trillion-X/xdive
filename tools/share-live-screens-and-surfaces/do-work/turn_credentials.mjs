// tools/share-live-screens-and-surfaces/do-work/turn_credentials.mjs
//
// Ephemeral 600-second TURN credential minter (zero static TURN secrets in clients or repos).
// Supports:
//   1. RFC 8489 / TURN REST HMAC-SHA1 (`eturnal` Apache-2.0 & `coturn` `use-auth-secret`)
//   2. Optional Cloudflare Realtime global anycast TURN API (when configured via env/vault)

import crypto from 'node:crypto';
import { DEFAULT_SHARE_TRANSPORTS } from './reachability_ladder.mjs';

export const DEFAULT_TURN_TTL_SECONDS = 600;

function sanitizeTokenPart(raw) {
  return String(raw || 'anon').replace(/[^A-Za-z0-9._-]/g, '_').slice(0, 64);
}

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
  const username = `${expirySec}:${sanitizeTokenPart(roomId)}:${sanitizeTokenPart(actorId)}`;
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

/**
 * Optional Cloudflare Realtime global anycast TURN credential generator.
 */
export async function fetchCloudflareRealtimeTurnCredentials({
  turnKeyId,
  apiToken,
  ttlSeconds = DEFAULT_TURN_TTL_SECONDS,
  fetchImpl = fetch,
}) {
  if (!turnKeyId || !apiToken) {
    throw new Error('turnKeyId and apiToken are required for Cloudflare Realtime TURN');
  }
  const ttl = Math.max(60, Math.min(86400, Math.floor(Number(ttlSeconds) || DEFAULT_TURN_TTL_SECONDS)));
  const endpoint = `https://rtc.live.cloudflare.com/v1/turn/keys/${encodeURIComponent(turnKeyId)}/credentials/generate-ice-servers`;
  const res = await fetchImpl(endpoint, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${apiToken}`,
      'content-type': 'application/json',
    },
    body: JSON.stringify({ ttl }),
  });
  if (!res.ok) {
    throw new Error(`Cloudflare Realtime TURN request failed with HTTP ${res.status}`);
  }
  const json = await res.json();
  const iceServers = Array.isArray(json?.iceServers)
    ? json.iceServers
    : json?.iceServers
      ? [json.iceServers]
      : [];
  return {
    ice_servers: iceServers,
    ttl_seconds: ttl,
    expires_at: Date.now() + ttl * 1000,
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
  fetchImpl = fetch,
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

  // Optional Cloudflare Realtime anycast TURN if explicitly configured via env
  const cfProfile = profiles.cloudflare_realtime_turn_optional;
  const cfKeyId = env?.[cfProfile?.key_id_env || 'CF_TURN_KEY_ID'];
  const cfToken = env?.[cfProfile?.api_token_env || 'CF_TURN_API_TOKEN'];
  if (cfKeyId && cfToken) {
    try {
      const cf = await fetchCloudflareRealtimeTurnCredentials({
        turnKeyId: cfKeyId,
        apiToken: cfToken,
        ttlSeconds: ttl,
        fetchImpl,
      });
      iceServers.push(...cf.ice_servers);
      turnProvisioned = true;
    } catch {
      // Fail-open to primary eturnal/STUN if optional CF Realtime API is unreachable
    }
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
