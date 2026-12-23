"""Attention-region algebra for addressed marks: open DATA attention rows,
bounding-box crop coordinates, OCR/context anchoring, multi-surface regions
(display, moving window, video frame, PDF page, mirrored phone surface),
target actor bindings (`circle-to-explain`, `lasso-to-context`,
`pin-mark-to-actor`), and strictly per-actor isolated attention ledgers.

Backed by the native arm64 Rust engine (`libmarks_engine`) when loaded, with a
deterministic 100%-parity pure-Python fallback.

Design invariants:
- Attention row shape is `{actor, kind, region, time, ...}` where `kind` is
  open DATA (loaded from `../read-data/attention-kinds.json` or caller DATA),
  NEVER a closed enum in code.
- Zero hardcoded application names; all bindings and rules are DATA-driven.
- Per-actor isolation: two actors marking the same coordinates at the exact
  same instant ALWAYS produce two distinct rows, never merged.
"""

from __future__ import annotations

import copy
import importlib.util
import json
import math
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Mapping, Sequence

_HERE = Path(__file__).resolve().parent
DEFAULT_ATTENTION_DATA_PATH = _HERE.parent / "read-data" / "attention-kinds.json"


def _load_sibling(filename: str, mod_name: str) -> Any:
    path = _HERE / filename
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location(mod_name, path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_RUST_BRIDGE = _load_sibling("_rust_bridge.py", "addressed_marks_attention_rust_bridge")


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_id(prefix: str = "attn") -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


def _round2(value: float) -> float:
    return round(float(value), 2)


def _clamp(value: float, lo: float, hi: float) -> float:
    return lo if value < lo else hi if value > hi else value


def load_attention_data(path: str | Path | None = None) -> dict[str, Any]:
    p = Path(path) if path is not None else DEFAULT_ATTENTION_DATA_PATH
    with p.open("r", encoding="utf-8") as fh:
        return json.load(fh)


class AttentionKindRegistry:
    """Open DATA registry for attention kinds, surface spaces, and actor bindings.

    Never enforces a closed enum: unknown kinds or bindings are openly accepted
    with deterministic defaults so new signals can be added purely as DATA.
    """

    def __init__(self, data: Mapping[str, Any] | None = None) -> None:
        raw = copy.deepcopy(dict(data)) if data is not None else load_attention_data()
        self.schema: str = str(raw.get("schema") or "trillion.attention-kinds.v1")
        self.defaults: dict[str, Any] = dict(raw.get("defaults") or {})
        self.kinds: dict[str, dict[str, Any]] = {
            str(k): copy.deepcopy(dict(v)) for k, v in (raw.get("kinds") or {}).items() if isinstance(v, Mapping)
        }
        self.bindings: dict[str, dict[str, Any]] = {
            str(k): copy.deepcopy(dict(v)) for k, v in (raw.get("bindings") or {}).items() if isinstance(v, Mapping)
        }
        self.surface_spaces: dict[str, dict[str, Any]] = {
            str(k): copy.deepcopy(dict(v))
            for k, v in (raw.get("surface_spaces") or {}).items()
            if isinstance(v, Mapping)
        }
        self.side_card_policy: dict[str, Any] = dict(raw.get("side_card_policy") or {})
        self.spoken_draft_policy: dict[str, Any] = dict(raw.get("spoken_draft_policy") or {})

    @classmethod
    def load_default(cls, path: str | Path | None = None) -> AttentionKindRegistry:
        return cls(load_attention_data(path))

    def register_kind(self, kind: str, spec: Mapping[str, Any]) -> dict[str, Any]:
        k = str(kind).strip()
        if not k:
            raise ValueError("attention kind must be a non-empty string")
        entry = copy.deepcopy(dict(spec))
        self.kinds[k] = entry
        return copy.deepcopy(entry)

    def register_binding(self, binding_name: str, spec: Mapping[str, Any]) -> dict[str, Any]:
        b = str(binding_name).strip()
        if not b:
            raise ValueError("binding name must be a non-empty string")
        entry = copy.deepcopy(dict(spec))
        self.bindings[b] = entry
        return copy.deepcopy(entry)

    def kind_spec(self, kind: str) -> dict[str, Any]:
        k = str(kind).strip()
        if not k:
            raise ValueError("attention kind must be a non-empty string")
        base = {
            "kind": k,
            "padding_px": float(self.defaults.get("padding_px", 12)),
            "underline_band_px": float(self.defaults.get("underline_band_px", 36)),
            "min_box_px": float(self.defaults.get("min_box_px", 8)),
            "default_binding": str(self.defaults.get("default_binding", "pin-mark-to-actor")),
            "side_card_preferred": list(
                self.side_card_policy.get("preferred_sides") or ["right", "left", "below", "above"]
            ),
            "known": k in self.kinds,
        }
        if k in self.kinds:
            base.update(copy.deepcopy(self.kinds[k]))
        return base

    def resolve_binding(
        self,
        binding_name: str | None = None,
        *,
        kind: str | None = None,
        target_actor: str | None = None,
    ) -> dict[str, Any]:
        name = str(binding_name or "").strip()
        if not name and kind:
            name = str(self.kind_spec(kind).get("default_binding") or "pin-mark-to-actor")
        if not name:
            name = str(self.defaults.get("default_binding", "pin-mark-to-actor"))
        spec = copy.deepcopy(self.bindings.get(name) or {})
        spec.setdefault("action", f"attention.{name.replace('-', '_')}")
        spec.setdefault("requires_crop", name in ("circle-to-explain", "lasso-to-context"))
        spec.setdefault("attach_ocr_anchor", True)
        spec.setdefault("place_answer_card", name == "circle-to-explain")
        spec.setdefault("merge_actors", False)
        return {
            "name": name,
            "target_actor": target_actor,
            **spec,
        }


def _collect_mark_points_py(mark: Mapping[str, Any]) -> list[tuple[float, float]]:
    pts: list[tuple[float, float]] = []

    def _add(raw: Any) -> None:
        if isinstance(raw, (list, tuple)) and len(raw) >= 2:
            x, y = float(raw[0]), float(raw[1])
            if math.isfinite(x) and math.isfinite(y):
                pts.append((x, y))
        elif isinstance(raw, Mapping):
            vals = raw.get("values")
            if isinstance(vals, (list, tuple)) and len(vals) >= 2:
                x, y = float(vals[0]), float(vals[1])
                if math.isfinite(x) and math.isfinite(y):
                    pts.append((x, y))
                return
            if "x" in raw and "y" in raw:
                x, y = float(raw["x"]), float(raw["y"])
                if math.isfinite(x) and math.isfinite(y):
                    pts.append((x, y))

    body = mark.get("body")
    if isinstance(body, Mapping):
        csets = body.get("coordinate_sets") or body.get("coordinateSets") or []
        if isinstance(csets, Mapping):
            csets = [csets]
        for cs in csets:
            if isinstance(cs, Mapping):
                for p in cs.get("points") or []:
                    _add(p)
        if pts:
            return pts

    raw_pts = mark.get("points") or mark.get("pts")
    if isinstance(raw_pts, (list, tuple)):
        for p in raw_pts:
            _add(p)
        if pts:
            return pts

    if "x" in mark and "y" in mark and isinstance(mark.get("moves"), list):
        cx, cy = float(mark["x"]), float(mark["y"])
        pts.append((cx, cy))
        for mv in mark["moves"]:
            if isinstance(mv, (list, tuple)) and len(mv) >= 2:
                cx += float(mv[0])
                cy += float(mv[1])
                pts.append((cx, cy))
        return pts

    if "x" in mark and "y" in mark and ("r" in mark or "radius" in mark):
        cx, cy = float(mark["x"]), float(mark["y"])
        r = abs(float(mark.get("r", mark.get("radius", 0.0))))
        return [(cx - r, cy - r), (cx + r, cy + r)]

    if all(k in mark for k in ("x1", "y1", "x2", "y2")):
        return [(float(mark["x1"]), float(mark["y1"])), (float(mark["x2"]), float(mark["y2"]))]

    if "x" in mark and "y" in mark and ("w" in mark or "width" in mark) and ("h" in mark or "height" in mark):
        x, y = float(mark["x"]), float(mark["y"])
        w = float(mark.get("w", mark.get("width", 0.0)))
        h = float(mark.get("h", mark.get("height", 0.0)))
        return [(x, y), (x + w, y + h)]

    box = mark.get("box")
    if isinstance(box, Mapping) and "x" in box and "y" in box:
        x, y = float(box["x"]), float(box["y"])
        w = float(box.get("width", box.get("w", 0.0)))
        h = float(box.get("height", box.get("h", 0.0)))
        return [(x, y), (x + w, y + h)]

    if "x" in mark and "y" in mark:
        return [(float(mark["x"]), float(mark["y"]))]

    return pts


def _clamp_box_py(
    box: Mapping[str, float],
    surface_size: tuple[float, float] | None,
    min_px: float,
) -> dict[str, float]:
    x1 = float(box["x"])
    y1 = float(box["y"])
    x2 = x1 + max(float(box["width"]), min_px)
    y2 = y1 + max(float(box["height"]), min_px)
    if surface_size is not None:
        sw, sh = float(surface_size[0]), float(surface_size[1])
        if sw > 0.0:
            x1 = _clamp(x1, 0.0, sw)
            x2 = _clamp(x2, 0.0, sw)
            if x2 - x1 < min(min_px, sw):
                x1 = min(x1, max(0.0, sw - min_px))
                x2 = min(sw, x1 + min_px)
        if sh > 0.0:
            y1 = _clamp(y1, 0.0, sh)
            y2 = _clamp(y2, 0.0, sh)
            if y2 - y1 < min(min_px, sh):
                y1 = min(y1, max(0.0, sh - min_px))
                y2 = min(sh, y1 + min_px)
    return {
        "x": _round2(x1),
        "y": _round2(y1),
        "width": _round2(max(0.0, x2 - x1)),
        "height": _round2(max(0.0, y2 - y1)),
    }


def _place_side_card_py(
    bbox: Mapping[str, float],
    *,
    card_width: float,
    card_height: float,
    gap: float,
    surface_size: tuple[float, float] | None,
    preferred_sides: Sequence[str],
) -> dict[str, Any]:
    order = list(preferred_sides) if preferred_sides else ["right", "left", "below", "above"]
    margin = 12.0
    sw = float(surface_size[0]) if surface_size and surface_size[0] > 0 else None
    sh = float(surface_size[1]) if surface_size and surface_size[1] > 0 else None

    def _cand(side: str) -> tuple[float, float]:
        if side == "left":
            return (bbox["x"] - gap - card_width, bbox["y"])
        if side == "below":
            return (bbox["x"], bbox["y"] + bbox["height"] + gap)
        if side == "above":
            return (bbox["x"], bbox["y"] - gap - card_height)
        return (bbox["x"] + bbox["width"] + gap, bbox["y"])

    for side in order:
        cx, cy = _cand(side)
        fits_x = (cx >= margin and cx + card_width <= sw - margin) if sw is not None else (cx >= 0.0)
        fits_y = (cy >= margin and cy + card_height <= sh - margin) if sh is not None else (cy >= 0.0)
        if fits_x and fits_y:
            return {
                "side": side,
                "x": _round2(cx),
                "y": _round2(cy),
                "width": _round2(card_width),
                "height": _round2(card_height),
            }
        if fits_x and sh is not None:
            cy = _clamp(cy, margin, max(margin, sh - margin - card_height))
            return {
                "side": side,
                "x": _round2(cx),
                "y": _round2(cy),
                "width": _round2(card_width),
                "height": _round2(card_height),
            }
        if fits_y and sw is not None:
            cx = _clamp(cx, margin, max(margin, sw - margin - card_width))
            return {
                "side": side,
                "x": _round2(cx),
                "y": _round2(cy),
                "width": _round2(card_width),
                "height": _round2(card_height),
            }

    first = order[0]
    cx, cy = _cand(first)
    if sw is not None:
        cx = _clamp(cx, margin, max(margin, sw - margin - card_width))
    if sh is not None:
        cy = _clamp(cy, margin, max(margin, sh - margin - card_height))
    return {
        "side": first,
        "x": _round2(cx),
        "y": _round2(cy),
        "width": _round2(card_width),
        "height": _round2(card_height),
    }


def infer_mark_kind(mark: Mapping[str, Any]) -> str:
    """Infer an open DATA attention kind from a mark dict or MarkOperationRecord."""
    for key in ("attention_kind", "kind", "shape", "verb"):
        val = mark.get(key)
        if isinstance(val, str) and val.strip():
            raw = val.strip().lower()
            aliases = {
                "ellipse": "circle",
                "oval": "circle",
                "stroke": "lasso",
                "pen": "lasso",
                "freehand": "lasso",
                "rect": "box",
                "rectangle": "box",
                "line": "underline",
                "segment": "underline",
            }
            return aliases.get(raw, raw)
    tool_ref = str(mark.get("tool_ref") or "").strip().lower()
    tool_map = {
        "tool:ellipse": "circle",
        "tool:draw": "lasso",
        "tool:line": "underline",
        "tool:rectangle": "box",
        "tool:highlight": "highlight",
    }
    if tool_ref in tool_map:
        return tool_map[tool_ref]
    if "r" in mark or "radius" in mark:
        return "circle"
    if all(k in mark for k in ("x1", "y1", "x2", "y2")):
        return "underline"
    if isinstance(mark.get("points") or mark.get("pts"), list):
        return "lasso"
    return "box"


def compute_mark_bbox(
    mark: Mapping[str, Any],
    *,
    kind: str | None = None,
    padding_px: float | None = None,
    underline_band_px: float | None = None,
    min_box_px: float | None = None,
    surface_size: tuple[float, float] | None = None,
    registry: AttentionKindRegistry | None = None,
    use_rust: bool = True,
) -> dict[str, Any]:
    """Compute tight bounding box, clamped crop coordinates, centroid, and side-card anchor."""
    reg = registry or AttentionKindRegistry.load_default()
    resolved_kind = kind or infer_mark_kind(mark)
    kspec = reg.kind_spec(resolved_kind)
    pad = float(kspec["padding_px"] if padding_px is None else padding_px)
    uband = float(kspec["underline_band_px"] if underline_band_px is None else underline_band_px)
    min_px = float(kspec["min_box_px"] if min_box_px is None else min_box_px)
    card_w = float(reg.side_card_policy.get("card_width_px", 320))
    card_h = float(reg.side_card_policy.get("card_height_px", 180))
    card_gap = float(reg.side_card_policy.get("gap_px", 16))
    preferred_sides = list(kspec.get("side_card_preferred") or reg.side_card_policy.get("preferred_sides") or [])

    if use_rust and _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        payload: dict[str, Any] = {
            "kind": resolved_kind,
            "mark": dict(mark),
            "padding_px": pad,
            "underline_band_px": uband,
            "min_box_px": min_px,
            "card_width": card_w,
            "card_height": card_h,
            "card_gap": card_gap,
            "preferred_sides": preferred_sides,
        }
        if surface_size is not None:
            payload["surface_width"] = float(surface_size[0])
            payload["surface_height"] = float(surface_size[1])
        resp = _RUST_BRIDGE.call_json("marks_attention_region_json", payload)
        if resp and resp.get("ok"):
            return {
                "kind": resolved_kind,
                "bbox": resp["bbox"],
                "crop_box": resp["crop_box"],
                "cx": resp["cx"],
                "cy": resp["cy"],
                "point_count": int(resp.get("point_count", 0)),
                "side_card_anchor": resp["side_card_anchor"],
                "engine": "rust",
            }

    pts = _collect_mark_points_py(mark)
    if not pts:
        min_x = min_y = max_x = max_y = 0.0
    else:
        min_x = min(p[0] for p in pts)
        min_y = min(p[1] for p in pts)
        max_x = max(p[0] for p in pts)
        max_y = max(p[1] for p in pts)

    klow = resolved_kind.lower()
    if klow == "underline" or (klow == "line" and (max_y - min_y) < uband):
        min_y -= max(uband, min_px)

    raw_w = max(0.0, max_x - min_x)
    raw_h = max(0.0, max_y - min_y)
    mpx = max(1.0, min_px)
    if raw_w < mpx:
        half = (mpx - raw_w) * 0.5
        min_x -= half
        max_x += half
    if raw_h < mpx:
        half = (mpx - raw_h) * 0.5
        min_y -= half
        max_y += half

    bbox = {
        "x": _round2(min_x),
        "y": _round2(min_y),
        "width": _round2(max(mpx, max_x - min_x)),
        "height": _round2(max(mpx, max_y - min_y)),
    }
    padded = {
        "x": bbox["x"] - max(0.0, pad),
        "y": bbox["y"] - max(0.0, pad),
        "width": bbox["width"] + max(0.0, pad) * 2.0,
        "height": bbox["height"] + max(0.0, pad) * 2.0,
    }
    crop_box = _clamp_box_py(padded, surface_size, mpx)
    cx = _round2(bbox["x"] + bbox["width"] * 0.5)
    cy = _round2(bbox["y"] + bbox["height"] * 0.5)
    side_card = _place_side_card_py(
        bbox,
        card_width=card_w,
        card_height=card_h,
        gap=card_gap,
        surface_size=surface_size,
        preferred_sides=preferred_sides,
    )
    return {
        "kind": resolved_kind,
        "bbox": bbox,
        "crop_box": crop_box,
        "cx": cx,
        "cy": cy,
        "point_count": len(pts),
        "side_card_anchor": side_card,
        "engine": "python",
    }


# ---------------------------------------------------------------- Multi-surface Region Constructors


def _normalize_box(box: Mapping[str, Any]) -> dict[str, float]:
    return {
        "x": _round2(float(box["x"])),
        "y": _round2(float(box["y"])),
        "width": _round2(float(box.get("width", box.get("w", 0.0)))),
        "height": _round2(float(box.get("height", box.get("h", 0.0)))),
    }


def make_display_region(
    box: Mapping[str, Any],
    *,
    display_id: str,
    origin_x: float = 0.0,
    origin_y: float = 0.0,
    display_width: float | None = None,
    display_height: float | None = None,
    scale_factor: float = 1.0,
    coordinates_are_global: bool = False,
) -> dict[str, Any]:
    """Multi-monitor display-scoped region (`ledger:attention:009`)."""
    b = _normalize_box(box)
    if coordinates_are_global:
        local_box = {
            "x": _round2(b["x"] - origin_x),
            "y": _round2(b["y"] - origin_y),
            "width": b["width"],
            "height": b["height"],
        }
        global_box = b
    else:
        local_box = b
        global_box = {
            "x": _round2(b["x"] + origin_x),
            "y": _round2(b["y"] + origin_y),
            "width": b["width"],
            "height": b["height"],
        }
    if display_width is not None and display_height is not None:
        local_box = _clamp_box_py(local_box, (display_width, display_height), 1.0)
        global_box = {
            "x": _round2(local_box["x"] + origin_x),
            "y": _round2(local_box["y"] + origin_y),
            "width": local_box["width"],
            "height": local_box["height"],
        }
    out: dict[str, Any] = {
        "space": "display",
        "display_id": str(display_id),
        "origin_x": _round2(origin_x),
        "origin_y": _round2(origin_y),
        "scale_factor": float(scale_factor),
        "box": local_box,
        "global_box": global_box,
    }
    if display_width is not None:
        out["display_width"] = _round2(display_width)
    if display_height is not None:
        out["display_height"] = _round2(display_height)
    return out


def resolve_display_for_point(
    x: float,
    y: float,
    displays: Sequence[Mapping[str, Any]],
) -> dict[str, Any] | None:
    """Locate the display containing global point `(x, y)` and return local coordinates."""
    for d in displays:
        ox = float(d.get("origin_x", d.get("x", 0.0)))
        oy = float(d.get("origin_y", d.get("y", 0.0)))
        w = float(d.get("width", d.get("display_width", 0.0)))
        h = float(d.get("height", d.get("display_height", 0.0)))
        if ox <= x < ox + w and oy <= y < oy + h:
            return {
                "display_id": str(d.get("display_id") or d.get("id") or "display:unknown"),
                "origin_x": ox,
                "origin_y": oy,
                "display_width": w,
                "display_height": h,
                "scale_factor": float(d.get("scale_factor", 1.0)),
                "local_x": _round2(x - ox),
                "local_y": _round2(y - oy),
            }
    return None


def make_window_region(
    box: Mapping[str, Any],
    *,
    window_id: str,
    window_frame: Mapping[str, Any],
    display_id: str | None = None,
) -> dict[str, Any]:
    """Window-anchored region that tracks window moves & resizes (`ledger:attention:010`)."""
    b = _normalize_box(box)
    wf = _normalize_box(window_frame)
    ww = max(wf["width"], 1e-6)
    wh = max(wf["height"], 1e-6)
    rel_box = {
        "rx": round((b["x"] - wf["x"]) / ww, 6),
        "ry": round((b["y"] - wf["y"]) / wh, 6),
        "rw": round(b["width"] / ww, 6),
        "rh": round(b["height"] / wh, 6),
    }
    out: dict[str, Any] = {
        "space": "window",
        "window_id": str(window_id),
        "box": b,
        "rel_box": rel_box,
        "window_frame": wf,
    }
    if display_id:
        out["display_id"] = str(display_id)
    return out


def follow_window_move(
    region: Mapping[str, Any],
    new_window_frame: Mapping[str, Any],
    *,
    preserve_size_on_move_only: bool = False,
) -> dict[str, Any]:
    """Project a window-anchored region onto a moved or resized window frame."""
    if region.get("space") != "window":
        raise ValueError(f"follow_window_move requires space='window', got {region.get('space')!r}")
    old_wf = _normalize_box(region["window_frame"])
    new_wf = _normalize_box(new_window_frame)
    old_box = _normalize_box(region["box"])

    if preserve_size_on_move_only and old_wf["width"] == new_wf["width"] and old_wf["height"] == new_wf["height"]:
        dx = new_wf["x"] - old_wf["x"]
        dy = new_wf["y"] - old_wf["y"]
        new_box = {
            "x": _round2(old_box["x"] + dx),
            "y": _round2(old_box["y"] + dy),
            "width": old_box["width"],
            "height": old_box["height"],
        }
    elif _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        resp = _RUST_BRIDGE.call_json(
            "marks_attention_region_json",
            {
                "kind": "box",
                "mark": {"box": old_box},
                "min_box_px": 1.0,
                "old_window_frame": old_wf,
                "new_window_frame": new_wf,
            },
        )
        if resp and resp.get("ok") and isinstance(resp.get("projected_box"), dict):
            new_box = _normalize_box(resp["projected_box"])
        else:
            rel = region["rel_box"]
            new_box = {
                "x": _round2(new_wf["x"] + rel["rx"] * new_wf["width"]),
                "y": _round2(new_wf["y"] + rel["ry"] * new_wf["height"]),
                "width": _round2(rel["rw"] * new_wf["width"]),
                "height": _round2(rel["rh"] * new_wf["height"]),
            }
    else:
        rel = region["rel_box"]
        new_box = {
            "x": _round2(new_wf["x"] + rel["rx"] * new_wf["width"]),
            "y": _round2(new_wf["y"] + rel["ry"] * new_wf["height"]),
            "width": _round2(rel["rw"] * new_wf["width"]),
            "height": _round2(rel["rh"] * new_wf["height"]),
        }

    updated = copy.deepcopy(dict(region))
    updated["box"] = new_box
    updated["window_frame"] = new_wf
    return updated


def make_video_frame_region(
    box: Mapping[str, Any],
    *,
    media_id: str,
    time_ms: int | float,
    frame_index: int | None = None,
    fps: float | None = None,
    duration_ms: int | float | None = None,
) -> dict[str, Any]:
    """Time-and-box region on a video frame (`ledger:attention:011`)."""
    t_ms = float(time_ms)
    if t_ms < 0:
        raise ValueError("video time_ms must be >= 0")
    derived_frame = frame_index
    if derived_frame is None and fps is not None and fps > 0:
        derived_frame = int(round((t_ms / 1000.0) * float(fps)))
    out: dict[str, Any] = {
        "space": "video_frame",
        "media_id": str(media_id),
        "time_ms": _round2(t_ms),
        "box": _normalize_box(box),
    }
    if derived_frame is not None:
        out["frame_index"] = int(derived_frame)
    if fps is not None:
        out["fps"] = float(fps)
    if duration_ms is not None:
        out["duration_ms"] = _round2(float(duration_ms))
    return out


def make_pdf_page_region(
    box: Mapping[str, Any],
    *,
    document_id: str,
    page_number: int,
    page_width: float | None = None,
    page_height: float | None = None,
    text_span: str | None = None,
) -> dict[str, Any]:
    """Page-and-box region on a PDF or paginated document (`ledger:attention:012`)."""
    pnum = int(page_number)
    if pnum < 1:
        raise ValueError("PDF page_number must be >= 1")
    out: dict[str, Any] = {
        "space": "pdf_page",
        "document_id": str(document_id),
        "page_number": pnum,
        "box": _normalize_box(box),
    }
    if page_width is not None:
        out["page_width"] = _round2(float(page_width))
    if page_height is not None:
        out["page_height"] = _round2(float(page_height))
    if text_span is not None:
        out["text_span"] = str(text_span)
    return out


def make_phone_surface_region(
    host_box: Mapping[str, Any],
    *,
    device_id: str,
    mirror_rect: Mapping[str, Any],
    phone_size: tuple[float, float],
    rotation_deg: int = 0,
    use_rust: bool = True,
) -> dict[str, Any]:
    """Map a host-screen region onto a mirrored phone's logical surface (`ledger:attention:013`)."""
    hb = _normalize_box(host_box)
    mr = _normalize_box(mirror_rect)
    pw, ph = float(phone_size[0]), float(phone_size[1])
    if pw <= 0 or ph <= 0:
        raise ValueError("phone_size dimensions must be > 0")
    rot = int(rotation_deg) % 360

    phone_box: dict[str, float] | None = None
    if use_rust and _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        resp = _RUST_BRIDGE.call_json(
            "marks_attention_region_json",
            {
                "kind": "box",
                "mark": {"box": hb},
                "min_box_px": 1.0,
                "mirror_rect": mr,
                "phone_width": pw,
                "phone_height": ph,
                "rotation_deg": rot,
            },
        )
        if resp and resp.get("ok") and isinstance(resp.get("phone_box"), dict):
            phone_box = _normalize_box(resp["phone_box"])

    if phone_box is None:
        eff_w, eff_h = (ph, pw) if rot in (90, 270) else (pw, ph)
        mw = max(mr["width"], 1e-6)
        mh = max(mr["height"], 1e-6)
        scale = min(mw / eff_w, mh / eff_h)
        content_w = eff_w * scale
        content_h = eff_h * scale
        off_x = mr["x"] + (mw - content_w) * 0.5
        off_y = mr["y"] + (mh - content_h) * 0.5

        nx1 = _clamp((hb["x"] - off_x) / content_w, 0.0, 1.0)
        ny1 = _clamp((hb["y"] - off_y) / content_h, 0.0, 1.0)
        nx2 = _clamp((hb["x"] + hb["width"] - off_x) / content_w, 0.0, 1.0)
        ny2 = _clamp((hb["y"] + hb["height"] - off_y) / content_h, 0.0, 1.0)

        mapped: list[tuple[float, float]] = []
        for u, v in ((nx1, ny1), (nx2, ny1), (nx2, ny2), (nx1, ny2)):
            if rot == 90:
                pu, pv = v, 1.0 - u
            elif rot == 180:
                pu, pv = 1.0 - u, 1.0 - v
            elif rot == 270:
                pu, pv = 1.0 - v, u
            else:
                pu, pv = u, v
            mapped.append((pu * pw, pv * ph))

        px_min = min(p[0] for p in mapped)
        py_min = min(p[1] for p in mapped)
        px_max = max(p[0] for p in mapped)
        py_max = max(p[1] for p in mapped)
        phone_box = {
            "x": _round2(px_min),
            "y": _round2(py_min),
            "width": _round2(max(0.0, px_max - px_min)),
            "height": _round2(max(0.0, py_max - py_min)),
        }

    return {
        "space": "phone_surface",
        "device_id": str(device_id),
        "box": phone_box,
        "host_box": hb,
        "mirror_rect": mr,
        "phone_size": {"width": _round2(pw), "height": _round2(ph)},
        "rotation_deg": rot,
    }


# ---------------------------------------------------------------- OCR / Context Anchor Extraction


def _boxes_overlap(a: Mapping[str, float], b: Mapping[str, float]) -> float:
    ax1, ay1 = float(a["x"]), float(a["y"])
    ax2, ay2 = ax1 + float(a.get("width", a.get("w", 0.0))), ay1 + float(a.get("height", a.get("h", 0.0)))
    bx1, by1 = float(b["x"]), float(b["y"])
    bx2, by2 = bx1 + float(b.get("width", b.get("w", 0.0))), by1 + float(b.get("height", b.get("h", 0.0)))
    ix = max(0.0, min(ax2, bx2) - max(ax1, bx1))
    iy = max(0.0, min(ay2, by2) - max(ay1, by1))
    return ix * iy


def extract_ocr_anchor(
    region_box: Mapping[str, float],
    ocr_tokens: Sequence[Mapping[str, Any]] | None,
    *,
    min_overlap_ratio: float = 0.05,
) -> dict[str, Any]:
    """Extract ordered OCR/text tokens intersecting `region_box` into a structured anchor."""
    if not ocr_tokens:
        return {"text": "", "tokens": [], "token_count": 0, "confidence": 0.0}

    matched: list[dict[str, Any]] = []
    for tok in ocr_tokens:
        tbox = tok.get("box") if isinstance(tok.get("box"), Mapping) else tok
        if not all(k in tbox for k in ("x", "y")):
            continue
        tw = float(tbox.get("width", tbox.get("w", 1.0)))
        th = float(tbox.get("height", tbox.get("h", 1.0)))
        area = max(tw * th, 1e-6)
        inter = _boxes_overlap(region_box, {"x": tbox["x"], "y": tbox["y"], "width": tw, "height": th})
        ratio = inter / area
        if ratio >= min_overlap_ratio:
            matched.append(
                {
                    "text": str(tok.get("text") or ""),
                    "box": _normalize_box({"x": tbox["x"], "y": tbox["y"], "width": tw, "height": th}),
                    "confidence": float(tok.get("confidence", 1.0)),
                    "overlap_ratio": round(ratio, 4),
                    "line_index": tok.get("line_index"),
                    "ref": tok.get("ref"),
                }
            )

    matched.sort(key=lambda t: (round(t["box"]["y"] / 12.0), t["box"]["x"]))
    joined = " ".join(t["text"].strip() for t in matched if t["text"].strip())
    mean_conf = round(sum(t["confidence"] for t in matched) / len(matched), 4) if matched else 0.0
    return {
        "text": joined,
        "tokens": matched,
        "token_count": len(matched),
        "confidence": mean_conf,
    }


# ---------------------------------------------------------------- Canonical Attention Row & Ledger


def build_attention_row(
    *,
    actor: str,
    kind: str,
    region: Mapping[str, Any],
    time: str | float | None = None,
    crop_box: Mapping[str, float] | None = None,
    ocr_anchor: Mapping[str, Any] | None = None,
    context_anchor: Mapping[str, Any] | None = None,
    target_actor: str | None = None,
    binding: str | Mapping[str, Any] | None = None,
    question: str | None = None,
    mark_id: str | None = None,
    layer_path: str | None = None,
    side_card_anchor: Mapping[str, Any] | None = None,
    metadata: Mapping[str, Any] | None = None,
    registry: AttentionKindRegistry | None = None,
) -> dict[str, Any]:
    """Build a canonical attention row `{actor, kind, region, time, ...}` with open DATA `kind`."""
    actor_str = str(actor).strip()
    if not actor_str:
        raise ValueError("attention row requires a non-empty actor")
    kind_str = str(kind).strip()
    if not kind_str:
        raise ValueError("attention row requires a non-empty open DATA kind")

    reg = registry or AttentionKindRegistry.load_default()
    if isinstance(binding, Mapping):
        resolved_binding = copy.deepcopy(dict(binding))
        if target_actor and not resolved_binding.get("target_actor"):
            resolved_binding["target_actor"] = target_actor
    else:
        resolved_binding = reg.resolve_binding(binding, kind=kind_str, target_actor=target_actor)

    ts: str | float = _now_iso() if time is None else time
    region_copy = copy.deepcopy(dict(region))
    effective_crop = copy.deepcopy(dict(crop_box)) if crop_box is not None else copy.deepcopy(region_copy.get("box"))

    row: dict[str, Any] = {
        "id": _new_id("attn"),
        "actor": actor_str,
        "kind": kind_str,
        "region": region_copy,
        "time": ts,
        "crop_box": effective_crop,
        "binding": resolved_binding,
        "target_actor": resolved_binding.get("target_actor"),
    }
    if ocr_anchor is not None:
        row["ocr_anchor"] = copy.deepcopy(dict(ocr_anchor))
    if context_anchor is not None:
        row["context_anchor"] = copy.deepcopy(dict(context_anchor))
    if question is not None:
        row["question"] = str(question)
    if mark_id is not None:
        row["mark_id"] = str(mark_id)
    if layer_path is not None:
        row["layer_path"] = str(layer_path)
    if side_card_anchor is not None:
        row["side_card_anchor"] = copy.deepcopy(dict(side_card_anchor))
    if metadata:
        row["metadata"] = copy.deepcopy(dict(metadata))
    return row


def attention_from_mark(
    mark: Mapping[str, Any],
    *,
    actor: str | None = None,
    kind: str | None = None,
    surface: Mapping[str, Any] | None = None,
    target_actor: str | None = None,
    binding: str | None = None,
    ocr_tokens: Sequence[Mapping[str, Any]] | None = None,
    context_anchor: Mapping[str, Any] | None = None,
    question: str | None = None,
    time: str | float | None = None,
    layer_path: str | None = None,
    registry: AttentionKindRegistry | None = None,
) -> dict[str, Any]:
    """Turn a circle, lasso, underline, box, or canonical MarkOperationRecord into a full
    attention row with crop coordinates, OCR/context anchor, and target actor binding."""
    reg = registry or AttentionKindRegistry.load_default()
    resolved_actor = str(actor or mark.get("made_by") or mark.get("by") or "").strip()
    if not resolved_actor:
        raise ValueError("attention_from_mark requires actor or mark['made_by']")
    resolved_kind = str(kind or infer_mark_kind(mark)).strip()

    surface_size: tuple[float, float] | None = None
    if surface is not None:
        if "display_width" in surface and "display_height" in surface:
            surface_size = (float(surface["display_width"]), float(surface["display_height"]))
        elif "surface_size" in surface and isinstance(surface["surface_size"], (list, tuple)):
            surface_size = (float(surface["surface_size"][0]), float(surface["surface_size"][1]))
        elif "page_width" in surface and "page_height" in surface:
            surface_size = (float(surface["page_width"]), float(surface["page_height"]))

    geom = compute_mark_bbox(mark, kind=resolved_kind, surface_size=surface_size, registry=reg)
    bbox = geom["bbox"]
    crop_box = geom["crop_box"]

    # Build surface-typed region according to caller surface descriptor
    space = str((surface or {}).get("space") or "display")
    if space == "window" and surface and "window_frame" in surface:
        region = make_window_region(
            bbox,
            window_id=str(surface.get("window_id") or "window:active"),
            window_frame=surface["window_frame"],
            display_id=surface.get("display_id"),
        )
    elif space == "video_frame" and surface:
        region = make_video_frame_region(
            bbox,
            media_id=str(surface.get("media_id") or "media:active"),
            time_ms=surface.get("time_ms", 0),
            frame_index=surface.get("frame_index"),
            fps=surface.get("fps"),
            duration_ms=surface.get("duration_ms"),
        )
    elif space == "pdf_page" and surface:
        region = make_pdf_page_region(
            bbox,
            document_id=str(surface.get("document_id") or "doc:active"),
            page_number=int(surface.get("page_number", 1)),
            page_width=surface.get("page_width"),
            page_height=surface.get("page_height"),
        )
    elif space == "phone_surface" and surface and "mirror_rect" in surface and "phone_size" in surface:
        ps = surface["phone_size"]
        phone_dims = (
            (float(ps["width"]), float(ps["height"])) if isinstance(ps, Mapping) else (float(ps[0]), float(ps[1]))
        )
        region = make_phone_surface_region(
            bbox,
            device_id=str(surface.get("device_id") or "device:phone"),
            mirror_rect=surface["mirror_rect"],
            phone_size=phone_dims,
            rotation_deg=int(surface.get("rotation_deg", 0)),
        )
    else:
        region = make_display_region(
            bbox,
            display_id=str((surface or {}).get("display_id") or "display:primary"),
            origin_x=float((surface or {}).get("origin_x", 0.0)),
            origin_y=float((surface or {}).get("origin_y", 0.0)),
            display_width=(surface or {}).get("display_width"),
            display_height=(surface or {}).get("display_height"),
            scale_factor=float((surface or {}).get("scale_factor", 1.0)),
            coordinates_are_global=bool((surface or {}).get("coordinates_are_global", False)),
        )

    ocr_anchor = extract_ocr_anchor(crop_box, ocr_tokens)
    ctx = copy.deepcopy(dict(context_anchor)) if context_anchor is not None else {}
    ctx.setdefault("centroid", {"x": geom["cx"], "y": geom["cy"]})
    ctx.setdefault("point_count", geom["point_count"])
    ctx.setdefault("space", region["space"])
    if ocr_anchor["text"] and "text" not in ctx:
        ctx["text"] = ocr_anchor["text"]

    return build_attention_row(
        actor=resolved_actor,
        kind=resolved_kind,
        region=region,
        time=time,
        crop_box=crop_box,
        ocr_anchor=ocr_anchor,
        context_anchor=ctx,
        target_actor=target_actor,
        binding=binding,
        question=question,
        mark_id=str(mark.get("id")) if mark.get("id") else None,
        layer_path=layer_path or mark.get("layer_path"),
        side_card_anchor=geom["side_card_anchor"],
        metadata={"engine": geom["engine"]},
        registry=reg,
    )


class AttentionRegionLedger:
    """Append-only attention ledger enforcing strict per-actor row isolation (`ledger:attention:014`).

    Concurrent attention events from distinct actors — even with identical
    coordinates and identical timestamps — are ALWAYS recorded as separate rows
    and NEVER merged.
    """

    def __init__(
        self,
        *,
        registry: AttentionKindRegistry | None = None,
        store_path: str | Path | None = None,
    ) -> None:
        self.registry = registry or AttentionKindRegistry.load_default()
        self.store_path = Path(store_path) if store_path is not None else None
        self._rows: list[dict[str, Any]] = []
        if self.store_path is not None and self.store_path.exists():
            self._load()

    def _load(self) -> None:
        assert self.store_path is not None
        for line in self.store_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
                if isinstance(obj, dict):
                    self._rows.append(obj)
            except json.JSONDecodeError:
                continue

    def _persist(self, row: Mapping[str, Any]) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        with self.store_path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, separators=(",", ":"), ensure_ascii=False) + "\n")

    def append(self, row: Mapping[str, Any]) -> dict[str, Any]:
        """Append an attention row without merging across actors."""
        if not row.get("actor") or not row.get("kind") or not isinstance(row.get("region"), Mapping):
            raise ValueError("attention row must carry non-empty actor, kind, and region")
        stored = copy.deepcopy(dict(row))
        if not stored.get("id") or any(r.get("id") == stored["id"] for r in self._rows):
            stored["id"] = _new_id("attn")
        stored.setdefault("time", _now_iso())
        stored["sequence"] = len(self._rows) + 1
        self._rows.append(stored)
        self._persist(stored)
        return copy.deepcopy(stored)

    def record_mark(
        self,
        mark: Mapping[str, Any],
        *,
        actor: str | None = None,
        kind: str | None = None,
        surface: Mapping[str, Any] | None = None,
        target_actor: str | None = None,
        binding: str | None = None,
        ocr_tokens: Sequence[Mapping[str, Any]] | None = None,
        context_anchor: Mapping[str, Any] | None = None,
        question: str | None = None,
        time: str | float | None = None,
        layer_path: str | None = None,
    ) -> dict[str, Any]:
        row = attention_from_mark(
            mark,
            actor=actor,
            kind=kind,
            surface=surface,
            target_actor=target_actor,
            binding=binding,
            ocr_tokens=ocr_tokens,
            context_anchor=context_anchor,
            question=question,
            time=time,
            layer_path=layer_path,
            registry=self.registry,
        )
        return self.append(row)

    def list_rows(
        self,
        *,
        actor: str | None = None,
        kind: str | None = None,
        target_actor: str | None = None,
        binding_name: str | None = None,
        space: str | None = None,
    ) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for r in self._rows:
            if actor is not None and r.get("actor") != actor:
                continue
            if kind is not None and r.get("kind") != kind:
                continue
            if target_actor is not None and r.get("target_actor") != target_actor:
                continue
            if binding_name is not None and (r.get("binding") or {}).get("name") != binding_name:
                continue
            if space is not None and (r.get("region") or {}).get("space") != space:
                continue
            out.append(copy.deepcopy(r))
        return out

    def actors(self) -> list[str]:
        seen: list[str] = []
        for r in self._rows:
            a = str(r.get("actor") or "")
            if a and a not in seen:
                seen.append(a)
        return seen


__all__ = [
    "AttentionKindRegistry",
    "AttentionRegionLedger",
    "DEFAULT_ATTENTION_DATA_PATH",
    "attention_from_mark",
    "build_attention_row",
    "compute_mark_bbox",
    "extract_ocr_anchor",
    "follow_window_move",
    "infer_mark_kind",
    "load_attention_data",
    "make_display_region",
    "make_pdf_page_region",
    "make_phone_surface_region",
    "make_video_frame_region",
    "make_window_region",
    "resolve_display_for_point",
]
