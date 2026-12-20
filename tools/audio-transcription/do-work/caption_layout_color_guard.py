"""V46-tl657: Deterministic caption centering, black-bar placement, and color-cast guard.

Reads geometry tolerances, black-bar thresholds, and neutral Rec.709 color-cast bounds from
``read-data/caption-layout-color-policy.json``. Eliminates left-shifted captions, places captions
inside letterbox black bars whenever bars exist (otherwise avoiding protected foreground subjects),
and flags/computes exact correction gains for warm/orange color shifts.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "caption-layout-color-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class CaptionLayoutError(ValueError):
    """Raised fail-closed when caption alignment, bar placement, or color pipeline fails."""

    def __init__(self, message: str, *, violations: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.violations = violations


def load_caption_color_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def _rects_overlap(a: dict[str, float], b: dict[str, float]) -> bool:
    return not (
        a["x"] + a["w"] <= b["x"]
        or b["x"] + b["w"] <= a["x"]
        or a["y"] + a["h"] <= b["y"]
        or b["y"] + b["h"] <= a["y"]
    )


class CaptionLayoutColorGuard:
    """Computes and enforces centered caption geometry, black-bar placement, and neutral color."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_caption_color_policy(policy_path)
        self._geom = self.policy["caption_geometry"]
        self._color = self.policy["color_pipeline"]
        self._reasons = self.policy["reason_codes"]

    def detect_letterbox_bars(
        self,
        *,
        frame_width: int,
        frame_height: int,
        content_rect: dict[str, float],
    ) -> dict[str, Any]:
        top_h = max(0.0, float(content_rect["y"]))
        bottom_y = float(content_rect["y"]) + float(content_rect["h"])
        bottom_h = max(0.0, float(frame_height) - bottom_y)
        min_bar = float(self._geom["min_black_bar_height_px"])

        top_bar = (
            {"x": 0.0, "y": 0.0, "w": float(frame_width), "h": top_h}
            if top_h >= min_bar
            else None
        )
        bottom_bar = (
            {"x": 0.0, "y": bottom_y, "w": float(frame_width), "h": bottom_h}
            if bottom_h >= min_bar
            else None
        )
        return {
            "has_top_bar": top_bar is not None,
            "has_bottom_bar": bottom_bar is not None,
            "top_bar": top_bar,
            "bottom_bar": bottom_bar,
        }

    def compute_caption_box(
        self,
        *,
        frame_width: int,
        frame_height: int,
        box_width: float,
        box_height: float,
        content_rect: dict[str, float],
        protected_rects: list[dict[str, float]] | None = None,
    ) -> dict[str, Any]:
        """Compute an exact horizontally centered box, prioritizing black bars when present."""
        margin_x = float(frame_width) * float(self._geom["safe_margin_x_ratio"])
        clamped_w = min(float(box_width), float(frame_width) - 2.0 * margin_x)
        # Exact frame horizontal center eliminates any left-shift drift
        centered_x = (float(frame_width) - clamped_w) * 0.5

        bars = self.detect_letterbox_bars(
            frame_width=frame_width,
            frame_height=frame_height,
            content_rect=content_rect,
        )
        pad = float(self._geom["bar_padding_px"])
        prefer_bottom = bool(self._geom.get("prefer_bottom_bar_over_top", True))
        bar_order = ("bottom_bar", "top_bar") if prefer_bottom else ("top_bar", "bottom_bar")

        for bar_key in bar_order:
            bar = bars[bar_key]
            if bar is not None and bar["h"] >= (float(box_height) + 2.0 * pad):
                y = bar["y"] + (bar["h"] - float(box_height)) * 0.5
                return {
                    "x": round(centered_x, 3),
                    "y": round(y, 3),
                    "w": round(clamped_w, 3),
                    "h": round(float(box_height), 3),
                    "placement_zone": bar_key,
                    "center_x": round(centered_x + clamped_w * 0.5, 3),
                    "frame_center_x": round(float(frame_width) * 0.5, 3),
                }

        # No usable bar: place in bottom safe-zone unless it overlaps a protected foreground box
        margin_bottom = float(frame_height) * float(self._geom["safe_margin_bottom_ratio"])
        candidates = [
            ("bottom_safe", float(frame_height) - margin_bottom - float(box_height)),
            ("top_safe", margin_bottom),
            ("lower_mid_safe", float(frame_height) * 0.68 - float(box_height) * 0.5),
        ]
        protected = protected_rects or []
        for zone_name, cy in candidates:
            rect = {"x": centered_x, "y": cy, "w": clamped_w, "h": float(box_height)}
            if not any(_rects_overlap(rect, p) for p in protected):
                return {
                    "x": round(centered_x, 3),
                    "y": round(cy, 3),
                    "w": round(clamped_w, 3),
                    "h": round(float(box_height), 3),
                    "placement_zone": zone_name,
                    "center_x": round(centered_x + clamped_w * 0.5, 3),
                    "frame_center_x": round(float(frame_width) * 0.5, 3),
                }

        # Fallback: bottom safe zone flagged for review
        fallback_y = float(frame_height) - margin_bottom - float(box_height)
        return {
            "x": round(centered_x, 3),
            "y": round(fallback_y, 3),
            "w": round(clamped_w, 3),
            "h": round(float(box_height), 3),
            "placement_zone": "bottom_safe_fallback",
            "center_x": round(centered_x + clamped_w * 0.5, 3),
            "frame_center_x": round(float(frame_width) * 0.5, 3),
        }

    def evaluate_color_pipeline(
        self,
        *,
        color_tags: dict[str, str],
        neutral_patch_rgb: tuple[float, float, float],
    ) -> dict[str, Any]:
        violations: list[dict[str, Any]] = []
        for key, policy_key in (
            ("primaries", "required_color_primaries"),
            ("transfer", "required_transfer"),
            ("matrix", "required_matrix"),
            ("range", "required_range"),
        ):
            actual = str(color_tags.get(key) or "").strip().casefold()
            expected = str(self._color[policy_key]).strip().casefold()
            if actual != expected:
                violations.append(
                    {
                        "code": "color_tag_mismatch",
                        "tag": key,
                        "actual": actual,
                        "expected": expected,
                        "message": self._reasons["color_tag_mismatch"],
                    }
                )

        r, g, b = (float(neutral_patch_rgb[0]), float(neutral_patch_rgb[1]), float(neutral_patch_rgb[2]))
        rb_ratio = r / max(1.0, b)
        max_delta = max(abs(r - g), abs(g - b), abs(r - b))
        max_rb = float(self._color["max_warm_cast_rb_ratio"])
        min_rb = float(self._color["min_warm_cast_rb_ratio"])
        max_chan = float(self._color["max_channel_delta_8bit"])

        if rb_ratio > max_rb or rb_ratio < min_rb or max_delta > max_chan:
            violations.append(
                {
                    "code": "orange_warm_cast_detected",
                    "neutral_patch_rgb": [r, g, b],
                    "rb_ratio": round(rb_ratio, 4),
                    "max_channel_delta": round(max_delta, 3),
                    "message": self._reasons["orange_warm_cast_detected"],
                }
            )

        target_luma = (r + g + b) / 3.0
        correction_gains = (
            round(target_luma / max(1.0, r), 4),
            round(target_luma / max(1.0, g), 4),
            round(target_luma / max(1.0, b), 4),
        )
        return {
            "passed": len(violations) == 0,
            "rb_ratio": round(rb_ratio, 4),
            "max_channel_delta": round(max_delta, 3),
            "suggested_rgb_gains": correction_gains,
            "violations": violations,
        }

    def evaluate_frame_render(
        self,
        *,
        frame_width: int,
        frame_height: int,
        content_rect: dict[str, float],
        caption_boxes: list[dict[str, float]],
        color_tags: dict[str, str],
        neutral_patch_rgb: tuple[float, float, float],
        protected_rects: list[dict[str, float]] | None = None,
    ) -> dict[str, Any]:
        violations: list[dict[str, Any]] = []
        frame_center_x = float(frame_width) * 0.5
        max_drift = float(self._geom["max_horizontal_drift_px"])
        bars = self.detect_letterbox_bars(
            frame_width=frame_width,
            frame_height=frame_height,
            content_rect=content_rect,
        )
        protected = protected_rects or []

        for idx, box in enumerate(caption_boxes):
            box_center_x = float(box["x"]) + float(box["w"]) * 0.5
            drift = abs(box_center_x - frame_center_x)
            if drift > max_drift:
                violations.append(
                    {
                        "code": "caption_horizontal_drift",
                        "index": idx,
                        "drift_px": round(drift, 3),
                        "max_drift_px": max_drift,
                        "message": self._reasons["caption_horizontal_drift"],
                    }
                )

            pad = float(self._geom["bar_padding_px"])
            usable_bars = [
                bar
                for bar in (bars["bottom_bar"], bars["top_bar"])
                if bar is not None and bar["h"] >= (float(box["h"]) + 2.0 * pad)
            ]
            if usable_bars:
                in_any_bar = any(
                    float(box["y"]) >= bar["y"] and (float(box["y"]) + float(box["h"])) <= (bar["y"] + bar["h"])
                    for bar in usable_bars
                )
                if not in_any_bar:
                    violations.append(
                        {
                            "code": "caption_missed_black_bar",
                            "index": idx,
                            "box": dict(box),
                            "message": self._reasons["caption_missed_black_bar"],
                        }
                    )

            for p_idx, p_rect in enumerate(protected):
                if _rects_overlap(box, p_rect):
                    violations.append(
                        {
                            "code": "caption_occludes_subject",
                            "index": idx,
                            "protected_index": p_idx,
                            "message": self._reasons["caption_occludes_subject"],
                        }
                    )

        color_res = self.evaluate_color_pipeline(
            color_tags=color_tags,
            neutral_patch_rgb=neutral_patch_rgb,
        )
        violations.extend(color_res["violations"])

        return {
            "passed": len(violations) == 0,
            "caption_count": len(caption_boxes),
            "letterbox_bars": {
                "has_top_bar": bars["has_top_bar"],
                "has_bottom_bar": bars["has_bottom_bar"],
            },
            "color": color_res,
            "violations": violations,
        }

    def enforce_frame_render(self, **kwargs: Any) -> dict[str, Any]:
        verdict = self.evaluate_frame_render(**kwargs)
        if not verdict["passed"]:
            raise CaptionLayoutError(
                verdict["violations"][0]["message"],
                violations=verdict["violations"],
            )
        return verdict
