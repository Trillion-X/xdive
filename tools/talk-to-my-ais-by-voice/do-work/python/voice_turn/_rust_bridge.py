"""Thin ctypes bridge to native arm64 Rust engines:
- Canonical `libaction_gate` (`tools/check-an-action-before-an-ai-takes-it/do-work/rust/target/release`)
  for Decide-Once compiled auto-approve policy evaluation (`auto_approve_compile_json`,
  `auto_approve_evaluate_json`, `auto_approve_op_json`), falling back cleanly to `libturn_router`
  only if `libaction_gate` is not yet built.
- `libturn_router` (`tools/talk-to-my-ais-by-voice/do-work/rust/target/release`) for
  `turn_router_route_json`, `turn_router_dispatch_json`, `placed_items_op_json`, and `live_ring_op_json`.
"""

from __future__ import annotations

import ctypes
import json
import sys
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[3]
_TOOLS_DIR = _TOOL_ROOT.parent
_RUST_RELEASE_DIR = _TOOL_ROOT / "do-work" / "rust" / "target" / "release"
_ACTION_GATE_RELEASE_DIR = (
    _TOOLS_DIR / "check-an-action-before-an-ai-takes-it" / "do-work" / "rust" / "target" / "release"
)
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_LIB: Any = None
_ACTION_GATE_LIB: Any = None

_EXPORTED_JSON_FNS = (
    "turn_router_route_json",
    "turn_router_dispatch_json",
    "policy_compile_json",
    "policy_evaluate_json",
    "policy_op_json",
    "placed_items_op_json",
    "live_ring_op_json",
)

_ACTION_GATE_POLICY_FNS = (
    "auto_approve_compile_json",
    "auto_approve_evaluate_json",
    "auto_approve_op_json",
)


def library_path() -> Path:
    return _RUST_RELEASE_DIR / f"{_LIB_PREFIX}turn_router.{_LIB_EXT}"


def action_gate_library_path() -> Path:
    return _ACTION_GATE_RELEASE_DIR / f"{_LIB_PREFIX}action_gate.{_LIB_EXT}"


def policy_library_path() -> Path:
    """Return the active canonical dylib backing Decide-Once auto-approve policy ops."""
    if _load_action_gate_lib() is not None:
        return action_gate_library_path()
    return library_path()


def _load_action_gate_lib() -> Any:
    global _ACTION_GATE_LIB
    if _ACTION_GATE_LIB is not None:
        return _ACTION_GATE_LIB if _ACTION_GATE_LIB is not False else None
    path = action_gate_library_path()
    if not path.is_file():
        _ACTION_GATE_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(path))
        for fn in _ACTION_GATE_POLICY_FNS:
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.action_gate_free_string.argtypes = [ctypes.c_void_p]
        lib.action_gate_free_string.restype = None
        _ACTION_GATE_LIB = lib
        return lib
    except (OSError, AttributeError):
        _ACTION_GATE_LIB = False
        return None


def _load_lib() -> Any:
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    path = library_path()
    if not path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(path))
        for fn in _EXPORTED_JSON_FNS:
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.turn_router_free_string.argtypes = [ctypes.c_void_p]
        lib.turn_router_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def is_loaded() -> bool:
    return _load_lib() is not None


def _call_lib_json(lib: Any, free_fn_name: str, fn_name: str, payload: Any) -> dict[str, Any]:
    encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    ptr = getattr(lib, fn_name)(encoded)
    if not ptr:
        raise RuntimeError(f"{fn_name} returned null")
    try:
        raw = ctypes.string_at(ptr).decode("utf-8")
    finally:
        getattr(lib, free_fn_name)(ptr)
    parsed = json.loads(raw)
    if not isinstance(parsed, dict):
        raise ValueError(f"{fn_name} returned non-object JSON")
    return parsed


def call_json(fn_name: str, payload: Any) -> dict[str, Any]:
    lib = _load_lib()
    if lib is None:
        raise RuntimeError(f"native Rust library not built at {library_path()}; run cargo build --release")
    return _call_lib_json(lib, "turn_router_free_string", fn_name, payload)


def _call_policy_json(action_gate_fn: str, fallback_turn_router_fn: str, payload: Any) -> dict[str, Any]:
    gate_lib = _load_action_gate_lib()
    if gate_lib is not None:
        return _call_lib_json(gate_lib, "action_gate_free_string", action_gate_fn, payload)
    return call_json(fallback_turn_router_fn, payload)


def compile_policy(rules_or_path: list[dict[str, Any]] | dict[str, Any] | Path | str) -> dict[str, Any]:
    """Compile open DATA auto-approve rules once in canonical `libaction_gate` (fallback: `libturn_router`)."""
    if isinstance(rules_or_path, (str, Path)):
        raw = json.loads(Path(rules_or_path).read_text(encoding="utf-8"))
    else:
        raw = rules_or_path
    return _call_policy_json("auto_approve_compile_json", "policy_compile_json", raw)


def evaluate_policy(
    action: dict[str, Any],
    *,
    policy_id: str | None = None,
    rules: list[dict[str, Any]] | dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Evaluate one open action descriptor against a compiled `policy_id` or inline `rules`."""
    payload: dict[str, Any] = {"action": action}
    if policy_id:
        payload["policy_id"] = policy_id
    if rules is not None:
        payload["rules"] = rules
    return _call_policy_json("auto_approve_evaluate_json", "policy_evaluate_json", payload)


def policy_op(op: str, **kwargs: Any) -> dict[str, Any]:
    return _call_policy_json("auto_approve_op_json", "policy_op_json", {"op": op, **kwargs})


def placed_items_op(
    op: str,
    items: list[dict[str, Any]] | None = None,
    arg: dict[str, Any] | None = None,
    *,
    config: dict[str, Any] | None = None,
    now_iso: str | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {"op": op, "items": items if items is not None else [], "arg": arg or {}}
    if config is not None:
        payload["config"] = config
    if now_iso is not None:
        payload["now_iso"] = now_iso
    return call_json("placed_items_op_json", payload)


def live_ring_op(op: str, *, ring_id: str | None = None, **kwargs: Any) -> dict[str, Any]:
    payload: dict[str, Any] = {"op": op, **kwargs}
    if ring_id is not None:
        payload["ring_id"] = ring_id
    return call_json("live_ring_op_json", payload)
