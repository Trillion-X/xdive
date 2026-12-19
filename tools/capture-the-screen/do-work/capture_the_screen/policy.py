"""Policy loader and helpers driven by read-data/capture-policy.json.

Implements:
- Adaptive resolution selector (1024px routine / 1280px detail & annotation)
- 0-1000 normalized coordinate mapper (frame pixels <-> normalized <-> display points)
- Click-retry exponential backoff policy with automatic resolution escalation
"""

from __future__ import annotations

import copy
import json
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Any

from . import _rust_bridge
from .types import DisplayGeometry

DEFAULT_POLICY_PATH = Path(__file__).resolve().parents[2] / "read-data" / "capture-policy.json"
_REQUIRED_SECTIONS = ("resolution", "coordinates", "click_retry", "ring_buffer")


@lru_cache(maxsize=8)
def _load_policy_cached(resolved_path: str) -> dict[str, Any]:
    raw = json.loads(Path(resolved_path).read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError(f"capture policy must be a JSON object: {resolved_path}")
    missing = [k for k in _REQUIRED_SECTIONS if k not in raw]
    if missing:
        raise ValueError(f"capture policy missing required sections {missing}: {resolved_path}")
    return raw


def load_capture_policy(path: Path | str | None = None) -> dict[str, Any]:
    """Load the pure DATA capture policy from read-data/capture-policy.json."""
    target = Path(path).resolve() if path is not None else DEFAULT_POLICY_PATH.resolve()
    return copy.deepcopy(_load_policy_cached(str(target)))


@dataclass(frozen=True)
class ResolutionSpec:
    """Selected capture resolution tier from capture-policy.json."""

    tier: str
    max_edge_px: int
    jpeg_quality: int
    reason: str


def select_resolution(
    mode: str | None = None,
    *,
    task: str | None = None,
    annotate: bool = False,
    detail: bool = False,
    retry_attempt: int = 0,
    policy: dict[str, Any] | None = None,
) -> ResolutionSpec:
    """Select adaptive capture resolution (1024px routine / 1280px detail or annotation).

    Precedence:
    1. Explicit `annotate=True` -> annotation tier (1280px)
    2. Explicit `detail=True` -> detail tier (1280px)
    3. `retry_attempt >= escalate_on_retry_attempt` -> click_retry.escalate_resolution_tier (1280px)
    4. Explicit `mode` (tier name or task alias; raises ValueError if unknown)
    5. `task` looked up in tiers / task_tier_map (falls back to default_tier if unknown)
    6. Policy default_tier (routine, 1024px)
    """
    cfg = policy if policy is not None else load_capture_policy()
    rust_res = _rust_bridge.call_json(
        "frame_diff_select_resolution_json",
        {
            "policy": cfg,
            "mode": mode,
            "task": task,
            "annotate": bool(annotate),
            "detail": bool(detail),
            "retry_attempt": int(retry_attempt),
        },
    )
    if rust_res is not None:
        if "error" in rust_res:
            raise ValueError(str(rust_res["error"]))
        return ResolutionSpec(
            tier=str(rust_res["tier"]),
            max_edge_px=int(rust_res["max_edge_px"]),
            jpeg_quality=int(rust_res["jpeg_quality"]),
            reason=str(rust_res["reason"]),
        )
    res_cfg = cfg["resolution"]
    tiers: dict[str, dict[str, Any]] = res_cfg["tiers"]
    task_map: dict[str, str] = res_cfg.get("task_tier_map", {})
    default_tier: str = res_cfg["default_tier"]
    escalate_at = int(res_cfg.get("escalate_on_retry_attempt", 1))
    retry_tier: str = cfg["click_retry"].get("escalate_resolution_tier", "annotation")

    def _spec(tier_name: str, reason: str) -> ResolutionSpec:
        entry = tiers[tier_name]
        return ResolutionSpec(
            tier=tier_name,
            max_edge_px=int(entry["max_edge_px"]),
            jpeg_quality=int(entry["jpeg_quality"]),
            reason=reason,
        )

    if annotate:
        return _spec("annotation", "annotate_flag")
    if detail:
        return _spec("detail", "detail_flag")
    if retry_attempt >= escalate_at:
        return _spec(retry_tier, f"retry_escalation_attempt_{retry_attempt}")

    if mode is not None:
        key = mode.strip().lower()
        if key in tiers:
            return _spec(key, f"mode:{key}")
        if key in task_map:
            mapped = task_map[key]
            return _spec(mapped, f"mode_alias:{key}")
        raise ValueError(f"unknown resolution mode {mode!r}; expected one of {sorted(set(tiers) | set(task_map))}")

    if task is not None:
        key = task.strip().lower()
        if key in tiers:
            return _spec(key, f"task:{key}")
        if key in task_map:
            mapped = task_map[key]
            return _spec(mapped, f"task_alias:{key}")

    return _spec(default_tier, "default")


def select_max_edge(
    mode: str | None = None,
    *,
    task: str | None = None,
    annotate: bool = False,
    detail: bool = False,
    retry_attempt: int = 0,
    policy: dict[str, Any] | None = None,
) -> int:
    """Convenience helper returning only max_edge_px (1024 or 1280)."""
    return select_resolution(
        mode,
        task=task,
        annotate=annotate,
        detail=detail,
        retry_attempt=retry_attempt,
        policy=policy,
    ).max_edge_px


@dataclass(frozen=True)
class NormalizedPoint:
    """Point in 0-1000 normalized screen space (origin top-left)."""

    x: float
    y: float

    def as_tuple(self) -> tuple[float, float]:
        return (self.x, self.y)


@dataclass(frozen=True)
class NormalizedBox:
    """Bounding box in 0-1000 normalized screen space (x1, y1, x2, y2)."""

    x1: float
    y1: float
    x2: float
    y2: float

    @property
    def center(self) -> NormalizedPoint:
        return NormalizedPoint((self.x1 + self.x2) / 2.0, (self.y1 + self.y2) / 2.0)

    def as_tuple(self) -> tuple[float, float, float, float]:
        return (self.x1, self.y1, self.x2, self.y2)


class CoordinateMapper:
    """Maps between 0-1000 normalized coordinates, frame pixels, and global display points.

    Normalized coordinates stay invariant when capture resolution switches between
    1024px (routine) and 1280px (detail/annotation).
    """

    def __init__(self, policy: dict[str, Any] | None = None):
        cfg = (policy if policy is not None else load_capture_policy())["coordinates"]
        self.norm_min = float(cfg["norm_min"])
        self.norm_max = float(cfg["norm_max"])
        if self.norm_max <= self.norm_min:
            raise ValueError(f"invalid coordinate range: [{self.norm_min}, {self.norm_max}]")
        self.norm_span = self.norm_max - self.norm_min
        self.clamp = bool(cfg.get("clamp", True))
        self.clamp_inside_bounds = bool(cfg.get("clamp_inside_bounds", True))

    def _bound_norm(self, value: float, axis: str) -> float:
        if self.clamp:
            return min(self.norm_max, max(self.norm_min, float(value)))
        v = float(value)
        if v < self.norm_min or v > self.norm_max:
            raise ValueError(f"{axis}={v} outside [{self.norm_min}, {self.norm_max}]")
        return v

    def normalize_point(self, nx: float, ny: float) -> NormalizedPoint:
        return NormalizedPoint(self._bound_norm(nx, "x"), self._bound_norm(ny, "y"))

    def _rust_coords(self, op: str, **kwargs: Any) -> dict[str, Any] | None:
        payload: dict[str, Any] = {
            "op": op,
            "norm_min": self.norm_min,
            "norm_max": self.norm_max,
            "clamp": self.clamp,
            "clamp_inside_bounds": self.clamp_inside_bounds,
            **kwargs,
        }
        res = _rust_bridge.call_json("frame_diff_coords_json", payload)
        if res is not None and "error" in res:
            raise ValueError(str(res["error"]))
        return res

    def to_frame_pixels(self, nx: float, ny: float, frame_width: int, frame_height: int) -> tuple[int, int]:
        """Convert 0-1000 normalized point into pixel coordinates on a captured frame."""
        res = self._rust_coords(
            "to_frame_pixels",
            x=float(nx),
            y=float(ny),
            frame_width=int(frame_width),
            frame_height=int(frame_height),
        )
        if res is not None and res.get("px") is not None and res.get("py") is not None:
            return int(res["px"]), int(res["py"])
        if frame_width <= 0 or frame_height <= 0:
            raise ValueError(f"frame dimensions must be positive: {frame_width}x{frame_height}")
        pt = self.normalize_point(nx, ny)
        u = (pt.x - self.norm_min) / self.norm_span
        v = (pt.y - self.norm_min) / self.norm_span
        px = round(u * frame_width)
        py = round(v * frame_height)
        if self.clamp_inside_bounds:
            px = min(frame_width - 1, max(0, px))
            py = min(frame_height - 1, max(0, py))
        return int(px), int(py)

    def from_frame_pixels(self, px: float, py: float, frame_width: int, frame_height: int) -> NormalizedPoint:
        """Convert frame pixel coordinates into 0-1000 normalized space."""
        res = self._rust_coords(
            "from_frame_pixels",
            x=float(px),
            y=float(py),
            frame_width=int(frame_width),
            frame_height=int(frame_height),
        )
        if res is not None and res.get("x") is not None and res.get("y") is not None:
            return NormalizedPoint(float(res["x"]), float(res["y"]))
        if frame_width <= 0 or frame_height <= 0:
            raise ValueError(f"frame dimensions must be positive: {frame_width}x{frame_height}")
        nx = (float(px) / float(frame_width)) * self.norm_span + self.norm_min
        ny = (float(py) / float(frame_height)) * self.norm_span + self.norm_min
        return self.normalize_point(nx, ny)

    def to_display_points(self, nx: float, ny: float, display: DisplayGeometry) -> tuple[float, float]:
        """Convert 0-1000 normalized point into global display coordinates (Quartz pt / Win32 px).

        Supports multi-monitor layouts including negative display origins.
        """
        res = self._rust_coords(
            "to_display_points",
            x=float(nx),
            y=float(ny),
            display={
                "x": float(display.x),
                "y": float(display.y),
                "width_pt": float(display.width_pt),
                "height_pt": float(display.height_pt),
            },
        )
        if res is not None and res.get("x") is not None and res.get("y") is not None:
            return float(res["x"]), float(res["y"])
        if display.width_pt <= 0 or display.height_pt <= 0:
            raise ValueError(f"display dimensions must be positive: {display.width_pt}x{display.height_pt}")
        pt = self.normalize_point(nx, ny)
        u = (pt.x - self.norm_min) / self.norm_span
        v = (pt.y - self.norm_min) / self.norm_span
        gx = display.x + u * display.width_pt
        gy = display.y + v * display.height_pt
        if self.clamp_inside_bounds:
            max_x = display.x + max(0.0, display.width_pt - 1.0)
            max_y = display.y + max(0.0, display.height_pt - 1.0)
            gx = min(max_x, max(display.x, gx))
            gy = min(max_y, max(display.y, gy))
        return round(gx, 3), round(gy, 3)

    def from_display_points(self, x: float, y: float, display: DisplayGeometry) -> NormalizedPoint:
        """Convert global display coordinates into 0-1000 normalized space."""
        res = self._rust_coords(
            "from_display_points",
            x=float(x),
            y=float(y),
            display={
                "x": float(display.x),
                "y": float(display.y),
                "width_pt": float(display.width_pt),
                "height_pt": float(display.height_pt),
            },
        )
        if res is not None and res.get("x") is not None and res.get("y") is not None:
            return NormalizedPoint(float(res["x"]), float(res["y"]))
        if display.width_pt <= 0 or display.height_pt <= 0:
            raise ValueError(f"display dimensions must be positive: {display.width_pt}x{display.height_pt}")
        nx = ((float(x) - display.x) / display.width_pt) * self.norm_span + self.norm_min
        ny = ((float(y) - display.y) / display.height_pt) * self.norm_span + self.norm_min
        return self.normalize_point(nx, ny)

    def frame_pixels_to_display_points(
        self,
        px: float,
        py: float,
        frame_width: int,
        frame_height: int,
        display: DisplayGeometry,
    ) -> tuple[float, float]:
        """Map a captured frame pixel to global display coordinates via 0-1000 normalized space."""
        norm = self.from_frame_pixels(px, py, frame_width, frame_height)
        return self.to_display_points(norm.x, norm.y, display)

    def box_to_frame_pixels(
        self,
        box: NormalizedBox,
        frame_width: int,
        frame_height: int,
    ) -> tuple[int, int, int, int]:
        """Convert a 0-1000 bounding box to (x1, y1, x2, y2) frame pixel coordinates."""
        res = self._rust_coords(
            "box_to_frame_pixels",
            x1=float(box.x1),
            y1=float(box.y1),
            x2=float(box.x2),
            y2=float(box.y2),
            frame_width=int(frame_width),
            frame_height=int(frame_height),
        )
        if res is not None and isinstance(res.get("box_px"), list) and len(res["box_px"]) == 4:
            b = res["box_px"]
            return int(b[0]), int(b[1]), int(b[2]), int(b[3])
        if frame_width <= 0 or frame_height <= 0:
            raise ValueError(f"frame dimensions must be positive: {frame_width}x{frame_height}")
        p1 = self.normalize_point(min(box.x1, box.x2), min(box.y1, box.y2))
        p2 = self.normalize_point(max(box.x1, box.x2), max(box.y1, box.y2))
        x1 = round(((p1.x - self.norm_min) / self.norm_span) * frame_width)
        y1 = round(((p1.y - self.norm_min) / self.norm_span) * frame_height)
        x2 = round(((p2.x - self.norm_min) / self.norm_span) * frame_width)
        y2 = round(((p2.y - self.norm_min) / self.norm_span) * frame_height)
        return (
            min(frame_width, max(0, int(x1))),
            min(frame_height, max(0, int(y1))),
            min(frame_width, max(0, int(x2))),
            min(frame_height, max(0, int(y2))),
        )

    def box_to_display_points(
        self,
        box: NormalizedBox,
        display: DisplayGeometry,
    ) -> tuple[float, float, float, float]:
        """Convert a 0-1000 bounding box to (x1, y1, x2, y2) global display coordinates."""
        res = self._rust_coords(
            "box_to_display_points",
            x1=float(box.x1),
            y1=float(box.y1),
            x2=float(box.x2),
            y2=float(box.y2),
            display={
                "x": float(display.x),
                "y": float(display.y),
                "width_pt": float(display.width_pt),
                "height_pt": float(display.height_pt),
            },
        )
        if res is not None and isinstance(res.get("box_pt"), list) and len(res["box_pt"]) == 4:
            b = res["box_pt"]
            return float(b[0]), float(b[1]), float(b[2]), float(b[3])
        if display.width_pt <= 0 or display.height_pt <= 0:
            raise ValueError(f"display dimensions must be positive: {display.width_pt}x{display.height_pt}")
        p1 = self.normalize_point(min(box.x1, box.x2), min(box.y1, box.y2))
        p2 = self.normalize_point(max(box.x1, box.x2), max(box.y1, box.y2))
        x1 = display.x + ((p1.x - self.norm_min) / self.norm_span) * display.width_pt
        y1 = display.y + ((p1.y - self.norm_min) / self.norm_span) * display.height_pt
        x2 = display.x + ((p2.x - self.norm_min) / self.norm_span) * display.width_pt
        y2 = display.y + ((p2.y - self.norm_min) / self.norm_span) * display.height_pt
        return round(x1, 3), round(y1, 3), round(x2, 3), round(y2, 3)


@dataclass(frozen=True)
class RetryDecision:
    """Outcome of evaluating the click-retry backoff policy after a failed attempt."""

    should_retry: bool
    next_attempt: int
    delay_ms: float
    resolution: ResolutionSpec
    verify_change_timeout_ms: float
    reason: str


class ClickRetryPolicy:
    """Data-driven exponential backoff & resolution escalation for click retries."""

    def __init__(self, policy: dict[str, Any] | None = None):
        self._policy = policy if policy is not None else load_capture_policy()
        cfg = self._policy["click_retry"]
        self.max_attempts = int(cfg["max_attempts"])
        self.base_delay_ms = float(cfg["base_delay_ms"])
        self.backoff_multiplier = float(cfg["backoff_multiplier"])
        self.max_delay_ms = float(cfg["max_delay_ms"])
        self.verify_change_timeout_ms = float(cfg["verify_change_timeout_ms"])
        self.escalate_resolution_tier = str(cfg["escalate_resolution_tier"])
        self.retryable_reasons = frozenset(cfg.get("retryable_reasons", []))
        self.non_retryable_reasons = frozenset(cfg.get("non_retryable_reasons", []))

    def delay_ms_for(self, retry_index: int) -> float:
        """Exponential backoff delay in ms for 1-based retry_index (1 -> base, 2 -> base*mult, ...)."""
        if retry_index <= 0:
            return 0.0
        raw = self.base_delay_ms * (self.backoff_multiplier ** (retry_index - 1))
        return float(min(self.max_delay_ms, raw))

    def decide(
        self,
        failed_attempt: int,
        failure_reason: str = "no_screen_change",
        *,
        current_mode: str = "routine",
    ) -> RetryDecision:
        """Decide whether to retry after `failed_attempt` (1-based) and at what delay + resolution."""
        if failed_attempt < 1:
            raise ValueError(f"failed_attempt must be >= 1, got {failed_attempt}")

        rust_res = _rust_bridge.call_json(
            "frame_diff_click_retry_json",
            {
                "policy": self._policy,
                "failed_attempt": int(failed_attempt),
                "failure_reason": str(failure_reason),
                "current_mode": str(current_mode),
            },
        )
        if rust_res is not None:
            if "error" in rust_res:
                raise ValueError(str(rust_res["error"]))
            rspec = rust_res["resolution"]
            return RetryDecision(
                should_retry=bool(rust_res["should_retry"]),
                next_attempt=int(rust_res["next_attempt"]),
                delay_ms=float(rust_res["delay_ms"]),
                resolution=ResolutionSpec(
                    tier=str(rspec["tier"]),
                    max_edge_px=int(rspec["max_edge_px"]),
                    jpeg_quality=int(rspec["jpeg_quality"]),
                    reason=str(rspec["reason"]),
                ),
                verify_change_timeout_ms=float(rust_res["verify_change_timeout_ms"]),
                reason=str(rust_res["reason"]),
            )

        base_res = select_resolution(current_mode, policy=self._policy)

        if failure_reason in self.non_retryable_reasons:
            return RetryDecision(
                should_retry=False,
                next_attempt=failed_attempt,
                delay_ms=0.0,
                resolution=base_res,
                verify_change_timeout_ms=self.verify_change_timeout_ms,
                reason=f"non_retryable:{failure_reason}",
            )

        if failed_attempt >= self.max_attempts:
            return RetryDecision(
                should_retry=False,
                next_attempt=failed_attempt,
                delay_ms=0.0,
                resolution=base_res,
                verify_change_timeout_ms=self.verify_change_timeout_ms,
                reason="max_attempts_exhausted",
            )

        retry_index = failed_attempt
        escalated = select_resolution(current_mode, retry_attempt=retry_index, policy=self._policy)
        return RetryDecision(
            should_retry=True,
            next_attempt=failed_attempt + 1,
            delay_ms=self.delay_ms_for(retry_index),
            resolution=escalated,
            verify_change_timeout_ms=self.verify_change_timeout_ms,
            reason=f"retry:{failure_reason}",
        )

    def schedule(
        self,
        failure_reason: str = "no_screen_change",
        *,
        current_mode: str = "routine",
    ) -> list[RetryDecision]:
        """Return the full deterministic retry sequence across 1..max_attempts."""
        return [
            self.decide(attempt, failure_reason, current_mode=current_mode)
            for attempt in range(1, self.max_attempts + 1)
        ]
