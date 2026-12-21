// tools/share-live-screens-and-surfaces/do-work/surface_coords.mjs
//
// Pure deterministic pixel-locked coordinate math bridging any remote viewer viewport
// (arbitrary aspect ratio, letterboxed/pillarboxed via CSS `object-fit: contain`)
// <-> normalized surface coordinates (u, v) in [0.0, 1.0]^2
// <-> host physical/logical macOS display or window coordinates (multi-monitor origins,
// Retina backingScale, cropped window bounds).
//
// Zero external dependencies. 100% numeric parity with do-work/surface_coords.py.

function assertPositiveNumber(value, name) {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    throw new RangeError(`${name} must be a finite positive number, got ${value}`);
  }
}

function assertFiniteNumber(value, name) {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    throw new RangeError(`${name} must be a finite number, got ${value}`);
  }
}

function clamp01(value) {
  if (value < 0) return 0;
  if (value > 1) return 1;
  return value;
}

/**
 * Compute the rendered video rectangle inside a viewer container using `object-fit: contain`.
 * Returns `{ offsetX, offsetY, renderW, renderH, scale }`.
 */
export function computeContainedRect(viewerW, viewerH, streamW, streamH) {
  assertPositiveNumber(viewerW, 'viewerW');
  assertPositiveNumber(viewerH, 'viewerH');
  assertPositiveNumber(streamW, 'streamW');
  assertPositiveNumber(streamH, 'streamH');

  const scale = Math.min(viewerW / streamW, viewerH / streamH);
  const renderW = streamW * scale;
  const renderH = streamH * scale;
  const offsetX = (viewerW - renderW) / 2;
  const offsetY = (viewerH - renderH) / 2;
  return { offsetX, offsetY, renderW, renderH, scale };
}

/**
 * Normalize a host surface bounds object with safe defaults.
 * - `originX`, `originY`: logical display/window origin in global screen points (can be negative on secondary displays)
 * - `widthPt`, `heightPt`: logical width/height in screen points (e.g. 2560x1440 on a 5K Retina Studio Display)
 * - `backingScale`: display backing scale factor (e.g. 2.0 on Retina, 1.0 on non-Retina)
 * - `streamW`, `streamH`: encoded video stream pixel dimensions (optional; defaults to widthPt*backingScale)
 */
export function normalizeSurfaceBounds(bounds) {
  if (!bounds || typeof bounds !== 'object') {
    throw new TypeError('surfaceBounds must be an object');
  }
  const originX = bounds.originX ?? bounds.origin_x ?? 0;
  const originY = bounds.originY ?? bounds.origin_y ?? 0;
  const backingScale = bounds.backingScale ?? bounds.backing_scale ?? 1;
  const widthPt = bounds.widthPt ?? bounds.width_pt ?? bounds.width;
  const heightPt = bounds.heightPt ?? bounds.height_pt ?? bounds.height;

  assertFiniteNumber(originX, 'originX');
  assertFiniteNumber(originY, 'originY');
  assertPositiveNumber(backingScale, 'backingScale');
  assertPositiveNumber(widthPt, 'widthPt');
  assertPositiveNumber(heightPt, 'heightPt');

  const streamW = bounds.streamW ?? bounds.stream_w ?? widthPt * backingScale;
  const streamH = bounds.streamH ?? bounds.stream_h ?? heightPt * backingScale;
  assertPositiveNumber(streamW, 'streamW');
  assertPositiveNumber(streamH, 'streamH');

  return { originX, originY, widthPt, heightPt, backingScale, streamW, streamH };
}

/**
 * Map a pointer position `(vx, vy)` inside a viewer element `(viewerW x viewerH)` displaying
 * a stream `(streamW x streamH)` with `object-fit: contain` into normalized surface coordinates `(u, v)`.
 *
 * When the pointer lands in a black letterbox/pillarbox bar:
 * - `insideVideo` is `false`
 * - If `clamp` is `true`, `(u, v)` is clamped to `[0, 1]`; otherwise raw values are kept (may be <0 or >1).
 */
