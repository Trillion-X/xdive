"""Thin ctypes bridge to native arm64 `libspace_layer_engine` (`do-work/rust`)."""

from __future__ import annotations

import ctypes
import json
import sys
from pathlib import Path
from typing import Any

_RUST_RELEASE_DIR = Path(__file__).resolve().parent / "rust" / "target" / "release"
_POLICY_PATH = Path(__file__).resolve().parent.parent / "read-data" / "space-layer-policy.json"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_LIB: Any = None
_POLICY_CACHE: dict[str, Any] | None = None


def load_policy() -> dict[str, Any]:
    global _POLICY_CACHE
    if _POLICY_CACHE is None:
        _POLICY_CACHE = json.loads(_POLICY_PATH.read_text(encoding="utf-8"))
    return _POLICY_CACHE


def _load_lib():
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = _RUST_RELEASE_DIR / f"{_LIB_PREFIX}space_layer_engine.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        lib.space_layer_identity_raw.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
        lib.space_layer_identity_raw.restype = ctypes.c_void_p
        for fn in (
            "space_layer_member_now_json",
            "space_layer_filter_layers_json",
            "space_layer_merge_lww_json",
            "space_layer_cursor_algebra_json",
            "space_layer_algebra_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.space_layer_free_string.argtypes = [ctypes.c_void_p]
        lib.space_layer_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def is_loaded() -> bool:
    return _load_lib() is not None


def identity_raw(data: bytes, prefix: str = "1f:") -> str | None:
    lib = _load_lib()
    if lib is None:
        return None
    ptr = lib.space_layer_identity_raw(data, len(data), prefix.encode("utf-8"))
    if not ptr:
        return None
    try:
        return ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.space_layer_free_string(ptr)


def call_json(fn_name: str, payload: dict[str, Any]) -> dict[str, Any] | None:
    lib = _load_lib()
    if lib is None:
        return None
    encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    ptr = getattr(lib, fn_name)(encoded)
    if not ptr:
        return None
    try:
        raw = ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.space_layer_free_string(ptr)
    parsed = json.loads(raw)
    return parsed if isinstance(parsed, dict) else None
