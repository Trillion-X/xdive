/**
 * @trillion/xdive-embed — Drop-In B2B Embeddable `xdive` Layer SDK (V80-19 #12)
 *
 * Zero external runtime dependencies. Embeds a non-blocking transparent multiplayer & AI
 * overlay onto any web/desktop/mobile-webview product in ~5 lines of code:
 *
 *   import { mountXdiveLayer } from '@trillion/xdive-embed';
 *   const layer = mountXdiveLayer({ container: document.body, transport: 'tailscale_p2p', actors: [...] });
 *
 * Capabilities:
 * - Non-blocking `pointer-events: none` transparent overlay canvas + floating cards
 * - 60fps C1-continuous cubic Bézier actor cursor interpolation & trails
 * - Live floating cards & spatial annotations (`pinCard`)
 * - Full N x N per-actor visibility matrix filtering (`setActorVisibility`)
 * - Inline `Allow / Stop` fail-closed approval gate (`requestApproval`)
 * - Voice & gesture event bus (`emitVoiceState`, `emitGesture`, `on`)
 * - Works seamlessly with `local_only`, `tailscale_p2p`, `cloud_sync`, and `hybrid_failover`
 */

import {
  DEFAULT_SYNC_POLICIES,
  HybridSyncTransport,
  InMemoryCloudStoreAdapter,
  HttpRelayStoreAdapter,
  PostgresRelayStoreAdapter,
  assertNoHeavyComputeLeak,
  classifyPeerAddress,
  createSyncTransport,
  issueRoomCapabilityToken,
  sha256Hex,
  verifyRoomCapabilityToken,
} from '../../do-work/sync_transports.mjs';

export {
  DEFAULT_SYNC_POLICIES,
  HybridSyncTransport,
  InMemoryCloudStoreAdapter,
  HttpRelayStoreAdapter,
  PostgresRelayStoreAdapter,
  assertNoHeavyComputeLeak,
  classifyPeerAddress,
  createSyncTransport,
  issueRoomCapabilityToken,
  verifyRoomCapabilityToken,
};

export const FRAME_INTERVAL_MS = 1000 / 60; // 16.6667ms (60fps)
export const DEFAULT_INTERPOLATION_MS = 64; // ~4 frames at 60fps
export const MAX_TRAIL_POINTS = 18;

const DEFAULT_ACTOR_COLORS = Object.freeze([
  '#38bdf8',
  '#22c55e',
  '#f59e0b',
  '#a855f7',
  '#f43f5e',
  '#14b8a6',
]);

// ---------------------------------------------------------------------------
// Cubic Bézier 60fps Cursor Interpolation Engine
// ---------------------------------------------------------------------------

export function evaluateCubicBezier(p0, p1, p2, p3, rawT) {
  const t = Math.max(0, Math.min(1, Number(rawT)));
  const u = 1 - t;
  const uu = u * u;
  const uuu = uu * u;
  const tt = t * t;
  const ttt = tt * t;

  return {
    x: uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x,
    y: uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y,
  };
}

export function evaluateCubicBezierTangent(p0, p1, p2, p3, rawT) {
  const t = Math.max(0, Math.min(1, Number(rawT)));
  const u = 1 - t;
  return {
    vx: 3 * u * u * (p1.x - p0.x) + 6 * u * t * (p2.x - p1.x) + 3 * t * t * (p3.x - p2.x),
    vy: 3 * u * u * (p1.y - p0.y) + 6 * u * t * (p2.y - p1.y) + 3 * t * t * (p3.y - p2.y),
  };
}

export function buildCursorBezierCurve(from, to, prevVelocity = { vx: 0, vy: 0 }, durationMs = DEFAULT_INTERPOLATION_MS) {
  const dx = to.x - from.x;
  const dy = to.y - from.y;
  const dtSec = Math.max(0.016, durationMs / 1000);

  // Control point 1 inherits incoming velocity for smooth C1 continuity
  const p1 = {
    x: from.x + (prevVelocity.vx * dtSec) / 3 + dx * 0.15,
    y: from.y + (prevVelocity.vy * dtSec) / 3 + dy * 0.15,
  };
  // Control point 2 eases gently into target to eliminate overshoot
  const p2 = {
    x: to.x - dx * 0.28,
    y: to.y - dy * 0.28,
  };
  return {
    p0: { x: from.x, y: from.y },
    p1,
    p2,
    p3: { x: to.x, y: to.y },
  };
}

export class CursorInterpolator {
  constructor({ interpolationMs = DEFAULT_INTERPOLATION_MS, maxTrailPoints = MAX_TRAIL_POINTS } = {}) {
    this.interpolationMs = Math.max(FRAME_INTERVAL_MS, Number(interpolationMs));
    this.maxTrailPoints = Math.max(2, Number(maxTrailPoints));
    this._states = new Map();
  }

