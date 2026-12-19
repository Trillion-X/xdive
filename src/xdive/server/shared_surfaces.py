"""Thin glue adapter routing all xdive sharing through canonical `tools/share-anything`.

Single canonical owner: `tools/share-anything/`
- Grants, presets + custom N x N actor/group/scope rules, share links, BLAKE3 key digests,
  expiry, and instant revocation (`do-work/share-anything.mjs`, `read-data/share-label.mjs`,
  `read-data/share-anything.json`, `do-work/share_runtime.py`).
- Live WebRTC P2P screen/surface signaling, pixel-locked coordinate mapping, and fail-closed
  overlay bridging (`do-work/signal_server.mjs`, `do-work/surface_room.mjs`,
  `do-work/surface_coords.py`, `do-work/capture_bridge.py`, `read-data/surface-policies.json`).
"""

from __future__ import annotations

import importlib.util
import os
import sys
from pathlib import Path
from typing import Any

from .. import tools_root

_SHARE_TOOL_NAME = "share-anything"
_COORDS_REL = Path("do-work") / "surface_coords.py"
_BRIDGE_REL = Path("do-work") / "capture_bridge.py"
_SIGNAL_REL = Path("do-work") / "signal_server.mjs"
_POLICIES_REL = Path("read-data") / "surface-policies.json"
_SHARE_MJS_REL = Path("do-work") / "share-anything.mjs"
_SHARE_LABEL_REL = Path("read-data") / "share-label.mjs"
_RUNTIME_REL = Path("do-work") / "share_runtime.py"

_REQUIRED_FILES = (
    _SHARE_MJS_REL,
    _SHARE_LABEL_REL,
    _RUNTIME_REL,
    _COORDS_REL,
    _BRIDGE_REL,
    _SIGNAL_REL,
    _POLICIES_REL,
)
_MODULE_CACHE: dict[tuple[str, str], Any] = {}


def share_anything_tool_root() -> Path:
    """Locate canonical `tools/share-anything` via XDIVE_TOOL_REGISTRY or tools_root."""
    env_reg = os.environ.get("XDIVE_TOOL_REGISTRY") or os.environ.get("TOOL_REGISTRY_DIR")
    bundled = tools_root.root() / _SHARE_TOOL_NAME
    candidates: list[Path] = []
    if env_reg:
        candidates.append(Path(env_reg) / "tools" / _SHARE_TOOL_NAME)
    candidates.append(bundled)
    if not env_reg:
        candidates.append(Path.home() / "dev" / "tool-registry" / "tools" / _SHARE_TOOL_NAME)

    for root in candidates:
        if all((root / rel).is_file() for rel in _REQUIRED_FILES):
            return root.resolve()

    searched = ", ".join(str(c) for c in candidates)
    raise FileNotFoundError(f"canonical {_SHARE_TOOL_NAME} tool not found in: {searched}")


def surface_tool_root() -> Path:
    """Compatibility alias returning the single canonical `tools/share-anything` root."""
    return share_anything_tool_root()


def _load_canonical(name: str, rel: Path) -> Any:
    root = share_anything_tool_root()
    path = (root / rel).resolve()
    cache_key = (name, str(path))
    cached = _MODULE_CACHE.get(cache_key)
    if cached is not None:
        return cached
    do_work = str((root / "do-work").resolve())
    if do_work not in sys.path:
        sys.path.insert(0, do_work)
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise FileNotFoundError(f"cannot load canonical module {name} from {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except Exception:
        sys.modules.pop(name, None)
        raise
    _MODULE_CACHE[cache_key] = module
    return module


def _runtime() -> Any:
    surface_coords_module()
    capture_bridge_module()
    return _load_canonical("xdive_canonical_share_runtime", _RUNTIME_REL)


def surface_coords_module() -> Any:
    """Import canonical `tools/share-anything/do-work/surface_coords.py`."""
    return _load_canonical("xdive_canonical_surface_coords", _COORDS_REL)


def capture_bridge_module() -> Any:
    """Import canonical `tools/share-anything/do-work/capture_bridge.py`."""
    surface_coords_module()
    return _load_canonical("xdive_canonical_capture_bridge", _BRIDGE_REL)


def signal_server_path() -> Path:
    """Return path to canonical `tools/share-anything/do-work/signal_server.mjs`."""
    return (share_anything_tool_root() / _SIGNAL_REL).resolve()


def surface_policies_path() -> Path:
    """Return path to canonical `tools/share-anything/read-data/surface-policies.json`."""
    return (share_anything_tool_root() / _POLICIES_REL).resolve()


def share_label_for_target(target_type: str, target_id: str) -> dict[str, Any]:
    """Compute canonical `{label, grant, reach}` via `tools/share-anything/read-data/share-label.mjs`."""
    return _runtime().share_label_for_target(target_type, target_id, tool_root=share_anything_tool_root())


def preset_capabilities(preset: str) -> list[str]:
    """Resolve a DATA-defined ACL preset via `tools/share-anything/read-data/surface-policies.json`."""
    return _runtime().preset_capabilities(preset, surface_policies_path())


class ShareAnythingStore:
    """Thin glue constructing canonical `tools/share-anything` `ShareAnythingStore`."""

    def __new__(cls, store_path: str | Path | None = None) -> Any:
        return _runtime().ShareAnythingStore(store_path, tool_root=share_anything_tool_root())


class SharedSurfaceSession:
    """Thin glue constructing canonical `tools/share-anything` `SharedSurfaceSession`."""

    def __new__(cls, *, grants_store_path: str | Path | None = None) -> Any:
        return _runtime().SharedSurfaceSession(
            grants_store_path=grants_store_path,
            tool_root=share_anything_tool_root(),
        )


__all__ = [
    "ShareAnythingStore",
    "SharedSurfaceSession",
    "capture_bridge_module",
    "preset_capabilities",
    "share_anything_tool_root",
    "share_label_for_target",
    "signal_server_path",
    "surface_coords_module",
    "surface_policies_path",
    "surface_tool_root",
]
