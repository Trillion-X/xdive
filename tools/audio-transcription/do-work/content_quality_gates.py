"""V75-A: Deterministic content quality gates — true-peak, safe-area, contact-sheet, and critic —
driven entirely by open BUDAG DATA in ``read-data/content-quality-gates.json``.

Pure Python / stdlib DSP + geometry with zero GPU requirement and ``.made-from.json`` SHA-256 provenance
for generated contact-sheet manifests.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import struct
import wave
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Sequence

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "content-quality-gates.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_content_gates_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _catmull_rom(y0: float, y1: float, y2: float, y3: float, t: float) -> float:
    t2 = t * t
    t3 = t2 * t
    return 0.5 * (
        (2.0 * y1)
        + (-y0 + y2) * t
        + (2.0 * y0 - 5.0 * y1 + 4.0 * y2 - y3) * t2
        + (-y0 + 3.0 * y1 - 3.0 * y2 + y3) * t3
    )


def evaluate_true_peak_samples(
    samples: Sequence[float],
    *,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """4x Catmull-Rom cubic-oversampled true-peak (dBTP) + RMS loudness gate over normalized [-1, 1] audio."""
    cfg = (policy or load_content_gates_policy())["true_peak"]
    floor_db = float(cfg["silence_floor_dbfs"])
    n = len(samples)
    if n == 0:
        return {
            "gate": "true_peak",
            "passed": False,
            "true_peak_dbtp": floor_db,
            "rms_dbfs": floor_db,
            "sample_peak_dbfs": floor_db,
            "defects": ["empty_audio"],
        }

    max_sample = 0.0
    max_true = 0.0
    sq_sum = 0.0
    factor = max(1, int(cfg.get("oversample_factor", 4)))

    for i in range(n):
        s = float(samples[i])
        a = abs(s)
        if a > max_sample:
            max_sample = a
        if a > max_true:
            max_true = a
        sq_sum += s * s
        if factor > 1 and 1 <= i <= n - 3:
            y0, y1, y2, y3 = float(samples[i - 1]), s, float(samples[i + 1]), float(samples[i + 2])
            for k in range(1, factor):
                interp = abs(_catmull_rom(y0, y1, y2, y3, k / float(factor)))
                if interp > max_true:
                    max_true = interp

    rms = math.sqrt(sq_sum / float(n))
    to_db = lambda v: floor_db if v <= 1e-9 else max(floor_db, 20.0 * math.log10(v))
    true_peak_dbtp = round(to_db(max_true), 3)
    sample_peak_dbfs = round(to_db(max_sample), 3)
    rms_dbfs = round(to_db(rms), 3)

    defects: list[str] = []
    if true_peak_dbtp > float(cfg["max_true_peak_dbtp"]):
        defects.append(f"true_peak_exceeded:{true_peak_dbtp}>{cfg['max_true_peak_dbtp']}dBTP")
    if rms_dbfs < float(cfg["min_rms_dbfs"]):
        defects.append(f"rms_too_quiet:{rms_dbfs}<{cfg['min_rms_dbfs']}dBFS")
    if rms_dbfs > float(cfg["max_rms_dbfs"]):
        defects.append(f"rms_too_loud:{rms_dbfs}>{cfg['max_rms_dbfs']}dBFS")

    return {
        "gate": "true_peak",
        "passed": len(defects) == 0,
        "true_peak_dbtp": true_peak_dbtp,
        "sample_peak_dbfs": sample_peak_dbfs,
        "rms_dbfs": rms_dbfs,
        "ceiling_dbtp": float(cfg["max_true_peak_dbtp"]),
        "defects": defects,
    }


def evaluate_wav_true_peak(
    wav_path: str | os.PathLike[str],
    *,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    path = Path(wav_path)
    with wave.open(str(path), "rb") as wf:
        if wf.getsampwidth() != 2:
            raise ValueError(f"Only 16-bit PCM WAV supported; got {wf.getsampwidth() * 8}-bit")
        raw = wf.readframes(wf.getnframes())
        count = len(raw) // 2
        ints = struct.unpack(f"<{count}h", raw)
        samples = [v / 32768.0 for v in ints]
    res = evaluate_true_peak_samples(samples, policy=policy)
    res["wav_path"] = str(path)
    return res


def evaluate_safe_area(
    overlays: Sequence[dict[str, Any]],
    *,
    aspect_ratio: str = "9:16",
    letterbox_bars: dict[str, float] | None = None,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate caption/title/action overlays in normalized [0, 1] viewport coordinates."""
    profiles = (policy or load_content_gates_policy())["safe_areas"]
    if aspect_ratio not in profiles:
        raise ValueError(f"Unsupported aspect_ratio {aspect_ratio!r}; expected one of {sorted(profiles)}")
    prof = profiles[aspect_ratio]
    defects: list[str] = []

    for idx, box in enumerate(overlays):
        kind = str(box.get("kind", "title"))
        bid = str(box.get("id", f"overlay-{idx}"))
        left = float(box["x"])
        top = float(box["y"])
        right = left + float(box["w"])
        bottom = top + float(box["h"])

        # Captions placed inside letterbox bars are explicitly allowed when the profile allows it.
        in_bar = False
        if kind == "caption" and letterbox_bars and prof.get("letterbox_bar_caption_allowed", False):
            top_bar = float(letterbox_bars.get("top_bar_bottom", 0.0))
            bot_bar = float(letterbox_bars.get("bottom_bar_top", 1.0))
            if (bottom <= top_bar and top >= 0.0) or (top >= bot_bar and bottom <= 1.0):
                in_bar = True

        zone = prof["action_safe"] if kind == "action" else prof["title_safe"]
        if not in_bar:
            if left < zone["left"] or right > zone["right"] or top < zone["top"] or bottom > zone["bottom"]:
                defects.append(f"out_of_safe_area:{bid}({kind})")

        if kind == "caption" and box.get("centered", True):
            cx = (left + right) * 0.5
            max_off = float(prof["caption_max_center_offset_x"])
            if abs(cx - 0.5) > max_off:
                defects.append(f"caption_shifted_off_center:{bid}(cx={cx:.3f})")

    return {
        "gate": "safe_area",
        "aspect_ratio": aspect_ratio,
        "passed": len(defects) == 0,
        "checked_count": len(overlays),
        "defects": defects,
    }


