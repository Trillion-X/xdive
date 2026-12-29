#!/usr/bin/env node
// tools/share-live-screens-and-surfaces/do-work/signal_server.mjs
//
// Stateless, zero-dependency, zero-knowledge HTTP + SSE WebRTC Signaling Room server
// for live shared screens and surfaces.
//
// Security & Reliability Invariants (Phase 4D / Gates H1–H10):
// - Default PORT=0 locally (ephemeral OS-assigned port — NEVER collides with :8788);
//   explicit PORT=8791 (or XDIVE_SIGNAL_PORT) for managed systemd deployments.
// - Fragment-only secrets (`/r/<room_id>#t=<cap>&k=<e2ee>`): `?token=` or `?k=` query
//   parameters are REJECTED fail-closed with HTTP 400 `TOKEN_QUERY_FORBIDDEN`.
// - Zero-knowledge relay: `#k` never crosses HTTP, never appears in logs, and encrypted
//   frames / offer and answer signatures (`sdp_sig`, `conn_id`, `conn_kind`, `offer_sig`) pass through opaquely.
// - Instant revocation (`DELETE /rooms/:id`): returns 200, emits `room.revoked`, closes
//   all SSE streams immediately, and tombstones the room (`410 Gone` on every subsequent
//   read/join/event/ICE request in <500 ms).
// - Strict security headers on every response: Referrer-Policy: no-referrer,
//   Cache-Control: no-store, X-Frame-Options: DENY, X-Content-Type-Options: nosniff,
//   and strict Content-Security-Policy (`script-src 'self'`).

import http from 'node:http';
import crypto from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { deserialize, serialize } from 'node:v8';
import {
  DEFAULT_POLICIES,
  SurfaceAccessError,
  SurfaceRoom,
  SurfaceValidationError,
  isSharedPass,
} from './surface_room.mjs';
import { DEFAULT_SHARE_TRANSPORTS, classifyOriginReachScope } from './reachability_ladder.mjs';
import { makeLastWayIn, resolveRoomIceCredentials } from './turn_credentials.mjs';
import { checkRoomPass, mayOpenRoom, readRoomPassRules } from './room_pass.mjs';
import { fingerprintOf, personSigned } from './person_key.mjs';

const BRAND_MARK_PATH = new URL('../show/xdive-mark.png', import.meta.url);
const VIEWER_HTML_PATH = new URL('../show/viewer.html', import.meta.url);
const VIEWER_JS_PATH = new URL('../show/viewer.js', import.meta.url);
const SCREEN_LAYER_JS_BUILT_PATH = new URL('../../screens/show/built/screen-layer-host.js', import.meta.url);
const SCREEN_LAYER_JS_LOCAL_PATH = new URL('../show/screen-layer-host.js', import.meta.url);
const SCREEN_LAYER_CSS_BUILT_PATH = new URL('../../screens/show/built/screen-layer-host.css', import.meta.url);
const SCREEN_LAYER_CSS_LOCAL_PATH = new URL('../show/screen-layer-host.css', import.meta.url);
const E2EE_JS_PATH = new URL('./e2ee_crypto.mjs', import.meta.url);
const PERSON_KEY_PATH = new URL('./person_key.mjs', import.meta.url);
const SFRAME_WORKER_PATH = new URL('./sframe_worker.mjs', import.meta.url);

function readWithFallback(primaryUrl, fallbackUrl) {
  return readFileSync(existsSync(primaryUrl) ? primaryUrl : fallbackUrl, 'utf8');
}

// What a page needs to play a moment from a friend: folders of the tool that plays them, and nothing else of it.
const MOMENTS = new URL('../../play-moments/', import.meta.url);
const MOMENT_FILE = /^(?:show|pieces|built-stored-bytes|do-work\/(?:moments|takes)\.mjs$)(?:\/[a-z0-9_-][a-z0-9_.-]*)*$/i;
const MOMENT_KINDS = {
  mjs: 'application/javascript; charset=utf-8', json: 'application/json; charset=utf-8', wasm: 'application/wasm', glsl: 'text/plain; charset=utf-8',
  webp: 'image/webp', svg: 'image/svg+xml', m4a: 'audio/mp4', woff2: 'font/woff2', bin: 'application/octet-stream',
};

const MAX_JSON_BYTES = 2 * 1024 * 1024;
const MAX_FRAME_BYTES = 8 * 1024 * 1024;
// A reload or a short loss of the network opens the stream again well within this. Longer is somebody who left.
const LEFT_AFTER_MS = 5000;
const BACK_AFTER_RESTART_MS = 30_000;

const STRICT_CSP = [
  "default-src 'self'",
  // The part that plays moments is a WebAssembly file of our own. This allows that, and no code made from text.
  "script-src 'self' 'wasm-unsafe-eval'",
  "style-src 'self' 'unsafe-inline'",
  "connect-src 'self' https: wss:",
  "img-src 'self' blob: data:",
  "media-src 'self' blob:",
  "worker-src 'self' blob:",
  "frame-ancestors 'none'",
  "base-uri 'none'",
  "form-action 'none'",
].join('; ');

const BASE_SECURITY_HEADERS = {
  'referrer-policy': 'no-referrer',
  'x-frame-options': 'DENY',
  'x-content-type-options': 'nosniff',
  'content-security-policy': STRICT_CSP,
  'access-control-allow-origin': '*',
  'access-control-allow-headers': 'content-type, authorization, x-xdive-e2ee',
  'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
};

const REVOKED_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <meta name="referrer" content="no-referrer" />
  <meta name="theme-color" content="#f4f0e8" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="#0d0d0d" media="(prefers-color-scheme: dark)" />
  <title>xdive Live Share - Ended</title>
  <style>
    :root {
      color-scheme: light dark;
      --bg-primary: #f4f0e8;
      --bg-surface: #fffdf8;
      --text-primary: #191919;
      --text-muted: rgba(25, 25, 25, 0.62);
      --border-subtle: rgba(25, 25, 25, 0.12);
      --accent-primary: #ff1d1d;
      --shadow-card: 0 2px 8px rgba(25, 25, 25, 0.06), 0 18px 48px -20px rgba(25, 25, 25, 0.16);
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg-primary: #0d0d0d;
        --bg-surface: #141414;
        --text-primary: #f4f0e8;
        --text-muted: rgba(244, 240, 232, 0.62);
        --border-subtle: rgba(244, 240, 232, 0.12);
        --shadow-card: inset 0 1px 0 rgba(244, 240, 232, 0.06), 0 16px 48px rgba(0, 0, 0, 0.55);
      }
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      width: 100%;
      height: 100%;
      min-height: 100dvh;
      padding: calc(20px + env(safe-area-inset-top, 0px)) calc(20px + env(safe-area-inset-right, 0px)) calc(20px + env(safe-area-inset-bottom, 0px)) calc(20px + env(safe-area-inset-left, 0px));
      background: var(--bg-primary);
      color: var(--text-primary);
      font-family: "Instrument Sans", -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
      display: grid;
      place-items: center;
    }
    .card {
      width: 100%;
      max-width: 400px;
      padding: 28px 28px 26px;
      border-radius: 16px;
      background: var(--bg-surface);
      border: 1px solid var(--border-subtle);
      box-shadow: var(--shadow-card);
      text-align: center;
    }
    .brand {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 8px;
      margin-bottom: 16px;
      color: var(--text-primary);
    }
    .brand svg { width: 22px; height: 22px; display: block; }
    .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--accent-primary); }
    h1 { margin: 0 0 8px; font-size: 19px; font-weight: 600; letter-spacing: -0.02em; line-height: 1.25; }
    p { margin: 0; font-size: 14px; line-height: 1.5; color: var(--text-muted); }
  </style>
