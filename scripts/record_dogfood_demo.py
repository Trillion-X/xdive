#!/usr/bin/env python3
"""Non-intrusive dogfooding recorder for goxdive.com use-case clips.

Locates a dedicated isolated macOS window via CoreGraphics (CGWindowListCopyWindowInfo),
records ONLY that window's clean region (including live xdive screen-layer overlays) via
`screencapture -x -v -R` or `ffmpeg -f avfoundation`, drives timed actions through
`~/.xdive/control-8765.sock`, and encodes a crisp 16:9 web-ready H.264 `.mp4`
(`yuv420p`, `+faststart`) without touching Jibran's active browser tab or stealing
mouse/keyboard focus.

Example dry-run:
    python3 scripts/record_dogfood_demo.py --list-windows
    python3 scripts/record_dogfood_demo.py \
        --window-title "Excalidraw" \
        --out /tmp/demo.mp4 \
        --actions-json /tmp/actions.json \
        --fps 30 \
        --dry-run
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

DEFAULT_SOCKET = "~/.xdive/control-8765.sock"
DEFAULT_FPS = 30
DEFAULT_RESOLUTION = "1920x1080"

# Verbs that move the OS cursor or inject keyboard events (blocked unless --allow-focus-steal is set).
FOCUS_STEALING_VERBS = frozenset(
    {
        "click",
        "double_click",
        "right_click",
        "triple_click",
        "move",
        "hover",
        "drag",
        "scroll",
        "type",
        "press",
        "key",
        "hotkey",
        "focus",
        "open_app",
        "el_click",
        "el_type",
    }
)

_TEMPLATE_RE = re.compile(r"\{(nx|ny|px|py)\(([+-]?\d+(?:\.\d+)?)\)\}")


@dataclass(frozen=True)
class DisplayInfo:
    display_id: int
    index: int
    x: float
    y: float
    width: float
    height: float
    pixel_width: int
    pixel_height: int
    scale: float


@dataclass(frozen=True)
class WindowMatch:
    window_id: int
    owner_name: str
    title: str
    layer: int
    x: float
    y: float
    width: float
    height: float
    display: DisplayInfo


def _load_quartz():
    try:
        import Quartz  # type: ignore
    except ImportError as exc:
        raise RuntimeError(
            "PyObjC Quartz is required to inspect macOS windows via CGWindowListCopyWindowInfo. "
            "Run with the xdive venv or system python3 that has pyobjc-framework-Quartz installed."
        ) from exc
    return Quartz


def list_displays() -> list[DisplayInfo]:
    """Return active macOS displays with logical bounds and Retina backing scale."""
    Quartz = _load_quartz()
    err, ids, count = Quartz.CGGetActiveDisplayList(16, None, None)
    if err != 0 or not ids:
        main_id = int(Quartz.CGMainDisplayID())
        ids = [main_id]
        count = 1
    out: list[DisplayInfo] = []
    for idx, did in enumerate(list(ids)[: int(count)]):
        bounds = Quartz.CGDisplayBounds(did)
        mode = Quartz.CGDisplayCopyDisplayMode(did)
        w = float(bounds.size.width)
        h = float(bounds.size.height)
        pw = int(Quartz.CGDisplayModeGetPixelWidth(mode)) if mode else int(round(w))
        ph = int(Quartz.CGDisplayModeGetPixelHeight(mode)) if mode else int(round(h))
        scale = round(pw / w, 3) if w > 0 else 1.0
        out.append(
            DisplayInfo(
                display_id=int(did),
                index=idx,
                x=float(bounds.origin.x),
                y=float(bounds.origin.y),
                width=w,
                height=h,
                pixel_width=pw,
                pixel_height=ph,
                scale=scale,
            )
        )
    return out


def _display_for_rect(x: float, y: float, w: float, h: float, displays: list[DisplayInfo]) -> DisplayInfo:
    cx = x + w / 2.0
    cy = y + h / 2.0
    for d in displays:
        if d.x <= cx <= d.x + d.width and d.y <= cy <= d.y + d.height:
            return d
    return displays[0]


def list_windows(*, include_untitled: bool = False) -> list[WindowMatch]:
    """Enumerate onscreen normal-layer application windows via CGWindowListCopyWindowInfo."""
    Quartz = _load_quartz()
    displays = list_displays()
    opts = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    raw = Quartz.CGWindowListCopyWindowInfo(opts, Quartz.kCGNullWindowID) or []
    matches: list[WindowMatch] = []
    for info in raw:
        layer = int(info.get("kCGWindowLayer", 0))
        if layer != 0:
            continue
        owner = str(info.get("kCGWindowOwnerName") or "")
        title = str(info.get("kCGWindowName") or "")
        if not include_untitled and not title.strip():
            continue
        bounds = info.get("kCGWindowBounds") or {}
        x = float(bounds.get("X", 0.0))
        y = float(bounds.get("Y", 0.0))
        w = float(bounds.get("Width", 0.0))
        h = float(bounds.get("Height", 0.0))
        if w < 120 or h < 80:
            continue
        wid = int(info.get("kCGWindowNumber", 0))
        matches.append(
            WindowMatch(
                window_id=wid,
                owner_name=owner,
                title=title,
                layer=layer,
                x=x,
                y=y,
                width=w,
                height=h,
                display=_display_for_rect(x, y, w, h, displays),
            )
        )
    return matches


def find_target_window(
    *,
    window_title: str | None = None,
    app_name: str | None = None,
    window_id: int | None = None,
) -> WindowMatch:
    """Locate one target window by exact window_id or case-insensitive title/app match."""
    windows = list_windows(include_untitled=bool(window_id or app_name))
    if window_id is not None:
        for w in windows:
            if w.window_id == window_id:
                return w
        raise LookupError(f"No onscreen normal window found with window_id={window_id}")

    candidates = windows
    if app_name:
        needle_app = app_name.casefold()
        candidates = [w for w in candidates if needle_app in w.owner_name.casefold()]
    if window_title:
        needle = window_title.casefold()
        exact = [w for w in candidates if w.title.casefold() == needle]
        if exact:
            return exact[0]
        substr = [
            w
            for w in candidates
            if needle in w.title.casefold() or needle in f"{w.owner_name}: {w.title}".casefold()
        ]
        if substr:
            # Prefer largest area match when multiple windows share a substring
            substr.sort(key=lambda item: item.width * item.height, reverse=True)
            return substr[0]
        try:
            rx = re.compile(window_title, re.IGNORECASE)
            regex_hits = [w for w in candidates if rx.search(w.title) or rx.search(f"{w.owner_name}: {w.title}")]
            if regex_hits:
                regex_hits.sort(key=lambda item: item.width * item.height, reverse=True)
                return regex_hits[0]
        except re.error:
            pass
        raise LookupError(
            f"No onscreen window matched --window-title={window_title!r}"
            + (f" (app={app_name!r})" if app_name else "")
            + ". Run with --list-windows to inspect visible windows."
        )
    if app_name and candidates:
        candidates.sort(key=lambda item: item.width * item.height, reverse=True)
        return candidates[0]
    raise ValueError("Provide --window-title, --app-name, or --window-id to select the target window.")


def clamped_capture_region(win: WindowMatch, inset: int = 0) -> tuple[int, int, int, int]:
    """Return even-pixel logical capture region (x, y, w, h) clamped to the window's display."""
    d = win.display
    x1 = max(d.x, win.x + inset)
    y1 = max(d.y, win.y + inset)
    x2 = min(d.x + d.width, win.x + win.width - inset)
    y2 = min(d.y + d.height, win.y + win.height - inset)
    w = max(2, int(round(x2 - x1)))
    h = max(2, int(round(y2 - y1)))
    # Ensure even width/height for clean H.264 4:2:0 encoding
    w -= w % 2
    h -= h % 2
    return (int(round(x1)), int(round(y1)), max(2, w), max(2, h))


