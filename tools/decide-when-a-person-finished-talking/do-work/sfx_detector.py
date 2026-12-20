"""V72-8 SFX hearing row beside the turn gate + edit-recipe SFX cues + hand-mark benchmark.

Zero GPU load, zero hardcoded vendor/device names. All thresholds, event classes, and edit-recipe cue defaults live as
open BUDAG DATA in ``read-data/sfx-hearing.json``.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import struct
import time
import wave
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_SFX_POLICY = _TOOL_ROOT / "read-data" / "sfx-hearing.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_sfx_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_SFX_POLICY
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class SfxHearingRow:
    row_kind: str
    sfx_kind: str
    at_ms: float
    rms: float
    zcr: float
    crest: float
    confidence: float
    route_id: str
    detect_ms: float

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


class SfxFrameDetector:
    """Streaming frame-level SFX detector designed to run beside ``end_of_turn.py`` at < 1 ms per frame."""

    def __init__(self, policy: dict[str, Any] | None = None) -> None:
        self.cfg = policy if policy is not None else load_sfx_policy()
        aud = self.cfg["audio"]
        self.sample_rate = int(aud["sample_rate_hz"])
        self.frame_ms = float(aud["frame_ms"])
        self.onset_rms_floor = float(aud["onset_rms_floor"])
        self.onset_ratio = float(aud["onset_ratio_over_baseline"])
        self.min_gap_ms = float(aud["min_event_gap_ms"])
        self.route_id = str(self.cfg["model_route"]["route_id"])
        self.classes = list(self.cfg["classes"])
        self._baseline_rms = 0.01
        self._last_fire_ms = -1e9

    def _classify(self, zcr: float, crest: float) -> str:
        for spec in self.classes:
            if float(spec["zcr_min"]) <= zcr <= float(spec["zcr_max"]) and crest >= float(spec["peak_crest_min"]):
                return str(spec["kind"])
        return str(self.classes[0]["kind"])

    def process_frame(self, samples: list[float], *, at_ms: float) -> SfxHearingRow | None:
        t0 = time.perf_counter_ns()
        n = len(samples)
        if n == 0:
            return None
        sq = 0.0
        peak = 0.0
        crossings = 0
        prev = samples[0]
        for x in samples:
            sq += x * x
            ax = abs(x)
            if ax > peak:
                peak = ax
            if (x >= 0.0) != (prev >= 0.0):
                crossings += 1
            prev = x
        rms = math.sqrt(sq / n)
        zcr = crossings / float(n)
        crest = peak / rms if rms > 1e-9 else 0.0

        fired: SfxHearingRow | None = None
        ratio = rms / max(self._baseline_rms, 1e-4)
        if rms >= self.onset_rms_floor and ratio >= self.onset_ratio and (at_ms - self._last_fire_ms) >= self.min_gap_ms:
            kind = self._classify(zcr, crest)
            conf = min(0.99, round(0.55 + 0.08 * min(ratio, 5.5), 4))
            elapsed_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
            self._last_fire_ms = at_ms
            fired = SfxHearingRow(
                row_kind="hearing_sfx",
                sfx_kind=kind,
                at_ms=round(at_ms, 2),
                rms=round(rms, 4),
                zcr=round(zcr, 4),
                crest=round(crest, 4),
                confidence=conf,
                route_id=self.route_id,
                detect_ms=round(elapsed_ms, 6),
            )
        else:
            # Slow EMA update on non-onset frames so noise floor adapts without masking bursts
            self._baseline_rms = 0.92 * self._baseline_rms + 0.08 * rms
        return fired


def read_wav_mono_float(path: str | os.PathLike[str]) -> tuple[list[float], int]:
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        n_channels = wf.getnchannels()
        width = wf.getsampwidth()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)
    if width != 2:
        raise ValueError(f"Expected 16-bit PCM WAV, got sample width {width}")
    total_samples = n_frames * n_channels
    ints = struct.unpack(f"<{total_samples}h", raw)
    if n_channels == 1:
        return [v / 32768.0 for v in ints], sr
    out = []
    for i in range(0, total_samples, n_channels):
        out.append(sum(ints[i : i + n_channels]) / (32768.0 * n_channels))
    return out, sr


def detect_sfx_in_wav(
    wav_path: str | os.PathLike[str],
    *,
    policy: dict[str, Any] | None = None,
) -> tuple[list[SfxHearingRow], list[float]]:
    """Scan a WAV clip frame-by-frame, returning detected ``SfxHearingRow`` events and per-frame latency in ms."""
    cfg = policy if policy is not None else load_sfx_policy()
    samples, sr = read_wav_mono_float(wav_path)
    detector = SfxFrameDetector(policy=cfg)
    frame_len = max(1, int(round(sr * float(cfg["audio"]["frame_ms"]) / 1000.0)))
    events: list[SfxHearingRow] = []
    frame_latencies_ms: list[float] = []
    for idx in range(0, len(samples), frame_len):
        chunk = samples[idx : idx + frame_len]
        if len(chunk) < frame_len // 2:
            break
        at_ms = (idx / float(sr)) * 1000.0
        t0 = time.perf_counter_ns()
        hit = detector.process_frame(chunk, at_ms=at_ms)
        frame_latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        if hit is not None:
            events.append(hit)
    return events, frame_latencies_ms


def build_edit_recipe_sfx_cues(
    events: list[SfxHearingRow],
    *,
    source_wav: str | os.PathLike[str],
    recipe_path: str | os.PathLike[str] | None = None,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Emit canonical edit-recipe SFX cues + ``.made-from.json`` provenance when ``recipe_path`` is supplied."""
    cfg = policy if policy is not None else load_sfx_policy()
    cue_cfg = cfg["edit_recipe_cue"]
    gain_by_kind = {str(c["kind"]): float(c["default_cue_gain_db"]) for c in cfg["classes"]}
    src = Path(source_wav)
    src_sha = hashlib.sha256(src.read_bytes()).hexdigest() if src.is_file() else ""

    cues = [
        {
            "cue_id": f"sfx-{i + 1:03d}",
            "track": str(cue_cfg["track"]),
            "sfx_kind": ev.sfx_kind,
            "at_ms": ev.at_ms,
            "duration_ms": int(cue_cfg["default_duration_ms"]),
            "gain_db": gain_by_kind.get(ev.sfx_kind, -3.0),
            "confidence": ev.confidence,
            "route_id": ev.route_id,
        }
        for i, ev in enumerate(events)
    ]
    recipe = {
        "schema_version": 1,
        "kind": "edit_recipe_sfx_cues",
        "source_path": str(src),
        "source_sha256": src_sha,
        "cue_count": len(cues),
        "cues": cues,
    }
    if recipe_path is not None:
        rp = Path(recipe_path)
        rp.parent.mkdir(parents=True, exist_ok=True)
        rp.write_text(json.dumps(recipe, indent=2) + "\n", encoding="utf-8")
        provenance = {
            "tool": str(cue_cfg["provenance_tool"]),
            "made_at": datetime.now(timezone.utc).isoformat(),
            "output_path": str(rp),
            "output_sha256": hashlib.sha256(rp.read_bytes()).hexdigest(),
            "inputs": [{"path": str(src), "sha256": src_sha}],
        }
        Path(f"{rp}.made-from.json").write_text(json.dumps(provenance, indent=2) + "\n", encoding="utf-8")
    return recipe


