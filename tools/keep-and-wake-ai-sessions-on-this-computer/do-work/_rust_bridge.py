"""Thin ctypes bridge to native arm64 `libwake_hearing_engine` (`do-work/rust`)."""

from __future__ import annotations

import ctypes
import json
import sys
from pathlib import Path
from typing import Any

_RUST_RELEASE_DIR = Path(__file__).resolve().parent / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_BIN_EXT = ".exe" if sys.platform == "win32" else ""
_RUST_LIB: Any = None


def dylib_path() -> Path:
    return _RUST_RELEASE_DIR / f"{_LIB_PREFIX}wake_hearing_engine.{_LIB_EXT}"


def binary_path() -> Path:
    return _RUST_RELEASE_DIR / f"wake-hearing-engine{_BIN_EXT}"


def _load_lib():
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = dylib_path()
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in ("wake_mailbox_op_json", "hearing_roster_op_json"):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.wake_hearing_free_string.argtypes = [ctypes.c_void_p]
        lib.wake_hearing_free_string.restype = None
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
        lib.wake_hearing_free_string(ptr)
    parsed = json.loads(raw)
    return parsed if isinstance(parsed, dict) else None


def mailbox_op(op: str, **kwargs: Any) -> dict[str, Any]:
    res = call_json("wake_mailbox_op_json", {"op": op, **kwargs})
    if res is None:
        raise RuntimeError(f"libwake_hearing_engine not loaded at {dylib_path()}")
    return res


def hearing_op(op: str, **kwargs: Any) -> dict[str, Any]:
    res = call_json("hearing_roster_op_json", {"op": op, **kwargs})
    if res is None:
        raise RuntimeError(f"libwake_hearing_engine not loaded at {dylib_path()}")
    return res
