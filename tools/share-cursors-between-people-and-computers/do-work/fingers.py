"""Finger cursors from the Mac camera: each tracked fingertip is its own cursor row.

Per camera frame (MediaPipe gesture recognizer; the model file is kept once in the person's cache folder by its
BLAKE3 name, read-data/settings.json `model`):
- every fingertip of every tracked hand is a row `<name>:<hand>-<finger>` (source finger, actor the person);
- a finger touching the thumb is a pinch, and a pinch is a click (each rising edge adds one to the row's clicks);
- a pinch over a live AI cursor row grabs it: the AI cursor follows the pinched finger until the pinch is let go,
  and every AI act refuses while it is held (the person's hand wins);
- the camera picture is mapped onto the main screen, mirrored (the camera faces the person), in top-left points.
The pointers are drawn by an overlay the caller passes in (any object with move(agent, x, y, text) and hide(agent));
without one, rows are written and nothing is drawn. Mode `system` also posts the real pointer with Quartz from the
index finger of the right hand.

Run: python3 -I fingers.py --seconds 20 [--screenshot OUT.png --at 8] [--video FILE] [--no-overlay]
"""

from __future__ import annotations

import argparse
import json
import math
import os
import statistics
import subprocess
import sys
import time
from pathlib import Path

import blake3

import rows

SETTINGS = json.loads((Path(__file__).resolve().parents[1] / "read-data" / "settings.json").read_text(encoding="utf-8"))
FINGERS = SETTINGS["fingertips"]  # name -> landmark index
THUMB = FINGERS["thumb"]


class GlobalInputRefusedError(PermissionError):
    """Raised fail-closed when a fixture-only cursor/steering path attempts global OS input."""


def is_fixture_only_env() -> bool:
    return os.environ.get("CURSOR_FIXTURE_ONLY", "").strip().lower() in ("1", "true", "yes", "on")


def hand_plate_angle_deg(hand_landmarks_list, *, aspect: float = 1.0, zero_offset_deg: float = 0.0) -> float | None:
    """Compute wheel/plate roll angle in degrees from tracked hand landmarks (`math.atan2`).

    - Two hands: angle of the line connecting the left and right hand wrist/middle-MCP centers
      (holding a plate or steering wheel with both hands).
    - One hand: angle across the palm from index MCP (landmark 5) to pinky MCP (landmark 17).
    - Zero hands: returns None (caller must treat as out-of-frame / stop).
    """
    if not hand_landmarks_list:
        return None
    if len(hand_landmarks_list) >= 2:
        centers = []
        for lms in hand_landmarks_list[:2]:
            cx = (float(lms[0].x) + float(lms[9].x)) * 0.5
            cy = (float(lms[0].y) + float(lms[9].y)) * 0.5
            # Mirrored camera x: invert so screen-left hand is smaller x
            centers.append((1.0 - cx, cy))
        centers.sort(key=lambda pt: pt[0])
        (lx, ly), (rx, ry) = centers[0], centers[1]
    else:
        lms = hand_landmarks_list[0]
        if len(lms) <= 17:
            return None
        lx, ly = 1.0 - float(lms[5].x), float(lms[5].y)
        rx, ry = 1.0 - float(lms[17].x), float(lms[17].y)
    dx = (rx - lx) * float(aspect)
    dy = ry - ly
    if abs(dx) <= 1e-12 and abs(dy) <= 1e-12:
        return 0.0
    ang = math.degrees(math.atan2(dy, dx)) - float(zero_offset_deg)
    while ang > 180.0:
        ang -= 360.0
    while ang < -180.0:
        ang += 360.0
    return round(ang, 4)


def self_name() -> str:
    """The signed-in person's name for the cursor label, from data. read-data/settings.json `person.name` holds it
    once a person row supplies it; while it is null the label reads `person.name_missing_label`."""
    return SETTINGS["person"]["name"] or SETTINGS["person"]["name_missing_label"]


def model_path() -> Path:
    """The gesture model in the cache folder by its BLAKE3 name. Refused when the file is not that model."""
    m = SETTINGS["model"]
    folder = Path(os.environ.get("MODEL_CACHE") or Path.home() / "Library" / "Caches" / m["cache_name"])
    path = folder / m["blake3"] / m["file"]
    if not path.exists():
        raise SystemExit(f"gesture model is not in the cache at {path}; nothing was started")
    if blake3.blake3(path.read_bytes()).hexdigest() != m["blake3"]:
        raise SystemExit(f"{path} is not the model its settings row names (BLAKE3 differs); nothing was started")
    return path


def screen_bounds() -> tuple[float, float, float, float]:
    import Quartz as Q

    r = Q.CGDisplayBounds(Q.CGMainDisplayID())
    return r.origin.x, r.origin.y, r.size.width, r.size.height


def _dist(a, b, aspect: float) -> float:
    dx = (a.x - b.x) * aspect
    dy = a.y - b.y
    return (dx * dx + dy * dy) ** 0.5