def _resolve_template_str(text: str, win: WindowMatch) -> str:
    """Expand window-relative coordinates {nx(r)}, {ny(r)} (xdive norm1000) and {px(r)}, {py(r)} (screen pt)."""
    d = win.display

    def repl(match: re.Match[str]) -> str:
        kind, raw_val = match.group(1), float(match.group(2))
        if kind == "nx":
            screen_x = win.x + raw_val * win.width
            norm = int(round(((screen_x - d.x) / d.width) * 1000.0))
            return str(max(0, min(1000, norm)))
        if kind == "ny":
            screen_y = win.y + raw_val * win.height
            norm = int(round(((screen_y - d.y) / d.height) * 1000.0))
            return str(max(0, min(1000, norm)))
        if kind == "px":
            return str(int(round(win.x + raw_val * win.width)))
        if kind == "py":
            return str(int(round(win.y + raw_val * win.height)))
        return match.group(0)

    return _TEMPLATE_RE.sub(repl, text)


def _expand_payload(value: Any, win: WindowMatch) -> Any:
    if isinstance(value, str):
        return _resolve_template_str(value, win)
    if isinstance(value, list):
        return [_expand_payload(item, win) for item in value]
    if isinstance(value, dict):
        return {k: _expand_payload(v, win) for k, v in value.items()}
    return value


