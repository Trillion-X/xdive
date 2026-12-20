#!/usr/bin/env node
// tools/share-anything/do-work/signal_server.mjs
//
// Tiny, zero-dependency HTTP + SSE WebRTC Signaling Room server for live shared screens
// and surfaces (V80-22).
//
// FaceTime-simple architecture:
// - Runs on ANY public HTTPS URL (self-hosted or cloud) or localhost for tests.
// - Introduces Host and Remote Peer via signed capability links
//   and exchanges WebRTC SDP offers, answers, and ICE candidates over SSE.
// - Once WebRTC connects, 60fps video + audio + cursors + strokes flow DIRECT P2P over UDP
//   (with configurable TURN/SFU fallback from read-data/surface-policies.json).
// - Also supports low-latency HTTP frame-stream + normalized overlay relay fallback on the
//   exact same room URL for headless/native capture bridges and automated tests.

import http from 'node:http';
import crypto from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { realpathSync } from 'node:fs';
import {
  DEFAULT_POLICIES,
  SurfaceAccessError,
  SurfaceRoom,
  SurfaceValidationError,
} from './surface_room.mjs';

const VIEWER_HTML_PATH = new URL('../show/viewer.html', import.meta.url);
const MAX_JSON_BYTES = 1 * 1024 * 1024;
const MAX_FRAME_BYTES = 8 * 1024 * 1024;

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

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'access-control-allow-origin': '*',
    'access-control-allow-headers': 'content-type, authorization',
    'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
  });
  res.end(body);
}

function extractToken(req, url, body = null) {
  const auth = req.headers.authorization || '';
  if (auth.toLowerCase().startsWith('bearer ')) return auth.slice(7).trim();
  const q = url.searchParams.get('token');
  if (q) return q.trim();
  if (body && typeof body.token === 'string') return body.token.trim();
  return '';
}

