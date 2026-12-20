"""V73 1c/2f: 3D model as a screen-layer item kind, reading canonical open BUDAG DATA from
``read-data/item-kinds.json`` (``model-3d``) and ``read-data/model3d-item-policy.json``.

Validates binary/JSON 3D asset headers (.glb, .gltf, .usdz, .vrm), enforces LOD triangle/byte/texture budgets,
and builds screen-layer item payloads & normalized viewport bounding projections with zero GPU calls.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import struct
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "model3d-item-policy.json"
DEFAULT_ITEM_KINDS_PATH = _TOOL_ROOT / "read-data" / "item-kinds.json"
_CACHE: dict[str, tuple[Path, float, dict[str, Any]]] = {}


class Model3DValidationError(ValueError):
    """Raised when a 3D model item violates format magic bytes, extension, or LOD budget constraints."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


def _load_json_cached(key: str, path: Path) -> dict[str, Any]:
    mtime = path.stat().st_mtime
    hit = _CACHE.get(key)
    if hit is not None and hit[0] == path and hit[1] == mtime:
        return hit[2]
    data = json.loads(path.read_text(encoding="utf-8"))
    _CACHE[key] = (path, mtime, data)
    return data


def load_model3d_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    return _load_json_cached("policy", Path(path) if path is not None else DEFAULT_POLICY_PATH)