def validate_step_safety(step: dict[str, Any], *, allow_focus_steal: bool) -> None:
    """Reject mouse/keyboard focus-stealing verbs unless --allow-focus-steal was explicitly passed."""
    if allow_focus_steal:
        return
    if step.get("op") != "act":
        return
    lines = step.get("lines")
    if not isinstance(lines, list):
        return
    for raw in lines:
        if not isinstance(raw, str) or not raw.strip():
            continue
        verb = raw.strip().split(None, 1)[0].lower()
        if verb in FOCUS_STEALING_VERBS:
            raise ValueError(
                f"Refusing focus-stealing verb {verb!r} in step {raw!r}. "
                "Keep demos non-intrusive (overlay/draw/put/proactive) or pass --allow-focus-steal explicitly."
            )


def load_actions_plan(
    path: Path | None,
    win: WindowMatch,
    *,
    allow_focus_steal: bool,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Load, validate, and expand window-relative templates in `--actions-json`."""
    if path is None:
        return [], []
    raw = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(raw, list):
        steps_raw = raw
        cleanup_raw: list[dict[str, Any]] = []
    elif isinstance(raw, dict):
        steps_raw = raw.get("steps") or []
        cleanup_raw = raw.get("cleanup") or []
    else:
        raise ValueError("actions JSON must be a list of steps or an object with 'steps' and optional 'cleanup'.")
    if not isinstance(steps_raw, list) or not isinstance(cleanup_raw, list):
        raise ValueError("'steps' and 'cleanup' in actions JSON must be lists.")

    steps: list[dict[str, Any]] = []
    for idx, item in enumerate(steps_raw):
        if not isinstance(item, dict) or not item.get("op"):
            raise ValueError(f"Step #{idx} must be a JSON object with an 'op' field.")
        expanded = _expand_payload(item, win)
        validate_step_safety(expanded, allow_focus_steal=allow_focus_steal)
        steps.append(expanded)

    cleanup: list[dict[str, Any]] = []
    for idx, item in enumerate(cleanup_raw):
        if not isinstance(item, dict) or not item.get("op"):
            raise ValueError(f"Cleanup step #{idx} must be a JSON object with an 'op' field.")
        expanded = _expand_payload(item, win)
        validate_step_safety(expanded, allow_focus_steal=allow_focus_steal)
        cleanup.append(expanded)

    return steps, cleanup


def send_control(sock_path: Path, payload: dict[str, Any], *, timeout_s: float = 10.0) -> dict[str, Any]:
    """Send one newline-delimited JSON control op to `~/.xdive/control-8765.sock`."""
    if not sock_path.exists():
        raise FileNotFoundError(f"xdive control socket not found at {sock_path}")
    wire = dict(payload)
    wire.setdefault("client", "dogfood-recorder")
    wire.setdefault("kind", "script")
    data = (json.dumps(wire) + "\n").encode("utf-8")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout_s)
        sock.connect(str(sock_path))
        sock.sendall(data)
        chunks: list[bytes] = []
        while True:
            buf = sock.recv(65536)
            if not buf:
                break
            chunks.append(buf)
            if b"\n" in buf:
                break
    line = b"".join(chunks).decode("utf-8", errors="replace").strip()
    if not line:
        raise RuntimeError(f"Empty reply from xdive control socket for op={wire.get('op')!r}")
    return json.loads(line.splitlines()[0])


def probe_socket(sock_path: Path, *, timeout_s: float = 3.0) -> dict[str, Any]:
    """Harmless read-only readiness probe against `~/.xdive/control-8765.sock`."""
    reply = send_control(sock_path, {"op": "status"}, timeout_s=timeout_s)
    if isinstance(reply.get("value"), dict) and reply["value"].get("ok"):
        return {"ok": True, "op": "status", "value": reply["value"]}
    # Current bundled server/__init__.py falls through on `status` (line 1881 `if` vs `elif`), so probe `list_placed`.
    reply2 = send_control(sock_path, {"op": "list_placed"}, timeout_s=timeout_s)
    if "value" in reply2:
        return {"ok": True, "op": "list_placed", "value": reply2["value"]}
    return {"ok": False, "reply": reply2}


def find_avfoundation_screen_index(ffmpeg_bin: str, display_index: int) -> int:
    """Resolve the AVFoundation video device index for `Capture screen <display_index>`."""
    proc = subprocess.run(
        [ffmpeg_bin, "-f", "avfoundation", "-list_devices", "true", "-i", ""],
        capture_output=True,
        text=True,
        timeout=10,
    )
    in_video = False
    target = f"Capture screen {display_index}"
    fallback: int | None = None
    for line in (proc.stderr or "").splitlines():
        if "AVFoundation video devices:" in line:
            in_video = True
            continue
        if "AVFoundation audio devices:" in line:
            break
        if not in_video:
            continue
        m = re.search(r"\[(\d+)\]\s+(.*)", line)
        if not m:
            continue
        dev_idx = int(m.group(1))
        name = m.group(2).strip()
        if name == target:
            return dev_idx
        if fallback is None and name.startswith("Capture screen "):
            fallback = dev_idx
    if fallback is not None:
        return fallback
    raise RuntimeError("Could not find an AVFoundation 'Capture screen' device in ffmpeg output.")


def parse_resolution(spec: str) -> tuple[int, int] | None:
    if spec.strip().lower() == "native":
        return None
    m = re.fullmatch(r"(\d+)x(\d+)", spec.strip().lower())
    if not m:
        raise ValueError(f"Invalid --resolution {spec!r}; use WxH (e.g. 1920x1080) or 'native'.")
    w, h = int(m.group(1)), int(m.group(2))
    if w < 16 or h < 16 or w % 2 or h % 2:
        raise ValueError(f"Resolution {spec!r} must have even dimensions >= 16.")
    return w, h


def build_video_filter(
    *,
    resolution: tuple[int, int] | None,
    fit: str,
    fps: int,
    pre_crop: tuple[int, int, int, int] | None = None,
    pad_color: str = "0x09090b",
) -> str:
    """Build deterministic ffmpeg `-vf` chain yielding crisp even-dimension 16:9 web video."""
    filters: list[str] = []
    if pre_crop is not None:
        cx, cy, cw, ch = pre_crop
        filters.append(f"crop={cw}:{ch}:{cx}:{cy}")
    if resolution is not None:
        tw, th = resolution
        if fit == "crop":
            filters.append(
                f"scale={tw}:{th}:force_original_aspect_ratio=increase:flags=lanczos,"
                f"crop={tw}:{th}"
            )
        else:
            filters.append(
                f"scale={tw}:{th}:force_original_aspect_ratio=decrease:flags=lanczos,"
                f"pad={tw}:{th}:(ow-iw)/2:(oh-ih)/2:color={pad_color}"
            )
    else:
        filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2:flags=lanczos")
    filters.append(f"fps={fps}")
    filters.append("format=yuv420p")
    return ",".join(filters)


def build_capture_and_encode_commands(
    *,
    win: WindowMatch,
    region: tuple[int, int, int, int],
    out_path: Path,
    raw_path: Path,
    fps: int,
    resolution: tuple[int, int] | None,
    fit: str,
    backend: str,
    show_cursor: bool,
    ffmpeg_bin: str,
    screencapture_bin: str,
) -> tuple[list[str], list[str] | None]:
    """Build (record_cmd, encode_cmd) for the selected backend."""
    rx, ry, rw, rh = region
    if backend == "screencapture":
        # `-x` mutes sound, `-v` records video, `-R` crops strictly to the window rect (including xdive overlays).
        rec_cmd = [screencapture_bin, "-x", "-v"]
        if show_cursor:
            rec_cmd.append("-C")
        rec_cmd.extend(["-R", f"{rx},{ry},{rw},{rh}", str(raw_path)])
        vf = build_video_filter(resolution=resolution, fit=fit, fps=fps)
        enc_cmd = [
            ffmpeg_bin,
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(raw_path),
            "-vf",
            vf,
            "-c:v",
            "libx264",
            "-preset",
            "slow",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-an",
            str(out_path),
        ]
        return rec_cmd, enc_cmd

    if backend == "avfoundation":
        screen_dev = find_avfoundation_screen_index(ffmpeg_bin, win.display.index)
        scale = win.display.scale
        px = max(0, int(round((rx - win.display.x) * scale)))
        py = max(0, int(round((ry - win.display.y) * scale)))
        pw = max(2, int(round(rw * scale)))
        ph = max(2, int(round(rh * scale)))
        pw = min(pw - (pw % 2), win.display.pixel_width - px)
        ph = min(ph - (ph % 2), win.display.pixel_height - py)
        vf = build_video_filter(
            resolution=resolution,
            fit=fit,
            fps=fps,
            pre_crop=(px, py, max(2, pw - (pw % 2)), max(2, ph - (ph % 2))),
        )
        rec_cmd = [
            ffmpeg_bin,
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "avfoundation",
            "-framerate",
            str(fps),
            "-capture_cursor",
            "1" if show_cursor else "0",
            "-i",
            f"{screen_dev}:none",
            "-vf",
            vf,
            "-c:v",
            "libx264",
            "-preset",
            "medium",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-an",
            str(out_path),
        ]
        return rec_cmd, None

    raise ValueError(f"Unknown backend {backend!r}")


def _stop_recorder(proc: subprocess.Popen, backend: str) -> None:
    if proc.poll() is not None:
        return
    if backend == "avfoundation" and proc.stdin is not None:
        try:
            proc.stdin.write(b"q\n")
            proc.stdin.flush()
            proc.wait(timeout=8)
            return
        except (OSError, subprocess.TimeoutExpired):
            pass
    try:
        proc.send_signal(signal.SIGINT)
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=3)


def _run_steps(
    sock_path: Path,
    steps: list[dict[str, Any]],
    *,
    start_monotonic: float,
    pre_roll_s: float,
    post_roll_s: float,
    min_duration_s: float,
) -> list[dict[str, Any]]:
    """Execute timed control-socket actions without blocking prematurely."""
    results: list[dict[str, Any]] = []
    if pre_roll_s > 0:
        time.sleep(pre_roll_s)

    for idx, step in enumerate(steps):
        if "at_s" in step:
            target = start_monotonic + float(step["at_s"])
            wait = target - time.monotonic()
            if wait > 0:
                time.sleep(wait)
        elif "wait_s" in step:
            wait = float(step["wait_s"])
            if wait > 0:
                time.sleep(wait)
        payload = {k: v for k, v in step.items() if k not in ("at_s", "wait_s", "note")}
        reply = send_control(sock_path, payload)
        results.append({"step": idx, "op": payload.get("op"), "t_s": round(time.monotonic() - start_monotonic, 3), "reply": reply})

    if post_roll_s > 0:
        time.sleep(post_roll_s)
    remaining = min_duration_s - (time.monotonic() - start_monotonic)
    if remaining > 0:
        time.sleep(remaining)
    return results


def _probe_mp4(ffprobe_bin: str | None, out_path: Path) -> dict[str, Any]:
    if not ffprobe_bin or not out_path.is_file():
        return {}
    proc = subprocess.run(
        [
            ffprobe_bin,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,pix_fmt,width,height,avg_frame_rate:format=duration,size",
            "-of",
            "json",
            str(out_path),
        ],
        capture_output=True,
        text=True,
        timeout=10,
    )
    if proc.returncode != 0:
        return {}
    return json.loads(proc.stdout)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--list-windows", action="store_true", help="List visible onscreen windows and exit.")
    parser.add_argument("--window-title", help="Substring or regex matching the isolated target window title.")
    parser.add_argument("--app-name", help="Optional owner application name filter (e.g. Dia, Chrome, Notes).")
    parser.add_argument("--window-id", type=int, help="Exact CGWindowNumber of the isolated target window.")
    parser.add_argument("--out", help="Output path for the web-ready H.264 .mp4 clip.")
    parser.add_argument("--actions-json", help="Path to JSON action script driven via ~/.xdive/control-8765.sock.")
    parser.add_argument("--fps", type=int, default=DEFAULT_FPS, help=f"Output video framerate (default: {DEFAULT_FPS}).")
    parser.add_argument(
        "--resolution",
        default=DEFAULT_RESOLUTION,
        help=f"Output resolution WxH or 'native' (default: {DEFAULT_RESOLUTION} for 16:9 goxdive.com).",
    )
    parser.add_argument(
        "--fit",
        choices=("crop", "pad"),
        default="pad",
        help="How to fit non-16:9 windows into 16:9: 'pad' keeps full window chrome; 'crop' fills edge-to-edge (default: pad).",
    )
    parser.add_argument("--inset", type=int, default=0, help="Logical pixels to trim from each window edge (default: 0).")
    parser.add_argument(
        "--backend",
        choices=("screencapture", "avfoundation"),
        default="screencapture",
        help="Capture backend (default: screencapture -x -v -R; alternative: ffmpeg avfoundation).",
    )
    parser.add_argument("--show-cursor", action="store_true", help="Include OS cursor in recording (default: hidden).")
    parser.add_argument("--socket", default=DEFAULT_SOCKET, help=f"xdive control socket path (default: {DEFAULT_SOCKET}).")
    parser.add_argument("--pre-roll", type=float, default=0.4, help="Seconds to record before step 0 (default: 0.4).")
    parser.add_argument("--post-roll", type=float, default=0.8, help="Seconds to record after the last step (default: 0.8).")
    parser.add_argument("--duration", type=float, default=2.0, help="Minimum clip duration in seconds (default: 2.0).")
    parser.add_argument(
        "--allow-focus-steal",
        action="store_true",
        help="Permit click/type/hotkey verbs in actions JSON (default: refused to keep recording non-intrusive).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Resolve window bounds, validate actions & commands, probe xdive socket status, and exit without recording or acting.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.list_windows:
        rows = [
            {
                "window_id": w.window_id,
                "owner": w.owner_name,
                "title": w.title,
                "bounds": {"x": w.x, "y": w.y, "w": w.width, "h": w.height},
                "display_index": w.display.index,
            }
            for w in list_windows()
        ]
        print(json.dumps({"windows": rows}, indent=2))
        return 0

    if not args.out:
        raise SystemExit("--out is required unless --list-windows is set.")
    if args.fps < 1 or args.fps > 120:
        raise SystemExit("--fps must be between 1 and 120.")

    search_path = os.pathsep.join(
        [
            os.environ.get("PATH", ""),
            os.path.expanduser("~/.local/bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/sbin",
        ]
    )
    ffmpeg_bin = shutil.which("ffmpeg", path=search_path)
    ffprobe_bin = shutil.which("ffprobe", path=search_path)
    screencapture_bin = shutil.which("screencapture", path=search_path) or "/usr/sbin/screencapture"
    if not ffmpeg_bin:
        raise SystemExit("ffmpeg not found on PATH (checked ~/.local/bin, /opt/homebrew/bin, /usr/local/bin).")
    if args.backend == "screencapture" and not Path(screencapture_bin).is_file():
        raise SystemExit(f"screencapture binary not found at {screencapture_bin}")

    win = find_target_window(
        window_title=args.window_title,
        app_name=args.app_name,
        window_id=args.window_id,
    )
    region = clamped_capture_region(win, inset=max(0, args.inset))
    resolution = parse_resolution(args.resolution)
    actions_path = Path(args.actions_json).expanduser() if args.actions_json else None
    steps, cleanup = load_actions_plan(actions_path, win, allow_focus_steal=args.allow_focus_steal)
    sock_path = Path(os.path.expanduser(args.socket))
    out_path = Path(os.path.expanduser(args.out)).resolve()

    with tempfile.TemporaryDirectory(prefix="xdive-dogfood-") as tmpdir:
        raw_path = Path(tmpdir) / "capture.mov"
        rec_cmd, enc_cmd = build_capture_and_encode_commands(
            win=win,
            region=region,
            out_path=out_path,
            raw_path=raw_path,
            fps=args.fps,
            resolution=resolution,
            fit=args.fit,
            backend=args.backend,
            show_cursor=args.show_cursor,
            ffmpeg_bin=ffmpeg_bin,
            screencapture_bin=screencapture_bin,
        )

        if args.dry_run:
            socket_status: dict[str, Any]
            try:
                socket_status = probe_socket(sock_path, timeout_s=3.0)
            except Exception as exc:
                socket_status = {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
            plan = {
                "dry_run": True,
                "window": asdict(win),
                "capture_region": {"x": region[0], "y": region[1], "w": region[2], "h": region[3]},
                "backend": args.backend,
                "fps": args.fps,
                "resolution": args.resolution,
                "fit": args.fit,
                "out": str(out_path),
                "socket": str(sock_path),
                "socket_status": socket_status,
                "record_cmd": rec_cmd,
                "encode_cmd": enc_cmd,
                "expanded_steps": steps,
                "expanded_cleanup": cleanup,
            }
            print(json.dumps(plan, indent=2))
            return 0

        out_path.parent.mkdir(parents=True, exist_ok=True)
        # Verify xdive control socket is alive before recording if actions will be sent.
        if steps or cleanup:
            status = probe_socket(sock_path, timeout_s=5.0)
            if not status.get("ok"):
                raise SystemExit(f"xdive control socket at {sock_path} is not ready: {status}")

        proc = subprocess.Popen(
            rec_cmd,
            stdin=subprocess.PIPE if args.backend == "avfoundation" else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        start_t = time.monotonic()
        step_results: list[dict[str, Any]] = []
        try:
            # Give screencapture/ffmpeg a brief beat to open capture stream before step 0
            time.sleep(0.25)
            if proc.poll() is not None:
                err = (proc.stderr.read() if proc.stderr else b"").decode(errors="replace").strip()
                raise SystemExit(f"Recorder exited immediately (rc={proc.returncode}): {err}")
            step_results = _run_steps(
                sock_path,
                steps,
                start_monotonic=start_t,
                pre_roll_s=max(0.0, args.pre_roll),
                post_roll_s=max(0.0, args.post_roll),
                min_duration_s=max(0.0, args.duration),
            )
        finally:
            _stop_recorder(proc, args.backend)
            for item in cleanup:
                try:
                    payload = {k: v for k, v in item.items() if k not in ("at_s", "wait_s", "note")}
                    send_control(sock_path, payload, timeout_s=5.0)
                except Exception:
                    pass

        if enc_cmd is not None:
            if not raw_path.is_file() or raw_path.stat().st_size == 0:
                err = (proc.stderr.read() if proc.stderr else b"").decode(errors="replace").strip()
                raise SystemExit(f"Raw capture missing or empty at {raw_path}: {err}")
            subprocess.run(enc_cmd, check=True)

    probe = _probe_mp4(ffprobe_bin, out_path)
    summary = {
        "ok": True,
        "out": str(out_path),
        "window": {"window_id": win.window_id, "owner": win.owner_name, "title": win.title},
        "capture_region": {"x": region[0], "y": region[1], "w": region[2], "h": region[3]},
        "steps_executed": len(step_results),
        "step_results": step_results,
        "probe": probe,
    }
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
