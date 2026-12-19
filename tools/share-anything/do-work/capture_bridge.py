#!/usr/bin/env python3
"""Host Capture & Live Overlay Bridge for tools/share-anything (V80-22).

Bridges remote actors' normalized `(u, v)` cursors and drawings on shared surfaces:
1. Enforces fail-closed ACL (`view` refuses draw/cursor/control; `draw` allows own-layer
   cursors & strokes without ever touching host clicks; `control` requires active
   explicit per-session host approval).
2. Projects normalized `(u, v)` via `surface_coords.py` into pixel-exact host coordinates
   (handling multi-monitor origins, Retina backing scale, and window bounds offset).
3. Emits exact `xdive` control-socket payloads (`~/.xdive/control-8765.sock`):
   - `{"op": "act", "lines": [...], "client": actor_id}` for `DrawOverlay.swift`
   - `{"op": "put", ...}` for live remote cursor pins
   - `{"op": "space_layer_publish", ...}` for toggleable per-actor SpaceLayer persistence
4. Optionally bridges a running `signal_server.mjs` room over SSE + captures macOS frames
   via `screencapture` when running headless/native capture without browser WebRTC.

Zero external dependencies (Python standard library only).
"""

from __future__ import annotations

import argparse
import json
import re
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

try:
    from . import surface_coords
except ImportError:
    import surface_coords  # type: ignore[no-redef]


DEFAULT_CONTROL_PORT = 8765
_SAFE_ID_RE = re.compile(r"[^A-Za-z0-9_-]+")
_SAFE_COLOR_RE = re.compile(r"^(?:#[0-9a-fA-F]{6}(?:[0-9a-fA-F]{2})?|[a-z]{3,12})$")
_MAX_STROKE_POINTS = 48

_ACL_RANK = {"view": 1, "draw": 2, "control": 3}


class BridgeAccessError(PermissionError):
    """Raised when fail-closed ACL refuses a remote overlay or control event."""

    def __init__(self, message: str, code: str = "ACL_REFUSED") -> None:
        super().__init__(message)
        self.code = code


@dataclass(slots=True)
class SharedSurfaceRecord:
    surface_id: str
    owner_actor: str
    computer_id: str
    kind: str
    title: str
    bounds: surface_coords.SurfaceBounds
    acl_mode: str = "draw"
    fps: float = 30.0
    codec: str = "video/H264"

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "SharedSurfaceRecord":
        raw_bounds = data.get("bounds") or {
            "origin_x": 0.0,
            "origin_y": 0.0,
            "width_pt": data.get("width", 1920),
            "height_pt": data.get("height", 1080),
            "backing_scale": 1.0,
            "stream_w": data.get("width", 1920),
            "stream_h": data.get("height", 1080),
        }
        return cls(
            surface_id=str(data["surface_id"]),
            owner_actor=str(data.get("owner_actor", "host")),
            computer_id=str(data.get("computer_id", "host-mac")),
            kind=str(data.get("kind", "display")),
            title=str(data.get("title", data["surface_id"])),
            bounds=surface_coords.normalize_surface_bounds(raw_bounds),
            acl_mode=str(data.get("acl_mode", "draw")),
            fps=float(data.get("fps", 30.0)),
            codec=str(data.get("codec", "video/H264")),
        )


def _sanitize_draw_id(raw: str) -> str:
    cleaned = _SAFE_ID_RE.sub("-", str(raw or "mark")).strip("-")
    return (cleaned or "mark")[:24]


def _sanitize_color(raw: Any) -> str:
    text = str(raw or "cyan").strip()
    if _SAFE_COLOR_RE.match(text):
        return text
    return "cyan"


def _sanitize_label(raw: Any) -> str:
    return str(raw or "").replace('"', "'").replace("\n", " ").strip()[:120]


def _clamp_int(value: float, lo: int, hi: int) -> int:
    return max(lo, min(hi, int(round(value))))


def default_xdive_socket_path(port: int = DEFAULT_CONTROL_PORT) -> Path:
    return Path.home() / ".xdive" / f"control-{port}.sock"


