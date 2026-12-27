// tools/share-live-screens-and-surfaces/do-work/surface_room.mjs
//
// Core SharedSurface primitive, multi-surface Room state, fail-closed ACL gate
// ("view" | "draw" | "control" with explicit per-session approval), HMAC-SHA256
// signed capability tokens, fragment-only zero-knowledge join URLs (#t=...&k=...),
// encrypted fallback frame relay, remote input routing (`applyInputEvent`),
// instant revocation (`revoke()`), and DATA-driven transport policy resolver.
//
// Architectural invariants:
// - Universal actor parity: person, AI, script, or any actor is the same kind of actor.
//   `actor_kind` is a recorded fact (`made_by`), never an authorization branch.
// - Fail-closed ACL: unknown/expired/tampered/wrong-surface tokens or unauthorized
//   actions are refused before state mutation.
// - Per-surface layer isolation: cursors and drawings on surface A never leak to surface B.
// - Zero hardcoded hosts/STUN/TURN/SFU: every default comes from read-data/surface-policies.json
//   and read-data/share-transports.json.

import crypto from 'node:crypto';
import { readFileSync } from 'node:fs';
import { normalizeSurfaceBounds, mapOverlayPrimitiveToHost } from './surface_coords.mjs';
import { classifyOriginReachScope } from './reachability_ladder.mjs';

export const DEFAULT_POLICIES = JSON.parse(
  readFileSync(new URL('../read-data/surface-policies.json', import.meta.url), 'utf8'),
);

export const VALID_SURFACE_KINDS = new Set(DEFAULT_POLICIES.surface_kinds);
export const VALID_ACL_MODES = new Set(Object.keys(DEFAULT_POLICIES.acl_modes));

export class SurfaceAccessError extends Error {
  constructor(message, code = 'ACCESS_REFUSED') {
    super(message);
    this.name = 'SurfaceAccessError';
    this.code = code;
  }
}

export class SurfaceValidationError extends Error {
  constructor(message, code = 'INVALID_INPUT') {
    super(message);
    this.name = 'SurfaceValidationError';
    this.code = code;
  }
}

function requireNonEmptyString(value, field) {
  if (typeof value !== 'string' || value.trim().length === 0) {
    throw new SurfaceValidationError(`${field} must be a non-empty string`);
  }
  return value.trim();
}

/**
 * The name shown beside a person's pointer and in the presence strip. Control characters are
 * stripped, length is capped, and anything that looks like an email address is dropped (null), so
 * the room never carries an email as a display name.
 */
export function sanitizeDisplayName(value) {
  if (typeof value !== 'string') return null;
  const clean = value.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 48);
  if (!clean || clean.includes('@')) return null;
  return clean;
}

/** A fresh id for each page that joins; a reloaded page gets a new one, so its old connection is replaced. */
function newSessionId() {
  return crypto.randomBytes(8).toString('hex');
}