def score_against_hand_marks(
    events: list[SfxHearingRow],
    hand_marks: list[dict[str, Any]],
    *,
    tolerance_ms: float | None = None,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Compare detected SFX hearing rows against ground-truth hand marks."""
    cfg = policy if policy is not None else load_sfx_policy()
    tol = float(tolerance_ms if tolerance_ms is not None else cfg["audio"]["hand_mark_tolerance_ms"])
    used_events: set[int] = set()
    matched = 0
    kind_matched = 0
    errors_ms: list[float] = []

    for mark in hand_marks:
        m_ms = float(mark["at_ms"])
        m_kind = str(mark.get("sfx_kind", ""))
        best_i: int | None = None
        best_err = 1e9
        for i, ev in enumerate(events):
            if i in used_events:
                continue
            err = abs(ev.at_ms - m_ms)
            if err <= tol and err < best_err:
                best_err = err
                best_i = i
        if best_i is not None:
            used_events.add(best_i)
            matched += 1
            errors_ms.append(round(best_err, 2))
            if not m_kind or events[best_i].sfx_kind == m_kind:
                kind_matched += 1

    precision = matched / len(events) if events else 0.0
    recall = matched / len(hand_marks) if hand_marks else 0.0
    return {
        "hand_marks": len(hand_marks),
        "detected": len(events),
        "matched": matched,
        "kind_matched": kind_matched,
        "precision": round(precision, 4),
        "recall": round(recall, 4),
        "max_error_ms": max(errors_ms) if errors_ms else 0.0,
        "tolerance_ms": tol,
    }
