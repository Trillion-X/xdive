// tools/place-stickers-and-gifs-on-a-layer/do-work/sticker-contract.mjs
//
// Pure, zero-dependency generic contract for transparent stickers, animated GIFs,
// memes, and 3-part elastic Stretchy Pointing Arm spring physics.
// Consumed by any host (Screen-Layer Host, services, native bridges) with zero app-specific glue.

import mediaContract from '../read-data/media-contract.json' with { type: 'json' };
import mediaProviders from '../read-data/media-providers.json' with { type: 'json' };
import stickerCatalog from '../read-data/sticker-catalog.json' with { type: 'json' };
import stretchyArmSpec from '../read-data/stretchy-arm-physics.json' with { type: 'json' };

export const STICKER_MEDIA_CONTRACT = mediaContract;
export const STICKER_MEDIA_PROVIDERS = mediaProviders;
export const STARTER_STICKER_PACK = stickerCatalog;
export const STRETCHY_ARM_SPEC = stretchyArmSpec;

export function isSupportedStickerMedia(nameOrMime = '') {
  const s = String(nameOrMime || '').trim().toLowerCase();
  if (!s) return false;
  if (mediaContract.supported_mime_types.some((m) => s === m || s.startsWith(`${m};`))) {
    return true;
  }
  return mediaContract.supported_extensions.some((ext) => s.endsWith(ext));
}