def _lm_xyz(lm) -> tuple[float, float, float]:
    """Extract mirrored 3D normalized coordinates ``(1 - x, y, z)`` from a hand landmark."""
    return (
        1.0 - float(getattr(lm, "x", 0.0)),
        float(getattr(lm, "y", 0.0)),
        float(getattr(lm, "z", 0.0)),
    )


def _dist3(a: tuple[float, float, float], b: tuple[float, float, float]) -> float:
    dx = a[0] - b[0]
    dy = a[1] - b[1]
    dz = a[2] - b[2]
    return math.sqrt(dx * dx + dy * dy + dz * dz)


# Finger (tip, mcp) MediaPipe landmark pairs for the four non-thumb fingers.
_NON_THUMB_PAIRS: tuple[tuple[str, int, int], ...] = (
    ("index", 8, 5),
    ("middle", 12, 9),
    ("ring", 16, 13),
    ("pinky", 20, 17),
)


def _finger_extension_ratios(lms, aspect: float) -> dict[str, float]:
    """Return ``tip_to_wrist / mcp_to_wrist`` for index, middle, ring, and pinky."""
    if len(lms) <= 20:
        return {}
    wrist = lms[0]
    ratios: dict[str, float] = {}
    for name, tip_idx, mcp_idx in _NON_THUMB_PAIRS:
        mcp_d = max(_dist(wrist, lms[mcp_idx], aspect), 1e-6)
        tip_d = _dist(wrist, lms[tip_idx], aspect)
        ratios[name] = tip_d / mcp_d
    return ratios


def _palm_center_lm(lms):
    """Return a synthetic landmark at the average of wrist (0) and middle MCP (9)."""
    class _Pt:
        __slots__ = ("x", "y", "z")

        def __init__(self, x: float, y: float, z: float) -> None:
            self.x = x
            self.y = y
            self.z = z

    return _Pt(
        (float(lms[0].x) + float(lms[9].x)) * 0.5,
        (float(lms[0].y) + float(lms[9].y)) * 0.5,
        (float(getattr(lms[0], "z", 0.0)) + float(getattr(lms[9], "z", 0.0))) * 0.5,
    )


class AppTargetedSink:
    """V72-1a/1b/1c app-targeted input delivery sink (scroll, palm pause, palm drag).

    Delivers events ONLY through an explicit callback or macOS ``CGEventPostToPid`` with a
    private event source (``kCGEventSourceStatePrivate``). NEVER calls ``_post_system`` and
    NEVER posts to a global HID tap.
    """

    def __init__(
        self,
        *,
        target_pid: int | None = None,
        dispatch=None,
    ) -> None:
        if target_pid is not None and int(target_pid) <= 0:
            raise ValueError(f"target_pid must be a positive OS PID, got {target_pid!r}")
        self.target_pid = int(target_pid) if target_pid is not None else None
        self._dispatch = dispatch
        self.events: list[dict] = []

    def emit(self, event: dict) -> dict:
        payload = dict(event)
        payload.setdefault("delivery_path", "app_targeted_pid")
        if self.target_pid is not None:
            payload.setdefault("target_pid", self.target_pid)
        self.events.append(payload)
        if self._dispatch is not None:
            self._dispatch(payload)
            return payload
        if self.target_pid is not None:
            self._post_to_pid(payload)
        return payload

    def _post_to_pid(self, payload: dict) -> None:
        """Deliver scroll or drag events directly to ``self.target_pid`` via ``CGEventPostToPid``."""
        kind = payload.get("kind")
        if kind == "palm_pause":
            # Pause/resume is an internal control state event, no OS mouse event needed.
            return
        import Quartz as Q

        src = Q.CGEventSourceCreate(Q.kCGEventSourceStatePrivate)
        x = float(payload.get("x", 0.0))
        y = float(payload.get("y", 0.0))
        if kind == "scroll":
            dy = int(round(float(payload.get("dy", 0.0))))
            dx = int(round(float(payload.get("dx", 0.0))))
            ev = Q.CGEventCreateScrollWheelEvent(src, Q.kCGScrollEventUnitPixel, 2, dy, dx)
        elif kind == "palm_drag_start":
            ev = Q.CGEventCreateMouseEvent(src, Q.kCGEventLeftMouseDown, (x, y), Q.kCGMouseButtonLeft)
        elif kind == "palm_drag_move":
            ev = Q.CGEventCreateMouseEvent(src, Q.kCGEventLeftMouseDragged, (x, y), Q.kCGMouseButtonLeft)
        elif kind == "palm_drag_end":
            ev = Q.CGEventCreateMouseEvent(src, Q.kCGEventLeftMouseUp, (x, y), Q.kCGMouseButtonLeft)
        else:
            return
        if ev is not None:
            Q.CGEventPostToPid(self.target_pid, ev)


def load_3d_verb_rows(settings: dict | None = None) -> list[dict]:
    """Return V73 2g 3D hand cursor verb rows from ``read-data/settings.json``."""
    cfg = settings if settings is not None else SETTINGS
    rows_3d = cfg.get("verbs_3d")
    return [dict(r) for r in rows_3d] if isinstance(rows_3d, list) else []