def evaluate_acl(
    *,
    actor_id: str,
    peer_acl_mode: str,
    surface_acl_mode: str,
    operation: str,
    is_owner: bool = False,
    control_approval: dict[str, Any] | None = None,
    now_ms: float | None = None,
) -> str:
    """Fail-closed ACL check matching `surface_room.mjs#evaluateSurfaceAcl`."""
    now = now_ms if now_ms is not None else time.time() * 1000.0
    if peer_acl_mode not in _ACL_RANK:
        raise BridgeAccessError(f"unknown peer acl_mode: {peer_acl_mode}", "ACL_UNKNOWN")
    if surface_acl_mode not in _ACL_RANK:
        raise BridgeAccessError(f"unknown surface acl_mode: {surface_acl_mode}", "ACL_UNKNOWN")

    effective = (
        "control"
        if is_owner
        else (peer_acl_mode if _ACL_RANK[peer_acl_mode] <= _ACL_RANK[surface_acl_mode] else surface_acl_mode)
    )
    op = str(operation).strip().lower()
    if op in ("view", "switch"):
        return effective
    if op in ("cursor", "draw", "erase"):
        if effective == "view":
            raise BridgeAccessError(
                f"actor {actor_id!r} has view-only access; {op} is refused",
                f"ACL_{op.upper()}_REFUSED",
            )
        return effective
    if op == "control":
        if effective != "control":
            raise BridgeAccessError(
                f"actor {actor_id!r} has {effective!r} access; host control is refused",
                "ACL_CONTROL_REFUSED",
            )
        if not is_owner:
            if (
                not isinstance(control_approval, dict)
                or control_approval.get("revoked") is True
                or control_approval.get("actor_id") != actor_id
                or not isinstance(control_approval.get("expires_at"), (int, float))
                or now > float(control_approval["expires_at"])
            ):
                raise BridgeAccessError(
                    f"host control for {actor_id!r} requires active explicit per-session host approval",
                    "ACL_CONTROL_APPROVAL_REQUIRED",
                )
        return effective
    raise BridgeAccessError(f"unknown operation: {op}", "ACL_UNKNOWN_OPERATION")