  upsertTarget(actorId, { x, y, pinched = false, label, color, actorKind = 'person', nowMs = Date.now() }) {
    const nx = Number(x);
    const ny = Number(y);
    if (!Number.isFinite(nx) || !Number.isFinite(ny)) {
      throw new TypeError(`Invalid cursor coordinates for actor "${actorId}": (${x}, ${y})`);
    }

    const existing = this._states.get(actorId);
    if (!existing) {
      const point = { x: nx, y: ny };
      const state = {
        actorId,
        actorKind,
        label: label || actorId,
        color: color || DEFAULT_ACTOR_COLORS[0],
        pinched: Boolean(pinched),
        current: { ...point },
        velocity: { vx: 0, vy: 0 },
        curve: { p0: point, p1: point, p2: point, p3: point },
        startMs: nowMs,
        durationMs: this.interpolationMs,
        updatedAt: nowMs,
        trail: [{ x: nx, y: ny, t: nowMs }],
      };
      this._states.set(actorId, state);
      return state;
    }

    // Snapshot current interpolated position and velocity before retargeting
    const sampled = this._sampleState(existing, nowMs);
    const curve = buildCursorBezierCurve(sampled.point, { x: nx, y: ny }, sampled.velocity, this.interpolationMs);
    existing.current = sampled.point;
    existing.velocity = sampled.velocity;
    existing.curve = curve;
    existing.startMs = nowMs;
    existing.durationMs = this.interpolationMs;
    existing.updatedAt = nowMs;
    existing.pinched = Boolean(pinched);
    if (label !== undefined) existing.label = label;
    if (color !== undefined) existing.color = color;
    if (actorKind !== undefined) existing.actorKind = actorKind;
    return existing;
  }

  _sampleState(state, nowMs) {
    const elapsed = Math.max(0, nowMs - state.startMs);
    const t = state.durationMs > 0 ? Math.min(1, elapsed / state.durationMs) : 1;
    const { p0, p1, p2, p3 } = state.curve;
    const point = evaluateCubicBezier(p0, p1, p2, p3, t);
    const tangent = evaluateCubicBezierTangent(p0, p1, p2, p3, t);
    const invDt = 1000 / Math.max(16, state.durationMs);
    const velocity = t >= 1 ? { vx: 0, vy: 0 } : { vx: tangent.vx * invDt, vy: tangent.vy * invDt };
    return { point, velocity, t };
  }

  step(nowMs = Date.now()) {
    const snapshot = [];
    for (const state of this._states.values()) {
      const { point, velocity, t } = this._sampleState(state, nowMs);
      state.current = point;
      state.velocity = velocity;
      const last = state.trail[state.trail.length - 1];
      if (!last || Math.hypot(point.x - last.x, point.y - last.y) > 0.5) {
        state.trail.push({ x: point.x, y: point.y, t: nowMs });
        if (state.trail.length > this.maxTrailPoints) {
          state.trail.shift();
        }
      }
      snapshot.push({
        actorId: state.actorId,
        actorKind: state.actorKind,
        label: state.label,
        color: state.color,
        pinched: state.pinched,
        x: point.x,
        y: point.y,
        progress: t,
        curve: state.curve,
        trail: state.trail.slice(),
      });
    }
    return snapshot;
  }

  getCursor(actorId) {
    const state = this._states.get(actorId);
    if (!state) return null;
    return {
      actorId: state.actorId,
      actorKind: state.actorKind,
      label: state.label,
      color: state.color,
      pinched: state.pinched,
      x: state.current.x,
      y: state.current.y,
      curve: state.curve,
      trail: state.trail.slice(),
    };
  }

  remove(actorId) {
    return this._states.delete(actorId);
  }

  clear() {
    this._states.clear();
  }
}

// ---------------------------------------------------------------------------
// Internal Helpers
// ---------------------------------------------------------------------------

function makeEphemeralSecret() {
  if (globalThis.crypto && typeof globalThis.crypto.getRandomValues === 'function') {
    const bytes = new Uint8Array(32);
    globalThis.crypto.getRandomValues(bytes);
    return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
  }
  return sha256Hex(`xdive-ephemeral:${Date.now()}:${Math.random()}`);
}

function makeUid(prefix) {
  if (globalThis.crypto && typeof globalThis.crypto.randomUUID === 'function') {
    return `${prefix}:${globalThis.crypto.randomUUID()}`;
  }
  return `${prefix}:${sha256Hex(`${prefix}:${Date.now()}:${Math.random()}`).slice(0, 16)}`;
}

class SdkEventBus {
  constructor() {
    this._handlers = new Map();
  }

  on(event, handler) {
    if (typeof handler !== 'function') return () => {};
    if (!this._handlers.has(event)) {
      this._handlers.set(event, new Set());
    }
    this._handlers.get(event).add(handler);
    return () => this.off(event, handler);
  }

  off(event, handler) {
    const set = this._handlers.get(event);
    if (set) set.delete(handler);
  }

