"""Palm-normalized adaptive gesture tracking, pose dwell gates, 9-point affine gaze
calibration, and per-profile gesture-to-action bindings.

Mathematical smoothing, hysteresis, dwell gates, and least-squares gaze calibration ported
from `gesture-pilot` (MIT License, Copyright (c) 2026 Deen Dabbagh):
- `PalmNormalizedTracker` (`Gesture.hpp` `GPTracker`):
  - Active-zone crop `x = clamp((tip.x - 0.18) / 0.64, 0, 1)`, `y = clamp((tip.y - 0.15) / 0.65, 0, 1)`
  - 5-frame open-hand ready gate (`gap > 0.55`)
  - Pinch hysteresis: `< 0.32` for 3 frames -> DOWN; `> 0.52` while held -> UP
  - 2-finger vertical scroll with 4-frame entry deadzone (`gap > 0.55`, `dy = clamp(int((last_y - tip.y) * 1400), -70, 70)`, `abs(dy) >= 4`)
  - Deadzone `d > 0.004` + velocity-adaptive gain `k = clamp(d * 5.0, 0.22, 0.72)`
- `PoseGate` (`Controls.hpp`): 0.75s palm pause dwell, 0.28s middle-pinch action dwell
- `AffineGazeCalibrator` (`Controls.hpp` `Gaze`): 9-point least-squares affine fit with
  degeneracy rejection (`det < 1e-9 or det < 0.08 * xx * yy`) and residual gate (`mean_err < 0.19`)
- `TargetCapture` & `GazeAccuracy` (`Controls.hpp`)
- `GestureBindingTable`: pure DATA default bindings (`read-data/default-gestures.json`)
  with per-profile custom overrides and fail-closed disable support.
"""

from __future__ import annotations

import copy
import json
import math
import os
import shutil
import subprocess
from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import Enum
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence
import uuid

DEFAULT_BINDINGS_PATH = Path(__file__).resolve().parents[1] / "read-data" / "default-gestures.json"

_GLOBAL_INPUT_ACTION_PREFIXES = ("system.global", "os.hid", "global.", "hid.global")


class GlobalInputRefusedError(PermissionError):
    """Raised fail-closed when a fixture-only control path attempts global OS input."""


def assert_fixture_only(
    target_mode: str | None = None,
    *,
    fixture_only: bool = True,
    action: str | None = None,
    global_hid: bool = False,
) -> None:
    """Fail-closed fence preventing fixture/steering/game paths from posting global OS input."""
    if not fixture_only:
        return
    if global_hid:
        raise GlobalInputRefusedError("fixture-only fence: global OS HID input is refused")
    mode_low = str(target_mode or "").strip().lower()
    if mode_low in ("system", "global", "os_hid", "hid"):
        raise GlobalInputRefusedError(
            f"fixture-only fence: target mode {target_mode!r} would emit global OS input and is refused"
        )
    act_low = str(action or "").strip().lower()
    if act_low and any(act_low.startswith(pref) for pref in _GLOBAL_INPUT_ACTION_PREFIXES):
        raise GlobalInputRefusedError(
            f"fixture-only fence: action {action!r} targets global OS input and is refused"
        )


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_attn_id(prefix: str = "attn") -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


def _clamp(value: float, lo: float, hi: float) -> float:
    return lo if value < lo else hi if value > hi else value


@dataclass(slots=True)
class Point:
    """2D normalized point (top-left origin, mirrored camera coordinates)."""

    x: float = 0.0
    y: float = 0.0

    def as_tuple(self) -> tuple[float, float]:
        return (self.x, self.y)


GPPoint = Point


class GestureAction(str, Enum):
    IDLE = "idle"
    MOVE = "move"
    DOWN = "down"
    DRAG = "drag"
    UP = "up"
    SCROLL = "scroll"


@dataclass(slots=True)
class GestureEvent:
    action: GestureAction
    point: Point
    dy: int = 0


def palm_normalized_gap(
    thumb_tip: Point | tuple[float, float],
    finger_tip: Point | tuple[float, float],
    wrist: Point | tuple[float, float],
    middle_mcp: Point | tuple[float, float],
    *,
    aspect: float = 1.0,
) -> float:
    """Compute thumb-to-finger distance in palm widths (wrist -> middle MCP)."""
    ax, ay = thumb_tip.as_tuple() if isinstance(thumb_tip, Point) else thumb_tip
    bx, by = finger_tip.as_tuple() if isinstance(finger_tip, Point) else finger_tip
    wx, wy = wrist.as_tuple() if isinstance(wrist, Point) else wrist
    mx, my = middle_mcp.as_tuple() if isinstance(middle_mcp, Point) else middle_mcp

    palm = math.hypot((wx - mx) * aspect, wy - my)
    if palm <= 1e-9:
        return 0.0
    return math.hypot((ax - bx) * aspect, ay - by) / palm


