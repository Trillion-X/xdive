"""Thin glue wiring canonical tools/capture-the-screen (backed by native Rust frame-diff-engine) into xdive."""

from __future__ import annotations

import importlib
import os
import sys
from pathlib import Path
from typing import Any

from PIL import Image

from . import tools_root

_TOOL_NAME = "capture-the-screen"
_POLICY_MARKER = Path("do-work") / "capture_the_screen" / "policy.py"
_POLICY_DATA_REL = Path("read-data") / "capture-policy.json"
_RELOADABLE_SUBMODULES = (
    "capture_the_screen._rust_bridge",
    "capture_the_screen.policy",
    "capture_the_screen.ring_buffer",
    "capture_the_screen.capturer",
)


def capture_tool_root(*, require_policy: bool = True) -> Path:
    """Locate canonical tools/capture-the-screen via tools_root or XDIVE_TOOL_REGISTRY."""
    env_reg = os.environ.get("XDIVE_TOOL_REGISTRY")
    bundled = tools_root.root() / _TOOL_NAME
    candidates: list[Path] = []
    if env_reg:
        candidates.append(Path(env_reg) / "tools" / _TOOL_NAME)
    candidates.append(bundled)
    if not env_reg:
        candidates.append(Path.home() / "dev" / "tool-registry" / "tools" / _TOOL_NAME)
    for root in candidates:
        if require_policy:
            if (root / _POLICY_MARKER).is_file():
                return root.resolve()
        elif (root / "do-work" / "capture_the_screen").is_dir():
            return root.resolve()
    raise FileNotFoundError(f"canonical {_TOOL_NAME} tool not found in: {', '.join(str(c) for c in candidates)}")


def policy_path() -> Path:
    path = capture_tool_root(require_policy=True) / _POLICY_DATA_REL
    if not path.is_file():
        raise FileNotFoundError(f"canonical capture-policy.json not found at {path}")
    return path


def ensure_canonical_capture_tool() -> Path:
    root = capture_tool_root(require_policy=True)
    do_work = str(root / "do-work")
    pkg_dir = str(root / "do-work" / "capture_the_screen")
    if do_work in sys.path:
        if sys.path[0] != do_work:
            sys.path.remove(do_work)
            sys.path.insert(0, do_work)
    else:
        sys.path.insert(0, do_work)

    pkg = sys.modules.get("capture_the_screen")
    if pkg is not None:
        pkg_path = list(getattr(pkg, "__path__", []))
        if not pkg_path or pkg_path[0] != pkg_dir:
            if pkg_dir in pkg.__path__:
                pkg.__path__.remove(pkg_dir)
            pkg.__path__.insert(0, pkg_dir)
            for sub in _RELOADABLE_SUBMODULES:
                mod = sys.modules.get(sub)
                mod_file = getattr(mod, "__file__", "") if mod is not None else ""
                if mod is not None and not str(mod_file).startswith(pkg_dir):
                    del sys.modules[sub]
    return root


def policy_module() -> Any:
    ensure_canonical_capture_tool()
    return importlib.import_module("capture_the_screen.policy")


def ring_buffer_module() -> Any:
    ensure_canonical_capture_tool()
    return importlib.import_module("capture_the_screen.ring_buffer")


def capturer_module() -> Any:
    ensure_canonical_capture_tool()
    return importlib.import_module("capture_the_screen.capturer")


def load_capture_policy(path: Path | str | None = None) -> dict[str, Any]:
    return policy_module().load_capture_policy(path)


def select_resolution(*args: Any, **kwargs: Any) -> Any:
    return policy_module().select_resolution(*args, **kwargs)


def select_max_edge(*args: Any, **kwargs: Any) -> int:
    return policy_module().select_max_edge(*args, **kwargs)


def normalized_point(x: float, y: float) -> Any:
    return policy_module().NormalizedPoint(x, y)


def normalized_box(x1: float, y1: float, x2: float, y2: float) -> Any:
    return policy_module().NormalizedBox(x1, y1, x2, y2)


def make_coordinate_mapper(policy: dict[str, Any] | None = None) -> Any:
    return policy_module().CoordinateMapper(policy=policy)


def make_click_retry_policy(policy: dict[str, Any] | None = None) -> Any:
    return policy_module().ClickRetryPolicy(policy=policy)


def make_changed_frame_ring(*args: Any, **kwargs: Any) -> Any:
    return ring_buffer_module().ChangedFrameRingBuffer(*args, **kwargs)


def measure_change(prev_thumb: Image.Image | None, curr_thumb: Image.Image, **kwargs: Any) -> Any:
    return ring_buffer_module().measure_change(prev_thumb, curr_thumb, **kwargs)


DuplexFrameBridge = ring_buffer_module().DuplexFrameBridge

__all__ = [
    "DuplexFrameBridge",
    "capture_tool_root",
    "capturer_module",
    "ensure_canonical_capture_tool",
    "load_capture_policy",
    "make_changed_frame_ring",
    "make_click_retry_policy",
    "make_coordinate_mapper",
    "measure_change",
    "normalized_box",
    "normalized_point",
    "policy_module",
    "policy_path",
    "ring_buffer_module",
    "select_max_edge",
    "select_resolution",
]