  emit(event, payload) {
    const set = this._handlers.get(event);
    if (!set) return;
    for (const fn of Array.from(set)) {
      fn(payload);
    }
  }

  clear() {
    this._handlers.clear();
  }
}

function resolveDocument(container, explicitDocument) {
  if (explicitDocument) return explicitDocument;
  if (container && container.ownerDocument) return container.ownerDocument;
  if (typeof globalThis.document !== 'undefined') return globalThis.document;
  return null;
}

// ---------------------------------------------------------------------------
// Drop-In Embed Mount (`mountXdiveLayer`)
// ---------------------------------------------------------------------------

export function mountXdiveLayer({
  container = typeof globalThis.document !== 'undefined' ? globalThis.document.body : null,
  document: explicitDocument = null,
  transport = 'tailscale_p2p',
  transportOptions = {},
  roomId = 'room:xdive-default',
  spaceId,
  secret = null,
  localAddress = '127.0.0.1',
  localActor = { actorId: 'actor:local', actorKind: 'person', label: 'You', color: '#38bdf8' },
  actors = [],
  zIndex = 2147483000,
  interpolationMs = DEFAULT_INTERPOLATION_MS,
  autoStartLoop = true,
  requestAnimationFrameImpl = typeof globalThis.requestAnimationFrame === 'function'
    ? globalThis.requestAnimationFrame.bind(globalThis)
    : null,
  cancelAnimationFrameImpl = typeof globalThis.cancelAnimationFrame === 'function'
    ? globalThis.cancelAnimationFrame.bind(globalThis)
    : null,
  nowFn = () => Date.now(),
  onApprovalRequest = null,
  policy = DEFAULT_SYNC_POLICIES,
} = {}) {
  let mounted = true;
  const bus = new SdkEventBus();
  const interpolator = new CursorInterpolator({ interpolationMs });

  // Actor registry (people, AI agents, scripts — all stored uniformly)
  const actorMap = new Map();
  const dissolvedActors = new Set();
  const layers = new Map();
  const cards = new Map();
  const voiceStates = new Map();
  const pendingApprovals = new Map();

  // N x N directed visibility matrix: Map<viewerActorId, Map<targetActorId, boolean>>
  const visibilityMatrix = new Map();

  function registerActor(actor) {
    if (!actor || !actor.actorId) return null;
    const idx = actorMap.size;
    const normalized = {
      actorId: actor.actorId,
      actorKind: actor.actorKind || 'person',
      label: actor.label || actor.actorId,
      color: actor.color || DEFAULT_ACTOR_COLORS[idx % DEFAULT_ACTOR_COLORS.length],
      role: actor.role || 'member',
      metadata: actor.metadata ? { ...actor.metadata } : {},
    };
    actorMap.set(normalized.actorId, normalized);
    dissolvedActors.delete(normalized.actorId);
    if (!visibilityMatrix.has(normalized.actorId)) {
      visibilityMatrix.set(normalized.actorId, new Map());
    }
    return normalized;
  }

  const resolvedLocalActor = registerActor(localActor) || registerActor({
    actorId: 'actor:local',
    actorKind: 'person',
    label: 'You',
    color: '#38bdf8',
  });
  for (const actor of actors) {
    registerActor(actor);
  }

  // Initialize transport (accepts mode string or pre-built HybridSyncTransport instance)
  let syncTransport;
  let resolvedSecret = secret || transportOptions.secret || null;
  if (transport && typeof transport === 'object' && typeof transport.sendDelta === 'function') {
    syncTransport = transport;
  } else {
    const mode = typeof transport === 'string' ? transport : 'tailscale_p2p';
    if (mode !== 'local_only' && !resolvedSecret) {
      resolvedSecret = makeEphemeralSecret();
    }
    syncTransport = createSyncTransport({
      mode,
      roomId,
      spaceId: spaceId || roomId,
      actorId: resolvedLocalActor.actorId,
      actorKind: resolvedLocalActor.actorKind,
      role: resolvedLocalActor.role,
      secret: mode === 'local_only' ? null : resolvedSecret,
      localAddress,
      policy,
      nowFn,
      ...transportOptions,
    });
  }

  // Visibility helpers (N x N matrix)
  function isActorVisible(viewerActorId, targetActorId) {
    if (dissolvedActors.has(targetActorId)) return false;
    const viewerRow = visibilityMatrix.get(viewerActorId);
    if (viewerRow && viewerRow.has(targetActorId)) {
      return viewerRow.get(targetActorId) === true;
    }
    return true;
  }

  function setActorVisibility(arg1, arg2, arg3) {
    let viewerActorId;
    let targetActorId;
    let visible;
    if (arg3 === undefined) {
      // Shorthand: setActorVisibility(targetActorId, visible) for localActor
      viewerActorId = resolvedLocalActor.actorId;
      targetActorId = arg1;
      visible = Boolean(arg2);
    } else {
      viewerActorId = arg1;
      targetActorId = arg2;
      visible = Boolean(arg3);
    }
    if (!visibilityMatrix.has(viewerActorId)) {
      visibilityMatrix.set(viewerActorId, new Map());
    }
    visibilityMatrix.get(viewerActorId).set(targetActorId, visible);
    const change = { viewerActorId, targetActorId, visible };
    bus.emit('visibility:change', change);
    syncDomCards();
    return change;
  }

  function getVisibilityMatrix() {
    const ids = Array.from(new Set([...actorMap.keys(), ...visibilityMatrix.keys()]));
    const out = {};
    for (const viewerId of ids) {
      out[viewerId] = {};
      for (const targetId of ids) {
        out[viewerId][targetId] = isActorVisible(viewerId, targetId);
      }
    }
    return out;
  }

  // -------------------------------------------------------------------------
  // Non-blocking DOM & Canvas Overlay Setup
  // -------------------------------------------------------------------------

  const doc = resolveDocument(container, explicitDocument);
  let overlayRoot = null;
  let canvasEl = null;
  let ctx = null;
  let cardsLayerEl = null;
  let approvalsLayerEl = null;
  let rafHandle = null;
  let frameCount = 0;

  if (container && doc && typeof doc.createElement === 'function') {
    const isBodyLike = container.tagName === 'BODY' || container.tagName === 'HTML';
    overlayRoot = doc.createElement('div');
    overlayRoot.setAttribute?.('data-xdive-overlay', 'true');
    overlayRoot.setAttribute?.('aria-hidden', 'false');
    Object.assign(overlayRoot.style, {
      position: isBodyLike ? 'fixed' : 'absolute',
      top: '0',
      left: '0',
      right: '0',
      bottom: '0',
      width: '100%',
      height: '100%',
      pointerEvents: 'none',
      overflow: 'hidden',
      background: 'transparent',
      zIndex: String(zIndex),
    });

    canvasEl = doc.createElement('canvas');
    canvasEl.setAttribute?.('data-xdive-canvas', 'true');
    Object.assign(canvasEl.style, {
      position: 'absolute',
      top: '0',
      left: '0',
      width: '100%',
      height: '100%',
      pointerEvents: 'none',
      display: 'block',
    });
    canvasEl.width = Number(container.clientWidth || 1280);
    canvasEl.height = Number(container.clientHeight || 720);
    if (typeof canvasEl.getContext === 'function') {
      ctx = canvasEl.getContext('2d');
    }

    cardsLayerEl = doc.createElement('div');
    cardsLayerEl.setAttribute?.('data-xdive-cards', 'true');
    Object.assign(cardsLayerEl.style, {
      position: 'absolute',
      top: '0',
      left: '0',
      width: '100%',
      height: '100%',
      pointerEvents: 'none',
    });

    approvalsLayerEl = doc.createElement('div');
    approvalsLayerEl.setAttribute?.('data-xdive-approvals', 'true');
    Object.assign(approvalsLayerEl.style, {
      position: 'absolute',
      bottom: '16px',
      right: '16px',
      display: 'flex',
      flexDirection: 'column',
      gap: '8px',
      pointerEvents: 'none',
    });

    overlayRoot.appendChild(canvasEl);
    overlayRoot.appendChild(cardsLayerEl);
    overlayRoot.appendChild(approvalsLayerEl);
    container.appendChild(overlayRoot);
  }

  function getVisibleCards(viewerActorId = resolvedLocalActor.actorId, nowMs = nowFn()) {
    const out = [];
    for (const card of cards.values()) {
      if (card.expiresAt !== null && card.expiresAt !== undefined && card.expiresAt <= nowMs) {
        continue;
      }
      if (!isActorVisible(viewerActorId, card.actorId)) {
        continue;
      }
      out.push({ ...card });
    }
    return out;
  }

  function getVisibleCursors(viewerActorId = resolvedLocalActor.actorId, nowMs = nowFn()) {
    const stepped = interpolator.step(nowMs);
    return stepped.filter((c) => isActorVisible(viewerActorId, c.actorId));
  }

  function syncDomCards() {
    if (!cardsLayerEl || !doc) return;
    while (cardsLayerEl.firstChild) {
      cardsLayerEl.removeChild(cardsLayerEl.firstChild);
    }
    const visible = getVisibleCards(resolvedLocalActor.actorId, nowFn());
    for (const card of visible) {
      const el = doc.createElement('div');
      el.setAttribute?.('data-xdive-card-id', card.cardId);
      el.setAttribute?.('data-xdive-actor-id', card.actorId);
      el.setAttribute?.('data-xdive-card-kind', card.kind || 'card');
      Object.assign(el.style, {
        position: 'absolute',
        left: `${Math.round(card.x)}px`,
        top: `${Math.round(card.y)}px`,
        pointerEvents: 'none',
        padding: '8px 12px',
        borderRadius: '10px',
        background: 'rgba(15, 23, 42, 0.84)',
        color: '#f8fafc',
        border: `1px solid ${card.color || '#38bdf8'}`,
        fontFamily: 'system-ui, -apple-system, sans-serif',
        fontSize: '12px',
        maxWidth: '280px',
      });
      el.textContent = card.title ? `${card.title}: ${card.body || ''}`.trim() : (card.body || '');
      cardsLayerEl.appendChild(el);
    }
  }

  function syncDomApprovals() {
    if (!approvalsLayerEl || !doc) return;
    while (approvalsLayerEl.firstChild) {
      approvalsLayerEl.removeChild(approvalsLayerEl.firstChild);
    }
    for (const gate of pendingApprovals.values()) {
      const pill = doc.createElement('div');
      pill.setAttribute?.('data-xdive-approval-id', gate.request.requestId);
      Object.assign(pill.style, {
        pointerEvents: 'auto', // Only interactive approval buttons capture clicks
        display: 'flex',
        alignItems: 'center',
        gap: '8px',
        padding: '10px 14px',
        borderRadius: '12px',
        background: 'rgba(15, 23, 42, 0.92)',
        color: '#f8fafc',
        border: '1px solid rgba(148, 163, 184, 0.35)',
        fontFamily: 'system-ui, -apple-system, sans-serif',
        fontSize: '13px',
      });

      const label = doc.createElement('span');
      label.textContent = `${gate.request.actorId}: ${gate.request.summary || gate.request.action}`;

      const allowBtn = doc.createElement('button');
      allowBtn.setAttribute?.('data-xdive-approval-action', 'allow');
      allowBtn.textContent = 'Allow';
      allowBtn.addEventListener?.('click', () => resolveApproval(gate.request.requestId, 'allow', {
        decidedBy: resolvedLocalActor.actorId,
        reason: 'clicked_allow',
      }));

      const stopBtn = doc.createElement('button');
      stopBtn.setAttribute?.('data-xdive-approval-action', 'stop');
      stopBtn.textContent = 'Stop';
      stopBtn.addEventListener?.('click', () => resolveApproval(gate.request.requestId, 'stop', {
        decidedBy: resolvedLocalActor.actorId,
        reason: 'clicked_stop',
      }));

      pill.appendChild(label);
      pill.appendChild(allowBtn);
      pill.appendChild(stopBtn);
      approvalsLayerEl.appendChild(pill);
    }
  }

  function renderFrame(nowMs = nowFn()) {
    if (!mounted) return { frame: frameCount, cursors: [], cards: [] };
    frameCount += 1;
    const visibleCursors = getVisibleCursors(resolvedLocalActor.actorId, nowMs);
    const visibleCards = getVisibleCards(resolvedLocalActor.actorId, nowMs);

    if (ctx && canvasEl) {
      ctx.clearRect?.(0, 0, canvasEl.width, canvasEl.height);

      // Draw spatial geometry annotations (e.g. swing-plane vectors / arcs / contact markers)
      for (const card of visibleCards) {
        const geom = card.geometry;
        if (!geom) continue;
        if (geom.type === 'line' && geom.from && geom.to) {
          ctx.save?.();
          ctx.beginPath?.();
          ctx.strokeStyle = card.color || '#22c55e';
          ctx.lineWidth = geom.lineWidth || 2.5;
          ctx.moveTo?.(geom.from.x, geom.from.y);
          ctx.lineTo?.(geom.to.x, geom.to.y);
          ctx.stroke?.();
          ctx.restore?.();
        } else if (geom.type === 'circle' && geom.center) {
          ctx.save?.();
          ctx.beginPath?.();
          ctx.strokeStyle = card.color || '#f59e0b';
          ctx.lineWidth = geom.lineWidth || 2;
          ctx.arc?.(geom.center.x, geom.center.y, geom.radius || 16, 0, Math.PI * 2);
          ctx.stroke?.();
          ctx.restore?.();
        }
      }

      // Draw 60fps cubic Bézier actor cursors + trails + voice rings
      for (const cursor of visibleCursors) {
        ctx.save?.();
        if (cursor.trail.length > 1) {
          ctx.beginPath?.();
          ctx.strokeStyle = cursor.color;
          ctx.lineWidth = 2;
          ctx.globalAlpha = 0.45;
          ctx.moveTo?.(cursor.trail[0].x, cursor.trail[0].y);
          for (let i = 1; i < cursor.trail.length; i += 1) {
            ctx.lineTo?.(cursor.trail[i].x, cursor.trail[i].y);
          }
          ctx.stroke?.();
        }

        ctx.globalAlpha = 1;
        const vState = voiceStates.get(cursor.actorId);
        if (vState && (vState.state === 'speaking' || vState.state === 'cue')) {
          ctx.beginPath?.();
          ctx.strokeStyle = cursor.color;
          ctx.lineWidth = 2;
          ctx.arc?.(cursor.x, cursor.y, 16, 0, Math.PI * 2);
          ctx.stroke?.();
        }

        ctx.beginPath?.();
        ctx.fillStyle = cursor.color;
        ctx.arc?.(cursor.x, cursor.y, cursor.pinched ? 8 : 5, 0, Math.PI * 2);
        ctx.fill?.();

        if (typeof ctx.fillText === 'function') {
          ctx.fillStyle = '#f8fafc';
          ctx.font = '12px system-ui, -apple-system, sans-serif';
          ctx.fillText(`${cursor.label}`, cursor.x + 10, cursor.y - 8);
        }
        ctx.restore?.();
      }
    }

    const frameResult = { frame: frameCount, cursors: visibleCursors, cards: visibleCards };
    bus.emit('frame', frameResult);
    return frameResult;
  }

  function scheduleLoop() {
    if (!mounted || !requestAnimationFrameImpl) return;
    rafHandle = requestAnimationFrameImpl(() => {
      if (!mounted) return;
      renderFrame(nowFn());
      scheduleLoop();
    });
  }

  if (autoStartLoop && requestAnimationFrameImpl) {
    scheduleLoop();
  }

  // -------------------------------------------------------------------------
  // Incoming Transport Delta Hydration
  // -------------------------------------------------------------------------

  function applyDeltaLocally(envelope, { fromRemote = false } = {}) {
    const { op, actorId, actorKind, madeBy, payload = {}, sentAt } = envelope;
    if (actorId && !actorMap.has(actorId) && op !== 'dissolve_actor') {
      registerActor({ actorId, actorKind: actorKind || 'person', label: payload.label || actorId, color: payload.color });
    }

    if (op === 'add_layer') {
      const layerRecord = {
        layerId: payload.layerId || `layer:${actorId}`,
        actorId,
        actorKind: actorKind || 'person',
        madeBy: madeBy || actorId,
        title: payload.title || payload.layerId || actorId,
        kind: payload.kind || 'overlay',
        metadata: payload.metadata ? { ...payload.metadata } : {},
        addedAt: sentAt || nowFn(),
      };
      layers.set(layerRecord.layerId, layerRecord);
      bus.emit('layer:add', { ...layerRecord, fromRemote });
    } else if (op === 'update_cursor') {
      const actorInfo = actorMap.get(actorId);
      interpolator.upsertTarget(actorId, {
        x: payload.x,
        y: payload.y,
        pinched: Boolean(payload.pinched),
        label: payload.label || actorInfo?.label || actorId,
        color: payload.color || actorInfo?.color,
        actorKind: actorKind || actorInfo?.actorKind || 'person',
        nowMs: payload.timestamp ?? sentAt ?? nowFn(),
      });
      bus.emit('cursor:update', { actorId, actorKind, ...payload, fromRemote });
    } else if (op === 'pin_card') {
      const actorInfo = actorMap.get(actorId);
      const card = {
        cardId: payload.cardId || makeUid('card'),
        layerId: payload.layerId || `layer:${actorId}`,
        actorId,
        actorKind: actorKind || actorInfo?.actorKind || 'person',
        madeBy: madeBy || actorId,
        kind: payload.kind || 'card',
        title: payload.title || '',
        body: payload.body || '',
        x: Number(payload.x ?? 0),
        y: Number(payload.y ?? 0),
        color: payload.color || actorInfo?.color || '#38bdf8',
        geometry: payload.geometry ? structuredClone(payload.geometry) : null,
        expiresAt: payload.expiresAt ?? null,
        metadata: payload.metadata ? structuredClone(payload.metadata) : {},
        pinnedAt: sentAt || nowFn(),
      };
      cards.set(card.cardId, card);
      syncDomCards();
      bus.emit('card:pin', { ...card, fromRemote });
    } else if (op === 'voice_state') {
      const vRecord = {
        actorId,
        actorKind: actorKind || 'person',
        madeBy: madeBy || actorId,
        state: payload.state || 'idle',
        cue: payload.cue || null,
        level: typeof payload.level === 'number' ? payload.level : 0,
        transcriptSummary: payload.transcriptSummary || null,
        updatedAt: sentAt || nowFn(),
      };
      voiceStates.set(actorId, vRecord);
      bus.emit('voice:state', { ...vRecord, fromRemote });
    } else if (op === 'dissolve_actor') {
      const targetId = payload.targetActorId || actorId;
      dissolvedActors.add(targetId);
      interpolator.remove(targetId);
      voiceStates.delete(targetId);
      for (const [cid, c] of Array.from(cards.entries())) {
        if (c.actorId === targetId) cards.delete(cid);
      }
      syncDomCards();
      bus.emit('actor:dissolve', { actorId: targetId, reason: payload.reason || 'dissolved', fromRemote });
    }
  }

  const unsubTransportDelta = syncTransport.on('delta', (env) => {
    if (!mounted) return;
    // In local_only mode, sendDelta emits locally; avoid double-applying if already applied
    if (env.envelopeId && appliedEnvelopeIds.has(env.envelopeId)) return;
    if (env.envelopeId) appliedEnvelopeIds.add(env.envelopeId);
    applyDeltaLocally(env, { fromRemote: true });
  });
  const unsubFailover = syncTransport.on('transport:failover', (info) => bus.emit('transport:failover', info));
  const unsubRecovered = syncTransport.on('transport:recovered', (info) => bus.emit('transport:recovered', info));

  const appliedEnvelopeIds = new Set();

  function assertMounted() {
    if (!mounted) {
      throw new Error('xdive layer has been unmounted');
    }
  }

  async function dispatchDelta(op, payload, { actorId, actorKind, madeBy } = {}) {
    assertMounted();
    const effectiveActorId = actorId || resolvedLocalActor.actorId;
    const actorInfo = actorMap.get(effectiveActorId);
    const effectiveActorKind = actorKind || actorInfo?.actorKind || resolvedLocalActor.actorKind;
    const effectiveMadeBy = madeBy || effectiveActorId;

    const delta = {
      op,
      actorId: effectiveActorId,
      actorKind: effectiveActorKind,
      madeBy: effectiveMadeBy,
      payload,
    };
    // Guard heavy compute policy before applying locally or transmitting
    assertNoHeavyComputeLeak(delta, policy);

    const receipt = await syncTransport.sendDelta(delta);
    const env = receipt.envelope || {
      ...delta,
      envelopeId: makeUid('env'),
      sentAt: nowFn(),
    };
    if (!env.envelopeId || !appliedEnvelopeIds.has(env.envelopeId)) {
      if (env.envelopeId) appliedEnvelopeIds.add(env.envelopeId);
      applyDeltaLocally(env, { fromRemote: false });
    }
    return receipt;
  }

  // -------------------------------------------------------------------------
  // Public SDK Methods
  // -------------------------------------------------------------------------

  async function addLayer({
    layerId,
    actorId = resolvedLocalActor.actorId,
    actorKind,
    title,
    kind = 'overlay',
    metadata = {},
  }) {
    const id = layerId || makeUid('layer');
    return dispatchDelta('add_layer', { layerId: id, title: title || id, kind, metadata }, { actorId, actorKind });
  }

  async function updateCursor({
    actorId = resolvedLocalActor.actorId,
    actorKind,
    x,
    y,
    pinched = false,
    label,
    color,
    timestamp = nowFn(),
  }) {
    return dispatchDelta(
      'update_cursor',
      { x: Number(x), y: Number(y), pinched: Boolean(pinched), label, color, timestamp },
      { actorId, actorKind }
    );
  }

  async function pinCard({
    cardId = makeUid('card'),
    layerId,
    actorId = resolvedLocalActor.actorId,
    actorKind,
    kind = 'card',
    title = '',
    body = '',
    x = 0,
    y = 0,
    color,
    geometry = null,
    expiresAt = null,
    metadata = {},
  }) {
    const receipt = await dispatchDelta(
      'pin_card',
      { cardId, layerId, kind, title, body, x: Number(x), y: Number(y), color, geometry, expiresAt, metadata },
      { actorId, actorKind }
    );
    return { cardId, receipt, card: cards.get(cardId) };
  }

  function unpinCard(cardId) {
    assertMounted();
    const existed = cards.delete(cardId);
    if (existed) {
      syncDomCards();
      bus.emit('card:unpin', { cardId });
    }
    return existed;
  }

  async function emitVoiceState({
    actorId = resolvedLocalActor.actorId,
    actorKind,
    state = 'speaking',
    cue = null,
    level = 0,
    transcriptSummary = null,
  }) {
    return dispatchDelta(
      'voice_state',
      { state, cue, level: Number(level), transcriptSummary },
      { actorId, actorKind }
    );
  }

  function emitGesture({
    actorId = resolvedLocalActor.actorId,
    actorKind,
    gesture,
    x = null,
    y = null,
    dy = 0,
    targetId = null,
    params = {},
  }) {
    assertMounted();
    if (!gesture || typeof gesture !== 'string') {
      throw new TypeError('emitGesture requires a gesture name');
    }
    const actorInfo = actorMap.get(actorId);
    const event = {
      actorId,
      actorKind: actorKind || actorInfo?.actorKind || 'person',
      gesture,
      x,
      y,
      dy,
      targetId,
      params: { ...params },
      timestamp: nowFn(),
    };
    bus.emit('gesture', event);
    bus.emit(`gesture:${gesture}`, event);
    return event;
  }

  async function dissolveActor(targetActorId, { reason = 'dissolved', requestedBy = resolvedLocalActor.actorId } = {}) {
    return dispatchDelta(
      'dissolve_actor',
      { targetActorId, reason },
      { actorId: requestedBy, madeBy: requestedBy }
    );
  }

  function resolveApproval(requestId, decision, { decidedBy = resolvedLocalActor.actorId, reason = null } = {}) {
    const gate = pendingApprovals.get(requestId);
    if (!gate) return null;
    if (gate.timer) clearTimeout(gate.timer);
    pendingApprovals.delete(requestId);
    syncDomApprovals();

    const normalizedDecision = decision === 'allow' ? 'allow' : 'stop';
    const resolution = {
      requestId,
      decision: normalizedDecision,
      decidedBy,
      decidedAt: nowFn(),
      reason,
      request: gate.request,
    };
    bus.emit('approval:resolved', resolution);
    gate.resolve(resolution);
    return resolution;
  }

  function requestApproval({
    requestId = makeUid('approval'),
    actorId = resolvedLocalActor.actorId,
    actorKind,
    action,
    summary = '',
    target = null,
    metadata = {},
    timeoutMs = 0,
  }) {
    assertMounted();
    if (!action || typeof action !== 'string') {
      throw new TypeError('requestApproval requires an action string');
    }
    const actorInfo = actorMap.get(actorId);
    const request = {
      requestId,
      actorId,
      actorKind: actorKind || actorInfo?.actorKind || 'person',
      action,
      summary,
      target,
      metadata: { ...metadata },
      requestedAt: nowFn(),
    };

    return new Promise((resolve) => {
      const gate = { request, resolve, timer: null };
      pendingApprovals.set(requestId, gate);
      syncDomApprovals();

      if (timeoutMs > 0) {
        gate.timer = setTimeout(() => {
          resolveApproval(requestId, 'stop', { decidedBy: 'system:timeout', reason: 'timeout' });
        }, timeoutMs);
      }

      bus.emit('approval:requested', request);

      if (typeof onApprovalRequest === 'function') {
        const controls = {
          allow: (opts = {}) => resolveApproval(requestId, 'allow', opts),
          stop: (opts = {}) => resolveApproval(requestId, 'stop', opts),
        };
        Promise.resolve(onApprovalRequest(request, controls))
          .then((result) => {
            if (!pendingApprovals.has(requestId)) return;
            if (result === 'allow' || result === 'stop') {
              resolveApproval(requestId, result, { decidedBy: resolvedLocalActor.actorId, reason: 'hook' });
            } else if (result && (result.decision === 'allow' || result.decision === 'stop')) {
              resolveApproval(requestId, result.decision, {
                decidedBy: result.decidedBy || resolvedLocalActor.actorId,
                reason: result.reason || 'hook',
              });
            }
          })
          .catch((err) => {
            // Fail closed on approval hook errors
            if (pendingApprovals.has(requestId)) {
              resolveApproval(requestId, 'stop', {
                decidedBy: 'system:error',
                reason: err?.message || 'hook_error',
              });
            }
          });
      }
    });
  }

  function unmount() {
    if (!mounted) return false;
    mounted = false;
    if (rafHandle !== null && cancelAnimationFrameImpl) {
      cancelAnimationFrameImpl(rafHandle);
      rafHandle = null;
    }
    // Fail-closed: stop all pending approval gates on unmount
    for (const reqId of Array.from(pendingApprovals.keys())) {
      resolveApproval(reqId, 'stop', { decidedBy: 'system:unmount', reason: 'unmounted' });
    }
    unsubTransportDelta();
    unsubFailover();
    unsubRecovered();
    if (overlayRoot && overlayRoot.parentNode && typeof overlayRoot.parentNode.removeChild === 'function') {
      overlayRoot.parentNode.removeChild(overlayRoot);
    }
    interpolator.clear();
    bus.emit('unmounted', { roomId: syncTransport.roomId });
    bus.clear();
    return true;
  }

  return {
    get mounted() {
      return mounted;
    },
    get transport() {
      return syncTransport;
    },
    get roomSecret() {
      return resolvedSecret;
    },
    get localActor() {
      return { ...resolvedLocalActor };
    },
    get overlayElement() {
      return overlayRoot;
    },
    get canvasElement() {
      return canvasEl;
    },
    registerActor,
    getActors: () => Array.from(actorMap.values()).filter((a) => !dissolvedActors.has(a.actorId)),
    getLayers: () => Array.from(layers.values()),
    getCards: (viewerActorId = resolvedLocalActor.actorId) => getVisibleCards(viewerActorId, nowFn()),
    getCursors: (viewerActorId = resolvedLocalActor.actorId) => getVisibleCursors(viewerActorId, nowFn()),
    getVoiceStates: () => Array.from(voiceStates.values()),
    getPendingApprovals: () => Array.from(pendingApprovals.values()).map((g) => ({ ...g.request })),
    addLayer,
    updateCursor,
    pinCard,
    unpinCard,
    emitVoiceState,
    emitGesture,
    dissolveActor,
    setActorVisibility,
    isActorVisible,
    getVisibilityMatrix,
    requestApproval,
    resolveApproval,
    renderFrame,
    on: (event, fn) => bus.on(event, fn),
    off: (event, fn) => bus.off(event, fn),
    unmount,
  };
}