class HandVerb3DEvaluator:
    """V73 2g deterministic evaluator for 3D hand cursor verbs: ``point``, ``target``, ``path``, ``volume``."""

    def __init__(self, verb_rows: list[dict] | None = None) -> None:
        rows_list = verb_rows if verb_rows is not None else load_3d_verb_rows()
        self.rows_by_verb: dict[str, dict] = {
            str(r["verb"]): dict(r) for r in rows_list if isinstance(r, dict) and r.get("verb")
        }
        self._dwell_anchor: dict[str, tuple[tuple[float, float, float], float]] = {}
        self._target_locked: dict[str, bool] = {}
        self._path_points: dict[str, list[list[float]]] = {}
        self.events: list[dict] = []

    def evaluate(
        self,
        hand_landmarks_list,
        handedness_list,
        *,
        aspect: float,
        now: float,
        pinched_by_hand: dict[str, bool] | None = None,
    ) -> list[dict]:
        """Evaluate all configured 3D verbs for one frame and return emitted verb events."""
        frame_events: list[dict] = []
        pinched_map = pinched_by_hand or {}
        hands_data: list[tuple[str, Any, dict[str, float]]] = []
        for hi, lms in enumerate(hand_landmarks_list or ()):
            if len(lms) <= 20:
                continue
            hand = handedness_list[hi][0].category_name[0] if hi < len(handedness_list) else ("R" if hi == 0 else "L")
            ratios = _finger_extension_ratios(lms, aspect)
            hands_data.append((hand, lms, ratios))

        # 1. Single-hand verbs: point, target, path
        point_cfg = self.rows_by_verb.get("point")
        target_cfg = self.rows_by_verb.get("target")
        path_cfg = self.rows_by_verb.get("path")

        seen_hands: set[str] = set()
        for hand, lms, ratios in hands_data:
            seen_hands.add(hand)
            is_pinched = bool(pinched_map.get(hand, False))

            # Verb: point (index extended, middle/ring/pinky curled -> 3D unit ray)
            is_pointing = False
            if point_cfg is not None and ratios:
                idx_min = float(point_cfg.get("index_extension_min", 1.35))
                other_max = float(point_cfg.get("other_curled_max", 1.15))
                if (
                    ratios.get("index", 0.0) >= idx_min
                    and ratios.get("middle", 9.0) <= other_max
                    and ratios.get("ring", 9.0) <= other_max
                    and ratios.get("pinky", 9.0) <= other_max
                ):
                    is_pointing = True
                    from_i = int(point_cfg.get("ray_from_landmark", 5))
                    to_i = int(point_cfg.get("ray_to_landmark", 8))
                    origin = _lm_xyz(lms[from_i])
                    tip = _lm_xyz(lms[to_i])
                    dx, dy, dz = tip[0] - origin[0], tip[1] - origin[1], tip[2] - origin[2]
                    norm = math.sqrt(dx * dx + dy * dy + dz * dz) or 1.0
                    direction = [round(dx / norm, 6), round(dy / norm, 6), round(dz / norm, 6)]
                    frame_events.append(
                        {
                            "verb_id": point_cfg.get("id", "verb:3d:point"),
                            "verb": "point",
                            "hand": hand,
                            "timestamp": now,
                            "origin": [round(origin[0], 6), round(origin[1], 6), round(origin[2], 6)],
                            "tip": [round(tip[0], 6), round(tip[1], 6), round(tip[2], 6)],
                            "direction": direction,
                        }
                    )

            # Verb: target (3D anchor lock by dwell or pinch confirmation)
            if target_cfg is not None:
                anchor_i = int(target_cfg.get("anchor_landmark", 8))
                pt = _lm_xyz(lms[anchor_i])
                max_jitter = float(target_cfg.get("max_jitter_norm", 0.035))
                dwell_req = float(target_cfg.get("dwell_seconds", 0.35))
                pinch_ok = bool(target_cfg.get("pinch_confirm", True))

                if pinch_ok and is_pinched:
                    self._dwell_anchor[hand] = (pt, now)
                    self._target_locked[hand] = True
                    frame_events.append(
                        {
                            "verb_id": target_cfg.get("id", "verb:3d:target"),
                            "verb": "target",
                            "hand": hand,
                            "timestamp": now,
                            "point": [round(pt[0], 6), round(pt[1], 6), round(pt[2], 6)],
                            "locked_by": "pinch",
                            "dwell_s": 0.0,
                        }
                    )
                elif is_pointing:
                    prev = self._dwell_anchor.get(hand)
                    if prev is None or _dist3(prev[0], pt) > max_jitter:
                        self._dwell_anchor[hand] = (pt, now)
                        self._target_locked[hand] = False
                    else:
                        elapsed = now - prev[1]
                        if elapsed >= dwell_req:
                            self._target_locked[hand] = True
                            frame_events.append(
                                {
                                    "verb_id": target_cfg.get("id", "verb:3d:target"),
                                    "verb": "target",
                                    "hand": hand,
                                    "timestamp": now,
                                    "point": [round(pt[0], 6), round(pt[1], 6), round(pt[2], 6)],
                                    "locked_by": "dwell",
                                    "dwell_s": round(elapsed, 4),
                                }
                            )
                else:
                    self._dwell_anchor.pop(hand, None)
                    self._target_locked[hand] = False

            # Verb: path (3D polyline trail while pinching or moving in point trace)
            if path_cfg is not None:
                trace_i = int(path_cfg.get("trace_landmark", 8))
                min_step = float(path_cfg.get("min_step_norm", 0.015))
                max_pts = int(path_cfg.get("max_points", 256))
                if is_pinched or is_pointing:
                    pt = _lm_xyz(lms[trace_i])
                    pts = self._path_points.setdefault(hand, [])
                    if not pts or _dist3(tuple(pts[-1]), pt) >= min_step:
                        if len(pts) < max_pts:
                            pts.append([round(pt[0], 6), round(pt[1], 6), round(pt[2], 6)])
                    if len(pts) >= 2:
                        total_len = sum(_dist3(tuple(pts[i - 1]), tuple(pts[i])) for i in range(1, len(pts)))
                        frame_events.append(
                            {
                                "verb_id": path_cfg.get("id", "verb:3d:path"),
                                "verb": "path",
                                "hand": hand,
                                "timestamp": now,
                                "points": [list(p) for p in pts],
                                "point_count": len(pts),
                                "length_3d": round(total_len, 6),
                                "closed": False,
                            }
                        )
                elif hand in self._path_points:
                    pts = self._path_points.pop(hand)
                    if len(pts) >= 2:
                        total_len = sum(_dist3(tuple(pts[i - 1]), tuple(pts[i])) for i in range(1, len(pts)))
                        frame_events.append(
                            {
                                "verb_id": path_cfg.get("id", "verb:3d:path"),
                                "verb": "path",
                                "hand": hand,
                                "timestamp": now,
                                "points": [list(p) for p in pts],
                                "point_count": len(pts),
                                "length_3d": round(total_len, 6),
                                "closed": True,
                            }
                        )

        # Clean up tracking state for vanished hands
        for stale in list(self._dwell_anchor):
            if stale not in seen_hands:
                self._dwell_anchor.pop(stale, None)
                self._target_locked.pop(stale, None)
        for stale in list(self._path_points):
            if stale not in seen_hands:
                self._path_points.pop(stale, None)

        # 2. Two-hand verb: volume (3D bounding box across two tracked hands)
        volume_cfg = self.rows_by_verb.get("volume")
        if volume_cfg is not None and len(hands_data) >= 2:
            corner_i = int(volume_cfg.get("corner_landmark", 8))
            min_ext = float(volume_cfg.get("min_extent_norm", 0.04))
            a = _lm_xyz(hands_data[0][1][corner_i])
            b = _lm_xyz(hands_data[1][1][corner_i])
            mn = [round(min(a[i], b[i]), 6) for i in range(3)]
            mx = [round(max(a[i], b[i]), 6) for i in range(3)]
            ext = [round(mx[i] - mn[i], 6) for i in range(3)]
            if max(ext) >= min_ext:
                center = [round((mn[i] + mx[i]) * 0.5, 6) for i in range(3)]
                vol = round(ext[0] * ext[1] * ext[2], 8)
                frame_events.append(
                    {
                        "verb_id": volume_cfg.get("id", "verb:3d:volume"),
                        "verb": "volume",
                        "hands": [hands_data[0][0], hands_data[1][0]],
                        "timestamp": now,
                        "min": mn,
                        "max": mx,
                        "center": center,
                        "extent": ext,
                        "volume_units": vol,
                    }
                )

        self.events.extend(frame_events)
        return frame_events