export function viewerToNormalized(vx, vy, viewerW, viewerH, streamW, streamH, { clamp = false } = {}) {
  assertFiniteNumber(vx, 'vx');
  assertFiniteNumber(vy, 'vy');
  const rect = computeContainedRect(viewerW, viewerH, streamW, streamH);
  const rawU = (vx - rect.offsetX) / rect.renderW;
  const rawV = (vy - rect.offsetY) / rect.renderH;
  const eps = 1e-9;
  const insideVideo = rawU >= -eps && rawU <= 1 + eps && rawV >= -eps && rawV <= 1 + eps;
  const u = clamp || insideVideo ? clamp01(rawU) : rawU;
  const v = clamp || insideVideo ? clamp01(rawV) : rawV;
  return { u, v, insideVideo, renderRect: rect };
}

/**
 * Map normalized surface coordinates `(u, v) in [0, 1]^2` into viewer viewport coordinates `(vx, vy)`.
 */
export function normalizedToViewer(u, v, viewerW, viewerH, streamW, streamH, { clamp = true } = {}) {
  assertFiniteNumber(u, 'u');
  assertFiniteNumber(v, 'v');
  const rect = computeContainedRect(viewerW, viewerH, streamW, streamH);
  const nu = clamp ? clamp01(u) : u;
  const nv = clamp ? clamp01(v) : v;
  return {
    vx: rect.offsetX + nu * rect.renderW,
    vy: rect.offsetY + nv * rect.renderH,
    renderRect: rect,
  };
}

/**
 * Map normalized surface coordinates `(u, v)` to host desktop/window coordinates.
 * Returns:
 * - `screenX`, `screenY`: global logical screen points (for macOS Overlay.swift / CoreGraphics / xdive draw)
 * - `localX`, `localY`: logical points relative to the surface origin
 * - `pixelX`, `pixelY`: backing physical pixels relative to the surface origin (at `backingScale`)
 * - `streamX`, `streamY`: pixel coordinates in the encoded stream frame (for xdive `draw` screenshot coords)
 */
export function normalizedToHost(u, v, surfaceBounds, { clamp = true } = {}) {
  assertFiniteNumber(u, 'u');
  assertFiniteNumber(v, 'v');
  const b = normalizeSurfaceBounds(surfaceBounds);
  const nu = clamp ? clamp01(u) : u;
  const nv = clamp ? clamp01(v) : v;

  const localX = nu * b.widthPt;
  const localY = nv * b.heightPt;
  const screenX = b.originX + localX;
  const screenY = b.originY + localY;
  const pixelX = localX * b.backingScale;
  const pixelY = localY * b.backingScale;
  const streamX = nu * b.streamW;
  const streamY = nv * b.streamH;

  return {
    u: nu,
    v: nv,
    screenX,
    screenY,
    localX,
    localY,
    pixelX,
    pixelY,
    streamX,
    streamY,
  };
}

/**
 * Map host global logical screen coordinates `(screenX, screenY)` back to normalized `(u, v)`.
 */
export function hostToNormalized(screenX, screenY, surfaceBounds, { clamp = false } = {}) {
  assertFiniteNumber(screenX, 'screenX');
  assertFiniteNumber(screenY, 'screenY');
  const b = normalizeSurfaceBounds(surfaceBounds);
  const rawU = (screenX - b.originX) / b.widthPt;
  const rawV = (screenY - b.originY) / b.heightPt;
  const eps = 1e-9;
  const insideSurface = rawU >= -eps && rawU <= 1 + eps && rawV >= -eps && rawV <= 1 + eps;
  const u = clamp || insideSurface ? clamp01(rawU) : rawU;
  const v = clamp || insideSurface ? clamp01(rawV) : rawV;
  return { u, v, insideSurface };
}

/**
 * Combined mapping: viewer viewport `(vx, vy)` -> normalized `(u, v)` -> host coordinates.
 */
export function viewerToHost(vx, vy, viewerRect, surfaceBounds, { clamp = false } = {}) {
  if (!viewerRect || typeof viewerRect !== 'object') {
    throw new TypeError('viewerRect must be an object with width and height');
  }
  const b = normalizeSurfaceBounds(surfaceBounds);
  const viewerW = viewerRect.width ?? viewerRect.viewerW ?? viewerRect.w;
  const viewerH = viewerRect.height ?? viewerRect.viewerH ?? viewerRect.h;
  const norm = viewerToNormalized(vx, vy, viewerW, viewerH, b.streamW, b.streamH, { clamp });
  const host = normalizedToHost(norm.u, norm.v, b, { clamp: true });
  return {
    ...host,
    insideVideo: norm.insideVideo,
    renderRect: norm.renderRect,
  };
}

