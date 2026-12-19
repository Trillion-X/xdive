"""Thin ctypes bridge to native arm64 `libframe_diff_engine` (`do-work/rust`)."""

from __future__ import annotations

import ctypes
import json
import sys
from pathlib import Path
from typing import Any

_RUST_RELEASE_DIR = Path(__file__).resolve().parents[1] / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_LIB: Any = None


class RawDiffResult(ctypes.Structure):
    _fields_ = [
        ("mean_diff", ctypes.c_double),
        ("peak_diff", ctypes.c_double),
        ("changed_fraction", ctypes.c_double),
        ("changed_pixels", ctypes.c_uint32),
        ("changed", ctypes.c_uint8),
        ("has_box", ctypes.c_uint8),
        ("_pad0", ctypes.c_uint16),
        ("dhash_hamming", ctypes.c_uint32),
        ("dhash_prev", ctypes.c_uint64),
        ("dhash_curr", ctypes.c_uint64),
        ("box_x1", ctypes.c_double),
        ("box_y1", ctypes.c_double),
        ("box_x2", ctypes.c_double),
        ("box_y2", ctypes.c_double),
    ]


def _load_lib():
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = _RUST_RELEASE_DIR / f"{_LIB_PREFIX}frame_diff_engine.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        lib.frame_diff_measure_raw.argtypes = [
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.c_double,
            ctypes.c_double,
            ctypes.c_double,
            ctypes.c_double,
            ctypes.c_double,
            ctypes.POINTER(RawDiffResult),
        ]
        lib.frame_diff_measure_raw.restype = ctypes.c_int32

        lib.frame_diff_dhash64_raw.argtypes = [
            ctypes.c_char_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
        ]
        lib.frame_diff_dhash64_raw.restype = ctypes.c_uint64

        for fn in (
            "frame_diff_select_resolution_json",
            "frame_diff_coords_json",
            "frame_diff_click_retry_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p

        lib.frame_diff_free_string.argtypes = [ctypes.c_void_p]
        lib.frame_diff_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def is_loaded() -> bool:
    return _load_lib() is not None


def measure_change_raw(
    prev_bytes: bytes | None,
    curr_bytes: bytes,
    width: int,
    height: int,
    *,
    mean_threshold: float,
    peak_threshold: float,
    min_changed_fraction: float,
    norm_min: float,
    norm_max: float,
) -> RawDiffResult | None:
    lib = _load_lib()
    if lib is None:
        return None
    out = RawDiffResult()
    rc = lib.frame_diff_measure_raw(
        prev_bytes,
        curr_bytes,
        int(width),
        int(height),
        float(mean_threshold),
        float(peak_threshold),
        float(min_changed_fraction),
        float(norm_min),
        float(norm_max),
        ctypes.byref(out),
    )
    return out if rc == 0 else None


def dhash64_raw(pixels: bytes, width: int, height: int) -> int | None:
    lib = _load_lib()
    if lib is None:
        return None
    return int(lib.frame_diff_dhash64_raw(pixels, int(width), int(height)))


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
        lib.frame_diff_free_string(ptr)
    parsed = json.loads(raw)
    return parsed if isinstance(parsed, dict) else None