def _post_system(kind: str, x: float, y: float, *, fixture_only: bool = False) -> None:
    if fixture_only or is_fixture_only_env():
        raise GlobalInputRefusedError(
            "fixture-only fence: global OS mouse events (Quartz CGEventPost) are refused"
        )
    import Quartz as Q

    kinds = {
        "move": Q.kCGEventMouseMoved,
        "down": Q.kCGEventLeftMouseDown,
        "up": Q.kCGEventLeftMouseUp,
        "drag": Q.kCGEventLeftMouseDragged,
    }
    ev = Q.CGEventCreateMouseEvent(None, kinds[kind], (x, y), Q.kCGMouseButtonLeft)
    Q.CGEventPost(Q.kCGHIDEventTap, ev)


class FingerTracker:
    def __init__(
        self,
        person: str,
        mode: str,
        overlay,
        db_path: str | None,
        *,
        fixture_only: bool = False,
        target_pid: int | None = None,
        app_sink: AppTargetedSink | None = None,
        settings: dict | None = None,
    ):
        self.fixture_only = bool(fixture_only or is_fixture_only_env() or mode == "fixture")
        if self.fixture_only and mode == "system":
            raise GlobalInputRefusedError(
                "fixture-only fence: FingerTracker refuses mode='system' when fixture_only is active"
            )
        self.settings = settings if settings is not None else SETTINGS
        self.person = person
        self.mode = mode
        self.overlay = overlay
        self.conn = rows.open_store(db_path)
        self.computer = rows.this_computer()
        self.bounds = screen_bounds()
        self.smooth: dict[str, tuple[float, float]] = {}
        self.pinched: dict[str, bool] = {}
        self.clicks: dict[str, int] = {}
        self.grabs: dict[str, str] = {}  # person cursor id -> AI row id it holds
        self.grab_radius = self.settings["grab_radius_points"]
        self.alpha = self.settings["smooth"]
        self.close = self.settings["pinch"]["close"]
        self.open = self.settings["pinch"]["open"]
        self.system_down = False
        self.last_plate_angle_deg: float | None = None
        self.frame_ms: list[float] = []
        self.hands_seen = 0
        self.frames = 0
        self.rows_written = 0
        self.grab_events: list[dict] = []
        # V72-1a/1b/1c: app-targeted scroll, palm pause, palm drag (never _post_system or HID tap)
        self.app_sink = app_sink if app_sink is not None else (
            AppTargetedSink(target_pid=target_pid) if target_pid is not None else None
        )
        self.paused = False
        self._palm_open_since: dict[str, float] = {}
        self._palm_pause_cooldown_until: dict[str, float] = {}
        self._scroll_prev: dict[str, tuple[float, float]] = {}
        self._palm_drag_active: dict[str, tuple[float, float]] = {}
        self.gesture_events: list[dict] = []
        # V73 2g: 3D hand cursor verbs (point, target, path, volume) from DATA rows
        self.verb_3d = HandVerb3DEvaluator(load_3d_verb_rows(self.settings))
        self.last_3d_verbs: list[dict] = []

    def cursor_id(self, hand: str, finger: str) -> str:
        return f"{self.person}:{hand}-{finger}"

    def label(self, hand: str, finger: str) -> str:
        return f"{self.person} {hand.lower()} {finger}"

    def _to_screen(self, lm) -> tuple[float, float]:
        x0, y0, w, h = self.bounds
        return x0 + (1.0 - lm.x) * w, y0 + lm.y * h  # mirrored: the camera faces the person

    def _ai_rows_near(self, x: float, y: float) -> list[dict]:
        found = []
        for r in rows.read(self.conn, live_only=True):
            if r["actor_kind"] != "ai" or r["held_by"] is not None or r["x"] is None:
                continue
            d = ((r["x"] - x) ** 2 + (r["y"] - y) ** 2) ** 0.5
            if d <= self.grab_radius:
                found.append((d, r))
        return [r for _, r in sorted(found, key=lambda t: t[0])]

    def _step_app_targeted_gestures(self, hand: str, lms, aspect: float, now: float) -> None:
        """V72-1a/1b/1c: evaluate palm pause, two-finger scroll, and palm drag through ``self.app_sink``.

        NEVER calls ``_post_system`` or global HID taps.
        """
        if len(lms) <= 20:
            return
        gcfg = self.settings.get("app_targeted_gestures") or {}
        pause_cfg = gcfg.get("palm_pause") or {}
        scroll_cfg = gcfg.get("scroll") or {}
        drag_cfg = gcfg.get("palm_drag") or {}

        ratios = _finger_extension_ratios(lms, aspect)
        if not ratios:
            return
        palm_x, palm_y = self._to_screen(_palm_center_lm(lms))

        # 1. V72-1b Palm Pause (open palm dwell toggles pause/resume)
        pause_ext = float(pause_cfg.get("extension_ratio", 1.35))
        open_min = int(pause_cfg.get("open_fingers_min", 4))
        dwell_s = float(pause_cfg.get("dwell_seconds", 0.65))
        cooldown_s = float(pause_cfg.get("cooldown_seconds", 0.8))
        extended_count = sum(1 for r in ratios.values() if r >= pause_ext)
        is_open_palm = extended_count >= open_min

        if is_open_palm:
            if now >= self._palm_pause_cooldown_until.get(hand, 0.0):
                started = self._palm_open_since.setdefault(hand, now)
                if now - started >= dwell_s:
                    self.paused = not self.paused
                    self._palm_open_since.pop(hand, None)
                    self._palm_pause_cooldown_until[hand] = now + cooldown_s
                    ev = {
                        "kind": "palm_pause",
                        "paused": self.paused,
                        "hand": hand,
                        "x": round(palm_x, 2),
                        "y": round(palm_y, 2),
                        "timestamp": now,
                    }
                    self.gesture_events.append(ev)
                    if self.app_sink is not None:
                        self.app_sink.emit(ev)
            # Clear active drag/scroll tracking while palm is open
            self._scroll_prev.pop(hand, None)
            if hand in self._palm_drag_active:
                self._end_palm_drag(hand, palm_x, palm_y, now)
            return
        else:
            self._palm_open_since.pop(hand, None)

        # While paused, suppress scroll and palm drag delivery
        if self.paused:
            self._scroll_prev.pop(hand, None)
            if hand in self._palm_drag_active:
                self._end_palm_drag(hand, palm_x, palm_y, now)
            return

        # 2. V72-1a App-targeted two-finger scroll (index + middle extended, ring + pinky curled)
        sc_ext = float(scroll_cfg.get("extension_ratio", 1.35))
        sc_curl = float(scroll_cfg.get("curl_ratio", 1.15))
        is_scroll_pose = (
            ratios.get("index", 0.0) >= sc_ext
            and ratios.get("middle", 0.0) >= sc_ext
            and ratios.get("ring", 9.0) <= sc_curl
            and ratios.get("pinky", 9.0) <= sc_curl
        )
        if is_scroll_pose:
            ix, iy = self._to_screen(lms[8])
            mx, my = self._to_screen(lms[12])
            mid_x, mid_y = (ix + mx) * 0.5, (iy + my) * 0.5
            prev = self._scroll_prev.get(hand)
            self._scroll_prev[hand] = (mid_x, mid_y)
            if prev is not None:
                raw_dx = mid_x - prev[0]
                raw_dy = mid_y - prev[1]
                deadzone = float(scroll_cfg.get("deadzone_px", 4.0))
                gain = float(scroll_cfg.get("gain", 1.2))
                max_d = float(scroll_cfg.get("max_delta_per_frame", 48.0))
                sign = -1.0 if bool(scroll_cfg.get("invert", False)) else 1.0
                if abs(raw_dy) >= deadzone or abs(raw_dx) >= deadzone:
                    dy = max(-max_d, min(max_d, raw_dy * gain * sign))
                    dx = max(-max_d, min(max_d, raw_dx * gain * sign))
                    ev = {
                        "kind": "scroll",
                        "hand": hand,
                        "x": round(mid_x, 2),
                        "y": round(mid_y, 2),
                        "dx": round(dx, 3),
                        "dy": round(dy, 3),
                        "timestamp": now,
                    }
                    self.gesture_events.append(ev)
                    if self.app_sink is not None:
                        self.app_sink.emit(ev)
            if hand in self._palm_drag_active:
                self._end_palm_drag(hand, palm_x, palm_y, now)
            return
        else:
            self._scroll_prev.pop(hand, None)

        # 3. V72-1c App-targeted palm drag (closed fist/palm drags without _post_system)
        drag_curl = float(drag_cfg.get("curl_ratio", 0.95))
        closed_min = int(drag_cfg.get("closed_fingers_min", 4))
        min_move = float(drag_cfg.get("min_move_px", 2.5))
        curled_count = sum(1 for r in ratios.values() if r <= drag_curl)
        is_closed_palm = curled_count >= closed_min

        if is_closed_palm:
            if hand not in self._palm_drag_active:
                self._palm_drag_active[hand] = (palm_x, palm_y)
                ev = {
                    "kind": "palm_drag_start",
                    "hand": hand,
                    "x": round(palm_x, 2),
                    "y": round(palm_y, 2),
                    "timestamp": now,
                }
                self.gesture_events.append(ev)
                if self.app_sink is not None:
                    self.app_sink.emit(ev)
            else:
                ox, oy = self._palm_drag_active[hand]
                if math.hypot(palm_x - ox, palm_y - oy) >= min_move:
                    self._palm_drag_active[hand] = (palm_x, palm_y)
                    ev = {
                        "kind": "palm_drag_move",
                        "hand": hand,
                        "x": round(palm_x, 2),
                        "y": round(palm_y, 2),
                        "dx": round(palm_x - ox, 2),
                        "dy": round(palm_y - oy, 2),
                        "timestamp": now,
                    }
                    self.gesture_events.append(ev)
                    if self.app_sink is not None:
                        self.app_sink.emit(ev)
        elif hand in self._palm_drag_active:
            self._end_palm_drag(hand, palm_x, palm_y, now)

    def _end_palm_drag(self, hand: str, x: float, y: float, now: float) -> None:
        self._palm_drag_active.pop(hand, None)
        ev = {
            "kind": "palm_drag_end",
            "hand": hand,
            "x": round(x, 2),
            "y": round(y, 2),
            "timestamp": now,
        }
        self.gesture_events.append(ev)
        if self.app_sink is not None:
            self.app_sink.emit(ev)

    def step(self, result, aspect: float, now: float) -> None:
        batch: list[dict] = []
        seen_ids: set[str] = set()
        seen_hands: set[str] = set()
        pinched_by_hand: dict[str, bool] = {}
        self.last_plate_angle_deg = hand_plate_angle_deg(result.hand_landmarks, aspect=aspect)
        for hi, lms in enumerate(result.hand_landmarks):
            self.hands_seen += 1
            hand = result.handedness[hi][0].category_name[0]  # 'L' or 'R' (camera's view, mirrored)
            seen_hands.add(hand)
            scale = max(_dist(lms[0], lms[9], aspect), 1e-6)  # wrist to middle knuckle
            hand_pinched = False
            for finger, idx in FINGERS.items():
                cid = self.cursor_id(hand, finger)
                seen_ids.add(cid)
                tip = lms[idx]
                sx, sy = self._to_screen(tip)
                if cid in self.smooth:
                    ox, oy = self.smooth[cid]
                    sx, sy = self.alpha * sx + (1 - self.alpha) * ox, self.alpha * sy + (1 - self.alpha) * oy
                self.smooth[cid] = (sx, sy)

                was = self.pinched.get(cid, False)
                pinch_now = False
                if finger != "thumb":
                    ratio = _dist(lms[THUMB], tip, aspect) / scale
                    pinch_now = ratio < self.close or (was and ratio < self.open)
                if finger == "index" and pinch_now:
                    hand_pinched = True
                self.pinched[cid] = pinch_now
                if pinch_now and not was:
                    self.clicks[cid] = self.clicks.get(cid, 0) + 1
                    self._on_press(cid, sx, sy)
                if was and not pinch_now:
                    self._on_release(cid, sx, sy)
                if cid in self.grabs and pinch_now:
                    ai_id = self.grabs[cid]
                    rows.move_held(self.conn, ai_id, sx, sy, cid)
                    if self.overlay is not None:
                        self.overlay.move(ai_id.removeprefix("ai:"), sx, sy, f"held by {self.person}")

                text = "pinch = click" if pinch_now else ""
                if self.overlay is not None:
                    self.overlay.move(self.label(hand, finger), sx, sy, text)
                batch.append({
                    "id": cid, "actor": self.person, "actor_kind": "person", "source": "finger",
                    "computer": self.computer, "mode": self.mode, "x": sx, "y": sy,
                    "colour": rows.colour_for(cid), "label": self.label(hand, finger),
                    "pinched": pinch_now, "clicks": self.clicks.get(cid, 0), "held_by": None,
                })
                if self.mode == "system" and hand == "R" and finger == "index":
                    self._system_pointer(sx, sy, pinch_now, was)
            pinched_by_hand[hand] = hand_pinched
            self._step_app_targeted_gestures(hand, lms, aspect, now)
        # Release any active palm drags for hands that left frame
        for stale_hand in list(self._palm_drag_active):
            if stale_hand not in seen_hands:
                ox, oy = self._palm_drag_active[stale_hand]
                self._end_palm_drag(stale_hand, ox, oy, now)
        for stale_hand in list(self._scroll_prev):
            if stale_hand not in seen_hands:
                self._scroll_prev.pop(stale_hand, None)
        for stale_hand in list(self._palm_open_since):
            if stale_hand not in seen_hands:
                self._palm_open_since.pop(stale_hand, None)
        # V73 2g: evaluate 3D hand cursor verbs (point, target, path, volume)
        self.last_3d_verbs = self.verb_3d.evaluate(
            result.hand_landmarks,
            result.handedness,
            aspect=aspect,
            now=now,
            pinched_by_hand=pinched_by_hand,
        )
        # A finger no longer tracked stops being a pointer: its pinch ends with it.
        for cid in list(self.pinched):
            if cid not in seen_ids and self.pinched[cid]:
                self.pinched[cid] = False
                if cid in self.grabs:
                    self._on_release(cid, *self.smooth.get(cid, (0.0, 0.0)))
        rows.put_many(self.conn, batch)
        self.rows_written += len(batch)

    def keep_ai_row(self, agent: str, x: float, y: float) -> None:
        """Keep a pinned AI pointer's row live (its writer updates it every frame, as an act does)."""
        rows.put(self.conn, rows.ai_row(agent, x, y))

    def _system_pointer(self, x: float, y: float, pinch_now: bool, was: bool) -> None:
        if self.fixture_only or is_fixture_only_env():
            raise GlobalInputRefusedError(
                "fixture-only fence: _system_pointer cannot emit global OS mouse events"
            )
        if pinch_now and not was:
            _post_system("down", x, y, fixture_only=self.fixture_only)
            self.system_down = True
        elif was and not pinch_now and self.system_down:
            _post_system("up", x, y, fixture_only=self.fixture_only)
            self.system_down = False
        elif self.system_down:
            _post_system("drag", x, y, fixture_only=self.fixture_only)
        else:
            _post_system("move", x, y, fixture_only=self.fixture_only)

    def _on_press(self, cid: str, x: float, y: float) -> None:
        near = self._ai_rows_near(x, y)
        if not near:
            return
        ai = near[0]
        self.grabs[cid] = ai["id"]
        rows.move_held(self.conn, ai["id"], x, y, cid)
        self.grab_events.append({"event": "grab", "by": cid, "ai": ai["actor"], "at": [round(x), round(y)]})

    def _on_release(self, cid: str, x: float, y: float) -> None:
        ai_id = self.grabs.pop(cid, None)
        if ai_id is not None:
            rows.move_held(self.conn, ai_id, x, y, None)
            self.grab_events.append({"event": "let go", "by": cid, "ai": ai_id, "at": [round(x), round(y)]})

    def summary(self, store: str) -> dict:
        ms = self.frame_ms
        return {
            "frames": self.frames,
            "hand_detections": self.hands_seen,
            "rows_written": self.rows_written,
            "clicks": dict(self.clicks),
            "grab_events": self.grab_events,
            "frame_ms_p50": round(statistics.median(ms), 1) if ms else None,
            "frame_ms_p95": round(sorted(ms)[int(0.95 * (len(ms) - 1))], 1) if ms else None,
            "store": store,
        }