class PalmNormalizedTracker:
    """Velocity-adaptive palm-normalized cursor, pinch hysteresis, and 2-finger scroll tracker."""

    CROP_X_OFFSET = 0.18
    CROP_X_SPAN = 0.64
    CROP_Y_OFFSET = 0.15
    CROP_Y_SPAN = 0.65

    OPEN_GAP = 0.55
    READY_FRAMES = 5
    PINCH_DOWN_GAP = 0.32
    PINCH_DOWN_FRAMES = 3
    PINCH_UP_GAP = 0.52
    SCROLL_DEADZONE_FRAMES = 4
    SCROLL_SCALE = 1400.0
    SCROLL_CLAMP = 70
    SCROLL_MIN_DY = 4
    MOVE_DEADZONE = 0.004
    GAIN_SLOPE = 5.0
    GAIN_MIN = 0.22
    GAIN_MAX = 0.72

    def __init__(self) -> None:
        self.cursor: Point = Point(0.0, 0.0)
        self.ready: bool = False
        self.held: bool = False
        self.scrolling: bool = False
        self.open_frames: int = 0
        self.closed_frames: int = 0
        self.spread_frames: int = 0
        self.last_y: float = 0.0

    def reset(self) -> GestureEvent:
        """Reset tracking state (emits UP if a pinch was held so no drag stays stuck)."""
        ev = GestureEvent(GestureAction.UP if self.held else GestureAction.IDLE, Point(self.cursor.x, self.cursor.y))
        self.cursor = Point(0.0, 0.0)
        self.ready = False
        self.held = False
        self.scrolling = False
        self.open_frames = 0
        self.closed_frames = 0
        self.spread_frames = 0
        self.last_y = 0.0
        return ev

    def feed(self, tip: Point | tuple[float, float], gap: float, two_fingers: bool = False) -> GestureEvent:
        """Feed one normalized fingertip sample + palm-width pinch gap + two-finger spread flag."""
        tx, ty = tip.as_tuple() if isinstance(tip, Point) else (float(tip[0]), float(tip[1]))
        target = Point(
            _clamp((tx - self.CROP_X_OFFSET) / self.CROP_X_SPAN, 0.0, 1.0),
            _clamp((ty - self.CROP_Y_OFFSET) / self.CROP_Y_SPAN, 0.0, 1.0),
        )

        if not self.ready:
            self.cursor = target
            self.open_frames = self.open_frames + 1 if gap > self.OPEN_GAP else 0
            self.ready = self.open_frames >= self.READY_FRAMES
            return GestureEvent(
                GestureAction.MOVE if self.ready else GestureAction.IDLE,
                Point(self.cursor.x, self.cursor.y),
            )

        if self.held and gap > self.PINCH_UP_GAP:
            self.held = False
            self.closed_frames = 0
            return GestureEvent(GestureAction.UP, Point(self.cursor.x, self.cursor.y))

        if not self.held and two_fingers and gap > self.OPEN_GAP:
            self.closed_frames = 0
            self.spread_frames += 1
            if self.spread_frames < self.SCROLL_DEADZONE_FRAMES:
                return GestureEvent(GestureAction.IDLE, Point(self.cursor.x, self.cursor.y))
            if not self.scrolling:
                self.scrolling = True
                self.last_y = ty
            dy = int(_clamp(int((self.last_y - ty) * self.SCROLL_SCALE), -self.SCROLL_CLAMP, self.SCROLL_CLAMP))
            if abs(dy) < self.SCROLL_MIN_DY:
                return GestureEvent(GestureAction.IDLE, Point(self.cursor.x, self.cursor.y))
            self.last_y = ty
            return GestureEvent(GestureAction.SCROLL, Point(self.cursor.x, self.cursor.y), dy=dy)

        self.spread_frames = 0
        self.scrolling = False

        if not self.held and gap < self.PINCH_DOWN_GAP:
            self.closed_frames += 1
            if self.closed_frames >= self.PINCH_DOWN_FRAMES:
                self.held = True
                return GestureEvent(GestureAction.DOWN, Point(self.cursor.x, self.cursor.y))
            return GestureEvent(GestureAction.IDLE, Point(self.cursor.x, self.cursor.y))

        self.closed_frames = 0
        d = math.hypot(target.x - self.cursor.x, target.y - self.cursor.y)
        if d > self.MOVE_DEADZONE:
            k = _clamp(d * self.GAIN_SLOPE, self.GAIN_MIN, self.GAIN_MAX)
            self.cursor.x += k * (target.x - self.cursor.x)
            self.cursor.y += k * (target.y - self.cursor.y)

        return GestureEvent(
            GestureAction.DRAG if self.held else GestureAction.MOVE,
            Point(self.cursor.x, self.cursor.y),
        )


class Pose(str, Enum):
    NONE = "none"
    PALM = "palm"
    MIDDLE_PINCH = "middle_pinch"


class PoseGate:
    """Dwell-gated pose detector (0.75s palm pause / 0.28s pinch action; fires once per hold)."""

    PALM_DWELL_S = 0.75
    PINCH_DWELL_S = 0.28

    def __init__(self, *, dwell_overrides: dict[str, float] | None = None) -> None:
        self.current: str = Pose.NONE.value
        self.since: float = 0.0
        self.fired: bool = False
        self._dwells: dict[str, float] = {
            Pose.PALM.value: self.PALM_DWELL_S,
            Pose.MIDDLE_PINCH.value: self.PINCH_DWELL_S,
        }
        if dwell_overrides:
            for k, v in dwell_overrides.items():
                self._dwells[str(k)] = float(v)

    def dwell_for(self, pose: Pose | str) -> float:
        key = pose.value if isinstance(pose, Pose) else str(pose)
        return self._dwells.get(key, self.PINCH_DWELL_S)

    def update(self, pose: Pose | str, now: float) -> bool:
        """Return True on the single frame when `pose` crosses its dwell threshold."""
        key = pose.value if isinstance(pose, Pose) else str(pose)
        ts = float(now)
        if self.current != key:
            self.current = key
            self.since = ts
            self.fired = False
        if key == Pose.NONE.value or self.fired:
            return False
        if (ts - self.since) + 1e-9 < self.dwell_for(key):
            return False
        self.fired = True
        return True

    def reset(self) -> None:
        self.current = Pose.NONE.value
        self.since = 0.0
        self.fired = False