class OverlayEventTranslator:
    """Translates normalized `(u, v)` remote surface events into exact xdive control-socket payloads."""

    def __init__(
        self,
        *,
        room_id: str,
        surfaces: dict[str, SharedSurfaceRecord] | None = None,
    ) -> None:
        self.room_id = room_id
        self.surfaces: dict[str, SharedSurfaceRecord] = dict(surfaces or {})
        self.hidden_layers: set[tuple[str, str]] = set()

    def register_surface(self, surface: SharedSurfaceRecord | dict[str, Any]) -> SharedSurfaceRecord:
        rec = surface if isinstance(surface, SharedSurfaceRecord) else SharedSurfaceRecord.from_dict(surface)
        self.surfaces[rec.surface_id] = rec
        return rec

    def set_layer_visible(self, surface_id: str, actor_id: str, visible: bool) -> None:
        key = (surface_id, actor_id)
        if visible:
            self.hidden_layers.discard(key)
        else:
            self.hidden_layers.add(key)

    def translate(
        self,
        event: dict[str, Any],
        *,
        peer_acl_mode: str = "draw",
        is_owner: bool = False,
        control_approval: dict[str, Any] | None = None,
        now_ms: float | None = None,
    ) -> dict[str, Any]:
        surface_id = str(event.get("surface_id") or "")
        if surface_id not in self.surfaces:
            raise KeyError(f"unknown surface_id: {surface_id!r}")
        surface = self.surfaces[surface_id]
        actor_id = str(event.get("actor_id") or event.get("made_by") or "").strip()
        if not actor_id:
            raise ValueError("overlay event requires actor_id")
        actor_kind = str(event.get("actor_kind") or "person")
        kind = str(event.get("kind") or "").strip().lower()

        if kind in ("cursor", "pointer"):
            op = "cursor"
        elif kind in ("control_click", "control_key", "control_scroll"):
            op = "control"
        elif kind in ("erase", "clear"):
            op = "erase"
        else:
            op = "draw"

        effective_acl = evaluate_acl(
            actor_id=actor_id,
            peer_acl_mode=peer_acl_mode,
            surface_acl_mode=surface.acl_mode,
            operation=op,
            is_owner=is_owner or actor_id == surface.owner_actor,
            control_approval=control_approval,
            now_ms=now_ms,
        )

        layer_id = f"surface:{surface_id}:actor:{actor_id}"
        space_id = f"surface:{self.room_id}:{surface_id}"
        hidden = (surface_id, actor_id) in self.hidden_layers
        item_id = _sanitize_draw_id(str(event.get("item_id") or f"{actor_id}-{kind}"))
        color = _sanitize_color(event.get("color", "#00E5FF"))
        width = _clamp_int(float(event.get("width", 4)), 1, 24)
        bounds = surface.bounds
        max_sx = max(1, int(round(bounds.stream_w)) - 1)
        max_sy = max(1, int(round(bounds.stream_h)) - 1)

        if op == "control":
            mapped = (
                surface_coords.normalized_to_host(event["u"], event["v"], bounds)
                if "u" in event and "v" in event
                else None
            )
            return {
                "surface_id": surface_id,
                "actor_id": actor_id,
                "actor_kind": actor_kind,
                "made_by": actor_id,
                "layer_id": layer_id,
                "effective_acl": effective_acl,
                "operation": "control",
                "kind": kind,
                "mapped": mapped,
                "socket_payloads": [],
            }

        mapped = surface_coords.map_overlay_primitive_to_host(event, bounds)
        socket_payloads: list[dict[str, Any]] = []

        if kind in ("cursor", "pointer"):
            sx = round(mapped["screen_x"], 2)
            sy = round(mapped["screen_y"], 2)
            if not hidden:
                socket_payloads.append(
                    {
                        "op": "put",
                        "client": actor_id,
                        "item_id": f"surface:{surface_id}:cursor:{actor_id}",
                        "made_by": actor_id,
                        "kind": "cursor",
                        "title": actor_id,
                        "x": sx,
                        "y": sy,
                        "color": color,
                        "layer": layer_id,
                        "surface_id": surface_id,
                    }
                )
            socket_payloads.append(
                {
                    "op": "space_layer_publish",
                    "space_id": space_id,
                    "actor_id": actor_id,
                    "actor_kind": actor_kind,
                    "layer_id": layer_id,
                    "item_id": f"cursor:{actor_id}",
                    "kind": "cursor",
                    "payload": {
                        "u": mapped["u"],
                        "v": mapped["v"],
                        "screen_x": sx,
                        "screen_y": sy,
                        "color": color,
                    },
                }
            )
            return {
                "surface_id": surface_id,
                "actor_id": actor_id,
                "actor_kind": actor_kind,
                "made_by": actor_id,
                "layer_id": layer_id,
                "effective_acl": effective_acl,
                "operation": op,
                "kind": kind,
                "mapped": mapped,
                "draw_lines": [],
                "socket_payloads": socket_payloads,
            }

        draw_lines: list[str] = []
        if kind == "circle":
            cx = _clamp_int(mapped["stream_x"], 0, max_sx)
            cy = _clamp_int(mapped["stream_y"], 0, max_sy)
            r = max(4, int(round(mapped["radius_stream"])))
            label = _sanitize_label(event.get("label"))
            label_part = f' "{label}"' if label else ""
            draw_lines.append(f"circle {cx} {cy} {r}{label_part} color={color} @{item_id}")
        elif kind == "stroke":
            pts = mapped["mapped_points"][:_MAX_STROKE_POINTS]
            coords: list[str] = []
            for pt in pts:
                coords.append(str(_clamp_int(pt["stream_x"], 0, max_sx)))
                coords.append(str(_clamp_int(pt["stream_y"], 0, max_sy)))
            draw_lines.append(f"stroke {' '.join(coords)} color={color} width={width} @{item_id}")
        elif kind in ("arrow", "line"):
            x1 = _clamp_int(mapped["stream_x1"], 0, max_sx)
            y1 = _clamp_int(mapped["stream_y1"], 0, max_sy)
            x2 = _clamp_int(mapped["stream_x2"], 0, max_sx)
            y2 = _clamp_int(mapped["stream_y2"], 0, max_sy)
            label = _sanitize_label(event.get("label"))
            label_part = f' "{label}"' if label and kind == "arrow" else ""
            draw_lines.append(f"{kind} {x1} {y1} {x2} {y2}{label_part} color={color} width={width} @{item_id}")
        elif kind == "box":
            x = _clamp_int(mapped["stream_x"], 0, max_sx)
            y = _clamp_int(mapped["stream_y"], 0, max_sy)
            w = max(2, int(round(mapped["width_stream"])))
            h = max(2, int(round(mapped["height_stream"])))
            label = _sanitize_label(event.get("label"))
            label_part = f' "{label}"' if label else ""
            draw_lines.append(f"box {x} {y} {w} {h}{label_part} color={color} @{item_id}")
        elif kind == "label":
            x = _clamp_int(mapped["stream_x"], 0, max_sx)
            y = _clamp_int(mapped["stream_y"], 0, max_sy)
            text = _sanitize_label(event.get("text") or event.get("label") or actor_id)
            draw_lines.append(f'label {x} {y} "{text}" color={color} @{item_id}')
        elif kind == "erase":
            draw_lines.append(f"erase @{item_id}")
        elif kind == "clear":
            draw_lines.append("clear")

        if draw_lines and not hidden:
            socket_payloads.append(
                {
                    "op": "act",
                    "client": actor_id,
                    "kind": actor_kind,
                    "lines": draw_lines,
                    "layer": layer_id,
                    "surface_id": surface_id,
                }
            )

        socket_payloads.append(
            {
                "op": "space_layer_publish",
                "space_id": space_id,
                "actor_id": actor_id,
                "actor_kind": actor_kind,
                "layer_id": layer_id,
                "item_id": item_id,
                "kind": kind,
                "payload": {
                    "surface_id": surface_id,
                    "color": color,
                    "width": width,
                    "draw_lines": draw_lines,
                    "mapped": mapped,
                },
            }
        )

        return {
            "surface_id": surface_id,
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "made_by": actor_id,
            "layer_id": layer_id,
            "effective_acl": effective_acl,
            "operation": op,
            "kind": kind,
            "mapped": mapped,
            "draw_lines": draw_lines,
            "socket_payloads": socket_payloads,
        }