def evaluate_contact_sheet(
    frames: Sequence[dict[str, Any]],
    *,
    source_id: str,
    manifest_out: str | os.PathLike[str] | None = None,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate sampled frame cadence, black-frame ratio, and frozen-frame ratio; optionally write
    contact-sheet manifest + ``<manifest>.made-from.json`` SHA-256 provenance."""
    cfg = (policy or load_content_gates_policy())["contact_sheet"]
    n = len(frames)
    defects: list[str] = []
    if n < int(cfg["min_frames"]):
        defects.append(f"too_few_frames:{n}<{cfg['min_frames']}")

    black_thresh = float(cfg["black_frame_luma_threshold"])
    frozen_thresh = float(cfg["frozen_frame_delta_threshold"])
    black_count = 0
    frozen_pairs = 0
    prev_luma: float | None = None

    for f in frames:
        luma = float(f["mean_luma"])
        if luma <= black_thresh:
            black_count += 1
        if prev_luma is not None and abs(luma - prev_luma) <= frozen_thresh:
            frozen_pairs += 1
        prev_luma = luma

    black_ratio = (black_count / float(n)) if n else 1.0
    frozen_ratio = (frozen_pairs / float(max(1, n - 1))) if n > 1 else 0.0
    if black_ratio > float(cfg["max_black_frame_ratio"]):
        defects.append(f"black_frame_ratio_exceeded:{black_ratio:.3f}>{cfg['max_black_frame_ratio']}")
    if n > 1 and frozen_ratio > float(cfg["max_frozen_pair_ratio"]):
        defects.append(f"frozen_frame_ratio_exceeded:{frozen_ratio:.3f}>{cfg['max_frozen_pair_ratio']}")

    cols = int(cfg["default_columns"])
    rows = max(1, math.ceil(n / float(cols)))
    manifest = {
        "source_id": str(source_id),
        "columns": cols,
        "rows": rows,
        "frame_count": n,
        "black_frame_ratio": round(black_ratio, 4),
        "frozen_pair_ratio": round(frozen_ratio, 4),
        "timestamps_s": [float(f.get("at_s", i)) for i, f in enumerate(frames)],
    }

    provenance_path: str | None = None
    if manifest_out is not None:
        out_p = Path(manifest_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(manifest, indent=2)
        out_p.write_text(payload, encoding="utf-8")
        prov = out_p.with_name(out_p.name + ".made-from.json")
        prov.write_text(
            json.dumps(
                {
                    "tool": "audio-transcription/content_quality_gates",
                    "source_id": str(source_id),
                    "output_sha256": hashlib.sha256(payload.encode("utf-8")).hexdigest(),
                    "created_at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                },
                indent=2,
            ),
            encoding="utf-8",
        )
        provenance_path = str(prov)

    return {
        "gate": "contact_sheet",
        "passed": len(defects) == 0,
        "manifest": manifest,
        "provenance_path": provenance_path,
        "defects": defects,
    }


def run_content_critic_gate(
    *,
    true_peak_result: dict[str, Any],
    safe_area_result: dict[str, Any],
    contact_sheet_result: dict[str, Any],
    rubric_scores: dict[str, float] | None = None,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Fail-closed critic aggregation across deterministic gates and rubric axes."""
    cfg = (policy or load_content_gates_policy())["critic"]
    gate_map = {
        "true_peak": true_peak_result,
        "safe_area": safe_area_result,
        "contact_sheet": contact_sheet_result,
    }
    blocking: list[str] = []
    for req in cfg["required_gates"]:
        res = gate_map.get(req)
        if not res or not res.get("passed", False):
            blocking.append(f"gate_failed:{req}")
            blocking.extend(res.get("defects", []) if res else [])

    axes = list(cfg["rubric_axes"])
    scores = rubric_scores or {}
    min_score = float(cfg["min_rubric_score"])
    missing_axes = [a for a in axes if a not in scores]
    for a in missing_axes:
        blocking.append(f"missing_rubric_axis:{a}")
    for a in axes:
        if a in scores and float(scores[a]) < min_score:
            blocking.append(f"rubric_below_bar:{a}={float(scores[a]):.2f}<{min_score:.2f}")

    mean_score = (
        round(sum(float(scores[a]) for a in axes) / float(len(axes)), 4)
        if not missing_axes and axes
        else 0.0
    )
    return {
        "gate": "critic",
        "passed": len(blocking) == 0,
        "mean_rubric_score": mean_score,
        "blocking_defects": blocking,
        "subgates": {k: bool(v.get("passed", False)) for k, v in gate_map.items()},
    }
