"""Where this Mac's sound goes now: default output device transport and CoreAudio latency per route (V8).

The open microphone hears this Mac's own voice only when the sound comes out of a loudspeaker the microphone can hear.
On headphones (Bluetooth, USB) it never does, so the first sound the microphone hears while a line plays is the person,
and the line can stop at that moment (session.py, hearing.json `stop_on_onset`). Off macOS, or when Core Audio does not
answer, the answer is None and nothing stops on loudness alone.

V8.1 adds live CoreAudio output route and latency measurement per device (device latency + safety offset + buffer
frames + stream latency divided by nominal sample rate) so every spoken reply can record its exact route and delay.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import struct
import sys
from typing import Any

_TRANSPORT_KINDS = {
    "bltn": "builtin",
    "blue": "bluetooth",
    "blea": "bluetooth_le",
    "usb ": "usb",
    "virt": "virtual",
    "hdmi": "hdmi",
    "dprt": "displayport",
    "airp": "airplay",
    "grup": "aggregate",
    "agg ": "aggregate",
    "fire": "firewire",
    "thun": "thunderbolt",
    "pci ": "pci",
}


def _fourcc(s: str) -> int:
    return struct.unpack(">I", s.encode("ascii"))[0]


class _Address(ctypes.Structure):
    _fields_ = [("selector", ctypes.c_uint32), ("scope", ctypes.c_uint32), ("element", ctypes.c_uint32)]


def _load_coreaudio():
    if sys.platform != "darwin":
        return None, None
    ca_path = ctypes.util.find_library("CoreAudio")
    cf_path = ctypes.util.find_library("CoreFoundation")
    if not ca_path or not cf_path:
        return None, None
    ca = ctypes.cdll.LoadLibrary(ca_path)
    cf = ctypes.cdll.LoadLibrary(cf_path)
    cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
    cf.CFStringGetCString.restype = ctypes.c_bool
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None
    return ca, cf


def _read_u32(ca, obj_id: int, selector: str, scope: str = "glob") -> int | None:
    val = ctypes.c_uint32(0)
    size = ctypes.c_uint32(4)
    addr = _Address(_fourcc(selector), _fourcc(scope), 0)
    if ca.AudioObjectGetPropertyData(obj_id, ctypes.byref(addr), 0, None, ctypes.byref(size), ctypes.byref(val)):
        return None
    return int(val.value)


def _read_f64(ca, obj_id: int, selector: str, scope: str = "glob") -> float | None:
    val = ctypes.c_double(0.0)
    size = ctypes.c_uint32(8)
    addr = _Address(_fourcc(selector), _fourcc(scope), 0)
    if ca.AudioObjectGetPropertyData(obj_id, ctypes.byref(addr), 0, None, ctypes.byref(size), ctypes.byref(val)):
        return None
    return float(val.value)


def _read_cfstring(ca, cf, obj_id: int, selector: str, scope: str = "glob") -> str | None:
    ptr = ctypes.c_void_p(0)
    size = ctypes.c_uint32(ctypes.sizeof(ctypes.c_void_p))
    addr = _Address(_fourcc(selector), _fourcc(scope), 0)
    if ca.AudioObjectGetPropertyData(obj_id, ctypes.byref(addr), 0, None, ctypes.byref(size), ctypes.byref(ptr)):
        return None
    if not ptr.value:
        return None
    try:
        buf = ctypes.create_string_buffer(512)
        # kCFStringEncodingUTF8 = 0x08000100
        if cf.CFStringGetCString(ptr, buf, len(buf), 0x08000100):
            return buf.value.decode("utf-8", errors="replace")
        return None
    finally:
        cf.CFRelease(ptr)


def _read_u32_array(ca, obj_id: int, selector: str, scope: str = "glob") -> list[int]:
    size = ctypes.c_uint32(0)
    addr = _Address(_fourcc(selector), _fourcc(scope), 0)
    if ca.AudioObjectGetPropertyDataSize(obj_id, ctypes.byref(addr), 0, None, ctypes.byref(size)):
        return []
    count = int(size.value) // 4
    if count <= 0:
        return []
    arr = (ctypes.c_uint32 * count)()
    if ca.AudioObjectGetPropertyData(obj_id, ctypes.byref(addr), 0, None, ctypes.byref(size), arr):
        return []
    return [int(arr[i]) for i in range(count)]


def _device_route_info(ca, cf, dev_id: int, default_id: int | None) -> dict[str, Any] | None:
    out_streams = _read_u32_array(ca, dev_id, "stm#", "outp")
    if not out_streams:
        return None
    sr = _read_f64(ca, dev_id, "nsrt", "glob") or 0.0
    if sr <= 0:
        return None
    tran_u32 = _read_u32(ca, dev_id, "tran", "glob")
    transport = struct.pack(">I", tran_u32).decode("ascii", "replace") if tran_u32 is not None else "unkn"
    route_kind = _TRANSPORT_KINDS.get(transport.lower(), transport.strip() or "unknown")
    name = _read_cfstring(ca, cf, dev_id, "lnam", "glob") or f"device-{dev_id}"
    dev_lat = _read_u32(ca, dev_id, "ltnc", "outp") or 0
    safety = _read_u32(ca, dev_id, "saft", "outp") or 0
    buf_frames = _read_u32(ca, dev_id, "fsiz", "outp") or 0
    stream_lat = _read_u32(ca, out_streams[0], "ltnc", "glob") or 0
    total_frames = dev_lat + safety + buf_frames + stream_lat
    latency_ms = round((total_frames / sr) * 1000.0, 2)
    return {
        "device_id": dev_id,
        "device_name": name,
        "transport": transport,
        "route_kind": route_kind,
        "sample_rate_hz": round(sr, 1),
        "device_latency_frames": dev_lat,
        "safety_offset_frames": safety,
        "buffer_frames": buf_frames,
        "stream_latency_frames": stream_lat,
        "total_frames": total_frames,
        "output_latency_ms": latency_ms,
        "is_default": dev_id == default_id,
    }


def output_route_info(device_id: int | None = None) -> dict[str, Any] | None:
    """Measure live CoreAudio output route metadata and hardware latency in ms for the default (or given) device."""
    try:
        ca, cf = _load_coreaudio()
        if ca is None or cf is None:
            return None
        default_id = _read_u32(ca, 1, "dOut", "glob")
        target = default_id if device_id is None else int(device_id)
        if not target:
            return None
        return _device_route_info(ca, cf, target, default_id)
    except (OSError, AttributeError, TypeError):
        return None


def all_output_routes() -> list[dict[str, Any]]:
    """Measure live CoreAudio output latency across every output route present on this Mac."""
    try:
        ca, cf = _load_coreaudio()
        if ca is None or cf is None:
            return []
        default_id = _read_u32(ca, 1, "dOut", "glob")
        routes: list[dict[str, Any]] = []
        for dev_id in _read_u32_array(ca, 1, "dev#", "glob"):
            info = _device_route_info(ca, cf, dev_id, default_id)
            if info is not None:
                routes.append(info)
        return routes
    except (OSError, AttributeError, TypeError):
        return []


def output_transport() -> str | None:
    """The default output device's transport type as its four letters ("blue" Bluetooth, "bltn" built in,
    "usb " USB ...), or None when it cannot be read."""
    if sys.platform != "darwin":
        return None
    try:
        lib = ctypes.cdll.LoadLibrary(ctypes.util.find_library("CoreAudio"))
        device, size = ctypes.c_uint32(), ctypes.c_uint32(4)
        addr = _Address(_fourcc("dOut"), _fourcc("glob"), 0)
        if lib.AudioObjectGetPropertyData(1, ctypes.byref(addr), 0, None, ctypes.byref(size), ctypes.byref(device)):
            return None
        kind, size = ctypes.c_uint32(), ctypes.c_uint32(4)
        addr = _Address(_fourcc("tran"), _fourcc("glob"), 0)
        if lib.AudioObjectGetPropertyData(device.value, ctypes.byref(addr), 0, None, ctypes.byref(size), ctypes.byref(kind)):
            return None
        return struct.pack(">I", kind.value).decode("ascii", "replace")
    except (OSError, AttributeError, TypeError):
        return None