class XdiveOverlaySocketClient:
    """Sends newline-delimited JSON payloads to xdive's Unix control socket (`~/.xdive/control-8765.sock`)."""

    def __init__(self, socket_path: str | Path | None = None, *, timeout_s: float = 2.0) -> None:
        self.socket_path = Path(socket_path) if socket_path is not None else default_xdive_socket_path()
        self.timeout_s = timeout_s

    def send(self, payload: dict[str, Any]) -> dict[str, Any]:
        if not self.socket_path.exists():
            return {"ok": False, "offline": True, "socket": str(self.socket_path)}
        wire = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(self.timeout_s)
            sock.connect(str(self.socket_path))
            sock.sendall(wire)
            chunks: list[bytes] = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chunks.append(data)
                if b"\n" in data:
                    break
        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        if not raw:
            return {"ok": True}
        try:
            return json.loads(raw.splitlines()[0])
        except json.JSONDecodeError:
            return {"ok": False, "raw": raw}

    def dispatch_translated(self, translated: dict[str, Any]) -> list[dict[str, Any]]:
        results: list[dict[str, Any]] = []
        for payload in translated.get("socket_payloads") or []:
            results.append(self.send(payload))
        return results


def capture_macos_display_jpeg(display_index: int = 1) -> bytes:
    """Capture one JPEG frame of a macOS display via built-in `screencapture` (fallback when browser WebRTC isn't open)."""
    with tempfile.NamedTemporaryFile(suffix=".jpg", delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        subprocess.run(
            ["screencapture", "-x", "-t", "jpg", "-D", str(display_index), str(tmp_path)],
            check=True,
            capture_output=True,
            timeout=5.0,
        )
        return tmp_path.read_bytes()
    finally:
        tmp_path.unlink(missing_ok=True)


def http_json(url: str, *, method: str = "GET", payload: dict[str, Any] | None = None, token: str | None = None) -> dict[str, Any]:
    headers = {"accept": "application/json"}
    data = None
    if token:
        headers["authorization"] = f"Bearer {token}"
    if payload is not None:
        headers["content-type"] = "application/json"
        data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=10.0) as resp:
        return json.loads(resp.read().decode("utf-8"))