def run(person: str, seconds: float, mode: str, screenshot: str | None, at: float, db_path: str | None,
        overlay, camera: int | None, video: str | None = None,
        ai_pins: list[tuple[str, float, float]] | None = None) -> dict:
    # Heavy camera and model packages load only when the camera tracker runs, not at import (brain start).
    import cv2
    import mediapipe as mp
    from mediapipe.tasks import python as mp_tasks
    from mediapipe.tasks.python import vision
    model = model_path()
    options = vision.GestureRecognizerOptions(
        base_options=mp_tasks.BaseOptions(model_asset_path=str(model)),
        running_mode=vision.RunningMode.VIDEO,
        num_hands=SETTINGS["hands"],
        min_hand_detection_confidence=0.5,
        min_hand_presence_confidence=0.5,
        min_tracking_confidence=0.5,
    )
    recognizer = vision.GestureRecognizer.create_from_options(options)
    cam = SETTINGS["camera"]
    if video is not None:
        # A recording stands in for the camera (nobody in front of it): its frames are read in order, at their pace.
        cap = cv2.VideoCapture(video)
    else:
        cap = cv2.VideoCapture(cam["index"] if camera is None else camera, cv2.CAP_AVFOUNDATION)
        cap.set(cv2.CAP_PROP_FRAME_WIDTH, cam["width"])
        cap.set(cv2.CAP_PROP_FRAME_HEIGHT, cam["height"])
    if not cap.isOpened():
        raise SystemExit("the camera did not open; nothing was started")
    fps = (cap.get(cv2.CAP_PROP_FPS) or 30.0) if video is not None else 30.0
    tracker = FingerTracker(person, mode, overlay, db_path)
    t0 = time.monotonic()
    shot_done = screenshot is None
    try:
        while True:
            now = time.monotonic() - t0
            if now >= seconds:
                break
            ok, frame = cap.read()
            if not ok:
                if video is not None:
                    break  # the recording ended
                raise SystemExit("the camera stopped giving frames")
            h, w = frame.shape[:2]
            t_frame = time.perf_counter()
            rgb = cv2.cvtColor(frame, cv2.COLOR_BGR2RGB)
            image = mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb)
            result = recognizer.recognize_for_video(image, int(now * 1000))
            tracker.step(result, w / h, now)
            for name, px, py in ai_pins or []:
                # An AI pointer held in place for the run: its row is kept live here, and the overlay is drawn.
                tracker.keep_ai_row(name, px, py)
                if overlay is not None:
                    overlay.move(name, px, py, "AI pointer")
            tracker.frames += 1
            tracker.frame_ms.append((time.perf_counter() - t_frame) * 1000)
            if video is not None:
                wait = tracker.frames / fps - (time.monotonic() - t0)
                if wait > 0:
                    time.sleep(wait)
            if not shot_done and now >= at:
                subprocess.run(["screencapture", "-x", screenshot], check=True)
                shot_done = True
    finally:
        cap.release()
        recognizer.close()
        tracker.conn.close()
        if overlay is not None:
            overlay.close()
    out = tracker.summary(str(Path(db_path) if db_path else rows.default_path()))
    if screenshot and not shot_done:
        out["screenshot"] = "not taken: the run ended before the screenshot time"
    return out


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="fingers", description=__doc__.split("\n")[0])
    p.add_argument("--seconds", type=float, default=20.0)
    p.add_argument("--mode", choices=["virtual", "system"], default=SETTINGS["mode"])
    p.add_argument("--screenshot", help="save the screen to this PNG once")
    p.add_argument("--at", type=float, default=0.0, help="seconds into the run when the screenshot is taken")
    p.add_argument("--db", help="cursor store path (default: CURSOR_ROWS_FILE)")
    p.add_argument("--camera", type=int, help="camera index (default: read-data/settings.json camera.index)")
    p.add_argument("--video", help="a recording to read as the camera")
    p.add_argument("--ai", action="append", default=[], metavar="NAME@X,Y",
                   help="hold an AI pointer named NAME at screen point X,Y for the run (repeatable)")
    args = p.parse_args(argv)
    pins = []
    for spec in args.ai:
        name, _, xy = spec.partition("@")
        x, _, y = xy.partition(",")
        pins.append((name, float(x), float(y)))
    # Standalone: no overlay, so the rows are written and nothing is drawn. A host app's glue passes its overlay to run().
    result = run(self_name(), args.seconds, args.mode, args.screenshot, args.at, args.db,
                 None, args.camera, args.video, pins)
    print(json.dumps(result, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