def resolve_model3d_item_kind(item_kinds_path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    """Read the canonical ``model-3d`` row directly from ``read-data/item-kinds.json``."""
    data = _load_json_cached("item_kinds", Path(item_kinds_path) if item_kinds_path is not None else DEFAULT_ITEM_KINDS_PATH)
    for row in data.get("kinds", []):
        if row.get("kind") == "model-3d":
            return row
    raise KeyError("Canonical 'model-3d' item kind not found in item-kinds.json")


def inspect_model_header(
    file_path: str | os.PathLike[str],
    *,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate format extension, binary magic header (glTF/GLB/VRM or ZIP/USDZ), and SHA-256 identity."""
    cfg = policy if policy is not None else load_model3d_policy()
    p = Path(file_path)
    ext = p.suffix.casefold()
    formats = cfg["supported_formats"]
    if ext not in formats:
        raise Model3DValidationError("unsupported_extension", f"Unsupported 3D model extension {ext!r}")
    if not p.is_file():
        raise Model3DValidationError("missing_asset", f"3D model file not found: {p}")

    raw = p.read_bytes()
    fmt = formats[ext]
    expected_magic = fmt.get("magic_hex")
    gltf_version: int | None = None

    if expected_magic is not None:
        magic_bytes = bytes.fromhex(expected_magic)
        if not raw.startswith(magic_bytes):
            raise Model3DValidationError(
                "invalid_magic_header",
                f"File {p.name} does not start with expected {ext} magic bytes {expected_magic}",
            )
        if ext in (".glb", ".vrm"):
            if len(raw) < 12:
                raise Model3DValidationError("truncated_glb_header", "GLB/VRM header shorter than 12 bytes")
            _, version, declared_len = struct.unpack("<4sII", raw[:12])
            gltf_version = int(version)
            if gltf_version != 2:
                raise Model3DValidationError("unsupported_gltf_version", f"Expected glTF v2, got v{gltf_version}")
            if declared_len != len(raw):
                raise Model3DValidationError(
                    "glb_length_mismatch",
                    f"GLB declared length {declared_len} != actual file bytes {len(raw)}",
                )
    else:
        try:
            doc = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise Model3DValidationError("invalid_gltf_json", f"Invalid glTF JSON: {exc}") from exc
        if not isinstance(doc, dict) or "asset" not in doc:
            raise Model3DValidationError("invalid_gltf_schema", "glTF JSON must contain an 'asset' object")
        gltf_version = 2

    return {
        "extension": ext,
        "mime": fmt["mime"],
        "stage_renderer": fmt["stage_renderer"],
        "byte_size": len(raw),
        "gltf_version": gltf_version,
        "sha256": hashlib.sha256(raw).hexdigest(),
    }


def validate_lod_budget(
    *,
    tier: str,
    triangles: int,
    byte_size: int,
    max_texture_px: int = 1024,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    cfg = policy if policy is not None else load_model3d_policy()
    budgets = cfg["lod_budgets"]
    if tier not in budgets:
        raise Model3DValidationError("unknown_lod_tier", f"Unknown LOD tier {tier!r}")
    b = budgets[tier]
    if triangles > int(b["max_triangles"]):
        raise Model3DValidationError("triangle_budget_exceeded", f"triangles {triangles} > {b['max_triangles']} ({tier})")
    if byte_size > int(b["max_file_bytes"]):
        raise Model3DValidationError("byte_budget_exceeded", f"bytes {byte_size} > {b['max_file_bytes']} ({tier})")
    if max_texture_px > int(b["max_texture_px"]):
        raise Model3DValidationError("texture_budget_exceeded", f"texture {max_texture_px}px > {b['max_texture_px']}px ({tier})")
    return {"passed": True, "tier": tier, "triangles": triangles, "byte_size": byte_size, "max_texture_px": max_texture_px}


def project_to_layer_rect(
    *,
    bounds_extents_m: tuple[float, float, float],
    scale: tuple[float, float, float] = (1.0, 1.0, 1.0),
    viewport_px: tuple[int, int] = (1920, 1080),
    anchor_norm: tuple[float, float] = (0.5, 0.5),
    policy: dict[str, Any] | None = None,
) -> dict[str, float]:
    """Project a 3D bounding box into a clamped screen-layer pixel rectangle using open DATA camera defaults."""
    cam = (policy if policy is not None else load_model3d_policy())["default_camera"]
    fov_rad = math.radians(float(cam["fov_deg"]))
    dist = max(float(cam["near_m"]), float(cam["distance_m"]))
    visible_h_m = 2.0 * dist * math.tan(fov_rad * 0.5)
    vw, vh = float(viewport_px[0]), float(viewport_px[1])
    px_per_m = vh / max(visible_h_m, 1e-6)

    w_px = min(vw, max(48.0, float(bounds_extents_m[0]) * float(scale[0]) * px_per_m))
    h_px = min(vh, max(48.0, float(bounds_extents_m[1]) * float(scale[1]) * px_per_m))
    x_px = max(0.0, min(vw - w_px, float(anchor_norm[0]) * vw - w_px * 0.5))
    y_px = max(0.0, min(vh - h_px, float(anchor_norm[1]) * vh - h_px * 0.5))
    return {
        "x": round(x_px, 2),
        "y": round(y_px, 2),
        "width": round(w_px, 2),
        "height": round(h_px, 2),
    }


def build_model3d_screen_layer_item(
    *,
    item_id: str,
    title: str,
    file_path: str | os.PathLike[str],
    made_by: str,
    triangles: int,
    max_texture_px: int = 1024,
    lod_tier: str = "overlay_card",
    bounds_extents_m: tuple[float, float, float] = (0.8, 1.6, 0.6),
    anchor_norm: tuple[float, float] = (0.5, 0.5),
    viewport_px: tuple[int, int] = (1920, 1080),
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a validated canonical ``model-3d`` screen-layer item descriptor ready for layer placement."""
    cfg = policy if policy is not None else load_model3d_policy()
    kind_row = resolve_model3d_item_kind()
    header = inspect_model_header(file_path, policy=cfg)
    lod = validate_lod_budget(
        tier=lod_tier,
        triangles=triangles,
        byte_size=header["byte_size"],
        max_texture_px=max_texture_px,
        policy=cfg,
    )
    rect = project_to_layer_rect(
        bounds_extents_m=bounds_extents_m,
        viewport_px=viewport_px,
        anchor_norm=anchor_norm,
        policy=cfg,
    )
    return {
        "id": str(item_id),
        "kind": kind_row["kind"],
        "ledger_id": kind_row.get("ledger_id"),
        "renderer_owner": kind_row["renderer_owner"],
        "a2ui_component": kind_row.get("a2ui_component"),
        "stage_renderer": header["stage_renderer"],
        "title": str(title),
        "made_by": str(made_by),
        "asset": {
            "path": str(Path(file_path)),
            "extension": header["extension"],
            "mime": header["mime"],
            "byte_size": header["byte_size"],
            "sha256": header["sha256"],
            "gltf_version": header["gltf_version"],
        },
        "lod": lod,
        "transform": cfg["default_transform"],
        "layer_rect": rect,
    }