// A link somebody else gave is never asked for: whoever holds it would learn where you are.
export function isSafeStickerSrc(src = '', own = false) {
  const s = String(src || '').trim();
  if (!s) return false;
  if (/^(https?:)?\/\//i.test(s)) return own;
  const lower = s.toLowerCase();
  return lower.startsWith('data:image/') || lower.startsWith('blob:') || s.startsWith('/');
}

export function fitStickerDimensions(naturalWidth, naturalHeight, opts = {}) {
  const minEdge = opts.minEdge ?? mediaContract.size_bounds.min_edge;
  const maxEdge = opts.maxEdge ?? mediaContract.size_bounds.default_max_drop_edge;
  const nw = Number.isFinite(naturalWidth) && naturalWidth > 1 ? naturalWidth : maxEdge;
  const nh = Number.isFinite(naturalHeight) && naturalHeight > 1 ? naturalHeight : maxEdge;
  const longest = Math.max(nw, nh);
  const scale = longest > maxEdge ? maxEdge / longest : 1;
  let w = nw * scale;
  let h = nh * scale;
  if (Math.min(w, h) < minEdge) {
    const up = minEdge / Math.max(1, Math.min(w, h));
    w = Math.min(maxEdge, w * up);
    h = Math.min(maxEdge, h * up);
  }
  return { width: Math.round(w), height: Math.round(h) };
}

export function normalizeStickerPlacement(raw = {}, catalog = stickerCatalog.stickers) {
  const hit = raw.sticker_id
    ? (catalog || []).find((e) => e.id === raw.sticker_id || e.slug === raw.sticker_id)
    : undefined;
  const given = String(raw.src || raw.data_uri || raw.url || hit?.asset_url || hit?.data_uri || '').trim();
  if (!isSafeStickerSrc(given, true)) return null;
  // Somebody else's link is left out: the sticker shows its words.
  const src = isSafeStickerSrc(given, raw.own === true) ? given : '';

  const lowerSrc = given.toLowerCase();
  const mime = String(
    raw.mime ||
      hit?.mime ||
      (lowerSrc.startsWith('data:image/gif') || lowerSrc.endsWith('.gif') ? 'image/gif' : 'image/png'),
  );
  const animated = Boolean(
    raw.animated ?? hit?.animated ?? mediaContract.animated_mime_types.includes(mime.toLowerCase()),
  );
  const mediaKind = String(
    raw.media_kind || hit?.media_kind || (raw.meme_top || raw.meme_bottom ? 'meme' : animated ? 'gif' : 'sticker'),
  );
  const minE = mediaContract.size_bounds.min_edge;
  const maxE = mediaContract.size_bounds.max_edge;
  const width = Math.max(minE, Math.min(maxE, Number.isFinite(raw.width) ? raw.width : (hit?.default_size?.width ?? 160)));
  const height = Math.max(minE, Math.min(maxE, Number.isFinite(raw.height) ? raw.height : (hit?.default_size?.height ?? 160)));

  return {
    id: raw.id || raw.item_id || `sticker-${Date.now().toString(36)}`,
    kind: mediaContract.placed_item_kind,
    title: String(raw.title || hit?.label || (mediaKind === 'gif' ? 'Animated GIF' : mediaKind === 'meme' ? 'Meme' : 'Sticker')),
    src,
    mime,
    media_kind: mediaKind,
    animated,
    transparent: raw.transparent !== false,
    x: Number.isFinite(raw.x) ? raw.x : 180,
    y: Number.isFinite(raw.y) ? raw.y : 180,
    width,
    height,
    rotation_deg: Number.isFinite(raw.rotation_deg) ? raw.rotation_deg : 0,
    ...(raw.meme_top ? { meme_top: String(raw.meme_top) } : {}),
    ...(raw.meme_bottom ? { meme_bottom: String(raw.meme_bottom) } : {}),
    ...(raw.sticker_id || hit?.id ? { sticker_id: raw.sticker_id || hit?.id } : {}),
  };
}

/**
 * Pure deterministic 3-part Stretchy Pointing Arm spring step (Elastic Boundary Return).
 * Identical across human and AI actors.
 */
export function stepStretchyArm(state, target, viewport, dt = 1 / 60, cfg = stretchyArmSpec.physics) {
  const vw = Math.max(64, Number.isFinite(viewport?.width) ? viewport.width : 1280);
  const vh = Math.max(64, Number.isFinite(viewport?.height) ? viewport.height : 800);
  const tx = Number.isFinite(target?.x) ? target.x : vw / 2;
  const ty = Number.isFinite(target?.y) ? target.y : vh / 2;

  const edge = state.edge || (tx >= vw * 0.5 ? 'right' : 'left');
  const insetY = Math.min(56, vh * 0.16);
  const shoulderX = edge === 'right' ? vw : 0;
  const shoulderY = Math.min(vh - insetY, Math.max(insetY, ty + vh * 0.1));

  const dx = tx - shoulderX;
  const dy = ty - shoulderY;
  const dist = Math.max(1, Math.hypot(dx, dy));
  const ux = dx / dist;
  const uy = dy / dist;

  const handBack = Math.min(cfg.hand_length, dist * 0.42);
  const desiredWristX = tx - ux * handBack;
  const desiredWristY = ty - uy * handBack;
  const sag = Math.min(cfg.max_elbow_sag, dist * cfg.elbow_sag_factor);
  const desiredElbowX = shoulderX + (desiredWristX - shoulderX) * 0.48;
  const desiredElbowY = shoulderY + (desiredWristY - shoulderY) * 0.48 + sag;

  const safeDt = Math.min(1 / 20, Math.max(0, Number.isFinite(dt) ? dt : 0));
  const next = {
    edge,
    elbowX: state.initialized ? state.elbowX : desiredElbowX,
    elbowY: state.initialized ? state.elbowY : desiredElbowY,
    elbowVx: state.initialized ? state.elbowVx : 0,
    elbowVy: state.initialized ? state.elbowVy : 0,
    wristX: state.initialized ? state.wristX : desiredWristX,
    wristY: state.initialized ? state.wristY : desiredWristY,
    wristVx: state.initialized ? state.wristVx : 0,
    wristVy: state.initialized ? state.wristVy : 0,
    pokeOffset: Number.isFinite(state.pokeOffset) ? state.pokeOffset : 0,
    pokeVelocity: Number.isFinite(state.pokeVelocity) ? state.pokeVelocity : 0,
    initialized: true,
  };

  if (safeDt > 0) {
    const h = safeDt / 2;
    for (let i = 0; i < 2; i++) {
      let eax = (desiredElbowX - next.elbowX) * cfg.elbow_stiffness - next.elbowVx * cfg.elbow_damping;
      let eay = (desiredElbowY - next.elbowY) * cfg.elbow_stiffness - next.elbowVy * cfg.elbow_damping;
      if (next.elbowX < -24) eax += (-24 - next.elbowX) * cfg.boundary_return_stiffness;
      if (next.elbowX > vw + 24) eax += (vw + 24 - next.elbowX) * cfg.boundary_return_stiffness;
      if (next.elbowY < -24) eay += (-24 - next.elbowY) * cfg.boundary_return_stiffness;
      if (next.elbowY > vh + 24) eay += (vh + 24 - next.elbowY) * cfg.boundary_return_stiffness;
      next.elbowVx += eax * h;
      next.elbowVy += eay * h;
      next.elbowX += next.elbowVx * h;
      next.elbowY += next.elbowVy * h;

      let wax = (desiredWristX - next.wristX) * cfg.wrist_stiffness - next.wristVx * cfg.wrist_damping;
      let way = (desiredWristY - next.wristY) * cfg.wrist_stiffness - next.wristVy * cfg.wrist_damping;
      if (next.wristX < -24) wax += (-24 - next.wristX) * cfg.boundary_return_stiffness;
      if (next.wristX > vw + 24) wax += (vw + 24 - next.wristX) * cfg.boundary_return_stiffness;
      if (next.wristY < -24) way += (-24 - next.wristY) * cfg.boundary_return_stiffness;
      if (next.wristY > vh + 24) way += (vh + 24 - next.wristY) * cfg.boundary_return_stiffness;
      next.wristVx += wax * h;
      next.wristVy += way * h;
      next.wristX += next.wristVx * h;
      next.wristY += next.wristVy * h;

      const pa = -cfg.poke_stiffness * next.pokeOffset - cfg.poke_damping * next.pokeVelocity;
      next.pokeVelocity += pa * h;
      next.pokeOffset = Math.max(-cfg.max_poke_offset * 0.6, Math.min(cfg.max_poke_offset, next.pokeOffset + next.pokeVelocity * h));
    }
  }

  const stretchRatio = Math.min(1, dist / Math.max(1, cfg.max_stretch_length));
  const upperArmWidth = Math.max(cfg.min_sleeve_width, cfg.base_sleeve_width - (cfg.base_sleeve_width - cfg.min_sleeve_width) * stretchRatio * 0.65);
  const forearmWidth = Math.max(cfg.min_sleeve_width * 0.9, cfg.base_sleeve_width * 0.84 - (cfg.base_sleeve_width * 0.84 - cfg.min_sleeve_width) * stretchRatio * 0.85);
  const handAngle = Math.atan2(ty - next.wristY, tx - next.wristX);

  return {
    state: next,
    geometry: {
      edge,
      shoulder: { x: shoulderX, y: shoulderY },
      elbow: { x: next.elbowX, y: next.elbowY },
      wrist: { x: next.wristX, y: next.wristY },
      tip: {
        x: tx + Math.cos(handAngle) * next.pokeOffset * 0.45,
        y: ty + Math.sin(handAngle) * next.pokeOffset * 0.45,
      },
      handAngle,
      upperArmWidth,
      forearmWidth,
      stretchRatio,
      pokeOffset: next.pokeOffset,
    },
  };
}
