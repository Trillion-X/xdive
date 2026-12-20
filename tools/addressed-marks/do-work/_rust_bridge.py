"""Thin ctypes bridge to native arm64 `libmarks_engine` (`do-work/rust`)."""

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
    lib_path = _RUST_RELEASE_DIR / f"{_LIB_PREFIX}marks_engine.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in (
            "marks_parse_json",
            "marks_to_frame_json",
            "marks_format_line_json",
            "marks_normalize_op_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        for opt_fn in ("marks_attention_region_json",):
            sym = getattr(lib, opt_fn, None)
            if sym is not None:
                sym.argtypes = [ctypes.c_char_p]
                sym.restype = ctypes.c_void_p
        lib.marks_free_string.argtypes = [ctypes.c_void_p]
        lib.marks_free_string.restype = None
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
    fn = getattr(lib, fn_name, None)
    if fn is None:
        return None
    encoded = json.dumps(payload, ensure_ascii=False, default=str).encode("utf-8")
    ptr = fn(encoded)
    if not ptr:
        return None
    try:
        raw = ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.marks_free_string(ptr)
    parsed = json.loads(raw)
    return parsed if isinstance(parsed, dict) else None