/**
 * Combined inverse mapping: host `(screenX, screenY)` -> normalized `(u, v)` -> viewer `(vx, vy)`.
 */
export function hostToViewer(screenX, screenY, viewerRect, surfaceBounds, { clamp = true } = {}) {
  if (!viewerRect || typeof viewerRect !== 'object') {
    throw new TypeError('viewerRect must be an object with width and height');
  }
  const b = normalizeSurfaceBounds(surfaceBounds);
  const viewerW = viewerRect.width ?? viewerRect.viewerW ?? viewerRect.w;
  const viewerH = viewerRect.height ?? viewerRect.viewerH ?? viewerRect.h;
  const norm = hostToNormalized(screenX, screenY, b, { clamp });
  const viewer = normalizedToViewer(norm.u, norm.v, viewerW, viewerH, b.streamW, b.streamH, { clamp });
  return {
    ...viewer,
    u: norm.u,
    v: norm.v,
    insideSurface: norm.insideSurface,
  };
}

/**
 * Map a normalized overlay primitive (`cursor`, `circle`, `stroke`, `arrow`, `box`, `label`)
 * to host coordinates, preserving both logical screen points and stream pixel coordinates.
 */
export function mapOverlayPrimitiveToHost(event, surfaceBounds) {
  const b = normalizeSurfaceBounds(surfaceBounds);
  const kind = String(event?.kind ?? '').toLowerCase();

  if (kind === 'cursor' || kind === 'pointer' || kind === 'label') {
    const pt = normalizedToHost(event.u, event.v, b);
    return { ...event, ...pt };
  }

  if (kind === 'circle') {
    const pt = normalizedToHost(event.u, event.v, b);
    const radiusNorm = event.radius_norm ?? event.radiusNorm ?? 0.03;
    assertPositiveNumber(radiusNorm, 'radius_norm');
    const radiusPt = radiusNorm * Math.min(b.widthPt, b.heightPt);
    const radiusStream = radiusNorm * Math.min(b.streamW, b.streamH);
    return {
      ...event,
      ...pt,
      radiusPt,
      radiusStream,
    };
  }

  if (kind === 'arrow' || kind === 'line') {
    const p1 = normalizedToHost(event.u1, event.v1, b);
    const p2 = normalizedToHost(event.u2, event.v2, b);
    return {
      ...event,
      screenX1: p1.screenX,
      screenY1: p1.screenY,
      screenX2: p2.screenX,
      screenY2: p2.screenY,
      streamX1: p1.streamX,
      streamY1: p1.streamY,
      streamX2: p2.streamX,
      streamY2: p2.streamY,
    };
  }

  if (kind === 'box') {
    const p = normalizedToHost(event.u, event.v, b);
    const wNorm = event.w_norm ?? event.wNorm;
    const hNorm = event.h_norm ?? event.hNorm;
    assertPositiveNumber(wNorm, 'w_norm');
    assertPositiveNumber(hNorm, 'h_norm');
    return {
      ...event,
      ...p,
      widthPt: wNorm * b.widthPt,
      heightPt: hNorm * b.heightPt,
      widthStream: wNorm * b.streamW,
      heightStream: hNorm * b.streamH,
    };
  }

  if (kind === 'stroke') {
    if (!Array.isArray(event.points) || event.points.length < 2) {
      throw new RangeError('stroke requires at least 2 normalized points');
    }
    const mappedPoints = event.points.map((pt) => {
      const u = Array.isArray(pt) ? pt[0] : pt.u;
      const v = Array.isArray(pt) ? pt[1] : pt.v;
      return normalizedToHost(u, v, b);
    });
    return {
      ...event,
      mappedPoints,
    };
  }

  if (kind === 'erase' || kind === 'clear') {
    return { ...event };
  }

  throw new RangeError(`unsupported overlay primitive kind: ${kind}`);
}
