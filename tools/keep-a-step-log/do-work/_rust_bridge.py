"""Thin ctypes bridge to native arm64 `libstep_log_engine` (`do-work/rust`)."""

from __future__ import annotations

import ctypes
import json
import sys
from pathlib import Path
from typing import Any

_RUST_RELEASE_DIR = Path(__file__).resolve().parent / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_LIB: Any = None


def _load_lib():
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = _RUST_RELEASE_DIR / f"{_LIB_PREFIX}step_log_engine.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in (
            "step_log_append_json",
            "step_log_read_day_json",
            "step_log_sql_lit_json",
            "step_log_event_append_json",
            "step_log_event_load_json",
            "step_log_reduce_presence_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.step_log_free_string.argtypes = [ctypes.c_void_p]
        lib.step_log_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def is_loaded() -> bool:
    return _load_lib() is not None


def call_json(fn_name: str, payload: dict[str, Any]) -> dict[str, Any] | None:
    lib = _load_lib()
    if lib is None:
        return None
    encoded = json.dumps(payload, ensure_ascii=False, default=str).encode("utf-8")
    ptr = getattr(lib, fn_name)(encoded)
    if not ptr:
        return None
    try:
        raw = ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.step_log_free_string(ptr)
    parsed = json.loads(raw)
    return parsed if isinstance(parsed, dict) else None