class AffineGazeCalibrator:
    """9-point least-squares affine mapping from binocular pupil offsets to display coordinates."""

    MIN_DET = 1e-9
    MIN_CONDITION_RATIO = 0.08
    MAX_MEAN_ERROR = 0.19

    def __init__(self) -> None:
        self.samples: list[Point] = [Point(0.0, 0.0) for _ in range(9)]
        self.mean: Point = Point(0.0, 0.0)
        self.x_axis: Point = Point(0.0, 0.0)
        self.y_axis: Point = Point(0.0, 0.0)
        self.ready: bool = False
        self.mean_error: float | None = None

    @staticmethod
    def target(index: int) -> Point:
        if not 0 <= index < 9:
            raise ValueError(f"calibration target index must be in 0..8, got {index}")
        return Point(0.1 + 0.4 * (index % 3), 0.1 + 0.4 * (index // 3))

    def set_sample(self, index: int, sample: Point | tuple[float, float]) -> None:
        if not 0 <= index < 9:
            raise ValueError(f"calibration sample index must be in 0..8, got {index}")
        pt = sample if isinstance(sample, Point) else Point(float(sample[0]), float(sample[1]))
        self.samples[index] = Point(pt.x, pt.y)

    def predict(self, sample: Point | tuple[float, float]) -> Point:
        px, py = sample.as_tuple() if isinstance(sample, Point) else (float(sample[0]), float(sample[1]))
        x = px - self.mean.x
        y = py - self.mean.y
        return Point(
            _clamp(0.5 + x * self.x_axis.x + y * self.x_axis.y, 0.0, 1.0),
            _clamp(0.5 + x * self.y_axis.x + y * self.y_axis.y, 0.0, 1.0),
        )

    def fit(self, samples: Sequence[Point | tuple[float, float]] | None = None) -> bool:
        """Fit 9-point affine calibration. Rejects degenerate/collinear samples (`det < 0.08 * xx * yy`)."""
        if samples is not None:
            if len(samples) != 9:
                raise ValueError(f"expected exactly 9 calibration samples, got {len(samples)}")
            for i, s in enumerate(samples):
                self.set_sample(i, s)

        self.ready = False
        self.mean_error = None
        mx = sum(p.x for p in self.samples) / 9.0
        my = sum(p.y for p in self.samples) / 9.0
        self.mean = Point(mx, my)

        xx = xy = yy = xu = xv = yu = yv = 0.0
        for i in range(9):
            t = self.target(i)
            x = self.samples[i].x - mx
            y = self.samples[i].y - my
            xx += x * x
            xy += x * y
            yy += y * y
            xu += x * (t.x - 0.5)
            xv += x * (t.y - 0.5)
            yu += y * (t.x - 0.5)
            yv += y * (t.y - 0.5)

        det = xx * yy - xy * xy
        if det < self.MIN_DET or det < self.MIN_CONDITION_RATIO * xx * yy:
            return False

        self.x_axis = Point((yy * xu - xy * yu) / det, (xx * yu - xy * xu) / det)
        self.y_axis = Point((yy * xv - xy * yv) / det, (xx * yv - xy * xv) / det)

        error = 0.0
        for i in range(9):
            pred = self.predict(self.samples[i])
            t = self.target(i)
            error += math.hypot(pred.x - t.x, pred.y - t.y)
        self.mean_error = error / 9.0
        self.ready = self.mean_error < self.MAX_MEAN_ERROR
        return self.ready


@dataclass(slots=True)
class TargetCapture:
    """Consecutive valid-frame gaze target capture (Controls.hpp TargetCapture)."""

    SETTLE_S: float = 2.0
    HOLD_S: float = 1.5
    TIMEOUT_S: float = 18.0
    FEEDBACK_S: float = 0.65

    start: float = 0.0
    previous: float = 0.0
    elapsed: float = 0.0
    saved: float = 0.0
    count: int = 0
    sum_point: Point = field(default_factory=Point)

    def expired(self, now: float) -> bool:
        return not self.saved and (now - self.start) >= self.TIMEOUT_S

    def progress(self) -> float:
        return min(1.0, self.elapsed / self.HOLD_S)

    def feed(self, point: Point | tuple[float, float], valid: bool, now: float) -> bool:
        if self.saved or self.expired(now) or (now - self.start) < self.SETTLE_S:
            return False
        if not valid:
            self.previous = 0.0
            return False
        if self.previous and now > self.previous and (now - self.previous) < 0.4:
            self.elapsed += now - self.previous
        self.previous = now
        px, py = point.as_tuple() if isinstance(point, Point) else (float(point[0]), float(point[1]))
        self.sum_point.x += px
        self.sum_point.y += py
        self.count += 1
        if self.elapsed < self.HOLD_S or self.count < 8:
            return False
        self.saved = now
        return True

    def average(self) -> Point:
        if self.count == 0:
            return Point(0.0, 0.0)
        return Point(self.sum_point.x / self.count, self.sum_point.y / self.count)


class GazeAccuracy:
    """Independent 5-point gaze validation accuracy tracker (Controls.hpp Accuracy)."""

    TARGETS: tuple[Point, ...] = (
        Point(0.28, 0.28),
        Point(0.74, 0.65),
        Point(0.31, 0.76),
        Point(0.69, 0.22),
        Point(0.52, 0.61),
    )

    def __init__(self) -> None:
        self.distance: float = 0.0
        self.worst: float = 0.0
        self.local_sum: float = 0.0
        self.frames: int = 0
        self.inside: int = 0
        self.completed: int = 0
        self.filtered: Point = Point(0.0, 0.0)

    def sample(self, prediction: Point | tuple[float, float], width: float, height: float) -> None:
        if self.completed >= len(self.TARGETS):
            return
        px, py = prediction.as_tuple() if isinstance(prediction, Point) else (float(prediction[0]), float(prediction[1]))
        if self.frames == 0:
            self.filtered = Point(px, py)
        else:
            self.filtered.x += 0.2 * (px - self.filtered.x)
            self.filtered.y += 0.2 * (py - self.filtered.y)
        t = self.TARGETS[self.completed]
        d = math.hypot((self.filtered.x - t.x) * width, (self.filtered.y - t.y) * height)
        self.local_sum += d
        self.frames += 1

    def finish(self) -> None:
        if self.frames == 0 or self.completed >= len(self.TARGETS):
            return
        err = self.local_sum / self.frames
        self.distance += err
        self.worst = max(self.worst, err)
        if err <= 22.0:
            self.inside += 1
        self.completed += 1
        self.frames = 0
        self.local_sum = 0.0

    def mean(self) -> float:
        return (self.distance / self.completed) if self.completed else 0.0


class GestureBindingTable:
    """Open DATA gesture-to-action binding resolver with modes and per-profile overrides.

    Pure DATA: supports arbitrary gesture names, arbitrary action targets, and
    arbitrary context modes (e.g. `canvas`, `decision`, `viewport_3d`, or any
    caller-defined mode) with zero closed enums and zero hardcoded app names.
    """

    def __init__(
        self,
        defaults: dict[str, dict[str, Any]] | None = None,
        *,
        dwell_seconds: dict[str, float] | None = None,
        modes: dict[str, dict[str, dict[str, Any] | str]] | None = None,
        steering_defaults: dict[str, Any] | None = None,
        attention_defaults: dict[str, Any] | None = None,
    ) -> None:
        self._defaults: dict[str, dict[str, Any]] = {}
        self._dwell_seconds: dict[str, float] = {
            Pose.PALM.value: PoseGate.PALM_DWELL_S,
            Pose.MIDDLE_PINCH.value: PoseGate.PINCH_DWELL_S,
        }
        if dwell_seconds:
            for k, v in dwell_seconds.items():
                self._dwell_seconds[str(k)] = float(v)
        for gesture, spec in (defaults or {}).items():
            self._defaults[str(gesture)] = self._normalize_spec(str(gesture), spec, source="default")
        self._modes: dict[str, dict[str, dict[str, Any] | None]] = {}
        for mname, mspecs in (modes or {}).items():
            if isinstance(mspecs, Mapping):
                self.register_mode(str(mname), dict(mspecs))
        self._profiles: dict[str, dict[str, dict[str, Any] | None]] = {}
        self.steering_defaults: dict[str, Any] = copy.deepcopy(dict(steering_defaults or {}))
        self.attention_defaults: dict[str, Any] = copy.deepcopy(dict(attention_defaults or {}))

    @classmethod
    def load_default(cls, path: str | Path | None = None) -> GestureBindingTable:
        p = Path(path) if path is not None else DEFAULT_BINDINGS_PATH
        raw = json.loads(p.read_text(encoding="utf-8"))
        return cls(
            defaults=raw.get("bindings") or {},
            dwell_seconds=raw.get("dwell_seconds") or {},
            modes=raw.get("modes") or {},
            steering_defaults=raw.get("steering_defaults") or {},
            attention_defaults=raw.get("attention_defaults") or {},
        )

    @staticmethod
    def _normalize_spec(
        gesture: str,
        spec: dict[str, Any] | str,
        *,
        source: str,
    ) -> dict[str, Any]:
        if isinstance(spec, str):
            action = spec.strip()
            if not action:
                raise ValueError(f"gesture {gesture!r} action must be non-empty")
            return {
                "gesture": gesture,
                "action": action,
                "description": "",
                "dwell_s": 0.0,
                "params": {},
                "disabled": False,
                "source": source,
            }
        if not isinstance(spec, dict):
            raise ValueError(f"gesture {gesture!r} binding must be a dict, str, or None")
        if spec.get("disabled") is True:
            return {
                "gesture": gesture,
                "action": None,
                "description": str(spec.get("description") or ""),
                "dwell_s": float(spec.get("dwell_s", 0.0)),
                "params": copy.deepcopy(dict(spec.get("params") or {})),
                "disabled": True,
                "source": source,
            }
        action = str(spec.get("action") or "").strip()
        if not action:
            raise ValueError(f"gesture {gesture!r} binding missing non-empty `action`")
        return {
            "gesture": gesture,
            "action": action,
            "description": str(spec.get("description") or ""),
            "dwell_s": float(spec.get("dwell_s", 0.0)),
            "params": copy.deepcopy(dict(spec.get("params") or {})),
            "disabled": False,
            "source": source,
        }

    def register_mode(
        self,
        mode: str,
        bindings: Mapping[str, dict[str, Any] | str | None],
    ) -> dict[str, dict[str, Any]]:
        """Register or update an open DATA steering/action mode table (e.g. `canvas`, `decision`, `viewport_3d`)."""
        mname = str(mode).strip()
        if not mname:
            raise ValueError("mode name must be a non-empty string")
        bucket = self._modes.setdefault(mname, {})
        for gesture, spec in bindings.items():
            gname = str(gesture).strip()
            if not gname:
                raise ValueError("gesture name must be non-empty")
            if spec is None:
                bucket[gname] = None
            else:
                bucket[gname] = self._normalize_spec(gname, spec, source=f"mode:{mname}")
        return self.list_bindings(mode=mname)

    def list_modes(self) -> list[str]:
        return sorted(self._modes.keys())

    def register_profile(
        self,
        profile_id: str,
        overrides: dict[str, dict[str, Any] | str | None],
    ) -> dict[str, dict[str, Any]]:
        """Register or update custom gesture overrides for a person/actor profile."""
        pid = str(profile_id).strip()
        if not pid:
            raise ValueError("profile_id must be a non-empty string")
        bucket = self._profiles.setdefault(pid, {})
        for gesture, spec in overrides.items():
            gname = str(gesture).strip()
            if not gname:
                raise ValueError("gesture name must be non-empty")
            if spec is None:
                bucket[gname] = None
            else:
                bucket[gname] = self._normalize_spec(gname, spec, source=f"profile:{pid}")
        return self.list_bindings(profile_id=pid)

    def clear_profile(self, profile_id: str) -> bool:
        return self._profiles.pop(profile_id, None) is not None

    def resolve(
        self,
        gesture: str,
        *,
        profile_id: str | None = None,
        mode: str | None = None,
    ) -> dict[str, Any] | None:
        """Resolve `gesture` using precedence: profile override -> mode table -> default.

        Returns None if disabled or unbound.
        """
        gname = str(gesture).strip()
        if profile_id is not None and profile_id in self._profiles:
            overrides = self._profiles[profile_id]
            if gname in overrides:
                entry = overrides[gname]
                if entry is None or entry.get("disabled"):
                    return None
                return copy.deepcopy(entry)
        if mode is not None and mode in self._modes:
            mbucket = self._modes[mode]
            if gname in mbucket:
                entry = mbucket[gname]
                if entry is None or entry.get("disabled"):
                    return None
                return copy.deepcopy(entry)
        default_entry = self._defaults.get(gname)
        if default_entry is None or default_entry.get("disabled"):
            return None
        return copy.deepcopy(default_entry)

    def list_bindings(
        self,
        profile_id: str | None = None,
        *,
        mode: str | None = None,
    ) -> dict[str, dict[str, Any]]:
        """Return all active gesture bindings for `profile_id` and optional `mode`."""
        names = set(self._defaults.keys())
        if mode is not None and mode in self._modes:
            names.update(self._modes[mode].keys())
        if profile_id is not None and profile_id in self._profiles:
            names.update(self._profiles[profile_id].keys())
        out: dict[str, dict[str, Any]] = {}
        for gname in sorted(names):
            resolved = self.resolve(gname, profile_id=profile_id, mode=mode)
            if resolved is not None:
                out[gname] = resolved
        return out

    def dispatch_gesture(
        self,
        gesture: str,
        *,
        payload: Mapping[str, Any] | None = None,
        profile_id: str | None = None,
        mode: str | None = None,
        fixture_only: bool = True,
        target_mode: str | None = None,
        target_sink: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any] | None:
        """Resolve an open DATA gesture trigger into an action event and optionally deliver
        it to an explicit fixture `target_sink` (refusing any global OS input when `fixture_only=True`)."""
        assert_fixture_only(target_mode, fixture_only=fixture_only)
        resolved = self.resolve(gesture, profile_id=profile_id, mode=mode)
        if resolved is None:
            return None
        action = str(resolved["action"])
        assert_fixture_only(
            target_mode,
            fixture_only=fixture_only or bool((resolved.get("params") or {}).get("fixture_only")),
            action=action,
        )
        event = {
            "gesture": resolved["gesture"],
            "action": action,
            "mode": mode,
            "profile_id": profile_id,
            "source": resolved["source"],
            "params": copy.deepcopy(resolved.get("params") or {}),
            "payload": copy.deepcopy(dict(payload or {})),
            "fixture_only": bool(fixture_only),
        }
        if target_sink is not None:
            target_sink(copy.deepcopy(event))
        return event

    def make_pose_gate(
        self,
        profile_id: str | None = None,
        *,
        mode: str | None = None,
    ) -> PoseGate:
        """Build a PoseGate honoring default, mode, or profile-customized dwell thresholds."""
        dwells = dict(self._dwell_seconds)
        for gesture_key, pose_key in (
            ("palm_hold", Pose.PALM.value),
            ("middle_pinch_hold", Pose.MIDDLE_PINCH.value),
            ("fist_stop", "fist_stop"),
            ("wave", "wave"),
        ):
            b = self.resolve(gesture_key, profile_id=profile_id, mode=mode)
            if b is not None and b.get("dwell_s", 0.0) > 0.0:
                dwells[pose_key] = float(b["dwell_s"])
        return PoseGate(dwell_overrides=dwells)


# ---------------------------------------------------------------- Hand/Plate Angle & Steering Control Loop


def compute_wheel_angle_deg(
    left_point: Point | tuple[float, float],
    right_point: Point | tuple[float, float],
    *,
    aspect: float = 1.0,
    zero_offset_deg: float = 0.0,
) -> float:
    """Compute wheel/plate roll angle in degrees (`[-180, 180]`) from two hand/plate points (`ledger:game:003`).

    Positive angle = clockwise tilt (right side lower than left side in top-left image coords).
    """
    lx, ly = left_point.as_tuple() if isinstance(left_point, Point) else (float(left_point[0]), float(left_point[1]))
    rx, ry = right_point.as_tuple() if isinstance(right_point, Point) else (float(right_point[0]), float(right_point[1]))
    dx = (rx - lx) * float(aspect)
    dy = ry - ly
    if abs(dx) <= 1e-12 and abs(dy) <= 1e-12:
        return 0.0
    raw = math.degrees(math.atan2(dy, dx)) - float(zero_offset_deg)
    while raw > 180.0:
        raw -= 360.0
    while raw < -180.0:
        raw += 360.0
    return round(raw, 4)


class SteeringController:
    """DATA-driven hand/plate wheel angle -> steering control loop with:
    - live control tweaking (`sensitivity`, `dead_zone_deg`, `max_angle_deg`, `smoothing`, `control_budget_ms`),
    - fail-safe stop when hand/plate leaves the frame (`ledger:game:009`),
    - latency budget + over-steer guard (`ledger:game:011`),
    - fail-closed fixture-only fence refusing global OS input (`ledger:game:006`),
    - open DATA gesture-steering table dispatch (`default-gestures.json`).
    """

    def __init__(
        self,
        *,
        bindings: GestureBindingTable | None = None,
        mode: str = "viewport_3d",
        profile_id: str | None = None,
        fixture_only: bool = True,
        config: Mapping[str, Any] | None = None,
    ) -> None:
        self.bindings = bindings if bindings is not None else GestureBindingTable.load_default()
        self.mode = str(mode)
        self.profile_id = profile_id
        self.fixture_only = bool(fixture_only)

        defaults = {
            "dead_zone_deg": 4.0,
            "max_angle_deg": 45.0,
            "sensitivity": 1.0,
            "smoothing": 0.35,
            "control_budget_ms": 80.0,
            "severe_latency_multiplier": 2.0,
            "max_steer_rate_per_s": 3.0,
            "hand_loss_timeout_ms": 250.0,
            "invert": False,
        }
        defaults.update(self.bindings.steering_defaults or {})
        if config:
            defaults.update(dict(config))

        self.dead_zone_deg: float = float(defaults["dead_zone_deg"])
        self.max_angle_deg: float = max(1.0, float(defaults["max_angle_deg"]))
        self.sensitivity: float = float(defaults["sensitivity"])
        self.smoothing: float = _clamp(float(defaults["smoothing"]), 0.01, 1.0)
        self.control_budget_ms: float = max(1.0, float(defaults["control_budget_ms"]))
        self.severe_latency_multiplier: float = max(1.0, float(defaults["severe_latency_multiplier"]))
        self.max_steer_rate_per_s: float = max(0.1, float(defaults["max_steer_rate_per_s"]))
        self.hand_loss_timeout_ms: float = max(1.0, float(defaults["hand_loss_timeout_ms"]))
        self.invert: bool = bool(defaults["invert"])

        self.zero_offset_deg: float = 0.0
        self.steer: float = 0.0
        self.active: bool = False
        self.stopped_reason: str | None = None
        self.last_valid_ms: float | None = None
        self.last_tick_ms: float | None = None

    def calibrate_zero(
        self,
        left_point: Point | tuple[float, float],
        right_point: Point | tuple[float, float],
        *,
        aspect: float = 1.0,
    ) -> float:
        """Calibrate neutral (straight-ahead) angle for the held plate/hands."""
        self.zero_offset_deg = compute_wheel_angle_deg(left_point, right_point, aspect=aspect, zero_offset_deg=0.0)
        return self.zero_offset_deg

    def tweak(self, **params: Any) -> dict[str, Any]:
        """Hot-update live control parameters (sensitivity, dead_zone_deg, max_angle_deg, etc.) while driving."""
        allowed = {
            "dead_zone_deg",
            "max_angle_deg",
            "sensitivity",
            "smoothing",
            "control_budget_ms",
            "severe_latency_multiplier",
            "max_steer_rate_per_s",
            "hand_loss_timeout_ms",
            "invert",
        }
        for key, val in params.items():
            if key not in allowed:
                raise ValueError(f"unknown live steering parameter: {key!r}")
            if key == "invert":
                self.invert = bool(val)
            elif key == "dead_zone_deg":
                self.dead_zone_deg = max(0.0, float(val))
            elif key == "max_angle_deg":
                self.max_angle_deg = max(1.0, float(val))
            elif key == "sensitivity":
                self.sensitivity = max(0.05, float(val))
            elif key == "smoothing":
                self.smoothing = _clamp(float(val), 0.01, 1.0)
            elif key == "control_budget_ms":
                self.control_budget_ms = max(1.0, float(val))
            elif key == "severe_latency_multiplier":
                self.severe_latency_multiplier = max(1.0, float(val))
            elif key == "max_steer_rate_per_s":
                self.max_steer_rate_per_s = max(0.1, float(val))
            elif key == "hand_loss_timeout_ms":
                self.hand_loss_timeout_ms = max(1.0, float(val))
        return self.live_config()

    def live_config(self) -> dict[str, Any]:
        return {
            "dead_zone_deg": self.dead_zone_deg,
            "max_angle_deg": self.max_angle_deg,
            "sensitivity": self.sensitivity,
            "smoothing": self.smoothing,
            "control_budget_ms": self.control_budget_ms,
            "severe_latency_multiplier": self.severe_latency_multiplier,
            "max_steer_rate_per_s": self.max_steer_rate_per_s,
            "hand_loss_timeout_ms": self.hand_loss_timeout_ms,
            "invert": self.invert,
            "zero_offset_deg": self.zero_offset_deg,
            "fixture_only": self.fixture_only,
        }

    def step_frame(
        self,
        *,
        now_ms: float,
        left_point: Point | tuple[float, float] | None = None,
        right_point: Point | tuple[float, float] | None = None,
        angle_deg: float | None = None,
        hand_present: bool = True,
        gesture: str | None = None,
        captured_at_ms: float | None = None,
        frame_latency_ms: float | None = None,
        aspect: float = 1.0,
        target_mode: str = "fixture",
        target_sink: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any]:
        """Process one camera/pose frame into a fixture-fenced steering event."""
        assert_fixture_only(target_mode, fixture_only=self.fixture_only)

        now = float(now_ms)
        dt_s = max(1e-3, (now - self.last_tick_ms) / 1000.0) if self.last_tick_ms is not None else (1.0 / 30.0)
        self.last_tick_ms = now

        # Explicit fist-stop immediately halts steering and fires DATA stop binding.
        if gesture == "fist_stop":
            self.steer = 0.0
            self.active = False
            self.stopped_reason = "fist_stop"
            binding = self.bindings.resolve("fist_stop", profile_id=self.profile_id, mode=self.mode)
            event = {
                "active": False,
                "send_input": True,
                "steer": 0.0,
                "angle_deg": 0.0,
                "gesture": "fist_stop",
                "action": binding["action"] if binding else "control.emergency_stop",
                "stopped_reason": "fist_stop",
                "over_steer_guarded": False,
                "latency_ms": 0.0,
                "fixture_only": self.fixture_only,
                "now_ms": now,
            }
            if target_sink is not None:
                target_sink(copy.deepcopy(event))
            return event

        # Hand or plate out of frame -> stop and send NO further steering input (`ledger:game:009`).
        has_pose = hand_present and (
            angle_deg is not None or (left_point is not None and right_point is not None)
        )
        timed_out = (
            not has_pose
            and self.last_valid_ms is not None
            and (now - self.last_valid_ms) >= self.hand_loss_timeout_ms
        )
        if not has_pose:
            was_active = self.active
            self.steer = 0.0
            self.active = False
            self.stopped_reason = "hand_out_of_frame" if not timed_out else "hand_loss_timeout"
            stop_binding = self.bindings.resolve("fist_stop", profile_id=self.profile_id, mode=self.mode)
            # Only emit a single zeroing stop frame on the active->lost transition; send NOTHING afterwards.
            send_stop = False
            event = {
                "active": False,
                "send_input": send_stop,
                "was_active": was_active,
                "steer": 0.0,
                "angle_deg": None,
                "gesture": None,
                "action": stop_binding["action"] if stop_binding else "control.emergency_stop",
                "stopped_reason": self.stopped_reason,
                "over_steer_guarded": False,
                "latency_ms": None,
                "fixture_only": self.fixture_only,
                "now_ms": now,
            }
            return event

        # Compute calibrated roll angle
        if angle_deg is not None:
            ang = float(angle_deg) - self.zero_offset_deg
        else:
            assert left_point is not None and right_point is not None
            ang = compute_wheel_angle_deg(
                left_point,
                right_point,
                aspect=aspect,
                zero_offset_deg=self.zero_offset_deg,
            )

        # Compute frame latency & evaluate control budget (`ledger:game:011`)
        if frame_latency_ms is not None:
            latency_ms = max(0.0, float(frame_latency_ms))
        elif captured_at_ms is not None:
            latency_ms = max(0.0, now - float(captured_at_ms))
        else:
            latency_ms = 0.0

        severe_limit = self.control_budget_ms * self.severe_latency_multiplier
        if latency_ms > severe_limit:
            # Stale frame well above budget: decay steering safely & withhold stale input to prevent over-steer.
            self.steer = round(self.steer * 0.5, 4)
            return {
                "active": self.active,
                "send_input": False,
                "steer": self.steer,
                "angle_deg": round(ang, 4),
                "gesture": gesture or "plate_steer",
                "action": None,
                "stopped_reason": None,
                "over_steer_guarded": True,
                "guard_reason": "latency_severely_above_budget",
                "latency_ms": round(latency_ms, 2),
                "control_budget_ms": self.control_budget_ms,
                "fixture_only": self.fixture_only,
                "now_ms": now,
            }

        # Dead zone + sensitivity normalization
        if abs(ang) <= self.dead_zone_deg:
            raw_steer = 0.0
        else:
            effective = (abs(ang) - self.dead_zone_deg) / max(1.0, self.max_angle_deg - self.dead_zone_deg)
            raw_steer = math.copysign(_clamp(effective * self.sensitivity, 0.0, 1.0), ang)
        if self.invert:
            raw_steer = -raw_steer

        over_steer_guarded = False
        guard_reason: str | None = None
        alpha = self.smoothing
        if latency_ms > self.control_budget_ms:
            over_steer_guarded = True
            guard_reason = "latency_above_budget"
            # Attenuate gain proportionally to over-budget ratio so delayed frames cannot oscillate/over-steer
            ratio = self.control_budget_ms / max(latency_ms, 1e-6)
            alpha = min(alpha, max(0.05, alpha * ratio * 0.5))

        blended = self.steer + alpha * (raw_steer - self.steer)
        max_delta = self.max_steer_rate_per_s * dt_s
        if over_steer_guarded:
            max_delta *= 0.5
        delta = _clamp(blended - self.steer, -max_delta, max_delta)
        self.steer = round(_clamp(self.steer + delta, -1.0, 1.0), 4)
        self.active = True
        self.stopped_reason = None
        self.last_valid_ms = now

        gname = gesture or "plate_steer"
        resolved = self.bindings.resolve(gname, profile_id=self.profile_id, mode=self.mode)
        action = resolved["action"] if resolved else "viewport.steer"
        assert_fixture_only(target_mode, fixture_only=self.fixture_only, action=action)

        event = {
            "active": True,
            "send_input": True,
            "steer": self.steer,
            "raw_steer": round(raw_steer, 4),
            "angle_deg": round(ang, 4),
            "gesture": gname,
            "action": action,
            "params": copy.deepcopy(resolved.get("params") or {}) if resolved else {},
            "stopped_reason": None,
            "over_steer_guarded": over_steer_guarded,
            "guard_reason": guard_reason,
            "latency_ms": round(latency_ms, 2),
            "control_budget_ms": self.control_budget_ms,
            "fixture_only": self.fixture_only,
            "now_ms": now,
        }
        if target_sink is not None:
            target_sink(copy.deepcopy(event))
        return event


# ---------------------------------------------------------------- Cursor & Gaze -> Attention Rows


def _load_attention_defaults(path: str | Path | None = None) -> dict[str, Any]:
    p = Path(path) if path is not None else DEFAULT_BINDINGS_PATH
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
        return dict(raw.get("attention_defaults") or {})
    except OSError:
        return {}


def point_and_hover_from_cursors(
    samples: Sequence[Mapping[str, Any]],
    *,
    thresholds: Mapping[str, Any] | None = None,
    display_id: str = "display:primary",
) -> list[dict[str, Any]]:
    """Derive `point` and `hover` attention rows `{actor, kind, region, time}` from cursor rows
    (`ledger:attention:003`), strictly isolating each actor (never merged across actors)."""
    cfg = _load_attention_defaults()
    if thresholds:
        cfg.update(dict(thresholds))
    point_r = float(cfg.get("point_radius_px", 16.0))
    hover_dwell_s = float(cfg.get("hover_dwell_s", 0.6))
    hover_r = float(cfg.get("hover_radius_px", 18.0))

    by_actor: dict[str, list[dict[str, Any]]] = {}
    for s in samples:
        if s.get("x") is None or s.get("y") is None:
            continue
        actor = str(s.get("actor") or s.get("id") or "").strip()
        if not actor:
            continue
        by_actor.setdefault(actor, []).append(dict(s))

    rows_out: list[dict[str, Any]] = []
    for actor, actor_samples in by_actor.items():
        ordered = sorted(actor_samples, key=lambda r: float(r.get("updated_at", r.get("time", 0.0))))
        if not ordered:
            continue

        # Emit `point` row for the latest active / pinched cursor position
        newest = ordered[-1]
        nx, ny = float(newest["x"]), float(newest["y"])
        nts = float(newest.get("updated_at", newest.get("time", 0.0)))
        rows_out.append(
            {
                "id": _new_attn_id("attn:point"),
                "actor": actor,
                "kind": "point",
                "region": {
                    "space": "display",
                    "display_id": str(newest.get("display_id") or display_id),
                    "box": {
                        "x": round(nx - point_r, 2),
                        "y": round(ny - point_r, 2),
                        "width": round(point_r * 2.0, 2),
                        "height": round(point_r * 2.0, 2),
                    },
                },
                "time": nts,
                "cursor_id": newest.get("id"),
                "pinched": bool(newest.get("pinched", False)),
            }
        )

        # Detect `hover` dwell window: contiguous cluster within `hover_radius_px` lasting >= `hover_dwell_s`
        anchor_x, anchor_y = float(ordered[0]["x"]), float(ordered[0]["y"])
        start_t = float(ordered[0].get("updated_at", ordered[0].get("time", 0.0)))
        cluster = [ordered[0]]
        hover_emitted = False

        def _flush_hover(pts: list[dict[str, Any]], t0: float, t1: float) -> None:
            nonlocal hover_emitted
            if (t1 - t0) + 1e-9 < hover_dwell_s or len(pts) < 2:
                return
            cx = sum(float(p["x"]) for p in pts) / len(pts)
            cy = sum(float(p["y"]) for p in pts) / len(pts)
            rows_out.append(
                {
                    "id": _new_attn_id("attn:hover"),
                    "actor": actor,
                    "kind": "hover",
                    "region": {
                        "space": "display",
                        "display_id": str(pts[-1].get("display_id") or display_id),
                        "box": {
                            "x": round(cx - hover_r, 2),
                            "y": round(cy - hover_r, 2),
                            "width": round(hover_r * 2.0, 2),
                            "height": round(hover_r * 2.0, 2),
                        },
                    },
                    "time": t1,
                    "dwell_s": round(t1 - t0, 3),
                    "cursor_id": pts[-1].get("id"),
                }
            )
            hover_emitted = True

        for s in ordered[1:]:
            sx, sy = float(s["x"]), float(s["y"])
            st = float(s.get("updated_at", s.get("time", 0.0)))
            if math.hypot(sx - anchor_x, sy - anchor_y) <= hover_r:
                cluster.append(s)
            else:
                if not hover_emitted:
                    prev_t = float(cluster[-1].get("updated_at", cluster[-1].get("time", start_t)))
                    _flush_hover(cluster, start_t, prev_t)
                anchor_x, anchor_y = sx, sy
                start_t = st
                cluster = [s]
                hover_emitted = False
        if not hover_emitted:
            end_t = float(cluster[-1].get("updated_at", cluster[-1].get("time", start_t)))
            _flush_hover(cluster, start_t, end_t)

    return rows_out


def gaze_to_attention_row(
    actor: str,
    sample_or_point: Point | tuple[float, float],
    *,
    calibrator: AffineGazeCalibrator | None = None,
    surface_size: tuple[float, float] = (1920.0, 1080.0),
    display_id: str = "display:primary",
    radius_px: float | None = None,
    time: str | float | None = None,
) -> dict[str, Any]:
    """Emit a canonical gaze attention row `{actor, kind: 'gaze', region, time}` (`ledger:attention:004`).

    If `calibrator` is provided and `calibrator.ready` is True, projects the raw
    binocular pupil sample into normalized display coordinates first.
    """
    actor_str = str(actor).strip()
    if not actor_str:
        raise ValueError("gaze_to_attention_row requires non-empty actor")
    if calibrator is not None:
        if not calibrator.ready:
            raise ValueError("AffineGazeCalibrator is not calibrated (ready=False)")
        norm = calibrator.predict(sample_or_point)
    else:
        norm = (
            sample_or_point
            if isinstance(sample_or_point, Point)
            else Point(float(sample_or_point[0]), float(sample_or_point[1]))
        )
    sw, sh = float(surface_size[0]), float(surface_size[1])
    px = _clamp(norm.x, 0.0, 1.0) * sw
    py = _clamp(norm.y, 0.0, 1.0) * sh
    cfg = _load_attention_defaults()
    r = float(radius_px if radius_px is not None else cfg.get("gaze_radius_px", 48.0))
    x0 = _clamp(px - r, 0.0, sw)
    y0 = _clamp(py - r, 0.0, sh)
    x1 = _clamp(px + r, 0.0, sw)
    y1 = _clamp(py + r, 0.0, sh)
    return {
        "id": _new_attn_id("attn:gaze"),
        "actor": actor_str,
        "kind": "gaze",
        "region": {
            "space": "display",
            "display_id": str(display_id),
            "display_width": round(sw, 2),
            "display_height": round(sh, 2),
            "box": {
                "x": round(x0, 2),
                "y": round(y0, 2),
                "width": round(max(1.0, x1 - x0), 2),
                "height": round(max(1.0, y1 - y0), 2),
            },
        },
        "time": _now_iso() if time is None else time,
        "normalized_gaze": {"x": round(norm.x, 4), "y": round(norm.y, 4)},
    }


_FORMULA_NODE_SEARCH = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    os.path.expanduser("~/.nvm/versions/node/v25.3.0/bin"),
)

_FORMULA_EVAL_SCRIPT = """
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const { dir, text, input } = JSON.parse(readFileSync(0, 'utf8'));
const mod = await import(pathToFileURL(dir + '/formula_engine.js').href);
mod.initSync({ module: readFileSync(dir + '/formula_engine_bg.wasm') });
const out = mod.evaluate({ text, input });
process.stdout.write(JSON.stringify({ ok: true, value: Boolean(out?.value) }));
"""


def _find_formula_engine_dir() -> Path | None:
    candidates: list[Path] = []
    env_dir = os.environ.get("FORMULA_ENGINE_DIR")
    if env_dir:
        candidates.append(Path(env_dir).expanduser())
    here = Path(__file__).resolve()
    candidates.extend([
        here.parents[2] / "formula-engine" / "built-stored-bytes" / "formula-engine",
        Path.home() / "dev" / "tool-registry" / "tools" / "formula-engine" / "built-stored-bytes" / "formula-engine",
    ])
    for cand in candidates:
        if (cand / "formula_engine.js").is_file() and (cand / "formula_engine_bg.wasm").is_file():
            return cand.resolve()
    return None


def _eval_struggle_formula(
    formula: str,
    row: Mapping[str, Any],
    *,
    use_formula_engine: bool = True,
) -> tuple[bool, str]:
    """Evaluate the DATA struggle predicate via canonical `formula-engine` when present,
    falling back with exact deterministic parity to Python."""
    def _deterministic_fallback() -> bool:
        return (
            float(row["dwell_s"]) + 1e-9 >= float(row["min_dwell_s"])
            and int(row["direction_reversals"]) >= int(row["min_direction_reversals"])
            and float(row["path_px"]) >= float(row["min_path_px"])
            and float(row["spread_px"]) <= float(row["max_spread_px"])
        )

    if use_formula_engine and formula:
        engine_dir = _find_formula_engine_dir()
        node = shutil.which("node", path=os.pathsep.join([os.environ.get("PATH", ""), *_FORMULA_NODE_SEARCH]))
        if engine_dir is not None and node:
            try:
                proc = subprocess.run(
                    [node, "--input-type=module", "-e", _FORMULA_EVAL_SCRIPT],
                    input=json.dumps({"dir": str(engine_dir), "text": formula, "input": dict(row)}),
                    capture_output=True,
                    text=True,
                    timeout=5,
                    check=True,
                )
                parsed = json.loads(proc.stdout.strip())
                if isinstance(parsed, dict) and parsed.get("ok"):
                    return bool(parsed.get("value")), "formula-engine"
            except Exception:
                pass
    return _deterministic_fallback(), "python-fallback"


def detect_struggle_from_cursors(
    samples: Sequence[Mapping[str, Any]],
    *,
    thresholds: Mapping[str, Any] | None = None,
    display_id: str = "display:primary",
    use_formula_engine: bool = True,
) -> list[dict[str, Any]]:
    """Detect dwell + back-and-forth hesitation (`struggle`) attention rows from cursor samples
    using pure DATA thresholds & formula predicate from `read-data/default-gestures.json`,
    evaluated via `formula-engine` when available (with deterministic fallback parity)."""
    base = dict((_load_attention_defaults().get("struggle") or {}))
    if thresholds:
        base.update(dict(thresholds))
    min_dwell_s = float(base.get("dwell_s", 1.2))
    dwell_radius = float(base.get("dwell_radius_px", 42.0))
    min_reversals = int(base.get("min_direction_reversals", 3))
    min_path_px = float(base.get("min_path_px", 80.0))
    formula = str(
        base.get("formula")
        or "dwell_s >= min_dwell_s && direction_reversals >= min_direction_reversals && path_px >= min_path_px && spread_px <= max_spread_px"
    )

    by_actor: dict[str, list[dict[str, Any]]] = {}
    for s in samples:
        if s.get("x") is None or s.get("y") is None:
            continue
        actor = str(s.get("actor") or s.get("id") or "").strip()
        if actor:
            by_actor.setdefault(actor, []).append(dict(s))

    out: list[dict[str, Any]] = []
    for actor, pts in by_actor.items():
        ordered = sorted(pts, key=lambda r: float(r.get("updated_at", r.get("time", 0.0))))
        if len(ordered) < 4:
            continue
        xs = [float(p["x"]) for p in ordered]
        ys = [float(p["y"]) for p in ordered]
        ts = [float(p.get("updated_at", p.get("time", 0.0))) for p in ordered]
        span_s = round(ts[-1] - ts[0], 6)

        reversals = 0
        path_px = 0.0
        prev_vx: float | None = None
        prev_vy: float | None = None
        for i in range(1, len(ordered)):
            vx = xs[i] - xs[i - 1]
            vy = ys[i] - ys[i - 1]
            seg = math.hypot(vx, vy)
            if seg < 1.0:
                continue
            path_px += seg
            if prev_vx is not None and prev_vy is not None:
                dot = prev_vx * vx + prev_vy * vy
                if dot < 0.0:
                    reversals += 1
            prev_vx, prev_vy = vx, vy

        min_x, max_x = min(xs), max(xs)
        min_y, max_y = min(ys), max(ys)
        spread = round(math.hypot(max_x - min_x, max_y - min_y), 6)
        formula_row = {
            "dwell_s": span_s,
            "min_dwell_s": min_dwell_s,
            "direction_reversals": reversals,
            "min_direction_reversals": min_reversals,
            "path_px": round(path_px, 6),
            "min_path_px": min_path_px,
            "spread_px": spread,
            "max_spread_px": round(dwell_radius * 4.0, 6),
        }
        matched, evaluated_by = _eval_struggle_formula(
            formula,
            formula_row,
            use_formula_engine=use_formula_engine,
        )
        if matched:
            out.append(
                {
                    "id": _new_attn_id("attn:struggle"),
                    "actor": actor,
                    "kind": "struggle",
                    "evaluated_by": evaluated_by,
                    "formula": formula,
                    "region": {
                        "space": "display",
                        "display_id": str(ordered[-1].get("display_id") or display_id),
                        "box": {
                            "x": round(min_x, 2),
                            "y": round(min_y, 2),
                            "width": round(max(12.0, max_x - min_x), 2),
                            "height": round(max(12.0, max_y - min_y), 2),
                        },
                    },
                    "time": ts[-1],
                    "metrics": {
                        "dwell_s": round(span_s, 3),
                        "direction_reversals": reversals,
                        "path_px": round(path_px, 2),
                        "spread_px": round(spread, 2),
                    },
                }
            )
    return out


__all__ = [
    "AffineGazeCalibrator",
    "DEFAULT_BINDINGS_PATH",
    "GPPoint",
    "GazeAccuracy",
    "GestureAction",
    "GestureBindingTable",
    "GestureEvent",
    "GlobalInputRefusedError",
    "PalmNormalizedTracker",
    "Point",
    "Pose",
    "PoseGate",
    "SteeringController",
    "TargetCapture",
    "assert_fixture_only",
    "compute_wheel_angle_deg",
    "detect_struggle_from_cursors",
    "gaze_to_attention_row",
    "palm_normalized_gap",
    "point_and_hover_from_cursors",
]