</head>
<body>
  <main class="card" role="status">
    <div class="brand" aria-hidden="true">
      <svg xmlns="http://www.w3.org/2000/svg" viewBox="48 36 900 900" fill="none"><defs><filter id="ds" filterUnits="userSpaceOnUse" x="0" y="0" width="1024" height="1024"><feDropShadow dx="10" dy="18" stdDeviation="20" flood-color="#0e122a" flood-opacity="0.24"/></filter><linearGradient id="g-blue" x1="0.12" y1="0.10" x2="0.85" y2="0.88" gradientUnits="objectBoundingBox"><stop offset="0%" stop-color="#52a2ff"/><stop offset="52%" stop-color="#1d6bff"/><stop offset="100%" stop-color="#0f44c6"/></linearGradient><linearGradient id="g-pink" x1="0.12" y1="0.10" x2="0.85" y2="0.88" gradientUnits="objectBoundingBox"><stop offset="0%" stop-color="#ff72a2"/><stop offset="52%" stop-color="#f42a72"/><stop offset="100%" stop-color="#c41254"/></linearGradient><linearGradient id="g-orange" x1="0.12" y1="0.10" x2="0.85" y2="0.88" gradientUnits="objectBoundingBox"><stop offset="0%" stop-color="#ffce3a"/><stop offset="52%" stop-color="#ff8e1a"/><stop offset="100%" stop-color="#eb560a"/></linearGradient></defs><g filter="url(#ds)"><g transform="translate(296.00 660.80) rotate(-7) scale(422.40) translate(-0.5 -0.5)"><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="#fff" stroke="#fff" stroke-width="0.1760" stroke-linejoin="round" stroke-linecap="round"/><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="url(#g-blue)"/></g></g><g filter="url(#ds)"><g transform="translate(689.60 334.40) rotate(6) scale(441.60) translate(-0.5 -0.5)"><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="#fff" stroke="#fff" stroke-width="0.1760" stroke-linejoin="round" stroke-linecap="round"/><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="url(#g-pink)"/></g></g><g filter="url(#ds)"><g transform="translate(526.40 536.00) rotate(0) scale(576.00) translate(-0.5 -0.5)"><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="#fff" stroke="#fff" stroke-width="0.1640" stroke-linejoin="round" stroke-linecap="round"/><path d="M0.1433 0.1461 Q0.1300 0.1000 0.1715 0.1240 L0.8485 0.5160 Q0.8900 0.5400 0.8441 0.5539 L0.5853 0.6323 Q0.5600 0.6400 0.5455 0.6621 L0.3963 0.8898 Q0.3700 0.9300 0.3567 0.8839 Z" fill="url(#g-orange)"/></g></g></svg>
      <span class="dot"></span>
    </div>
    <h1>This share has ended</h1>
    <p>The host stopped sharing or revoked this link.</p>
  </main>
