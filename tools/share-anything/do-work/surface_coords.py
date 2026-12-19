"""Pure deterministic pixel-locked coordinate math for shared screens and surfaces.

Bridges any remote viewer viewport (arbitrary aspect ratio, letterboxed/pillarboxed
via CSS `object-fit: contain`) <-> normalized surface coordinates `(u, v) in [0.0, 1.0]^2`
<-> host physical/logical macOS display or window coordinates (multi-monitor origins,
Retina backingScale, cropped window bounds).

Zero external dependencies. 100% numeric parity with `do-work/surface_coords.mjs`.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Any


def _assert_positive(value: Any, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
        raise ValueError(f"{name} must be a finite positive number, got {value!r}")
    return float(value)


def _assert_finite(value: Any, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"{name} must be a finite number, got {value!r}")
    return float(value)


def _clamp01(value: float) -> float:
    if value < 0.0:
        return 0.0
    if value > 1.0:
        return 1.0
    return value


@dataclass(frozen=True, slots=True)
class ContainedRect:
    offset_x: float
    offset_y: float
    render_w: float
    render_h: float
    scale: float


@dataclass(frozen=True, slots=True)
class SurfaceBounds:
    origin_x: float
    origin_y: float
    width_pt: float
    height_pt: float
    backing_scale: float
    stream_w: float
    stream_h: float


def compute_contained_rect(viewer_w: float, viewer_h: float, stream_w: float, stream_h: float) -> ContainedRect:
    """Compute the rendered video rectangle inside a viewer container using `object-fit: contain`."""
    vw = _assert_positive(viewer_w, "viewer_w")
    vh = _assert_positive(viewer_h, "viewer_h")
    sw = _assert_positive(stream_w, "stream_w")
    sh = _assert_positive(stream_h, "stream_h")

    scale = min(vw / sw, vh / sh)
    render_w = sw * scale
    render_h = sh * scale
    offset_x = (vw - render_w) / 2.0
    offset_y = (vh - render_h) / 2.0
    return ContainedRect(offset_x=offset_x, offset_y=offset_y, render_w=render_w, render_h=render_h, scale=scale)


def normalize_surface_bounds(bounds: SurfaceBounds | dict[str, Any]) -> SurfaceBounds:
    """Normalize a host surface bounds dict or dataclass with safe defaults."""
    if isinstance(bounds, SurfaceBounds):
        return bounds
    if not isinstance(bounds, dict):
        raise TypeError("surface_bounds must be a SurfaceBounds or dict")

    origin_x = _assert_finite(bounds.get("originX", bounds.get("origin_x", 0.0)), "origin_x")
    origin_y = _assert_finite(bounds.get("originY", bounds.get("origin_y", 0.0)), "origin_y")
    backing_scale = _assert_positive(bounds.get("backingScale", bounds.get("backing_scale", 1.0)), "backing_scale")

    raw_w = bounds.get("widthPt", bounds.get("width_pt", bounds.get("width")))
    raw_h = bounds.get("heightPt", bounds.get("height_pt", bounds.get("height")))
    width_pt = _assert_positive(raw_w, "width_pt")
    height_pt = _assert_positive(raw_h, "height_pt")

    stream_w = _assert_positive(
        bounds.get("streamW", bounds.get("stream_w", width_pt * backing_scale)),
        "stream_w",
    )
    stream_h = _assert_positive(
        bounds.get("streamH", bounds.get("stream_h", height_pt * backing_scale)),
        "stream_h",
    )
    return SurfaceBounds(
        origin_x=origin_x,
        origin_y=origin_y,
        width_pt=width_pt,
        height_pt=height_pt,
        backing_scale=backing_scale,
        stream_w=stream_w,
        stream_h=stream_h,
    )


def viewer_to_normalized(
    vx: float,
    vy: float,
    viewer_w: float,
    viewer_h: float,
    stream_w: float,
    stream_h: float,
    *,
    clamp: bool = False,
) -> dict[str, Any]:
    """Map viewer viewport `(vx, vy)` into normalized `(u, v)` accounting for letterboxing."""
    x = _assert_finite(vx, "vx")
    y = _assert_finite(vy, "vy")
    rect = compute_contained_rect(viewer_w, viewer_h, stream_w, stream_h)
    raw_u = (x - rect.offset_x) / rect.render_w
    raw_v = (y - rect.offset_y) / rect.render_h
    eps = 1e-9
    inside_video = (-eps <= raw_u <= 1.0 + eps) and (-eps <= raw_v <= 1.0 + eps)
    u = _clamp01(raw_u) if (clamp or inside_video) else raw_u
    v = _clamp01(raw_v) if (clamp or inside_video) else raw_v
    return {"u": u, "v": v, "inside_video": inside_video, "render_rect": rect}


def normalized_to_viewer(
    u: float,
    v: float,
    viewer_w: float,
    viewer_h: float,
    stream_w: float,
    stream_h: float,
    *,
    clamp: bool = True,
) -> dict[str, Any]:
    """Map normalized `(u, v)` into viewer viewport `(vx, vy)`."""
    nu = _clamp01(_assert_finite(u, "u")) if clamp else _assert_finite(u, "u")
    nv = _clamp01(_assert_finite(v, "v")) if clamp else _assert_finite(v, "v")
    rect = compute_contained_rect(viewer_w, viewer_h, stream_w, stream_h)
    return {
        "vx": rect.offset_x + nu * rect.render_w,
        "vy": rect.offset_y + nv * rect.render_h,
        "render_rect": rect,
    }


def normalized_to_host(
    u: float,
    v: float,
    surface_bounds: SurfaceBounds | dict[str, Any],
    *,
    clamp: bool = True,
) -> dict[str, float]:
    """Map normalized `(u, v)` to host desktop logical points, Retina pixels, and stream pixels."""
    nu = _clamp01(_assert_finite(u, "u")) if clamp else _assert_finite(u, "u")
    nv = _clamp01(_assert_finite(v, "v")) if clamp else _assert_finite(v, "v")
    b = normalize_surface_bounds(surface_bounds)

    local_x = nu * b.width_pt
    local_y = nv * b.height_pt
    screen_x = b.origin_x + local_x
    screen_y = b.origin_y + local_y
    pixel_x = local_x * b.backing_scale
    pixel_y = local_y * b.backing_scale
    stream_x = nu * b.stream_w
    stream_y = nv * b.stream_h
    return {
        "u": nu,
        "v": nv,
        "screen_x": screen_x,
        "screen_y": screen_y,
        "local_x": local_x,
        "local_y": local_y,
        "pixel_x": pixel_x,
        "pixel_y": pixel_y,
        "stream_x": stream_x,
        "stream_y": stream_y,
    }


def host_to_normalized(
    screen_x: float,
    screen_y: float,
    surface_bounds: SurfaceBounds | dict[str, Any],
    *,
    clamp: bool = False,
) -> dict[str, Any]:
    """Map global host screen points `(screen_x, screen_y)` back to normalized `(u, v)`."""
    sx = _assert_finite(screen_x, "screen_x")
    sy = _assert_finite(screen_y, "screen_y")
    b = normalize_surface_bounds(surface_bounds)
    raw_u = (sx - b.origin_x) / b.width_pt
    raw_v = (sy - b.origin_y) / b.height_pt
    eps = 1e-9
    inside_surface = (-eps <= raw_u <= 1.0 + eps) and (-eps <= raw_v <= 1.0 + eps)
    u = _clamp01(raw_u) if (clamp or inside_surface) else raw_u
    v = _clamp01(raw_v) if (clamp or inside_surface) else raw_v
    return {"u": u, "v": v, "inside_surface": inside_surface}


def viewer_to_host(
    vx: float,
    vy: float,
    viewer_rect: dict[str, Any],
    surface_bounds: SurfaceBounds | dict[str, Any],
    *,
    clamp: bool = False,
) -> dict[str, Any]:
    """Combined viewer `(vx, vy)` -> normalized `(u, v)` -> host coordinates."""
    if not isinstance(viewer_rect, dict):
        raise TypeError("viewer_rect must be a dict")
    b = normalize_surface_bounds(surface_bounds)
    vw = viewer_rect.get("width", viewer_rect.get("viewer_w", viewer_rect.get("w")))
    vh = viewer_rect.get("height", viewer_rect.get("viewer_h", viewer_rect.get("h")))
    norm = viewer_to_normalized(vx, vy, vw, vh, b.stream_w, b.stream_h, clamp=clamp)
    host = normalized_to_host(norm["u"], norm["v"], b, clamp=True)
    return {
        **host,
        "inside_video": norm["inside_video"],
        "render_rect": norm["render_rect"],
    }


def host_to_viewer(
    screen_x: float,
    screen_y: float,
    viewer_rect: dict[str, Any],
    surface_bounds: SurfaceBounds | dict[str, Any],
    *,
    clamp: bool = True,
) -> dict[str, Any]:
    """Combined host `(screen_x, screen_y)` -> normalized `(u, v)` -> viewer `(vx, vy)`."""
    if not isinstance(viewer_rect, dict):
        raise TypeError("viewer_rect must be a dict")
    b = normalize_surface_bounds(surface_bounds)
    vw = viewer_rect.get("width", viewer_rect.get("viewer_w", viewer_rect.get("w")))
    vh = viewer_rect.get("height", viewer_rect.get("viewer_h", viewer_rect.get("h")))
    norm = host_to_normalized(screen_x, screen_y, b, clamp=clamp)
    viewer = normalized_to_viewer(norm["u"], norm["v"], vw, vh, b.stream_w, b.stream_h, clamp=clamp)
    return {
        **viewer,
        "u": norm["u"],
        "v": norm["v"],
        "inside_surface": norm["inside_surface"],
    }


def map_overlay_primitive_to_host(
    event: dict[str, Any],
    surface_bounds: SurfaceBounds | dict[str, Any],
) -> dict[str, Any]:
    """Map a normalized overlay primitive (`cursor`, `circle`, `stroke`, `arrow`, `box`, `label`, `erase`, `clear`)."""
    b = normalize_surface_bounds(surface_bounds)
    kind = str(event.get("kind", "")).strip().lower()

    if kind in ("cursor", "pointer", "label"):
        pt = normalized_to_host(event["u"], event["v"], b)
        return {**event, **pt}

    if kind == "circle":
        pt = normalized_to_host(event["u"], event["v"], b)
        radius_norm = _assert_positive(event.get("radius_norm", event.get("radiusNorm", 0.03)), "radius_norm")
        return {
            **event,
            **pt,
            "radius_pt": radius_norm * min(b.width_pt, b.height_pt),
            "radius_stream": radius_norm * min(b.stream_w, b.stream_h),
        }

    if kind in ("arrow", "line"):
        p1 = normalized_to_host(event["u1"], event["v1"], b)
        p2 = normalized_to_host(event["u2"], event["v2"], b)
        return {
            **event,
            "screen_x1": p1["screen_x"],
            "screen_y1": p1["screen_y"],
            "screen_x2": p2["screen_x"],
            "screen_y2": p2["screen_y"],
            "stream_x1": p1["stream_x"],
            "stream_y1": p1["stream_y"],
            "stream_x2": p2["stream_x"],
            "stream_y2": p2["stream_y"],
        }

    if kind == "box":
        p = normalized_to_host(event["u"], event["v"], b)
        w_norm = _assert_positive(event.get("w_norm", event.get("wNorm")), "w_norm")
        h_norm = _assert_positive(event.get("h_norm", event.get("hNorm")), "h_norm")
        return {
            **event,
            **p,
            "width_pt": w_norm * b.width_pt,
            "height_pt": h_norm * b.height_pt,
            "width_stream": w_norm * b.stream_w,
            "height_stream": h_norm * b.stream_h,
        }

    if kind == "stroke":
        pts = event.get("points")
        if not isinstance(pts, list) or len(pts) < 2:
            raise ValueError("stroke requires at least 2 normalized points")
        mapped_points = []
        for pt in pts:
            if isinstance(pt, (list, tuple)) and len(pt) >= 2:
                u, v = pt[0], pt[1]
            elif isinstance(pt, dict):
                u, v = pt["u"], pt["v"]
            else:
                raise ValueError(f"invalid stroke point: {pt!r}")
            mapped_points.append(normalized_to_host(u, v, b))
        return {**event, "mapped_points": mapped_points}

    if kind in ("erase", "clear"):
        return dict(event)

    raise ValueError(f"unsupported overlay primitive kind: {kind!r}")