def stream_sse_events(
    events_url: str,
    *,
    on_event: Callable[[str, dict[str, Any]], bool | None],
    max_events: int | None = None,
) -> int:
    """Consume an SSE stream from `signal_server.mjs` and invoke `on_event(event_name, data)`."""
    req = urllib.request.Request(events_url, headers={"accept": "text/event-stream"})
    count = 0
    event_name = "message"
    data_lines: list[str] = []
    with urllib.request.urlopen(req, timeout=60.0) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
            if not line:
                if data_lines:
                    raw_data = "\n".join(data_lines)
                    try:
                        parsed = json.loads(raw_data)
                    except json.JSONDecodeError:
                        parsed = {"raw": raw_data}
                    count += 1
                    keep_going = on_event(event_name, parsed)
                    event_name = "message"
                    data_lines = []
                    if keep_going is False or (max_events is not None and count >= max_events):
                        break
                continue
            if line.startswith(":"):
                continue
            if line.startswith("event:"):
                event_name = line[6:].strip()
            elif line.startswith("data:"):
                data_lines.append(line[5:].strip())
    return count


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Bridge shared surface overlay events to xdive control socket.")
    parser.add_argument("--signal-url", required=True, help="Signaling server origin, e.g. http://127.0.0.1:8788")
    parser.add_argument("--room-id", required=True, help="Shared surface room id")
    parser.add_argument("--token", required=True, help="Host signed capability token")
    parser.add_argument("--socket", default=None, help="Path to xdive control socket (default ~/.xdive/control-8765.sock)")
    parser.add_argument("--max-events", type=int, default=None, help="Stop after N SSE events (useful for tests)")
    args = parser.parse_args(argv)

    origin = args.signal_url.rstrip("/")
    translator = OverlayEventTranslator(room_id=args.room_id)
    sock_client = XdiveOverlaySocketClient(args.socket)

    events_url = f"{origin}/rooms/{urllib.parse.quote(args.room_id)}/events?token={urllib.parse.quote(args.token)}"

    def handle(ev_name: str, data: dict[str, Any]) -> None:
        if ev_name == "room.snapshot":
            for surf in data.get("surfaces") or []:
                translator.register_surface(surf)
            print(
                json.dumps(
                    {
                        "connected": True,
                        "room_id": args.room_id,
                        "surfaces": list(translator.surfaces.keys()),
                    }
                ),
                flush=True,
            )
        elif ev_name == "surface.published" and isinstance(data.get("surface"), dict):
            translator.register_surface(data["surface"])
        elif ev_name == "layer.visibility":
            translator.set_layer_visible(
                str(data.get("surface_id", "")),
                str(data.get("actor_id", "")),
                bool(data.get("visible", True)),
            )
        elif ev_name == "overlay.event":
            surface_id = str(data.get("surface_id") or "")
            if surface_id not in translator.surfaces:
                return
            translated = translator.translate(
                data,
                peer_acl_mode=str(data.get("acl_mode", "draw")),
            )
            results = sock_client.dispatch_translated(translated)
            print(
                json.dumps(
                    {
                        "dispatched": True,
                        "surface_id": surface_id,
                        "actor_id": translated["actor_id"],
                        "kind": translated["kind"],
                        "draw_lines": translated.get("draw_lines", []),
                        "results": results,
                    }
                ),
                flush=True,
            )

    stream_sse_events(events_url, on_event=handle, max_events=args.max_events)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