</body>
</html>`;

function readBody(req, maxBytes = MAX_JSON_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        reject(new SurfaceValidationError(`request body exceeded ${maxBytes} bytes`, 'BODY_TOO_LARGE'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function readJson(req) {
  const buf = await readBody(req, MAX_JSON_BYTES);
  if (buf.length === 0) return {};
  try {
    return JSON.parse(buf.toString('utf8'));
  } catch {
    throw new SurfaceValidationError('request body must be valid JSON', 'INVALID_JSON');
  }
}

function sendJson(res, status, payload, extraHeaders = {}) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    ...BASE_SECURITY_HEADERS,
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    ...extraHeaders,
  });
  res.end(body);
}

function sendHtml(res, status, html) {
  res.writeHead(status, {
    ...BASE_SECURITY_HEADERS,
    'content-type': 'text/html; charset=utf-8',
    'cache-control': 'no-store',
  });
  res.end(html);
}

function sendJs(res, jsText) {
  res.writeHead(200, {
    ...BASE_SECURITY_HEADERS,
    'content-type': 'application/javascript; charset=utf-8',
    'cache-control': 'no-store',
  });
  res.end(jsText);
}

function sendCss(res, cssText) {
  res.writeHead(200, {
    ...BASE_SECURITY_HEADERS,
    'content-type': 'text/css; charset=utf-8',
    'cache-control': 'no-store',
  });
  res.end(cssText);
}

/** Kept by the browser and asked for again each visit, so a second moment is there at once and an update is never half old. */
function sendMomentFile(req, res, name) {
  const kind = MOMENT_KINDS[name.split('.').pop()];
  const file = new URL(name, MOMENTS);
  const found = kind && MOMENT_FILE.test(name) && statSync(file, { throwIfNoEntry: false });
  if (!found || !found.isFile()) {
    sendJson(res, 404, { error: 'not found', code: 'NOT_FOUND' });
    return 404;
  }
  const etag = `"${found.size}-${Math.round(found.mtimeMs)}"`;
  const status = req.headers['if-none-match'] === etag ? 304 : 200;
  res.writeHead(status, { ...BASE_SECURITY_HEADERS, 'content-type': kind, 'cache-control': 'no-cache', etag });
  res.end(status === 200 ? readFileSync(file) : undefined);
  return status;
}

/**
 * Extract capability token ONLY from Authorization: Bearer header (or JSON body fallback).
 * Query-string tokens (`?token=`) are explicitly forbidden (Gate H4).
 */
function extractToken(req, body = null) {
  const auth = req.headers.authorization || '';
  if (auth.toLowerCase().startsWith('bearer ')) return auth.slice(7).trim();
  if (body && typeof body.token === 'string') return body.token.trim();
  return '';
}

function readVisitorCookie(req) {
  const raw = String(req.headers.cookie || '');
  for (const part of raw.split(';')) {
    const idx = part.indexOf('=');
    if (idx === -1) continue;
    if (part.slice(0, idx).trim() !== 'xdive_c') continue;
    const val = part.slice(idx + 1).trim();
    if (/^[A-Za-z0-9_-]{8,64}$/.test(val)) return val;
  }
  return null;
}

export function createSignalServer({
  publicUrl = null,
  policy = DEFAULT_POLICIES,
  transports = DEFAULT_SHARE_TRANSPORTS,
  turnServers = [],
  extraIceServers = [],
  turnSecret = null,
  turnUrls = null,
  env = process.env,
  fetchImpl = fetch,
  lastWayStopsAtBytes = undefined,
  onRequestLog = null,
  viewerHtmlProvider = () => readFileSync(VIEWER_HTML_PATH, 'utf8'),
  viewerJsProvider = () => readFileSync(VIEWER_JS_PATH, 'utf8'),
  screenLayerJsProvider = () => readWithFallback(SCREEN_LAYER_JS_BUILT_PATH, SCREEN_LAYER_JS_LOCAL_PATH),
  screenLayerCssProvider = () => readWithFallback(SCREEN_LAYER_CSS_BUILT_PATH, SCREEN_LAYER_CSS_LOCAL_PATH),
  e2eeJsProvider = () => readFileSync(E2EE_JS_PATH, 'utf8'),
  sframeWorkerProvider = () => readFileSync(SFRAME_WORKER_PATH, 'utf8'),
} = {}) {
  /** @type {Map<string, SurfaceRoom>} */
  const rooms = new Map();
  /** @type {Map<string, { revoked_at: number, revoked_by: string }>} */
  const revokedRooms = new Map();
  /** @type {Map<string, Set<{ res: http.ServerResponse, actor_id: string, is_host: boolean, keepalive: NodeJS.Timeout }>>} */
  const sseClients = new Map();
  /** One pending presence timer per (roomId, actorId): disconnect grace, restart grace, unattached cleanup, or left-slot expiry. */
  const actorTimers = new Map();
  let closed = false;

  const actorTimerKey = (roomId, actorId) => `${roomId}\0${actorId}`;

  function cancelActorTimer(roomId, actorId) {
    const key = actorTimerKey(roomId, actorId);
    const prev = actorTimers.get(key);
    if (prev) {
      clearTimeout(prev);
      actorTimers.delete(key);
    }
  }

  function scheduleActorTimer(roomId, actorId, delayMs, fn) {
    cancelActorTimer(roomId, actorId);
    if (closed) return;
    const key = actorTimerKey(roomId, actorId);
    const timer = setTimeout(() => {
      if (actorTimers.get(key) === timer) actorTimers.delete(key);
      if (closed) return;
      fn();
    }, Math.max(0, delayMs));
    timer.unref();
    actorTimers.set(key, timer);
  }

  function clearRoomTimers(roomId) {
    const prefix = `${roomId}\0`;
    for (const [key, timer] of [...actorTimers.entries()]) {
      if (key.startsWith(prefix)) {
        clearTimeout(timer);
        actorTimers.delete(key);
      }
    }
  }

  function hasOpenStream(roomId, actorId) {
    for (const client of sseClients.get(roomId) ?? []) {
      if (client.actor_id === actorId) return true;
    }
    return false;
  }

  const passRules = readRoomPassRules(env);
  const lastWayIn = makeLastWayIn({ env, fetchImpl, stopsAtBytes: lastWayStopsAtBytes });
  const maxTombstones = Number(policy?.security?.revocation_tombstone_max_entries ?? 4096);
  const tombstoneTtlMs = Number(policy?.security?.revocation_tombstone_ttl_seconds ?? 86400) * 1000;

  // Each room has one file, written when it opens, ends, or somebody may or may no longer come in. So a restart, a crash or
  // a power cut breaks no link, and brings back nothing that was ended. Only where the service has a folder of its own.
  const keptDir = env?.STATE_DIRECTORY ? path.join(env.STATE_DIRECTORY, 'kept-rooms') : null;
  if (keptDir) mkdirSync(keptDir, { recursive: true, mode: 0o700 });
  const keptFile = (roomId) => path.join(keptDir, crypto.createHash('sha256').update(roomId).digest('hex'));
  function keep(roomId, what) {
    if (!keptDir) return;
    const file = keptFile(roomId);
    try {
      // Whole and on the disk before it takes the old one's place.
      writeFileSync(`${file}.new`, serialize(what), { mode: 0o600, flush: true });
      renameSync(`${file}.new`, file);
    } catch (err) {
      console.error(`a room was not written down: ${err.code || err.message}`); // it goes on as long as the server runs
    }
  }
  const keepRoom = (room) => keep(room.room_id, { room: room.toKeep() });
  function forgetEnded(roomId) {
    revokedRooms.delete(roomId);
    if (keptDir) rmSync(keptFile(roomId), { force: true });
  }
  function readKeptRooms() {
    for (const name of keptDir ? readdirSync(keptDir) : []) {
      const file = path.join(keptDir, name);
      if (name.endsWith('.new')) { rmSync(file); continue; } // cut off while it was written: the one before it counts
      const { room: kept, ended } = deserialize(readFileSync(file));
      if (ended) { revokedRooms.set(ended.room_id, ended); continue; }
      const room = SurfaceRoom.fromKept(kept, policy);
      const nowMs = Date.now();
      room.restart_grace_until = nowMs + BACK_AFTER_RESTART_MS;
      rooms.set(room.room_id, room);
      sseClients.set(room.room_id, new Set());
      // Whoever was inside (or waiting to open their stream) has the restart grace period to come back.
      const leftGraceMs = Number(room.policy.token_defaults?.left_visitor_grace_ms ?? 60_000);
      for (const peer of room.peers.values()) {
        if (peer.stream_state === 'open') {
          scheduleActorTimer(room.room_id, peer.actor_id, BACK_AFTER_RESTART_MS, () => markLeft(room.room_id, peer.actor_id));
        } else if (peer.stream_state === 'waiting') {
          scheduleActorTimer(room.room_id, peer.actor_id, BACK_AFTER_RESTART_MS, () => {
            if (peer.via_actor) pruneRoomVisitors(room.room_id);
            else markLeft(room.room_id, peer.actor_id);
          });
        } else if (peer.stream_state === 'gone' && peer.via_actor) {
          const since = typeof peer.stream_state_at === 'number' ? peer.stream_state_at : nowMs;
          const remain = Math.max(0, since + leftGraceMs - nowMs);
          scheduleActorTimer(room.room_id, peer.actor_id, remain, () => pruneRoomVisitors(room.room_id));
        }
      }
    }
  }

  function pruneTombstones(nowMs = Date.now()) {
    for (const [id, rec] of revokedRooms.entries()) {
      if (nowMs - rec.revoked_at > tombstoneTtlMs) {
        forgetEnded(id);
      }
    }
    while (revokedRooms.size > maxTombstones) {
      const oldest = revokedRooms.keys().next().value;
      forgetEnded(oldest);
    }
  }

  function isRoomRevoked(roomId, nowMs = Date.now()) {
    const rec = revokedRooms.get(roomId);
    if (!rec) return false;
    if (nowMs - rec.revoked_at > tombstoneTtlMs) {
      forgetEnded(roomId);
      return false;
    }
    return true;
  }

  function emitRoomEvent(roomId, eventName, data, { targetActorId = null, excludeActorId = null } = {}) {
    // SSE event names occupy exactly one line, regardless of which route supplied them.
    if (typeof eventName !== 'string' || /[\r\n]/.test(eventName)) {
      throw new SurfaceValidationError('Invalid room event name', 'INVALID_EVENT_NAME');
    }
    const clients = sseClients.get(roomId);
    if (!clients || clients.size === 0) return 0;
    const payload = `event: ${eventName}\ndata: ${JSON.stringify(data)}\n\n`;
    let delivered = 0;
    for (const client of [...clients]) {
      if (targetActorId && client.actor_id !== targetActorId) continue;
      if (excludeActorId && client.actor_id === excludeActorId) continue;
      try {
        client.res.write(payload);
        delivered += 1;
      } catch {
        clearInterval(client.keepalive);
        clients.delete(client);
      }
    }
    return delivered;
  }

  function revokeRoomById(roomId, { revokedBy = 'host', nowMs = Date.now(), reason = 'host_stopped' } = {}) {
    const room = rooms.get(roomId);
    if (!room) return null;
    const revInfo = {
      room_id: roomId,
      revoked: true,
      revoked_at: nowMs,
      revoked_by: revokedBy,
      reason,
    };
    // Broadcast room.revoked and close every open SSE stream immediately (<500 ms Gate H7)
    emitRoomEvent(roomId, 'room.revoked', revInfo);
    const clients = sseClients.get(roomId);
    if (clients) {
      for (const client of [...clients]) {
        clearInterval(client.keepalive);
        try {
          client.res.end();
        } catch {}
      }
      clients.clear();
      sseClients.delete(roomId);
    }
    room.revoke({ revoked_by: revokedBy, now_ms: nowMs });
    clearRoomTimers(roomId);
    rooms.delete(roomId);
    lastWayIn.end(roomId);
    const ended = { room_id: roomId, revoked_at: nowMs, revoked_by: revokedBy };
    revokedRooms.set(roomId, ended);
    keep(roomId, { ended });
    pruneTombstones(nowMs);
    return revInfo;
  }

  /** Ends a room whose lifetime has run out, at the same moment its host key stops working. */
  function endIfExpired(roomId, nowMs = Date.now()) {
    const room = rooms.get(roomId);
    if (!room || typeof room.expires_at !== 'number' || nowMs < room.expires_at) return false;
    revokeRoomById(roomId, { revokedBy: 'expired', nowMs, reason: 'expired' });
    return true;
  }

  // A room without an end, empty, whose last key ran out: nobody can ever come in again, so it isn't kept.
  function forgetEmptyRoom(roomId) {
    clearRoomTimers(roomId);
    rooms.delete(roomId);
    sseClients.delete(roomId);
    lastWayIn.end(roomId);
    if (keptDir) rmSync(keptFile(roomId), { force: true });
  }

  function openActorSet(roomId) {
    const out = new Set();
    for (const client of sseClients.get(roomId) ?? []) out.add(client.actor_id);
    return out;
  }

  function notifyPrunedVisitors(roomId, removed) {
    if (!removed?.length) return;
    const room = rooms.get(roomId);
    for (const item of removed) {
      cancelActorTimer(roomId, item.actor_id);
      if (item.reason === 'unattached') {
        emitRoomEvent(roomId, 'peer.left', { actor_id: item.actor_id, session_id: item.session_id });
      }
    }
    if (room) keepRoom(room);
  }

  function pruneRoomVisitors(roomId, nowMs = Date.now()) {
    const room = rooms.get(roomId);
    if (!room) return [];
    const removed = room.pruneInactiveVisitors({ now_ms: nowMs, open_actors: openActorSet(roomId) });
    notifyPrunedVisitors(roomId, removed);
    return removed;
  }

  function sweepExpiredRooms(nowMs = Date.now()) {
    let ended = 0;
    for (const roomId of [...rooms.keys()]) {
      if (endIfExpired(roomId, nowMs)) ended += 1;
      else if (nowMs >= rooms.get(roomId).last_key_ends && insideNow(roomId).count === 0) forgetEmptyRoom(roomId);
      else pruneRoomVisitors(roomId, nowMs);
    }
    return ended;
  }

  // Their last page closed and none came back. Told to everyone, so nobody goes on calling someone who isn't there.
  // Their invite is still good: opening the page again brings them back.
  function markLeft(roomId, actorId) {
    const room = rooms.get(roomId);
    if (!room || hasOpenStream(roomId, actorId)) return;
    const peer = room.markPeerGone(actorId);
    if (!peer) return;
    emitRoomEvent(roomId, 'peer.left', { actor_id: actorId, session_id: peer.session_id });
    keepRoom(room);
    if (peer.via_actor) {
      const leftGraceMs = Number(room.policy.token_defaults?.left_visitor_grace_ms ?? 60_000);
      scheduleActorTimer(roomId, actorId, leftGraceMs, () => pruneRoomVisitors(roomId));
    }
  }

  /** Who has an open event stream on this room right now, named as the room shows them (display name, else actor id). */
  function insideNow(roomId) {
    const room = rooms.get(roomId);
    const connected = new Map();
    for (const client of sseClients.get(roomId) ?? []) {
      if (!connected.has(client.actor_id)) connected.set(client.actor_id, client);
    }
    const names = [...connected.keys()].map((actorId) => room?.peers.get(actorId)?.display_name || actorId);
    return { count: names.length, names };
  }

  function effectiveOrigin(req) {
    if (publicUrl) return String(publicUrl).replace(/\/+$/g, '');
    const envBase = env?.XDIVE_SHARE_PUBLIC_BASE_URL || env?.XDIVE_LIVE_SHARE_ORIGIN || '';
    if (typeof envBase === 'string' && envBase.trim()) return envBase.trim().replace(/\/+$/g, '');
    const proto = req.headers['x-forwarded-proto'] || 'http';
    const host = req.headers.host || '127.0.0.1';
    return `${proto}://${host}`;
  }

  function safeJoinUrlForRoom(room, token, { origin, mode = 'viewer' } = {}) {
    const res = room.buildSafeJoinResult(token, { origin, mode });
    return res;
  }

  function createRoomRecord(spec = {}, origin = 'https://join.goxdive.com') {
    // Everyone with a link knows the room's id, so a live room is never replaced.
    if (spec.room_id && rooms.has(spec.room_id)) {
      throw new SurfaceValidationError('a room with this id is already open', 'ROOM_EXISTS');
    }
    // One lifetime, in whole seconds, sets both the room's end and its host key's end. Without one, the host key gets
    // the policy default and the room stays open until someone ends it. Anything outside 1..max is refused, never clamped.
    const maxTtl = policy.token_defaults.max_ttl_seconds;
    const ttlSeconds = spec.ttl_seconds ?? policy.token_defaults.ttl_seconds;
    if (!Number.isInteger(ttlSeconds) || ttlSeconds < 1 || ttlSeconds > maxTtl) {
      throw new SurfaceValidationError(`ttl_seconds must be a whole number of seconds from 1 to ${maxTtl}`, 'INVALID_TTL');
    }
    const nowMs = Date.now();
    const room = new SurfaceRoom({
      room_id: spec.room_id || `room-${crypto.randomBytes(6).toString('hex')}`,
      host_actor: spec.host_actor || 'host',
      host_actor_kind: spec.host_actor_kind || 'person',
      host_computer_id: spec.host_computer_id || 'host-mac',
      secret: spec.secret || crypto.randomBytes(32).toString('hex'),
      transport_way: spec.transport_way || policy.default_transport_way,
      signaling_origin: spec.signaling_origin || origin,
      turn_servers: [...turnServers, ...(spec.turn_servers || [])],
      extra_ice_servers: [...extraIceServers, ...(spec.extra_ice_servers || [])],
      host_display_name: spec.display_name ?? null,
      shared_visitors: Boolean(spec.shared_visitors),
      policy,
    });
    room.expires_at = spec.ttl_seconds == null ? null : nowMs + ttlSeconds * 1000;
    revokedRooms.delete(room.room_id);
    rooms.set(room.room_id, room);
    sseClients.set(room.room_id, new Set());
    const hostMint = room.mintToken({
      actor_id: room.host_actor,
      actor_kind: room.host_actor_kind,
      computer_id: room.host_computer_id,
      acl_mode: 'control',
      is_host: true,
      display_name: spec.display_name ?? null,
      ttl_seconds: ttlSeconds,
      now_ms: nowMs,
    });
    keepRoom(room);
    const hostJoin = safeJoinUrlForRoom(room, hostMint.token, {
      origin: room.transport.signaling_origin,
      mode: 'host',
    });
    return {
      room,
      host_token: hostMint.token,
      // Zero-knowledge server: emits `#t=...` only when origin is global HTTPS; null when loopback (Gate H1)
      host_url: hostJoin.invite_url,
      link_status: hostJoin.status,
      guidance: hostJoin.guidance,
    };
  }

  // Ends rooms at their lifetime even when nobody calls them. unref: this timer never keeps the process alive.
  readKeptRooms();
  const expirySweep = setInterval(() => sweepExpiredRooms(), 30000);
  expirySweep.unref();

  const server = http.createServer(async (req, res) => {
    const reqStart = Date.now();
    const rawUrl = req.url || '/';
    let loggedPath = rawUrl;
    const logFinish = (statusCode) => {
      if (typeof onRequestLog === 'function') {
        // Zero-knowledge log: NEVER records Authorization headers, tokens, or #k fragments
        onRequestLog({
          method: req.method,
          path: loggedPath,
          status: statusCode,
          duration_ms: Date.now() - reqStart,
        });
      }
    };

    try {
      if (req.method === 'OPTIONS') {
        res.writeHead(204, BASE_SECURITY_HEADERS);
        res.end();
        logFinish(204);
        return;
      }

      const url = new URL(rawUrl, effectiveOrigin(req));
      const path = url.pathname;
      loggedPath = path;

      // Gate H4: Fail-closed rejection of `?token=` or `?k=` query parameters everywhere
      if (url.searchParams.has('token') || url.searchParams.has('k')) {
        sendJson(res, 400, {
          error: 'capability tokens and encryption keys are forbidden in query strings; use Authorization: Bearer and URL #fragment',
          code: 'TOKEN_QUERY_FORBIDDEN',
        });
        logFinish(400);
        return;
      }

      if (req.method === 'GET' && (path === '/healthz' || path === '/health')) {
        const addr = server.address();
        sendJson(res, 200, {
          ok: true,
          schema_version: policy.schema_version,
          default_transport_way: policy.default_transport_way,
          rooms: rooms.size,
          // How many people are in a room right now, over all rooms. 0 means a restart ends nobody's call.
          people_inside: [...rooms.keys()].reduce((sum, roomId) => sum + insideNow(roomId).count, 0),
          revoked_rooms: revokedRooms.size,
          port: typeof addr === 'object' && addr ? addr.port : null,
        });
        logFinish(200);
        return;
      }

      if (req.method === 'GET' && path === '/policies') {
        sendJson(res, 200, policy);
        logFinish(200);
        return;
      }

      if (req.method === 'GET' && path === '/transports') {
        sendJson(res, 200, transports);
        logFinish(200);
        return;
      }

      // Static assets served with strict `script-src 'self'` CSP
      if (req.method === 'GET' && path === '/assets/xdive-mark.png') {
        const mark = readFileSync(BRAND_MARK_PATH);
        res.writeHead(200, {
          ...BASE_SECURITY_HEADERS,
          'content-type': 'image/png',
          'cache-control': 'no-cache',
        });
        res.end(mark);
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/viewer.js') {
        sendJs(res, viewerJsProvider());
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/screen-layer-host.js') {
        sendJs(res, screenLayerJsProvider());
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/screen-layer-host.css') {
        sendCss(res, screenLayerCssProvider());
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/e2ee_crypto.mjs') {
        sendJs(res, e2eeJsProvider());
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/person_key.mjs') {
        sendJs(res, readFileSync(PERSON_KEY_PATH, 'utf8'));
        logFinish(200);
        return;
      }
      if (req.method === 'GET' && path === '/assets/sframe_worker.mjs') {
        sendJs(res, sframeWorkerProvider());
        logFinish(200);
        return;
      }

      if (req.method === 'GET' && path.startsWith('/assets/moments/')) {
        // Which picture or sound a page asks for tells what somebody sent in a sealed room. The log only knows that it asked.
        loggedPath = '/assets/moments/';
        logFinish(sendMomentFile(req, res, path.slice('/assets/moments/'.length)));
        return;
      }

      // Fragment-based viewer route: GET /r/:roomId
      const shortRoomMatch = path.match(/^\/r\/([^/]+)$/);
      if (req.method === 'GET' && shortRoomMatch) {
        const roomId = decodeURIComponent(shortRoomMatch[1]);
        if (isRoomRevoked(roomId)) {
          const accept = String(req.headers.accept || '');
          if (accept.includes('application/json')) {
            sendJson(res, 410, { error: 'This share has ended', code: 'ROOM_REVOKED', room_id: roomId });
          } else {
            sendHtml(res, 410, REVOKED_HTML);
          }
          logFinish(410);
          return;
        }
        sendHtml(res, 200, viewerHtmlProvider());
        logFinish(200);
        return;
      }

      if (req.method === 'GET' && (path === '/' || path === '/viewer' || path === '/host')) {
        sendHtml(res, 200, viewerHtmlProvider());
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && path === '/rooms') {
        const body = await readJson(req);
        const pass = checkRoomPass(body.pass, { keys: passRules.keys, host: body.host_actor || 'host', audience: effectiveOrigin(req) });
        if (!mayOpenRoom(pass, passRules)) {
          throw new SurfaceAccessError('This server opens rooms only for its members. xDive can open one from your own computer.', 'ROOM_PASS_NEEDED');
        }
        const created = createRoomRecord(body, effectiveOrigin(req));
        const invites = {};
        if (Array.isArray(body.invites)) {
          for (const inv of body.invites) {
            const minted = created.room.mintToken(inv);
            const inviteJoin = safeJoinUrlForRoom(created.room, minted.token, {
              origin: created.room.transport.signaling_origin,
            });
            invites[minted.claims.actor_id] = {
              token: minted.token,
              acl_mode: minted.claims.acl_mode,
              join_url: inviteJoin.invite_url,
              status: inviteJoin.status,
              guidance: inviteJoin.guidance,
            };
          }
          keepRoom(created.room);
        }
        sendJson(res, 201, {
          room_id: created.room.room_id,
          host_actor: created.room.host_actor,
          host_token: created.host_token,
          // The app puts the host's fingerprint in its links only where the proof is passed on.
          carries_person_proof: true,
          shared_visitors: created.room.shared_visitors_enabled,
          host_url: created.host_url,
          status: created.link_status,
          guidance: created.guidance,
          reach_scope: created.room.reach_scope,
          allow_default_copy_link: created.room.allow_default_copy_link,
          transport: created.room.transport,
          pass,
          invites,
        });
        logFinish(201);
        return;
      }

      // Gate H7: DELETE /rooms/:id — instant host revocation & 410 Gone tombstone
      const roomRootMatch = path.match(/^\/rooms\/([^/]+)$/);
      if (req.method === 'DELETE' && roomRootMatch) {
        const roomId = decodeURIComponent(roomRootMatch[1]);
        if (isRoomRevoked(roomId)) {
          sendJson(res, 410, { error: 'This share has ended', code: 'ROOM_REVOKED', room_id: roomId });
          logFinish(410);
          return;
        }
        const room = rooms.get(roomId);
        if (!room) {
          sendJson(res, 404, { error: `room ${roomId} not found`, code: 'ROOM_NOT_FOUND' });
          logFinish(404);
          return;
        }
        if (endIfExpired(roomId)) {
          sendJson(res, 410, { error: 'This share has ended', code: 'ROOM_REVOKED', room_id: roomId });
          logFinish(410);
          return;
        }
        const token = extractToken(req);
        const claims = room.verifyToken(token);
        if (!claims.is_host && claims.actor_id !== room.host_actor) {
          throw new SurfaceAccessError('only the room host may stop and revoke the room', 'ACL_HOST_REQUIRED');
        }
        const revoked = revokeRoomById(roomId, { revokedBy: claims.actor_id });
        sendJson(res, 200, { ok: true, ...revoked });
        logFinish(200);
        return;
      }

      const match = path.match(/^\/rooms\/([^/]+)\/(.+)$/);
      if (!match) {
        sendJson(res, 404, { error: 'not found' });
        logFinish(404);
        return;
      }
      const roomId = decodeURIComponent(match[1]);
      const subPath = match[2];

      if (isRoomRevoked(roomId)) {
        sendJson(res, 410, { error: 'This share has ended', code: 'ROOM_REVOKED', room_id: roomId });
        logFinish(410);
        return;
      }

      if (endIfExpired(roomId)) {
        sendJson(res, 410, { error: 'This share has ended', code: 'ROOM_REVOKED', room_id: roomId });
        logFinish(410);
        return;
      }

      const room = rooms.get(roomId);
      if (!room) {
        sendJson(res, 404, { error: `room ${roomId} not found`, code: 'ROOM_NOT_FOUND' });
        logFinish(404);
        return;
      }

      // SSE room event stream: GET /rooms/:id/events (Authorization: Bearer ONLY)
      if (req.method === 'GET' && subPath === 'events') {
        const token = extractToken(req);
        const claims = room.resolveToken(token);
        let createdPeer = false;
        if (claims.via_actor && room.shared_visitors_enabled) {
          pruneRoomVisitors(roomId);
          const pruned = room.reclaimVisitorSlot(claims, { open_actors: openActorSet(roomId) });
          notifyPrunedVisitors(roomId, pruned);
          if (!room.peers.has(claims.actor_id)) {
            const nowMs = Date.now();
            room.peers.set(claims.actor_id, {
              actor_id: claims.actor_id,
              actor_kind: claims.actor_kind,
              computer_id: claims.computer_id,
              display_name: claims.display_name ?? null,
              via_actor: claims.via_actor,
              session_id: crypto.randomBytes(8).toString('hex'),
              acl_mode: room.effectiveAclFor(claims),
              is_host: false,
              allowed_surfaces: claims.allowed_surfaces,
              active_surface_id: room.active_surface_id,
              joined_at: nowMs,
              stream_state: 'open',
              stream_state_at: nowMs,
            });
            createdPeer = true;
          }
        }
        const rawSharedParent = room.shared_visitors_enabled && isSharedPass(claims) ? claims.actor_id : null;
        res.writeHead(200, {
          ...BASE_SECURITY_HEADERS,
          'content-type': 'text/event-stream; charset=utf-8',
          'cache-control': 'no-cache, no-transform',
          connection: 'keep-alive',
        });
        const set = sseClients.get(roomId);
        // Any returning stream cancels older disconnect, restart-grace, unattached, or left-expiry timers.
        cancelActorTimer(roomId, claims.actor_id);
        const { changed } = room.markPeerStreamOpen(claims.actor_id);
        if (changed || createdPeer) keepRoom(room);
        const client = {
          res,
          actor_id: claims.actor_id,
          raw_shared_parent: rawSharedParent,
          is_host: claims.is_host || claims.actor_id === room.host_actor,
          keepalive: null,
        };
        set.add(client);
        res.write(`event: room.snapshot\ndata: ${JSON.stringify(room.getSnapshotFor(claims))}\n\n`);
        // Announce this page to everyone else now that its stream is open. A page that joined
        // before its stream opened (or that reconnects) misses any offer sent in that gap; the
        // others answer this announcement with a fresh offer, and this stream receives it.
        const me = room.peers.get(claims.actor_id);
        if (me) emitRoomEvent(roomId, 'peer.joined', { peer: me }, { excludeActorId: claims.actor_id });
        client.keepalive = setInterval(() => {
          try {
            res.write(': keepalive\n\n');
          } catch {
            clearInterval(client.keepalive);
            set.delete(client);
          }
        }, 15000);
        req.on('close', () => {
          clearInterval(client.keepalive);
          set.delete(client);
          if (!hasOpenStream(roomId, client.actor_id)) {
            scheduleActorTimer(roomId, client.actor_id, LEFT_AFTER_MS, () => markLeft(roomId, client.actor_id));
          }
        });
        logFinish(200);
        return;
      }

      // Ephemeral 600s ICE / TURN credentials: GET /rooms/:id/ice-credentials
      if (req.method === 'GET' && subPath === 'ice-credentials') {
        const token = extractToken(req);
        const claims = room.resolveToken(token);
        // Only a page whose connection failed asks for this (JOIN-A-ROOM.md).
        if (url.searchParams.has('last_way')) {
          sendJson(res, 200, { ok: true, ice_servers: await lastWayIn.ask(roomId) });
          logFinish(200);
          return;
        }
        const creds = await resolveRoomIceCredentials({
          roomId,
          actorId: claims.actor_id,
          profileId: room.transport.ice_profile_ref || 'managed_goxdive_ice',
          transports,
          env,
          turnSecret,
          turnUrls,
          extraIceServers,
        });
        sendJson(res, 200, { ok: true, ...creds });
        logFinish(200);
        return;
      }

      // Room snapshot: GET /rooms/:id/snapshot (merged from share-anything)
      if (req.method === 'GET' && subPath === 'snapshot') {
        const token = extractToken(req);
        const claims = room.resolveToken(token);
        sendJson(res, 200, { ok: true, snapshot: { ...room.getSnapshotFor(claims), inside_now: insideNow(roomId) } });
        logFinish(200);
        return;
      }

      // Latest frame GET /rooms/:id/frames/:surfaceId (Authorization: Bearer ONLY)
      const frameMatch = subPath.match(/^frames\/([^/]+)$/);
      if (req.method === 'GET' && frameMatch) {
        const surfaceId = decodeURIComponent(frameMatch[1]);
        const token = extractToken(req);
        room.verifyToken(token, { surface_id: surfaceId });
        const frame = room.latest_frames.get(surfaceId);
        if (!frame) {
          sendJson(res, 404, { error: 'no frame yet for surface', surface_id: surfaceId });
          logFinish(404);
          return;
        }
        if (frame.encrypted && frame.envelope) {
          sendJson(
            res,
            200,
            {
              ok: true,
              encrypted: true,
              surface_id: surfaceId,
              seq: frame.seq,
              updated_at: frame.updated_at,
              envelope: frame.envelope,
            },
            { 'x-surface-seq': String(frame.seq), 'x-xdive-e2ee': 'A256GCM' },
          );
          logFinish(200);
          return;
        }
        res.writeHead(200, {
          ...BASE_SECURITY_HEADERS,
          'content-type': frame.content_type,
          'cache-control': 'no-store',
          'x-surface-seq': String(frame.seq),
        });
        res.end(frame.bytes);
        logFinish(200);
        return;
      }

      // Frame upload POST /rooms/:id/frames/:surfaceId (raw JPEG/PNG, base64 JSON, or AES-256-GCM envelope)
      if (req.method === 'POST' && frameMatch) {
        const surfaceId = decodeURIComponent(frameMatch[1]);
        const ct = String(req.headers['content-type'] || '').toLowerCase();
        let token = extractToken(req);
        let bytes;
        let frameType = 'image/jpeg';
        let encrypted = false;
        let envelope = null;
        if (ct.includes('application/json') || ct.includes('application/vnd.xdive.e2ee-frame+json')) {
          const body = await readJson(req);
          token = token || body.token || '';
          if (body.encrypted && body.envelope && typeof body.envelope === 'object') {
            encrypted = true;
            envelope = body.envelope;
            frameType = 'application/vnd.xdive.e2ee-frame+json';
            bytes = Buffer.from(JSON.stringify(body.envelope), 'utf8');
          } else {
            frameType = body.content_type || 'image/jpeg';
            bytes = Buffer.from(String(body.data_b64 || ''), 'base64');
          }
        } else {
          frameType = ct.split(';')[0] || 'image/jpeg';
          encrypted = String(req.headers['x-xdive-e2ee'] || '').length > 0;
          bytes = await readBody(req, MAX_FRAME_BYTES);
        }
        const meta = room.putFrame(token, surfaceId, bytes, { content_type: frameType, encrypted, envelope });
        emitRoomEvent(roomId, 'frame.updated', meta);
        sendJson(res, 200, meta);
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'invite') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const claims = room.verifyToken(token);
        if (!claims.is_host && claims.actor_id !== room.host_actor) {
          throw new SurfaceAccessError('only the room host can mint invite links', 'ACL_HOST_REQUIRED');
        }
        const minted = room.mintToken(body);
        keepRoom(room);
        const inviteJoin = safeJoinUrlForRoom(room, minted.token, { origin: effectiveOrigin(req) });
        sendJson(res, 201, {
          room_id: roomId,
          token: minted.token,
          claims: minted.claims,
          join_url: inviteJoin.invite_url,
          status: inviteJoin.status,
          reach_scope: inviteJoin.reach_scope,
          allow_default_copy_link: inviteJoin.allow_default_copy_link,
          guidance: inviteJoin.guidance,
        });
        logFinish(201);
        return;
      }

      if (req.method === 'POST' && subPath === 'join') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const rawClaims = room.verifyToken(token);
        let clientId = null;
        let issueCookie = false;
        let personKeyFp = null;
        const sharedActive = room.shared_visitors_enabled && isSharedPass(rawClaims);
        if (sharedActive) {
          const existingCookie = readVisitorCookie(req);
          if (existingCookie) {
            clientId = existingCookie;
          } else {
            clientId = crypto.randomBytes(16).toString('base64url');
            issueCookie = true;
          }
          if (body.person_key || body.person_sig) {
            const ok = await personSigned(body.person_key, 'join', [roomId, rawClaims.jti || ''], body.person_sig);
            if (!ok) {
              throw new SurfaceAccessError('invalid person signature', 'PERSON_SIGNATURE_WRONG');
            }
            personKeyFp = await fingerprintOf(body.person_key);
          }
        }
        pruneRoomVisitors(roomId);
        const joined = room.joinPeer(token, {
          display_name: body.display_name ?? null,
          client_id: clientId,
          person_key_fingerprint: personKeyFp,
          visitor_pass: Boolean(body.visitor_pass),
          visit_id: body.visit_id ?? null,
          open_actors: openActorSet(roomId),
        });
        notifyPrunedVisitors(roomId, joined.pruned);
        if (joined.shared_parent && !body.visitor_pass) {
          // Older pages open /events with the shared pass before /join and ignore joined.token:
          // rebind that waiting stream so signals for joined.peer.actor_id reach it.
          for (const client of sseClients.get(roomId) ?? []) {
            if (client.raw_shared_parent === joined.shared_parent && client.actor_id === joined.shared_parent) {
              client.actor_id = joined.peer.actor_id;
              room.markPeerStreamOpen(joined.peer.actor_id);
              cancelActorTimer(roomId, joined.peer.actor_id);
              room.bindLegacySharedActor(joined.shared_parent, joined.peer.actor_id);
              break;
            }
          }
        }
        if (joined.peer.via_actor) {
          if (joined.peer.stream_state === 'waiting') {
            const unattachedMs = Number(room.policy.token_defaults?.unattached_visitor_ms ?? 30_000);
            scheduleActorTimer(roomId, joined.peer.actor_id, unattachedMs, () => pruneRoomVisitors(roomId));
          } else if (joined.peer.stream_state === 'open') {
            cancelActorTimer(roomId, joined.peer.actor_id);
          }
        }
        keepRoom(room);
        if (!joined.reused) {
          emitRoomEvent(roomId, 'peer.joined', { peer: joined.peer }, { excludeActorId: joined.peer.actor_id });
        }
        const extraHeaders = {};
        const cookieId = joined.client_id || clientId;
        if (issueCookie && cookieId) {
          const secure = effectiveOrigin(req).startsWith('https://') ? '; Secure' : '';
          extraHeaders['set-cookie'] = `xdive_c=${cookieId}; HttpOnly; SameSite=Lax; Path=/rooms/${encodeURIComponent(roomId)}${secure}`;
        }
        sendJson(
          res,
          200,
          {
            ok: true,
            peer: joined.peer,
            ...(joined.token ? { token: joined.token } : {}),
            snapshot: joined.snapshot,
          },
          extraHeaders,
        );
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'surfaces') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const surface = room.publishSurface(token, body);
        keepRoom(room);
        emitRoomEvent(roomId, 'surface.published', { surface });
        sendJson(res, 201, { ok: true, surface });
        logFinish(201);
        return;
      }

      const deleteSurfaceMatch = subPath.match(/^surfaces\/([^/]+)$/);
      if (req.method === 'DELETE' && deleteSurfaceMatch) {
        const surfaceId = decodeURIComponent(deleteSurfaceMatch[1]);
        const token = extractToken(req);
        const removed = room.removeSurface(token, surfaceId);
        keepRoom(room);
        if (removed) emitRoomEvent(roomId, 'surface.removed', { surface_id: surfaceId });
        sendJson(res, 200, { ok: true, removed, surface_id: surfaceId });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'switch') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const switched = room.switchSurface(token, body.surface_id, {
          broadcast_room: Boolean(body.broadcast_room),
        });
        emitRoomEvent(roomId, 'surface.switched', {
          actor_id: switched.actor_id,
          surface_id: switched.surface_id,
          broadcast_room: Boolean(body.broadcast_room),
        });
        sendJson(res, 200, { ok: true, ...switched });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && (subPath === 'offer' || subPath === 'answer' || subPath === 'ice')) {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const claims = room.resolveToken(token);
        const targetActorId = body.to_actor || null;
        const payload = {
          room_id: roomId,
          from_actor: claims.actor_id,
          to_actor: targetActorId,
          surface_id: body.surface_id || room.active_surface_id,
          sdp: body.sdp,
          sdp_sig: body.sdp_sig || null,
          // Who signed it (person_key.mjs). Passed on unchanged, like the rest.
          person_key: body.person_key || null,
          person_sig: body.person_sig || null,
          // Released pages (20298e8) check this key-based MAC before they set a remote description.
          // The server passes it on unchanged; the page that reads it decides what it means.
          sdp_mac: body.sdp_mac || null,
          conn_id: body.conn_id || null,
          conn_kind: body.conn_kind || null,
          offer_sig: body.offer_sig || null,
          e2ee_suite: body.e2ee_suite || null,
          candidate: body.candidate,
          from_session: room.peers.get(claims.actor_id)?.session_id ?? null,
          ts: Date.now(),
        };
        const delivered = emitRoomEvent(roomId, `webrtc.${subPath}`, payload, {
          targetActorId,
          excludeActorId: targetActorId ? null : claims.actor_id,
        });
        sendJson(res, 200, { ok: true, signal: subPath, delivered });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'draw') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const enriched = room.applyOverlayEvent(token, body);
        emitRoomEvent(roomId, 'overlay.event', enriched);
        sendJson(res, 200, { ok: true, event: enriched });
        logFinish(200);
        return;
      }

      // Cross-device cursor handoff relay: GET/POST /rooms/:id/handoff
      if (req.method === 'GET' && subPath === 'handoff') {
        const token = extractToken(req);
        room.verifyToken(token);
        sendJson(res, 200, {
          ok: true,
          last_cursor_handoff: room.last_cursor_handoff,
          handoffs: [...room.recent_handoffs.values()],
        });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'handoff') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const result = room.applyCursorHandoff(token, body);
        const delivered = result.duplicate
          ? 0
          : emitRoomEvent(roomId, 'cursor_handoff', result.event);
        sendJson(res, 200, {
          ok: true,
          duplicate: result.duplicate,
          handoff: result.event,
          delivered,
        });
        logFinish(200);
        return;
      }

      // Generic room signal endpoint supporting cursor_handoff relay: POST /rooms/:id/signal
      if (req.method === 'POST' && subPath === 'signal') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const { event = 'cursor_handoff', type: sigType = event } = body ?? {};
        if (!body || typeof body !== 'object' || Array.isArray(body) ||
            typeof sigType !== 'string' || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(sigType)) {
          throw new SurfaceValidationError('Invalid room signal type', 'INVALID_SIGNAL_TYPE');
        }
        if (sigType === 'cursor_handoff') {
          const payload = body.payload && typeof body.payload === 'object' ? body.payload : body;
          const result = room.applyCursorHandoff(token, payload);
          const delivered = result.duplicate
            ? 0
            : emitRoomEvent(roomId, 'cursor_handoff', result.event);
          sendJson(res, 200, {
            ok: true,
            signal: 'cursor_handoff',
            duplicate: result.duplicate,
            handoff: result.event,
            delivered,
          });
          logFinish(200);
          return;
        }
        const claims = room.resolveToken(token);
        const targetActorId = body.to_actor || null;
        const relayPayload = {
          room_id: roomId,
          type: sigType,
          from_actor: claims.actor_id,
          to_actor: targetActorId,
          payload: body.payload ?? null,
          ts: Date.now(),
        };
        const delivered = emitRoomEvent(roomId, `room.signal.${sigType}`, relayPayload, {
          targetActorId,
          excludeActorId: targetActorId ? null : claims.actor_id,
        });
        sendJson(res, 200, { ok: true, signal: sigType, delivered });
        logFinish(200);
        return;
      }

      // Guest request to control host screen: POST /rooms/:id/control-request (never grants control)
      if (req.method === 'POST' && subPath === 'control-request') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const request = room.requestControl(token, body ?? {});
        const delivered = emitRoomEvent(roomId, 'control.request', request, {
          targetActorId: room.host_actor,
        });
        sendJson(res, 200, { ok: true, request, delivered });
        logFinish(200);
        return;
      }

      // Remote interactive input: POST /rooms/:id/input (merged from share-anything)
      if (req.method === 'POST' && subPath === 'input') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const routed = room.applyInputEvent(token, body);
        const delivered = emitRoomEvent(roomId, 'input.event', routed, {
          targetActorId: routed.target_actor_id || room.host_actor,
        });
        sendJson(res, 200, { ok: true, event: routed, delivered });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'acl') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const updated = room.updatePeerAcl(token, body);
        keepRoom(room);
        if (updated.revoked) {
          const ended = { room_id: roomId, revoked: true, reason: 'removed_by_host' };
          const revokedIds = updated.revoked_actors || [updated.actor_id];
          const revokedSet = new Set(revokedIds);
          for (const id of revokedIds) {
            cancelActorTimer(roomId, id);
            emitRoomEvent(roomId, 'room.revoked', ended, { targetActorId: id });
          }
          // Out of the broadcast set at once: nothing sent to the room after this reaches a removed person.
          const set = sseClients.get(roomId);
          for (const client of [...(set ?? [])]) {
            if (!revokedSet.has(client.actor_id) && !revokedSet.has(client.raw_shared_parent)) continue;
            clearInterval(client.keepalive);
            set.delete(client);
            try { client.res.end(); } catch {}
          }
          for (const surfaceId of updated.surfaces_removed) {
            emitRoomEvent(roomId, 'surface.removed', { surface_id: surfaceId });
          }
          for (const id of revokedIds) {
            emitRoomEvent(roomId, 'acl.updated', { actor_id: id, revoked: true });
          }
        } else {
          emitRoomEvent(roomId, 'acl.updated', updated);
          for (const childUpdate of updated.affected_updates || []) {
            emitRoomEvent(roomId, 'acl.updated', childUpdate);
          }
        }
        sendJson(res, 200, { ok: true, ...updated });
        logFinish(200);
        return;
      }

      if (req.method === 'POST' && subPath === 'layer-visibility') {
        const body = await readJson(req);
        const token = extractToken(req, body);
        const updated = room.setLayerVisibility(token, body);
        emitRoomEvent(roomId, 'layer.visibility', updated);
        sendJson(res, 200, { ok: true, ...updated });
        logFinish(200);
        return;
      }

      sendJson(res, 404, { error: `unknown room endpoint: ${subPath}` });
      logFinish(404);
    } catch (err) {
      if (err instanceof SurfaceAccessError) {
        const code = err.code === 'ROOM_REVOKED' ? 410 : err.code === 'VISITOR_LIMIT' ? 429 : 403;
        sendJson(res, code, { error: err.message, code: err.code });
        logFinish(code);
        return;
      }
      if (err instanceof SurfaceValidationError) {
        sendJson(res, 400, { error: err.message, code: err.code });
        logFinish(400);
        return;
      }
      sendJson(res, 500, { error: err?.message || 'internal error', code: 'INTERNAL_ERROR' });
      logFinish(500);
    }
  });

  return {
    server,
    rooms,
    revokedRooms,
    sseClients,
    createRoom: createRoomRecord,
    revokeRoom: revokeRoomById,
    sweepExpiredRooms,
    async listen({ host = '127.0.0.1', port = 0 } = {}) {
      await new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, host, () => {
          server.removeListener('error', reject);
          resolve();
        });
      });
      const addr = server.address();
      return {
        host: addr.address,
        port: addr.port,
        url: publicUrl || `http://${addr.address === '0.0.0.0' ? '127.0.0.1' : addr.address}:${addr.port}`,
      };
    },
    async close() {
      closed = true;
      clearInterval(expirySweep);
      for (const timer of actorTimers.values()) clearTimeout(timer);
      actorTimers.clear();
      await Promise.all([...rooms.keys()].map((roomId) => lastWayIn.end(roomId))); // nobody watches the use while we are away
      for (const set of sseClients.values()) {
        for (const client of set) {
          clearInterval(client.keepalive);
          try {
            client.res.end();
          } catch {}
        }
        set.clear();
      }
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

export async function runCLI(argv = process.argv.slice(2)) {
  const arg = (flag, fallback = null) => {
    const idx = argv.indexOf(flag);
    return idx >= 0 && idx + 1 < argv.length ? argv[idx + 1] : fallback;
  };
  const host = arg('--host', process.env.XDIVE_SIGNAL_HOST || '127.0.0.1');
  // Default PORT=0 locally (never collides with :8788); managed systemd sets XDIVE_SIGNAL_PORT=8791 or PORT=8791
  const defaultPort = process.env.XDIVE_SIGNAL_PORT ?? process.env.PORT ?? '0';
  const port = Number(arg('--port', defaultPort));
  const publicUrl = arg('--public-url', process.env.XDIVE_SIGNAL_PUBLIC_URL || null);
  const createRoomFlag = argv.includes('--create-room');
  const hostActor = arg('--host-actor', 'host');
  const peerActor = arg('--peer-actor', 'guest');
  const peerAcl = arg('--peer-acl', 'draw');

  const signal = createSignalServer({ publicUrl });
  const listening = await signal.listen({ host, port });

  const info = {
    ok: true,
    listening,
    viewer_ui: `${listening.url}/`,
  };

  if (createRoomFlag) {
    const created = signal.createRoom({ host_actor: hostActor, signaling_origin: listening.url }, listening.url);
    const peerMint = created.room.mintToken({ actor_id: peerActor, acl_mode: peerAcl });
    info.room_id = created.room.room_id;
    info.host_token = created.host_token;
    info.host_url = created.host_url;
    info.peer_actor = peerActor;
    info.peer_acl = peerAcl;
    info.peer_token = peerMint.token;
    const peerJoin = created.room.buildSafeJoinResult(peerMint.token, {
      origin: listening.url,
      mode: 'viewer',
    });
    info.peer_join_url = peerJoin.invite_url;
    info.status = peerJoin.status;
    info.reach_scope = peerJoin.reach_scope;
    info.allow_default_copy_link = peerJoin.allow_default_copy_link;
    if (!peerJoin.ok) {
      info.guidance = peerJoin.guidance;
      const cls = classifyOriginReachScope(listening.url);
      if (cls.reach_scope === 'loopback' || cls.reach_scope === 'lan') {
        info.local_debug_url = created.room.buildJoinUrl(peerMint.token, {
          origin: listening.url,
          mode: 'viewer',
          allow_loopback: true,
        });
      }
    }
  }

  process.stdout.write(`${JSON.stringify(info, null, 2)}\n`);
  for (const sig of ['SIGINT', 'SIGTERM']) {
    process.once(sig, async () => {
      await signal.close();
      process.exit(0);
    });
  }
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  await runCLI();
}