export function createSignalServer({
  publicUrl = null,
  policy = DEFAULT_POLICIES,
  turnServers = [],
  extraIceServers = [],
  viewerHtmlProvider = () => readFileSync(VIEWER_HTML_PATH, 'utf8'),
} = {}) {
  /** @type {Map<string, SurfaceRoom>} */
  const rooms = new Map();
  /** @type {Map<string, Set<{ res: http.ServerResponse, actor_id: string, is_host: boolean }>>} */
  const sseClients = new Map();

  function emitRoomEvent(roomId, eventName, data, { targetActorId = null, excludeActorId = null } = {}) {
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
        clients.delete(client);
      }
    }
    return delivered;
  }

  function effectiveOrigin(req) {
    if (publicUrl) return String(publicUrl).replace(/\/+$/g, '');
    const proto = req.headers['x-forwarded-proto'] || 'http';
    const host = req.headers.host || '127.0.0.1';
    return `${proto}://${host}`;
  }

  function createRoomRecord(spec = {}, origin = 'http://127.0.0.1:8788') {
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
      policy,
    });
    rooms.set(room.room_id, room);
    sseClients.set(room.room_id, new Set());
    const hostMint = room.mintToken({
      actor_id: room.host_actor,
      actor_kind: room.host_actor_kind,
      computer_id: room.host_computer_id,
      acl_mode: 'control',
      is_host: true,
    });
    return {
      room,
      host_token: hostMint.token,
      host_url: room.buildJoinUrl(hostMint.token, { origin: room.transport.signaling_origin, mode: 'host' }),
    };
  }

  const server = http.createServer(async (req, res) => {
    try {
      if (req.method === 'OPTIONS') {
        res.writeHead(204, {
          'access-control-allow-origin': '*',
          'access-control-allow-headers': 'content-type, authorization',
          'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
        });
        res.end();
        return;
      }

      const url = new URL(req.url || '/', effectiveOrigin(req));
      const path = url.pathname;

      if (req.method === 'GET' && path === '/healthz') {
        sendJson(res, 200, {
          ok: true,
          schema_version: policy.schema_version,
          default_transport_way: policy.default_transport_way,
          rooms: rooms.size,
        });
        return;
      }

      if (req.method === 'GET' && path === '/policies') {
        sendJson(res, 200, policy);
        return;
      }

      if (req.method === 'GET' && (path === '/' || path === '/viewer' || path === '/host')) {
        const html = viewerHtmlProvider();
        res.writeHead(200, {
          'content-type': 'text/html; charset=utf-8',
          'cache-control': 'no-store',
        });
        res.end(html);
        return;
      }

      if (req.method === 'POST' && path === '/rooms') {
        const body = await readJson(req);
        const created = createRoomRecord(body, effectiveOrigin(req));
        const invites = {};
        if (Array.isArray(body.invites)) {
          for (const inv of body.invites) {
            const minted = created.room.mintToken(inv);
            invites[minted.claims.actor_id] = {
              token: minted.token,
              acl_mode: minted.claims.acl_mode,
              join_url: created.room.buildJoinUrl(minted.token, { origin: created.room.transport.signaling_origin }),
            };
          }
        }
        sendJson(res, 201, {
          room_id: created.room.room_id,
          host_actor: created.room.host_actor,
          host_token: created.host_token,
          host_url: created.host_url,
          transport: created.room.transport,
          invites,
        });
        return;
      }

      const match = path.match(/^\/rooms\/([^/]+)\/(.+)$/);
      if (!match) {
        sendJson(res, 404, { error: 'not found' });
        return;
      }
      const roomId = decodeURIComponent(match[1]);
      const subPath = match[2];
      const room = rooms.get(roomId);
      if (!room) {
        sendJson(res, 404, { error: `room ${roomId} not found`, code: 'ROOM_NOT_FOUND' });
        return;
      }

      // SSE room event stream: GET /rooms/:id/events?token=...
      if (req.method === 'GET' && subPath === 'events') {
        const token = extractToken(req, url);
        const claims = room.verifyToken(token);
        res.writeHead(200, {
          'content-type': 'text/event-stream; charset=utf-8',
          'cache-control': 'no-cache, no-transform',
          connection: 'keep-alive',
          'access-control-allow-origin': '*',
        });
        const client = {
          res,
          actor_id: claims.actor_id,
          is_host: claims.is_host || claims.actor_id === room.host_actor,
        };
        const set = sseClients.get(roomId);
        set.add(client);
        res.write(`event: room.snapshot\ndata: ${JSON.stringify(room.getSnapshotFor(claims))}\n\n`);
        const keepalive = setInterval(() => {
          try {
            res.write(': keepalive\n\n');
          } catch {
            clearInterval(keepalive);
            set.delete(client);
          }
        }, 15000);
        req.on('close', () => {
          clearInterval(keepalive);
          set.delete(client);
        });
        return;
      }

      // Latest frame GET /rooms/:id/frames/:surfaceId?token=...
      const frameMatch = subPath.match(/^frames\/([^/]+)$/);
      if (req.method === 'GET' && frameMatch) {
        const surfaceId = decodeURIComponent(frameMatch[1]);
        const token = extractToken(req, url);
        room.verifyToken(token, { surface_id: surfaceId });
        const frame = room.latest_frames.get(surfaceId);
        if (!frame) {
          sendJson(res, 404, { error: 'no frame yet for surface', surface_id: surfaceId });
          return;
        }
        res.writeHead(200, {
          'content-type': frame.content_type,
          'cache-control': 'no-store',
          'x-surface-seq': String(frame.seq),
          'access-control-allow-origin': '*',
        });
        res.end(frame.bytes);
        return;
      }

      // Frame upload POST /rooms/:id/frames/:surfaceId (raw JPEG/PNG bytes or base64 JSON)
      if (req.method === 'POST' && frameMatch) {
        const surfaceId = decodeURIComponent(frameMatch[1]);
        const ct = String(req.headers['content-type'] || '').toLowerCase();
        let token = extractToken(req, url);
        let bytes;
        let frameType = 'image/jpeg';
        if (ct.includes('application/json')) {
          const body = await readJson(req);
          token = token || body.token || '';
          frameType = body.content_type || 'image/jpeg';
          bytes = Buffer.from(String(body.data_b64 || ''), 'base64');
        } else {
          frameType = ct.split(';')[0] || 'image/jpeg';
          bytes = await readBody(req, MAX_FRAME_BYTES);
        }
        const meta = room.putFrame(token, surfaceId, bytes, { content_type: frameType });
        emitRoomEvent(roomId, 'frame.updated', meta);
        sendJson(res, 200, meta);
        return;
      }

      if (req.method === 'POST' && subPath === 'invite') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const claims = room.verifyToken(token);
        if (!claims.is_host && claims.actor_id !== room.host_actor) {
          throw new SurfaceAccessError('only the room host can mint invite links', 'ACL_HOST_REQUIRED');
        }
        const minted = room.mintToken(body);
        const join_url = room.buildJoinUrl(minted.token, { origin: effectiveOrigin(req) });
        sendJson(res, 201, {
          room_id: roomId,
          token: minted.token,
          claims: minted.claims,
          join_url,
        });
        return;
      }

      if (req.method === 'POST' && subPath === 'join') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const joined = room.joinPeer(token);
        emitRoomEvent(roomId, 'peer.joined', { peer: joined.peer }, { excludeActorId: joined.peer.actor_id });
        sendJson(res, 200, {
          ok: true,
          peer: joined.peer,
          snapshot: joined.snapshot,
        });
        return;
      }

      if (req.method === 'POST' && subPath === 'surfaces') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const surface = room.publishSurface(token, body);
        emitRoomEvent(roomId, 'surface.published', { surface });
        sendJson(res, 201, { ok: true, surface });
        return;
      }

      const deleteSurfaceMatch = subPath.match(/^surfaces\/([^/]+)$/);
      if (req.method === 'DELETE' && deleteSurfaceMatch) {
        const surfaceId = decodeURIComponent(deleteSurfaceMatch[1]);
        const token = extractToken(req, url);
        const removed = room.removeSurface(token, surfaceId);
        if (removed) emitRoomEvent(roomId, 'surface.removed', { surface_id: surfaceId });
        sendJson(res, 200, { ok: true, removed, surface_id: surfaceId });
        return;
      }

      if (req.method === 'POST' && subPath === 'switch') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const switched = room.switchSurface(token, body.surface_id, {
          broadcast_room: Boolean(body.broadcast_room),
        });
        emitRoomEvent(roomId, 'surface.switched', {
          actor_id: switched.actor_id,
          surface_id: switched.surface_id,
          broadcast_room: Boolean(body.broadcast_room),
        });
        sendJson(res, 200, { ok: true, ...switched });
        return;
      }

      if (req.method === 'POST' && (subPath === 'offer' || subPath === 'answer' || subPath === 'ice')) {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const claims = room.verifyToken(token);
        const targetActorId = body.to_actor || null;
        const payload = {
          room_id: roomId,
          from_actor: claims.actor_id,
          to_actor: targetActorId,
          surface_id: body.surface_id || room.active_surface_id,
          sdp: body.sdp,
          candidate: body.candidate,
          ts: Date.now(),
        };
        const delivered = emitRoomEvent(roomId, `webrtc.${subPath}`, payload, {
          targetActorId,
          excludeActorId: targetActorId ? null : claims.actor_id,
        });
        sendJson(res, 200, { ok: true, signal: subPath, delivered });
        return;
      }

      if (req.method === 'GET' && subPath === 'snapshot') {
        const token = extractToken(req, url);
        const claims = room.verifyToken(token);
        sendJson(res, 200, { ok: true, snapshot: room.getSnapshotFor(claims) });
        return;
      }

      if (req.method === 'POST' && subPath === 'draw') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const enriched = room.applyOverlayEvent(token, body);
        emitRoomEvent(roomId, 'overlay.event', enriched);
        sendJson(res, 200, { ok: true, event: enriched });
        return;
      }

      if (req.method === 'POST' && subPath === 'input') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const routed = room.applyInputEvent(token, body);
        const delivered = emitRoomEvent(roomId, 'input.event', routed, {
          targetActorId: routed.target_actor_id || room.host_actor,
        });
        sendJson(res, 200, { ok: true, event: routed, delivered });
        return;
      }

      if (req.method === 'POST' && subPath === 'acl') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const updated = room.updatePeerAcl(token, body);
        emitRoomEvent(roomId, 'acl.updated', updated);
        sendJson(res, 200, { ok: true, ...updated });
        return;
      }

      if (req.method === 'POST' && subPath === 'layer-visibility') {
        const body = await readJson(req);
        const token = extractToken(req, url, body);
        const updated = room.setLayerVisibility(token, body);
        emitRoomEvent(roomId, 'layer.visibility', updated);
        sendJson(res, 200, { ok: true, ...updated });
        return;
      }

      sendJson(res, 404, { error: `unknown room endpoint: ${subPath}` });
    } catch (err) {
      if (err instanceof SurfaceAccessError) {
        sendJson(res, 403, { error: err.message, code: err.code });
        return;
      }
      if (err instanceof SurfaceValidationError) {
        sendJson(res, 400, { error: err.message, code: err.code });
        return;
      }
      sendJson(res, 500, { error: err?.message || 'internal error', code: 'INTERNAL_ERROR' });
    }
  });

  return {
    server,
    rooms,
    sseClients,
    createRoom: createRoomRecord,
    async listen({ host = '127.0.0.1', port = 8788 } = {}) {
      await new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, host, () => {
          server.removeListener('error', reject);
          resolve();
        });
      });
      const addr = server.address();
      return { host: addr.address, port: addr.port, url: publicUrl || `http://${addr.address === '0.0.0.0' ? '127.0.0.1' : addr.address}:${addr.port}` };
    },
    async close() {
      for (const set of sseClients.values()) {
        for (const client of set) {
          try { client.res.end(); } catch {}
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
  const host = arg('--host', '127.0.0.1');
  const port = Number(arg('--port', '8788'));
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
    info.peer_join_url = created.room.buildJoinUrl(peerMint.token, { origin: listening.url, mode: 'viewer' });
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
