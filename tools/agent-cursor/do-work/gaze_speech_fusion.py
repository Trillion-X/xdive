"""V42: Eye-gaze + deictic speech ("that one") fusion resolver and candidate benchmark table.

Reads deictic trigger phrases, fixation dispersion bounds, target distance limits, and benchmark
scoring weights from open DATA in ``read-data/gaze-speech-fusion-policy.json``. Maintains a fast
ring buffer of gaze samples, resolves spoken deictic references to the exact target element (or
fails closed on dispersion/ambiguity), and benchmarks competing gaze trackers on identical trials.
"""

from __future__ import annotations

import json
import math
import os
from collections import deque
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "gaze-speech-fusion-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class GazeResolutionError(ValueError):
    """Raised fail-closed when gaze-speech fusion cannot unambiguously resolve a target."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_gaze_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def _point_to_rect_distance(px: float, py: float, rect: dict[str, float]) -> tuple[float, bool]:
    rx = float(rect["x"])
    ry = float(rect["y"])
    rw = float(rect["w"])
    rh = float(rect["h"])
    cx = min(max(px, rx), rx + rw)
    cy = min(max(py, ry), ry + rh)
    dx = px - cx
    dy = py - cy
    dist = math.hypot(dx, dy)
    inside = rx <= px <= (rx + rw) and ry <= py <= (ry + rh)
    return dist, inside


class GazeSpeechFusionResolver:
    """Resolves spoken deictic phrases ('that one') against buffered eye-gaze fixations."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_gaze_policy(policy_path)
        self._phrases = tuple(p.strip().casefold() for p in self.policy["deictic_phrases"])
        self._win = self.policy["fusion_window"]
        self._weights = self.policy["scoring_weights"]
        self._reasons = self.policy["reason_codes"]
        self._samples: deque[dict[str, Any]] = deque(
            maxlen=int(self.policy["ring_buffer_capacity"])
        )

    def push_gaze_sample(
        self,
        *,
        t_ms: float,
        x: float,
        y: float,
        confidence: float,
        display_id: str = "display:primary",
    ) -> None:
        self._samples.append(
            {
                "t_ms": float(t_ms),
                "x": float(x),
                "y": float(y),
                "confidence": float(confidence),
                "display_id": display_id,
            }
        )

    def match_deictic_phrase(self, utterance: str) -> str | None:
        lowered = utterance.strip().casefold()
        for phrase in self._phrases:
            if phrase in lowered:
                return phrase
        return None

    def resolve_deictic_target(
        self,
        *,
        utterance: str,
        utterance_t_ms: float,
        targets: list[dict[str, Any]],
        display_id: str = "display:primary",
        made_by: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        matched_phrase = self.match_deictic_phrase(utterance)
        if matched_phrase is None:
            raise GazeResolutionError(
                self._reasons["not_deictic_utterance"],
                code="not_deictic_utterance",
                details={"utterance": utterance},
            )

        t_min = float(utterance_t_ms) - float(self._win["lookback_ms"])
        t_max = float(utterance_t_ms) + float(self._win["lookahead_ms"])
        min_conf = float(self._win["min_sample_confidence"])

        window_samples = [
            s
            for s in self._samples
            if s["display_id"] == display_id
            and t_min <= s["t_ms"] <= t_max
            and s["confidence"] >= min_conf
        ]
        if len(window_samples) < int(self._win["min_samples"]):
            raise GazeResolutionError(
                self._reasons["insufficient_gaze_samples"],
                code="insufficient_gaze_samples",
                details={"found": len(window_samples), "required": int(self._win["min_samples"])},
            )

        xs = [s["x"] for s in window_samples]
        ys = [s["y"] for s in window_samples]
        dispersion = (max(xs) - min(xs)) + (max(ys) - min(ys))
        if dispersion > float(self._win["max_dispersion_px"]):
            raise GazeResolutionError(
                self._reasons["gaze_dispersion_too_high"],
                code="gaze_dispersion_too_high",
                details={
                    "dispersion_px": round(dispersion, 3),
                    "max_dispersion_px": float(self._win["max_dispersion_px"]),
                },
            )

        total_w = sum(s["confidence"] for s in window_samples)
        fix_x = sum(s["x"] * s["confidence"] for s in window_samples) / total_w
        fix_y = sum(s["y"] * s["confidence"] for s in window_samples) / total_w
        mean_conf = total_w / len(window_samples)

        max_dist = float(self._win["max_target_distance_px"])
        w_prox = float(self._weights["proximity"])
        w_inside = float(self._weights["inside_bonus"])
        w_conf = float(self._weights["confidence"])

        scored: list[dict[str, Any]] = []
        for t in targets:
            if t.get("display_id", display_id) != display_id:
                continue
            dist, inside = _point_to_rect_distance(fix_x, fix_y, t["rect"])
            if dist > max_dist:
                continue
            prox_score = max(0.0, 1.0 - (dist / max_dist))
            # Prefer closer center when multiple boxes contain the point
            cx = float(t["rect"]["x"]) + float(t["rect"]["w"]) * 0.5
            cy = float(t["rect"]["y"]) + float(t["rect"]["h"]) * 0.5
            center_dist = math.hypot(fix_x - cx, fix_y - cy)
            center_tie = max(0.0, 1.0 - center_dist / max(1.0, max_dist * 2.0)) * 0.05
            score = w_prox * prox_score + (w_inside if inside else 0.0) + w_conf * mean_conf + center_tie
            scored.append(
                {
                    "target_id": str(t["target_id"]),
                    "label": str(t.get("label") or ""),
                    "distance_px": round(dist, 3),
                    "inside": inside,
                    "score": round(score, 4),
                }
            )

        if not scored:
            raise GazeResolutionError(
                self._reasons["no_target_near_gaze"],
                code="no_target_near_gaze",
                details={"fixation": {"x": round(fix_x, 2), "y": round(fix_y, 2)}},
            )

        scored.sort(key=lambda item: (-item["score"], item["distance_px"], item["target_id"]))
        if len(scored) >= 2:
            margin = scored[0]["score"] - scored[1]["score"]
            if margin < float(self._win["ambiguity_score_margin"]):
                raise GazeResolutionError(
                    self._reasons["ambiguous_gaze_target"],
                    code="ambiguous_gaze_target",
                    details={"top_two": scored[:2], "margin": round(margin, 4)},
                )

        return {
            "resolved": True,
            "matched_phrase": matched_phrase,
            "display_id": display_id,
            "fixation": {
                "x": round(fix_x, 2),
                "y": round(fix_y, 2),
                "dispersion_px": round(dispersion, 2),
                "sample_count": len(window_samples),
                "mean_confidence": round(mean_conf, 4),
            },
            "selected_target": scored[0],
            "candidates": scored,
            "made_by": made_by or {"actor_id": "actor:person", "actor_kind": "person"},
        }


def benchmark_gaze_candidates(
    *,
    candidates: list[dict[str, Any]],
    ground_truth_trials: list[dict[str, Any]],
    policy_path: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    """Compare competing gaze-tracker candidates on identical labelled trials and pick the winner."""
    policy = load_gaze_policy(policy_path)
    weights = policy["candidate_benchmark_weights"]
    latency_budget = float(policy["latency_budget_ms"])
    max_dist = float(policy["fusion_window"]["max_target_distance_px"])

    truth_by_id = {str(tr["trial_id"]): tr for tr in ground_truth_trials}
    rows: list[dict[str, Any]] = []

    for cand in candidates:
        cid = str(cand["candidate_id"])
        preds = cand.get("predictions", [])
        errors: list[float] = []
        latencies: list[float] = []
        hits = 0

        for pred in preds:
            tr = truth_by_id.get(str(pred["trial_id"]))
            if tr is None:
                continue
            err = math.hypot(
                float(pred["x"]) - float(tr["true_x"]),
                float(pred["y"]) - float(tr["true_y"]),
            )
            errors.append(err)
            latencies.append(float(pred["latency_ms"]))
            if str(pred.get("selected_target_id") or "") == str(tr["true_target_id"]):
                hits += 1

        n = max(1, len(errors))
        mean_err = sum(errors) / n
        hit_rate = hits / n
        sorted_lat = sorted(latencies) if latencies else [latency_budget]
        p50_lat = sorted_lat[len(sorted_lat) // 2]
        p99_lat = sorted_lat[min(len(sorted_lat) - 1, int(len(sorted_lat) * 0.99))]

        acc_score = max(0.0, 1.0 - (mean_err / max_dist))
        lat_score = max(0.0, min(1.0, latency_budget / max(0.1, p99_lat)))
        composite = (
            hit_rate * float(weights["top1_hit_rate"])
            + acc_score * float(weights["accuracy_inverse_error"])
            + lat_score * float(weights["latency_score"])
        )
        rows.append(
            {
                "candidate_id": cid,
                "trials_evaluated": len(errors),
                "top1_hit_rate": round(hit_rate, 4),
                "mean_error_px": round(mean_err, 3),
                "p50_latency_ms": round(p50_lat, 3),
                "p99_latency_ms": round(p99_lat, 3),
                "composite_score": round(composite, 4),
            }
        )

    rows.sort(key=lambda r: (-r["composite_score"], r["mean_error_px"], r["candidate_id"]))
    return {
        "trial_count": len(ground_truth_trials),
        "winner": rows[0] if rows else None,
        "comparison_rows": rows,
    }