function b64urlEncode(bufOrStr) {
  const buf = Buffer.isBuffer(bufOrStr) ? bufOrStr : Buffer.from(String(bufOrStr), 'utf8');
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

function b64urlDecode(str) {
  if (typeof str !== 'string' || !/^[A-Za-z0-9_-]+$/.test(str)) {
    throw new SurfaceAccessError('malformed token encoding', 'TOKEN_MALFORMED');
  }
  const pad = (4 - (str.length % 4)) % 4;
  return Buffer.from(str.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat(pad), 'base64');
}

/**
 * Resolve WebRTC ICE servers, RTCDataChannel config, and transport way row from DATA policy.
 * Allows runtime override of TURN servers, SFU origin, or signaling origin without editing code.
 */
export function resolveTransportPolicy({
  policy = DEFAULT_POLICIES,
  transportWay = policy.default_transport_way,
  signalingOrigin = null,
  extraIceServers = [],
  turnServers = [],
  iceTransportPolicy = null,
} = {}) {
  const way = (policy.transport_ways || []).find((row) => row.id === transportWay);
  if (!way) {
    throw new SurfaceValidationError(`unknown transport way: ${transportWay}`, 'UNKNOWN_TRANSPORT_WAY');
  }

  const baseIce = way.id === 'lan_direct' ? [] : [...(policy.webrtc?.ice_servers || [])];
  const configuredTurn = [...(policy.webrtc?.turn_servers || []), ...turnServers].filter(Boolean);
  const iceServers = [...baseIce, ...configuredTurn, ...extraIceServers];

  const resolvedOrigin =
    signalingOrigin ||
    policy.signaling_origins?.find((row) => row.url)?.url ||
    'https://join.goxdive.com';

  const normalizedOrigin = String(resolvedOrigin).replace(/\/+$/g, '');
  const reach = classifyOriginReachScope(normalizedOrigin);

  return {
    way,
    signaling_origin: normalizedOrigin,
    reach_scope: reach.reach_scope,
    allowed_for_remote: reach.allowed_for_remote,
    allow_default_copy_link: reach.allow_default_copy_link,
    ice_profile_ref: policy.webrtc?.ice_profile_ref || 'managed_goxdive_ice',
    ice_servers: iceServers,
    ice_transport_policy: iceTransportPolicy || policy.webrtc?.ice_transport_policy || 'all',
    turn_credentials_endpoint: policy.webrtc?.turn_credentials_endpoint || '/rooms/{room_id}/ice-credentials',
    video_defaults: { ...(policy.webrtc?.video_defaults || {}) },
    data_channels: structuredClone(policy.webrtc?.data_channels || {}),
    acl_modes: structuredClone(policy.acl_modes || {}),
    security: structuredClone(policy.security || {}),
  };
}

/**
 * Mint an HMAC-SHA256 signed capability token (`v1.<payload_b64url>.<sig_b64url>`).
 */
export function mintCapabilityToken(
  secret,
  {
    room_id,
    actor_id,
    actor_kind = 'person',
    computer_id = 'unknown-computer',
    acl_mode = 'view',
    is_host = false,
    display_name = null,
    allowed_surfaces = null,
    ttl_seconds = DEFAULT_POLICIES.token_defaults.ttl_seconds,
    now_ms = Date.now(),
  },
) {
  const key = requireNonEmptyString(secret, 'secret');
  const roomId = requireNonEmptyString(room_id, 'room_id');
  const actorId = requireNonEmptyString(actor_id, 'actor_id');
  const actorKind = requireNonEmptyString(actor_kind, 'actor_kind');
  const computerId = requireNonEmptyString(computer_id, 'computer_id');

  if (!VALID_ACL_MODES.has(acl_mode)) {
    throw new SurfaceValidationError(`invalid acl_mode: ${acl_mode}`, 'INVALID_ACL_MODE');
  }
  const maxTtl = DEFAULT_POLICIES.token_defaults.max_ttl_seconds;
  if (typeof ttl_seconds !== 'number' || !Number.isFinite(ttl_seconds) || ttl_seconds <= 0 || ttl_seconds > maxTtl) {
    throw new SurfaceValidationError(`ttl_seconds must be between 1 and ${maxTtl}`, 'INVALID_TTL');
  }

  let surfaceScope = null;
  if (allowed_surfaces !== null && allowed_surfaces !== undefined) {
    if (!Array.isArray(allowed_surfaces) || allowed_surfaces.some((s) => typeof s !== 'string' || !s.trim())) {
      throw new SurfaceValidationError('allowed_surfaces must be null or an array of non-empty strings');
    }
    surfaceScope = [...new Set(allowed_surfaces.map((s) => s.trim()))];
  }

  const iat = Math.floor(now_ms / 1000);
  const exp = iat + Math.floor(ttl_seconds);
  const payload = {
    v: 1,
    jti: crypto.randomBytes(12).toString('hex'),
    room_id: roomId,
    actor_id: actorId,
    actor_kind: actorKind,
    computer_id: computerId,
    acl_mode,
    is_host: Boolean(is_host),
    display_name: sanitizeDisplayName(display_name),
    allowed_surfaces: surfaceScope,
    iat,
    exp,
  };

  const payloadPart = b64urlEncode(JSON.stringify(payload));
  const sig = crypto.createHmac('sha256', key).update(`v1.${payloadPart}`).digest();
  return {
    token: `v1.${payloadPart}.${b64urlEncode(sig)}`,
    claims: payload,
  };
}

/**
 * Verify a signed capability token (constant-time HMAC check, expiry, room binding, surface scope).
 */
export function verifyCapabilityToken(
  secret,
  token,
  {
    expected_room_id = null,
    surface_id = null,
    revoked_jtis = null,
    revoked_actors = null,
    now_ms = Date.now(),
    clock_skew_seconds = DEFAULT_POLICIES.token_defaults.clock_skew_seconds,
  } = {},
) {
  if (typeof token !== 'string' || !token.trim()) {
    throw new SurfaceAccessError('missing capability token', 'TOKEN_MISSING');
  }
  const parts = token.trim().split('.');
  if (parts.length !== 3 || parts[0] !== 'v1') {
    throw new SurfaceAccessError('invalid capability token format', 'TOKEN_MALFORMED');
  }
  const [, payloadPart, sigPart] = parts;
  const presentedSig = b64urlDecode(sigPart);
  const expectedSig = crypto.createHmac('sha256', secret).update(`v1.${payloadPart}`).digest();
  if (presentedSig.length !== expectedSig.length || !crypto.timingSafeEqual(presentedSig, expectedSig)) {
    throw new SurfaceAccessError('capability token signature mismatch', 'TOKEN_TAMPERED');
  }

  let claims;
  try {
    claims = JSON.parse(b64urlDecode(payloadPart).toString('utf8'));
  } catch {
    throw new SurfaceAccessError('capability token payload is not valid JSON', 'TOKEN_MALFORMED');
  }

  if (!claims || typeof claims !== 'object' || claims.v !== 1) {
    throw new SurfaceAccessError('unsupported capability token version', 'TOKEN_MALFORMED');
  }

  const nowSec = Math.floor(now_ms / 1000);
  if (typeof claims.exp !== 'number' || nowSec > claims.exp + clock_skew_seconds) {
    throw new SurfaceAccessError('capability token expired', 'TOKEN_EXPIRED');
  }
  if (typeof claims.iat !== 'number' || claims.iat > nowSec + clock_skew_seconds) {
    throw new SurfaceAccessError('capability token issued in the future', 'TOKEN_NOT_YET_VALID');
  }
  if (!VALID_ACL_MODES.has(claims.acl_mode)) {
    throw new SurfaceAccessError(`invalid acl_mode in token: ${claims.acl_mode}`, 'TOKEN_INVALID_ACL');
  }
  if (expected_room_id && claims.room_id !== expected_room_id) {
    throw new SurfaceAccessError('capability token does not match this room', 'TOKEN_WRONG_ROOM');
  }
  if (revoked_actors && revoked_actors.has(claims.actor_id)) {
    throw new SurfaceAccessError(`actor ${claims.actor_id} has been revoked from this room`, 'ACTOR_REVOKED');
  }
  if (revoked_jtis && revoked_jtis.has(claims.jti)) {
    throw new SurfaceAccessError('capability token has been revoked', 'TOKEN_REVOKED');
  }
  if (surface_id && Array.isArray(claims.allowed_surfaces) && !claims.allowed_surfaces.includes(surface_id)) {
    throw new SurfaceAccessError(
      `capability token does not grant access to surface ${surface_id}`,
      'TOKEN_WRONG_SURFACE',
    );
  }
  return claims;
}

/**
 * Normalize and validate a SharedSurface row.
 */
export function createSharedSurface(spec, { now_ms = Date.now() } = {}) {
  if (!spec || typeof spec !== 'object') {
    throw new SurfaceValidationError('surface spec must be an object');
  }
  const surface_id = requireNonEmptyString(spec.surface_id || `surf-${crypto.randomBytes(6).toString('hex')}`, 'surface_id');
  const owner_actor = requireNonEmptyString(spec.owner_actor, 'owner_actor');
  const computer_id = requireNonEmptyString(spec.computer_id || 'local-mac', 'computer_id');
  const kind = requireNonEmptyString(spec.kind || 'display', 'kind');
  if (!VALID_SURFACE_KINDS.has(kind)) {
    throw new SurfaceValidationError(`unsupported surface kind: ${kind}`, 'INVALID_SURFACE_KIND');
  }
  const title = requireNonEmptyString(spec.title || `${kind}:${surface_id}`, 'title');
  const acl_mode = spec.acl_mode || 'draw';
  if (!VALID_ACL_MODES.has(acl_mode)) {
    throw new SurfaceValidationError(`invalid surface acl_mode: ${acl_mode}`, 'INVALID_ACL_MODE');
  }

  const width = Number(spec.width ?? spec.bounds?.streamW ?? spec.bounds?.stream_w ?? 1920);
  const height = Number(spec.height ?? spec.bounds?.streamH ?? spec.bounds?.stream_h ?? 1080);
  if (!Number.isFinite(width) || width <= 0 || !Number.isFinite(height) || height <= 0) {
    throw new SurfaceValidationError('surface width and height must be positive finite numbers');
  }

  const fps = Number(spec.fps ?? DEFAULT_POLICIES.webrtc.video_defaults.default_fps);
  if (!Number.isFinite(fps) || fps <= 0 || fps > 240) {
    throw new SurfaceValidationError('surface fps must be between 1 and 240');
  }
  const codec = requireNonEmptyString(spec.codec || 'video/H264', 'codec');

  const rawBounds = spec.bounds || {
    origin_x: 0,
    origin_y: 0,
    width_pt: width,
    height_pt: height,
    backing_scale: 1,
    stream_w: width,
    stream_h: height,
  };
  const b = normalizeSurfaceBounds({
    originX: rawBounds.originX ?? rawBounds.origin_x ?? 0,
    originY: rawBounds.originY ?? rawBounds.origin_y ?? 0,
    widthPt: rawBounds.widthPt ?? rawBounds.width_pt ?? width,
    heightPt: rawBounds.heightPt ?? rawBounds.height_pt ?? height,
    backingScale: rawBounds.backingScale ?? rawBounds.backing_scale ?? 1,
    streamW: rawBounds.streamW ?? rawBounds.stream_w ?? width,
    streamH: rawBounds.streamH ?? rawBounds.stream_h ?? height,
  });

  return {
    surface_id,
    owner_actor,
    owner_actor_kind: String(spec.owner_actor_kind || 'person'),
    computer_id,
    kind,
    title,
    width: b.streamW,
    height: b.streamH,
    fps,
    codec,
    acl_mode,
    bounds: {
      origin_x: b.originX,
      origin_y: b.originY,
      width_pt: b.widthPt,
      height_pt: b.heightPt,
      backing_scale: b.backingScale,
      stream_w: b.streamW,
      stream_h: b.streamH,
    },
    created_at: spec.created_at ?? now_ms,
    updated_at: now_ms,
  };
}

/**
 * Evaluate fail-closed ACL for an actor performing an operation on a surface.
 */
export function evaluateSurfaceAcl({
  actor_id,
  peer_acl_mode,
  surface_acl_mode,
  operation,
  is_owner = false,
  control_approval = null,
  now_ms = Date.now(),
  policy = DEFAULT_POLICIES,
}) {
  const op = String(operation || '').toLowerCase();
  const rank = { view: 1, draw: 2, control: 3 };
  if (!rank[peer_acl_mode]) {
    throw new SurfaceAccessError(`unknown peer acl_mode: ${peer_acl_mode}`, 'ACL_UNKNOWN');
  }
  if (!rank[surface_acl_mode]) {
    throw new SurfaceAccessError(`unknown surface acl_mode: ${surface_acl_mode}`, 'ACL_UNKNOWN');
  }

  const effectiveMode = is_owner
    ? 'control'
    : rank[peer_acl_mode] <= rank[surface_acl_mode]
      ? peer_acl_mode
      : surface_acl_mode;

  const rules = policy.acl_modes?.[effectiveMode];
  if (!rules) {
    throw new SurfaceAccessError(`no ACL policy row for mode ${effectiveMode}`, 'ACL_MISSING');
  }

  if (op === 'view' || op === 'switch') {
    if (!rules.can_view_stream) {
      throw new SurfaceAccessError(`actor ${actor_id} cannot view this surface`, 'ACL_VIEW_REFUSED');
    }
    return { allowed: true, effective_mode: effectiveMode, operation: op };
  }

  if (op === 'cursor') {
    if (!rules.can_send_cursor) {
      throw new SurfaceAccessError(
        `actor ${actor_id} has "${effectiveMode}" access; cursor projection is refused`,
        'ACL_CURSOR_REFUSED',
      );
    }
    return { allowed: true, effective_mode: effectiveMode, operation: op };
  }

  if (op === 'draw' || op === 'erase') {
    if (!rules.can_draw_own_layer) {
      throw new SurfaceAccessError(
        `actor ${actor_id} has "${effectiveMode}" access; drawing is refused`,
        'ACL_DRAW_REFUSED',
      );
    }
    return { allowed: true, effective_mode: effectiveMode, operation: op };
  }

  if (op === 'control') {
    if (!rules.can_control_host_input) {
      throw new SurfaceAccessError(
        `actor ${actor_id} has "${effectiveMode}" access; host OS control is refused`,
        'ACL_CONTROL_REFUSED',
      );
    }
    if (rules.requires_explicit_session_approval && !is_owner) {
      if (
        !control_approval ||
        control_approval.revoked === true ||
        control_approval.actor_id !== actor_id ||
        typeof control_approval.expires_at !== 'number' ||
        now_ms > control_approval.expires_at
      ) {
        throw new SurfaceAccessError(
          `host control for ${actor_id} requires active explicit per-session host approval`,
          'ACL_CONTROL_APPROVAL_REQUIRED',
        );
      }
    }
    return { allowed: true, effective_mode: effectiveMode, operation: op };
  }

  throw new SurfaceAccessError(`unknown operation: ${op}`, 'ACL_UNKNOWN_OPERATION');
}

/**
 * In-memory state for a single live screen/surface sharing room.
 * Stateless-friendly & zero-knowledge: never receives or stores the E2EE root key `#k`.
 */
export class SurfaceRoom {
  constructor({
    room_id = `room-${crypto.randomBytes(6).toString('hex')}`,
    host_actor,
    host_actor_kind = 'person',
    host_computer_id = 'host-mac',
    secret = crypto.randomBytes(32).toString('hex'),
    transport_way = DEFAULT_POLICIES.default_transport_way,
    signaling_origin = null,
    extra_ice_servers = [],
    turn_servers = [],
    host_display_name = null,
    policy = DEFAULT_POLICIES,
    now_ms = Date.now(),
  }) {
    this.room_id = requireNonEmptyString(room_id, 'room_id');
    this.host_actor = requireNonEmptyString(host_actor, 'host_actor');
    this.host_actor_kind = requireNonEmptyString(host_actor_kind, 'host_actor_kind');
    this.host_computer_id = requireNonEmptyString(host_computer_id, 'host_computer_id');
    this.secret = requireNonEmptyString(secret, 'secret');
    this.policy = policy;
    this.transport = resolveTransportPolicy({
      policy,
      transportWay: transport_way,
      signalingOrigin: signaling_origin,
      extraIceServers: extra_ice_servers,
      turnServers: turn_servers,
    });
    this.reach_scope = this.transport.reach_scope;
    this.allow_default_copy_link = this.transport.allow_default_copy_link;
    this.created_at = now_ms;
    this.revoked = false;
    this.revoked_at = null;
    this.revoked_by = null;

    /** @type {Map<string, object>} surface_id -> SharedSurface */
    this.surfaces = new Map();
    /** @type {string | null} */
    this.active_surface_id = null;
    /** @type {Map<string, object>} actor_id -> peer state */
    this.peers = new Map();
    // Voice is independent of the screen ACL. Permission never joins a person or starts capture.
    this.voiceAllowed = new Set([this.host_actor]);
    this.voiceMembers = new Set();
    this.voiceRinging = new Set();
    this.voiceTargets = new Map();
    this.voiceRevision = 0;
    /** @type {Map<string, string>} actor_id -> acl_mode override set by host */
    this.acl_overrides = new Map();
    /** @type {Map<string, object>} actor_id -> explicit control approval record */
    this.control_approvals = new Map();
    /** @type {Set<string>} */
    this.revoked_jtis = new Set();
    /** @type {Set<string>} */
    this.revoked_actors = new Set();
    /** Every pass given to an actor, so removing them ends all of them for good. */
    this.minted_jtis = new Map();

    // Per-surface isolated layers: surface_id -> Map<actor_id, { visible, cursor, items: Map<item_id, item> }>
    /** @type {Map<string, Map<string, { visible: boolean, cursor: object | null, items: Map<string, object> }>>} */
    this.surface_layers = new Map();

    // Latest fallback JPEG/PNG or AES-256-GCM encrypted frames per surface
    /** @type {Map<string, { content_type: string, bytes: Buffer, encrypted: boolean, envelope: object | null, seq: number, updated_at: number }>} */
    this.latest_frames = new Map();

    // Bounded FIFO cache of recent cursor_handoff events for deduplication & readback
    /** @type {Map<string, object>} */
    this.recent_handoffs = new Map();
    /** @type {object | null} */
    this.last_cursor_handoff = null;

    // Register host as peer automatically
    this.peers.set(this.host_actor, {
      actor_id: this.host_actor,
      actor_kind: this.host_actor_kind,
      computer_id: this.host_computer_id,
      display_name: sanitizeDisplayName(host_display_name),
      session_id: newSessionId(),
      acl_mode: 'control',
      is_host: true,
      active_surface_id: null,
      joined_at: now_ms,
    });
  }

  /** What a restart must not lose: who may come in, who may not, and the screens' names. No picture, drawing or cursor. */
  toKeep() {
    const { policy, ...room } = this;
    return { ...room, surface_layers: new Map(), latest_frames: new Map(), recent_handoffs: new Map(), last_cursor_handoff: null };
  }

  static fromKept(kept, policy = DEFAULT_POLICIES) {
    // A restart breaks all live connections. Keep grants and private mode, never live listeners.
    return Object.assign(Object.create(SurfaceRoom.prototype), kept, {
      policy,
      voiceAllowed: kept.voiceAllowed ?? new Set([kept.host_actor]),
      voiceMembers: new Set(),
      voiceRinging: new Set(),
      voiceTargets: new Map(Array.from(kept.voiceTargets?.keys() ?? [], id => [id, new Set()])),
      voiceRevision: (kept.voiceRevision ?? 0) + 1,
    });
  }

  /**
   * Immediately revoke the entire room, wipe active state, and rotate/destroy signing secret.
   */
  revoke({ revoked_by = this.host_actor, now_ms = Date.now() } = {}) {
    this.revoked = true;
    this.revoked_at = now_ms;
    this.revoked_by = revoked_by;
    this.surfaces.clear();
    this.surface_layers.clear();
    this.latest_frames.clear();
    this.recent_handoffs.clear();
    this.last_cursor_handoff = null;
    this.peers.clear();
    this.voiceAllowed.clear();
    this.voiceMembers.clear();
    this.voiceRinging.clear();
    this.voiceTargets.clear();
    this.control_approvals.clear();
    this.acl_overrides.clear();
    this.active_surface_id = null;
    // Rotate secret so no previously minted token can ever verify again
    this.secret = crypto.randomBytes(32).toString('hex');
    return {
      room_id: this.room_id,
      revoked: true,
      revoked_at: now_ms,
      revoked_by,
    };
  }

  mintToken({
    actor_id,
    actor_kind = 'person',
    computer_id = 'remote-mac',
    acl_mode = 'draw',
    is_host = false,
    display_name = null,
    allowed_surfaces = null,
    ttl_seconds = this.policy.token_defaults.ttl_seconds,
    now_ms = Date.now(),
  }) {
    if (this.revoked) {
      throw new SurfaceAccessError('room has been revoked', 'ROOM_REVOKED');
    }
    // A removed person stays removed: a new invite for them is refused, not a way back in.
    if (this.revoked_actors.has(actor_id)) {
      throw new SurfaceAccessError('this person was removed from the room', 'ACTOR_REVOKED');
    }
    const minted = mintCapabilityToken(this.secret, {
      room_id: this.room_id,
      actor_id,
      actor_kind,
      computer_id,
      acl_mode,
      is_host,
      display_name,
      allowed_surfaces,
      ttl_seconds,
      now_ms,
    });
    this.minted_jtis.set(actor_id, [...(this.minted_jtis.get(actor_id) ?? []), minted.claims.jti]);
    this.last_key_ends = Math.max(this.last_key_ends ?? 0, minted.claims.exp * 1000);
    return minted;
  }

  verifyToken(token, { surface_id = null, now_ms = Date.now() } = {}) {
    if (this.revoked) {
      throw new SurfaceAccessError('This share has ended', 'ROOM_REVOKED');
    }
    return verifyCapabilityToken(this.secret, token, {
      expected_room_id: this.room_id,
      surface_id,
      revoked_jtis: this.revoked_jtis,
      revoked_actors: this.revoked_actors,
      now_ms,
      clock_skew_seconds: this.policy.token_defaults.clock_skew_seconds,
    });
  }

  /**
   * Build a fragment-only join URL: `https://<relay>/r/<room_id>#t=<cap_token>[&k=<e2ee_key>][&m=host]`
   * Never places capability tokens or E2EE keys in query parameters (Gate H4).
   * Hard-refuses loopback (`127.0.0.1`, `localhost`, `::1`, `0.0.0.0`) and plaintext public `http://`
   * unless `allow_loopback: true` is explicitly passed for local-only diagnostics (Gate H1).
   */
  buildJoinUrl(
    token,
    {
      origin = this.transport.signaling_origin,
      mode = 'viewer',
      e2ee_key = null,
      allow_loopback = false,
    } = {},
  ) {
    const rawOrigin = String(origin || this.transport.signaling_origin || '').trim();
    const reach = classifyOriginReachScope(rawOrigin);
    if (!allow_loopback) {
      if (reach.reach_scope === 'loopback') {
        throw new SurfaceValidationError(
          'loopback origin cannot be used as a remote invite link; configure XDIVE_SHARE_PUBLIC_BASE_URL or an HTTPS relay route',
          'LOOPBACK_REFUSED_FOR_REMOTE',
        );
      }
      if (reach.reach_scope === 'insecure_public_http') {
        throw new SurfaceValidationError(
          'remote invite link must use https:// for end-to-end encryption',
          'PUBLIC_HTTP_TLS_REQUIRED',
        );
      }
      if (reach.reach_scope === 'invalid') {
        throw new SurfaceValidationError(
          'no valid remote relay origin is configured',
          'REMOTE_RELAY_NOT_CONFIGURED',
        );
      }
    }
    const base = (reach.normalized_origin || rawOrigin).replace(/\/+$/g, '');
    const frag = new URLSearchParams();
    frag.set('t', token);
    if (e2ee_key) frag.set('k', e2ee_key);
    if (mode && mode !== 'viewer') frag.set('m', mode);
    return `${base}/r/${encodeURIComponent(this.room_id)}#${frag.toString()}`;
  }

  /**
   * Safe wrapper that returns honest structured `remote_relay_not_configured` status
   * instead of throwing or returning a dead loopback invite URL (Gate H1).
   */
  buildSafeJoinResult(token, { origin = this.transport.signaling_origin, mode = 'viewer', e2ee_key = null } = {}) {
    const rawOrigin = String(origin || this.transport.signaling_origin || '').trim();
    const reach = classifyOriginReachScope(rawOrigin);
    if (reach.reach_scope !== 'global') {
      return {
        ok: false,
        status: 'remote_relay_not_configured',
        error_code: reach.reason,
        invite_url: null,
        reach_scope: reach.reach_scope === 'invalid' ? 'loopback' : reach.reach_scope,
        allowed_for_remote: false,
        allow_default_copy_link: false,
        plain_status: 'This Mac only — connect internet relay to share remotely',
        guidance:
          'Configure XDIVE_SHARE_PUBLIC_BASE_URL (or an HTTPS route in read-data/share-transports.json) to mint remote invite links.',
      };
    }
    return {
      ok: true,
      status: 'ok',
      invite_url: this.buildJoinUrl(token, { origin: reach.normalized_origin, mode, e2ee_key }),
      reach_scope: 'global',
      allowed_for_remote: true,
      allow_default_copy_link: true,
      plain_status: 'Live · Anyone with link can join',
      guidance: null,
    };
  }

  voiceFor(id) {
    const members = [...this.voiceMembers];
    // An absent target list means the whole group. An empty private list means nobody.
    const targets = this.voiceTargets.get(id);
    const recipients = this.voiceMembers.has(id)
      ? members.filter(other => other !== id && (!targets || targets.has(other))) : [];
    return { revision: this.voiceRevision, allowed: [...this.voiceAllowed], members, recipients,
      ...(this.voiceRinging.size && { ringing: [...this.voiceRinging] }) };
  }

  leaveVoice(id, remove = false) {
    const left = this.voiceMembers.delete(id);
    const removed = remove && this.voiceAllowed.delete(id);
    const declined = this.voiceRinging.delete(id);
    if (!left && !removed && !declined) return;
    if (id === this.host_actor) this.voiceRinging.clear();
    if (removed) this.voiceTargets.delete(id);
    for (const targets of this.voiceTargets.values()) targets.delete(id);
    this.voiceRevision++;
  }

  changeVoice(id, { action, actor_id, recipients, revision }, connected, online) {
    if (revision !== undefined && revision !== this.voiceRevision) {
      throw new SurfaceValidationError('The call changed. Choose again.');
    }
    if (action === 'ring') {
      if (id !== this.host_actor || !this.voiceMembers.has(id)) {
        throw new SurfaceAccessError('Only the host on the call can ring someone.');
      }
      const guests = [...online].filter(other => other !== id && this.peers.has(other));
      if (actor_id !== undefined && !guests.includes(actor_id)) {
        throw new SurfaceValidationError('Choose a guest in this room.');
      }
      const previous = this.voiceTargets.get(id);
      const group = actor_id === undefined;
      const changed = group ? !!previous : previous?.size !== 1 || !previous.has(actor_id);
      if (group) this.voiceTargets.delete(id);
      else this.voiceTargets.set(id, new Set([actor_id]));
      const ringing = new Set(guests.filter(guest =>
        (group || actor_id === guest) && !this.voiceMembers.has(guest)));
      for (const guest of ringing) {
        this.voiceAllowed.add(guest);
        // Answering a direct invitation cannot send the first reply to bystanders.
        // A later group invitation never widens the guest's own selection.
        if (!group) this.voiceTargets.set(guest, new Set([id]));
      }
      if (changed || this.voiceRinging.size !== ringing.size || [...ringing].some(peer => !this.voiceRinging.has(peer))) {
        this.voiceRinging = ringing;
        this.voiceRevision++;
      }
      return;
    }
    if (action === 'allow' || action === 'remove') {
      if (id !== this.host_actor) throw new SurfaceAccessError('Only the host can change voice permissions.');
      if (!this.peers.has(actor_id) || actor_id === this.host_actor) {
        throw new SurfaceValidationError('Choose a guest in this room.');
      }
      if (action === 'remove') return this.leaveVoice(actor_id, true);
      if (this.voiceAllowed.has(actor_id)) return;
      this.voiceAllowed.add(actor_id);
    } else if (action === 'leave') {
      return this.leaveVoice(id);
    } else if (action === 'join') {
      if (!this.voiceAllowed.has(id) || !connected || !this.peers.has(id)) {
        throw new SurfaceAccessError('Join the room and ask the host to allow voice.');
      }
      if (this.voiceMembers.has(id)) return;
      this.voiceRinging.delete(id);
      this.voiceMembers.add(id);
    } else if (action === 'target') {
      if (!this.voiceMembers.has(id)) throw new SurfaceAccessError('Join voice first.');
      if (recipients === null) {
        if (!this.voiceTargets.delete(id)) return;
      } else {
        if (!Array.isArray(recipients)) throw new SurfaceValidationError('Choose a list of listeners.');
        if (recipients.some(other => other === id || !this.voiceMembers.has(other))) {
          throw new SurfaceAccessError('Choose listeners who are on the call.');
        }
        const targets = new Set(recipients);
        const before = this.voiceTargets.get(id);
        if (before && before.size === targets.size && recipients.every(other => before.has(other))) return;
        this.voiceTargets.set(id, targets);
      }
    } else {
      throw new SurfaceValidationError('Unknown voice action.');
    }
    this.voiceRevision++;
  }

  joinPeer(token, { now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { now_ms });
    const effectiveAcl = this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode;
    const peer = {
      actor_id: claims.actor_id,
      actor_kind: claims.actor_kind,
      computer_id: claims.computer_id,
      display_name: claims.display_name ?? null,
      session_id: newSessionId(),
      acl_mode: effectiveAcl,
      is_host: claims.is_host || claims.actor_id === this.host_actor,
      allowed_surfaces: claims.allowed_surfaces,
      active_surface_id: this.active_surface_id,
      joined_at: now_ms,
    };
    this.peers.set(claims.actor_id, peer);
    return { claims, peer, snapshot: this.getSnapshotFor(claims) };
  }

  publishSurface(token, spec, { now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { now_ms });
    const isHost = claims.is_host || claims.actor_id === this.host_actor;
    if (!isHost && (this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode) === 'view') {
      throw new SurfaceAccessError('view-only peers cannot publish shared surfaces', 'ACL_PUBLISH_REFUSED');
    }
    const maxSurfaces = this.policy.token_defaults.max_surfaces_per_room;
    if (!this.surfaces.has(spec.surface_id) && this.surfaces.size >= maxSurfaces) {
      throw new SurfaceValidationError(`room reached maximum of ${maxSurfaces} surfaces`, 'SURFACE_LIMIT');
    }
    const surface = createSharedSurface(
      {
        ...spec,
        owner_actor: spec.owner_actor || claims.actor_id,
        owner_actor_kind: spec.owner_actor_kind || claims.actor_kind,
        computer_id: spec.computer_id || claims.computer_id,
      },
      { now_ms },
    );
    this.surfaces.set(surface.surface_id, surface);
    if (!this.surface_layers.has(surface.surface_id)) {
      this.surface_layers.set(surface.surface_id, new Map());
    }
    if (!this.active_surface_id) {
      this.active_surface_id = surface.surface_id;
    }
    return surface;
  }

  removeSurface(token, surface_id, { now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { now_ms });
    const surface = this.surfaces.get(surface_id);
    if (!surface) return false;
    const isHost = claims.is_host || claims.actor_id === this.host_actor;
    if (!isHost && surface.owner_actor !== claims.actor_id) {
      throw new SurfaceAccessError('only the room host or surface owner may remove a surface', 'ACL_REMOVE_REFUSED');
    }
    this.surfaces.delete(surface_id);
    this.surface_layers.delete(surface_id);
    this.latest_frames.delete(surface_id);
    if (this.active_surface_id === surface_id) {
      this.active_surface_id = this.surfaces.keys().next().value ?? null;
    }
    return true;
  }

  switchSurface(token, surface_id, { broadcast_room = false, now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { surface_id, now_ms });
    const surface = this.surfaces.get(surface_id);
    if (!surface) {
      throw new SurfaceValidationError(`unknown surface_id: ${surface_id}`, 'SURFACE_NOT_FOUND');
    }
    const peerAcl = this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode;
    evaluateSurfaceAcl({
      actor_id: claims.actor_id,
      peer_acl_mode: peerAcl,
      surface_acl_mode: surface.acl_mode,
      operation: 'switch',
      is_owner: claims.is_host || claims.actor_id === surface.owner_actor,
      policy: this.policy,
      now_ms,
    });
    const peer = this.peers.get(claims.actor_id);
    if (peer) peer.active_surface_id = surface_id;
    if (broadcast_room && (claims.is_host || claims.actor_id === this.host_actor)) {
      this.active_surface_id = surface_id;
    }
    return {
      actor_id: claims.actor_id,
      surface_id,
      surface,
      layers: this.getSurfaceLayers(surface_id),
    };
  }

  updatePeerAcl(hostToken, { actor_id, acl_mode, approve_control = false, revoke = false, approval_ttl_seconds = null }, { now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(hostToken, { now_ms });
    if (!claims.is_host && claims.actor_id !== this.host_actor) {
      throw new SurfaceAccessError('only the room host may modify peer ACLs', 'ACL_HOST_REQUIRED');
    }
    const target = requireNonEmptyString(actor_id, 'actor_id');
    if (revoke) {
      this.revoked_actors.add(target);
      for (const jti of this.minted_jtis.get(target) ?? []) this.revoked_jtis.add(jti);
      this.minted_jtis.delete(target);
      this.acl_overrides.delete(target);
      this.control_approvals.delete(target);
      this.leaveVoice(target, true);
      this.peers.delete(target);
      for (const layerMap of this.surface_layers.values()) {
        layerMap.delete(target);
      }
      // Their screens leave the room with them; the others are told one by one (see signal_server).
      const surfacesRemoved = [];
      for (const surface of [...this.surfaces.values()]) {
        if (surface.owner_actor !== target) continue;
        this.surfaces.delete(surface.surface_id);
        this.surface_layers.delete(surface.surface_id);
        this.latest_frames.delete(surface.surface_id);
        surfacesRemoved.push(surface.surface_id);
      }
      if (surfacesRemoved.includes(this.active_surface_id)) {
        this.active_surface_id = this.surfaces.keys().next().value ?? null;
      }
      return { actor_id: target, revoked: true, surfaces_removed: surfacesRemoved };
    }
    if (acl_mode) {
      if (!VALID_ACL_MODES.has(acl_mode)) {
        throw new SurfaceValidationError(`invalid acl_mode: ${acl_mode}`, 'INVALID_ACL_MODE');
      }
      this.acl_overrides.set(target, acl_mode);
      const peer = this.peers.get(target);
      if (peer) peer.acl_mode = acl_mode;
      if (acl_mode !== 'control') {
        this.control_approvals.delete(target);
      }
    }
    if (approve_control === true) {
      const ttl = approval_ttl_seconds ?? this.policy.acl_modes.control.approval_ttl_seconds ?? 900;
      this.control_approvals.set(target, {
        room_id: this.room_id,
        actor_id: target,
        approved_by: claims.actor_id,
        approved_at: now_ms,
        expires_at: now_ms + ttl * 1000,
        revoked: false,
      });
    } else if (approve_control === false && this.control_approvals.has(target)) {
      this.control_approvals.delete(target);
    }
    return {
      actor_id: target,
      acl_mode: this.acl_overrides.get(target) ?? this.peers.get(target)?.acl_mode ?? null,
      control_approval: this.control_approvals.get(target) ?? null,
      revoked: false,
    };
  }

  /**
   * Apply a normalized `(u, v)` cursor, drawing, erase, or control event to a specific `surface_id`.
   */
  applyOverlayEvent(token, event, { now_ms = Date.now() } = {}) {
    if (!event || typeof event !== 'object') {
      throw new SurfaceValidationError('overlay event must be an object');
    }
    const surface_id = requireNonEmptyString(event.surface_id || this.active_surface_id, 'surface_id');
    const claims = this.verifyToken(token, { surface_id, now_ms });
    const surface = this.surfaces.get(surface_id);
    if (!surface) {
      throw new SurfaceValidationError(`unknown surface_id: ${surface_id}`, 'SURFACE_NOT_FOUND');
    }

    const kind = requireNonEmptyString(event.kind, 'kind').toLowerCase();
    const op =
      kind === 'cursor' || kind === 'pointer'
        ? 'cursor'
        : kind === 'control_click' || kind === 'control_key' || kind === 'control_scroll'
          ? 'control'
          : kind === 'erase' || kind === 'clear'
            ? 'erase'
            : 'draw';

    const peerAcl = this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode;
    const isOwner = claims.is_host || claims.actor_id === surface.owner_actor;
    const acl = evaluateSurfaceAcl({
      actor_id: claims.actor_id,
      peer_acl_mode: peerAcl,
      surface_acl_mode: surface.acl_mode,
      operation: op,
      is_owner: isOwner,
      control_approval: this.control_approvals.get(claims.actor_id) ?? null,
      policy: this.policy,
      now_ms,
    });

    const layerMap = this.surface_layers.get(surface_id) ?? new Map();
    this.surface_layers.set(surface_id, layerMap);
    let actorLayer = layerMap.get(claims.actor_id);
    if (!actorLayer) {
      actorLayer = { visible: true, cursor: null, items: new Map() };
      layerMap.set(claims.actor_id, actorLayer);
    }

    const layer_id = `surface:${surface_id}:actor:${claims.actor_id}`;
    const item_id = String(event.item_id || `${claims.actor_id}-${crypto.randomBytes(4).toString('hex')}`);

    if (op === 'control') {
      const mapped =
        typeof event.u === 'number' && typeof event.v === 'number'
          ? mapOverlayPrimitiveToHost({ kind: 'cursor', u: event.u, v: event.v }, surface.bounds)
          : null;
      return {
        room_id: this.room_id,
        surface_id,
        layer_id,
        actor_id: claims.actor_id,
        actor_kind: claims.actor_kind,
        made_by: claims.actor_id,
        acl_mode: acl.effective_mode,
        operation: 'control',
        kind,
        item_id,
        mapped,
        payload: event,
        ts: now_ms,
      };
    }

    // Encrypted opaque overlay envelope passthrough (zero-knowledge relay support)
    if (event.e2ee_envelope && typeof event.e2ee_envelope === 'object') {
      const enriched = {
        room_id: this.room_id,
        surface_id,
        layer_id,
        item_id,
        actor_id: claims.actor_id,
        actor_kind: claims.actor_kind,
        made_by: claims.actor_id,
        acl_mode: acl.effective_mode,
        operation: op,
        kind,
        display_name: claims.display_name ?? null,
        encrypted: true,
        e2ee_envelope: event.e2ee_envelope,
        ts: now_ms,
      };
      if (op === 'cursor') actorLayer.cursor = enriched;
      else if (kind === 'clear') actorLayer.items.clear();
      else if (kind === 'erase') actorLayer.items.delete(item_id);
      else actorLayer.items.set(item_id, enriched);
      return enriched;
    }

    const mapped = mapOverlayPrimitiveToHost(event, surface.bounds);
    const enriched = {
      room_id: this.room_id,
      surface_id,
      layer_id,
      item_id,
      actor_id: claims.actor_id,
      actor_kind: claims.actor_kind,
      made_by: claims.actor_id,
      acl_mode: acl.effective_mode,
      operation: op,
      kind,
      display_name: claims.display_name ?? null,
      color: String(event.color || '#00E5FF'),
      width: Number(event.width || 4),
      label: event.label ? String(event.label).slice(0, 120) : undefined,
      text: event.text ? String(event.text).slice(0, 120) : undefined,
      ...(event.u !== undefined ? { u: event.u } : {}),
      ...(event.v !== undefined ? { v: event.v } : {}),
      ...(event.radius_norm !== undefined ? { radius_norm: event.radius_norm } : {}),
      ...(event.u1 !== undefined ? { u1: event.u1, v1: event.v1, u2: event.u2, v2: event.v2 } : {}),
      ...(event.w_norm !== undefined ? { w_norm: event.w_norm, h_norm: event.h_norm } : {}),
      ...(Array.isArray(event.points) ? { points: event.points } : {}),
      mapped,
      ts: now_ms,
    };

    if (op === 'cursor') {
      actorLayer.cursor = enriched;
    } else if (kind === 'clear') {
      actorLayer.items.clear();
    } else if (kind === 'erase') {
      actorLayer.items.delete(item_id);
    } else {
      const maxItems = this.policy.token_defaults.max_overlay_items_per_actor_per_surface;
      if (!actorLayer.items.has(item_id) && actorLayer.items.size >= maxItems) {
        const oldestKey = actorLayer.items.keys().next().value;
        actorLayer.items.delete(oldestKey);
      }
      actorLayer.items.set(item_id, enriched);
    }

    return enriched;
  }

  setLayerVisibility(token, { surface_id, target_actor_id, visible }, { now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { surface_id, now_ms });
    const layerMap = this.surface_layers.get(surface_id);
    if (!layerMap) {
      throw new SurfaceValidationError(`unknown surface_id: ${surface_id}`, 'SURFACE_NOT_FOUND');
    }
    const actorLayer = layerMap.get(target_actor_id);
    if (!actorLayer) {
      return { surface_id, actor_id: target_actor_id, visible: Boolean(visible), exists: false };
    }
    actorLayer.visible = Boolean(visible);
    return { surface_id, actor_id: target_actor_id, visible: actorLayer.visible, updated_by: claims.actor_id };
  }

  getSurfaceLayers(surface_id) {
    const layerMap = this.surface_layers.get(surface_id);
    if (!layerMap) return [];
    const out = [];
    for (const [actor_id, layer] of layerMap.entries()) {
      out.push({
        surface_id,
        actor_id,
        layer_id: `surface:${surface_id}:actor:${actor_id}`,
        visible: layer.visible,
        cursor: layer.cursor,
        items: [...layer.items.values()],
      });
    }
    return out;
  }

  /**
   * Store latest fallback frame (raw media bytes OR opaque AES-256-GCM E2EE envelope).
   * Server never receives or requires `#k`.
   */
  putFrame(token, surface_id, bytes, { content_type = 'image/jpeg', encrypted = false, envelope = null, now_ms = Date.now() } = {}) {
    const claims = this.verifyToken(token, { surface_id, now_ms });
    const surface = this.surfaces.get(surface_id);
    if (!surface) {
      throw new SurfaceValidationError(`unknown surface_id: ${surface_id}`, 'SURFACE_NOT_FOUND');
    }
    const isOwner = claims.is_host || claims.actor_id === surface.owner_actor;
    if (!isOwner) {
      throw new SurfaceAccessError('only the surface owner or host may push frames', 'ACL_FRAME_REFUSED');
    }
    const prev = this.latest_frames.get(surface_id);
    const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes || '');
    const frame = {
      surface_id,
      content_type,
      bytes: buf,
      encrypted: Boolean(encrypted || envelope),
      envelope: envelope || null,
      seq: (prev?.seq ?? 0) + 1,
      updated_at: now_ms,
    };
    this.latest_frames.set(surface_id, frame);
    return {
      surface_id,
      seq: frame.seq,
      byte_length: frame.bytes.length,
      encrypted: frame.encrypted,
      content_type: frame.content_type,
      updated_at: now_ms,
    };
  }

  /**
   * Apply a fail-closed ACL-checked interactive input event (`click`, `double_click`, `right_click`,
   * `mouse_down`, `mouse_up`, `mouse_move`, `drag`, `scroll`, `key_down`, `key_up`, `key_tap`, `text`,
   * or legacy `control_click` / `control_key` / `control_scroll`) to a shared surface without stealing
   * host foreground focus. Identical path for human and AI/MCP actors (Gate H8).
   */
  applyInputEvent(token, event, { now_ms = Date.now() } = {}) {
    if (!event || typeof event !== 'object') {
      throw new SurfaceValidationError('input event must be an object');
    }
    const surface_id = requireNonEmptyString(event.surface_id || this.active_surface_id, 'surface_id');
    const claims = this.verifyToken(token, { surface_id, now_ms });
    const surface = this.surfaces.get(surface_id);
    if (!surface) {
      throw new SurfaceValidationError(`unknown surface_id: ${surface_id}`, 'SURFACE_NOT_FOUND');
    }

    const kind = requireNonEmptyString(event.kind, 'kind').toLowerCase();
    const validInputKinds = new Set([
      'click',
      'double_click',
      'right_click',
      'mouse_down',
      'mouse_up',
      'mouse_move',
      'drag',
      'scroll',
      'key_down',
      'key_up',
      'key_tap',
      'text',
      'control_click',
      'control_key',
      'control_scroll',
    ]);
    if (!validInputKinds.has(kind)) {
      throw new SurfaceValidationError(`unsupported input event kind: ${kind}`, 'INVALID_INPUT_KIND');
    }

    const peerAcl = this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode;
    const isOwner = claims.is_host || claims.actor_id === surface.owner_actor;
    const acl = evaluateSurfaceAcl({
      actor_id: claims.actor_id,
      peer_acl_mode: peerAcl,
      surface_acl_mode: surface.acl_mode,
      operation: 'control',
      is_owner: isOwner,
      control_approval: this.control_approvals.get(claims.actor_id) ?? null,
      policy: this.policy,
      now_ms,
    });

    const toMappedPoint = (u, v) => {
      const pt = mapOverlayPrimitiveToHost({ kind: 'cursor', u, v }, surface.bounds);
      return {
        ...pt,
        screen_x: pt.screenX,
        screen_y: pt.screenY,
        local_x: pt.localX,
        local_y: pt.localY,
        pixel_x: pt.pixelX,
        pixel_y: pt.pixelY,
        stream_x: pt.streamX,
        stream_y: pt.streamY,
      };
    };

    let mapped = null;
    if (kind === 'drag') {
      const p1 = toMappedPoint(event.u1, event.v1);
      const p2 = toMappedPoint(event.u2, event.v2);
      mapped = {
        start: p1,
        end: p2,
        screen_x1: p1.screen_x,
        screen_y1: p1.screen_y,
        screen_x2: p2.screen_x,
        screen_y2: p2.screen_y,
      };
    } else if (typeof event.u === 'number' && typeof event.v === 'number') {
      mapped = toMappedPoint(event.u, event.v);
    }

    return {
      room_id: this.room_id,
      surface_id,
      target_actor_id: surface.owner_actor,
      actor_id: claims.actor_id,
      actor_kind: claims.actor_kind,
      made_by: claims.actor_id,
      acl_mode: acl.effective_mode,
      operation: 'control',
      kind,
      steals_focus: false,
      activates_target_app: false,
      button: event.button || (kind === 'right_click' ? 'right' : 'left'),
      modifiers: Array.isArray(event.modifiers) ? event.modifiers.map(String) : [],
      ...(event.dx !== undefined ? { dx: Number(event.dx) } : {}),
      ...(event.dy !== undefined ? { dy: Number(event.dy) } : {}),
      ...(event.key !== undefined ? { key: String(event.key) } : {}),
      ...(event.text !== undefined ? { text: String(event.text) } : {}),
      ...(event.u !== undefined ? { u: event.u } : {}),
      ...(event.v !== undefined ? { v: event.v } : {}),
      ...(event.e2ee_envelope ? { encrypted: true, e2ee_envelope: event.e2ee_envelope } : {}),
      mapped,
      ts: now_ms,
    };
  }

  /**
   * Record and validate a cross-device `cursor_handoff` event (Mac <-> Phone <-> Browser).
   * Idempotent by `handoff_id` so dual-path SSE + DataChannel delivery never duplicates.
   */
  applyCursorHandoff(token, payload = {}, { now_ms = Date.now() } = {}) {
    if (!payload || typeof payload !== 'object') {
      throw new SurfaceValidationError('cursor_handoff payload must be an object');
    }
    const claims = this.verifyToken(token, { now_ms });
    const surfaceId = payload.surface_id || this.active_surface_id || null;
    const surface = surfaceId ? this.surfaces.get(surfaceId) : null;
    const peerAcl = this.acl_overrides.get(claims.actor_id) ?? claims.acl_mode;
    const isOwner = claims.is_host || (surface ? claims.actor_id === surface.owner_actor : false);

    evaluateSurfaceAcl({
      actor_id: claims.actor_id,
      peer_acl_mode: peerAcl,
      surface_acl_mode: surface ? surface.acl_mode : 'draw',
      operation: 'cursor',
      is_owner: isOwner,
      control_approval: this.control_approvals.get(claims.actor_id) ?? null,
      policy: this.policy,
      now_ms,
    });

    const handoffId = String(payload.handoff_id || `hoff-${crypto.randomBytes(6).toString('hex')}`).trim().slice(0, 128);
    if (this.recent_handoffs.has(handoffId)) {
      return { duplicate: true, event: this.recent_handoffs.get(handoffId) };
    }

    const validEdges = new Set(['left', 'right', 'top', 'bottom']);
    const rawFromEdge = String(payload.from_edge || 'left').toLowerCase();
    const rawToEdge = String(payload.to_edge || rawFromEdge).toLowerCase();
    const from_edge = validEdges.has(rawFromEdge) ? rawFromEdge : 'left';
    const to_edge = validEdges.has(rawToEdge) ? rawToEdge : 'left';

    const rawY = Number(payload.normalized_y);
    const normalized_y = Number.isFinite(rawY) ? Math.max(0.05, Math.min(0.95, rawY)) : 0.45;
    const rawVel = Number(payload.velocity_pt_s);
    const velocity_pt_s = Number.isFinite(rawVel) ? Math.max(0, Math.min(8000, rawVel)) : 1180;
    const rawSent = Number(payload.sent_mono_ms);
    const sent_mono_ms = Number.isFinite(rawSent) ? rawSent : now_ms;

    const event = {
      type: 'cursor_handoff',
      handoff_id: handoffId,
      room_id: this.room_id,
      surface_id: surfaceId,
      from_device_id: String(payload.from_device_id || claims.computer_id || claims.actor_id).slice(0, 128),
      to_device_id: String(payload.to_device_id || 'any').slice(0, 128),
      from_edge,
      to_edge,
      normalized_y,
      velocity_pt_s,
      sent_mono_ms,
      cursor_skin_id: String(payload.cursor_skin_id || 'default').slice(0, 64),
      peer_id: String(payload.peer_id || claims.actor_id).slice(0, 128),
      actor_id: claims.actor_id,
      actor_kind: claims.actor_kind,
      ts: now_ms,
    };

    if (this.recent_handoffs.size >= 64) {
      const oldestKey = this.recent_handoffs.keys().next().value;
      this.recent_handoffs.delete(oldestKey);
    }
    this.recent_handoffs.set(handoffId, event);
    this.last_cursor_handoff = event;
    return { duplicate: false, event };
  }

  getSnapshotFor(claims) {
    const allowed = claims.allowed_surfaces ? new Set(claims.allowed_surfaces) : null;
    const surfaces = [...this.surfaces.values()]
      .filter((s) => !allowed || allowed.has(s.surface_id))
      .map((s) => {
        const frame = this.latest_frames.get(s.surface_id);
        return {
          ...s,
          frame_seq: frame?.seq ?? 0,
          frame_encrypted: Boolean(frame?.encrypted),
          last_frame_at: frame?.updated_at ?? null,
        };
      });
    return {
      room_id: this.room_id,
      host_actor: this.host_actor,
      reach_scope: this.reach_scope,
      allow_default_copy_link: this.allow_default_copy_link,
      active_surface_id: this.active_surface_id,
      surfaces,
      voice: this.voiceFor(claims.actor_id),
      peers: [...this.peers.values()].filter((peer) => !peer.left),
      last_cursor_handoff: this.last_cursor_handoff,
      transport: this.transport,
      layers: Object.fromEntries(surfaces.map((s) => [s.surface_id, this.getSurfaceLayers(s.surface_id)])),
    };
  }
}
