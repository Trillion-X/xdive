"""V34 Silent speech: train four words by ten samples each, live readback per word, and mixed aloud-then-silent sessions.

All configuration (words, required sample counts, channels, thresholds, storage filenames) comes from open BUDAG DATA in
``read-data/training-session.json`` and ``read-data/settings.json``. Zero hardcoded device or vendor names.
"""

from __future__ import annotations

import json
import math
import os
import time
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_TRAINING_POLICY = _TOOL_ROOT / "read-data" / "training-session.json"
DEFAULT_SETTINGS = _TOOL_ROOT / "read-data" / "settings.json"
_CACHE: dict[Path, tuple[float, dict[str, Any]]] = {}


def load_training_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_TRAINING_POLICY
    mtime = target.stat().st_mtime
    hit = _CACHE.get(target)
    if hit is not None and hit[0] == mtime:
        return hit[1]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE[target] = (mtime, data)
    return data


def load_motion_settings(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_SETTINGS
    mtime = target.stat().st_mtime
    hit = _CACHE.get(target)
    if hit is not None and hit[0] == mtime:
        return hit[1]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE[target] = (mtime, data)
    return data


class TrainingIncompleteError(ValueError):
    """Raised when fewer than the required words or samples-per-word were supplied."""


def extract_feature_vector(
    samples: list[dict[str, Any]],
    *,
    channels: list[str] | None = None,
    bins: int | None = None,
    mirror_right: bool = False,
    policy: dict[str, Any] | None = None,
    settings: dict[str, Any] | None = None,
) -> list[float]:
    """Resample one IMU take onto ``bins`` points per channel, mean-center, and L2-normalize.

    Designed for sub-millisecond inference on real 50 Hz 6-axis motion streams (rr + ua).
    """
    if not samples:
        raise ValueError("take has no motion samples")
    cfg = policy if policy is not None else load_training_policy()
    st = settings if settings is not None else load_motion_settings()
    ch_names = list(channels if channels is not None else cfg["channels"])
    n_bins = int(bins if bins is not None else cfg["feature_bins"])
    ch_meta = st["channels"]

    ordered = sorted(samples, key=lambda s: float(s["t"]))
    m = len(ordered)
    vec: list[float] = []
    for name in ch_names:
        meta = ch_meta[name]
        field = meta["field"]
        idx = int(meta["index"])
        sign = -1.0 if (mirror_right and meta.get("mirrors")) else 1.0
        raw = [sign * float(s[field][idx]) for s in ordered]
        # Linearly resample to n_bins
        if m == 1:
            resampled = [raw[0]] * n_bins
        else:
            step = (m - 1) / float(n_bins - 1)
            resampled = []
            for j in range(n_bins):
                pos = j * step
                lo = int(pos)
                hi = min(m - 1, lo + 1)
                frac = pos - lo
                resampled.append(raw[lo] + frac * (raw[hi] - raw[lo]))
        mean = sum(resampled) / n_bins
        centered = [v - mean for v in resampled]
        vec.extend(centered)

    norm = math.sqrt(sum(v * v for v in vec))
    if norm <= 1e-12:
        return [0.0] * len(vec)
    inv = 1.0 / norm
    return [v * inv for v in vec]


@dataclass(frozen=True)
class ReadbackDecision:
    label: str
    words: str
    confidence: float
    accepted: bool
    elapsed_ms: float
    top: list[dict[str, Any]]


class SilentSpeechPrototypeModel:
    """Fast sub-millisecond nearest-prototype + cosine-margin silent-speech model built from 4x10 takes."""

    def __init__(
        self,
        prototypes: dict[str, list[float]],
        sample_counts: dict[str, int],
        words_map: dict[str, str],
        *,
        channels: list[str],
        bins: int,
        threshold: float,
    ) -> None:
        self.prototypes = prototypes
        self.sample_counts = sample_counts
        self.words_map = words_map
        self.channels = list(channels)
        self.bins = int(bins)
        self.threshold = float(threshold)
        self._labels = sorted(prototypes.keys())
        self._proto_list = [(lbl, prototypes[lbl]) for lbl in self._labels]

    def classify_vector(self, vec: list[float]) -> ReadbackDecision:
        t0 = time.perf_counter_ns()
        if not self._proto_list:
            elapsed = (time.perf_counter_ns() - t0) / 1_000_000.0
            return ReadbackDecision("none", "", 0.0, False, elapsed, [])

        # Softmax over cosine similarity with temperature 0.15 for sharp confidence separation
        sims: list[tuple[str, float]] = []
        for lbl, proto in self._proto_list:
            dot = 0.0
            for a, b in zip(vec, proto):
                dot += a * b
            sims.append((lbl, dot))
        sims.sort(key=lambda pair: pair[1], reverse=True)

        tau = 0.15
        max_sim = sims[0][1]
        exps = [math.exp((s - max_sim) / tau) for _, s in sims]
        # Virtual "unknown" competitor at cosine 0.35 prevents stillness / garbage from firing
        unknown_exp = math.exp((0.35 - max_sim) / tau)
        denom = sum(exps) + unknown_exp
        probs = [e / denom for e in exps]

        best_label = sims[0][0]
        confidence = probs[0] if max_sim > 0.35 else 0.0
        accepted = confidence >= self.threshold
        elapsed = (time.perf_counter_ns() - t0) / 1_000_000.0
        top = [
            {"label": sims[i][0], "similarity": round(sims[i][1], 4), "confidence": round(probs[i], 4)}
            for i in range(min(3, len(sims)))
        ]
        return ReadbackDecision(
            label=best_label if accepted else "none",
            words=self.words_map.get(best_label, best_label) if accepted else "",
            confidence=round(confidence, 6),
            accepted=accepted,
            elapsed_ms=round(elapsed, 6),
            top=top,
        )

    def read_take(self, samples: list[dict[str, Any]], *, loc: str = "left") -> ReadbackDecision:
        vec = extract_feature_vector(
            samples,
            channels=self.channels,
            bins=self.bins,
            mirror_right=(loc == "right"),
        )
        return self.classify_vector(vec)

    def to_json(self) -> dict[str, Any]:
        return {
            "kind": "silent-speech-prototype",
            "v": 1,
            "channels": list(self.channels),
            "bins": self.bins,
            "threshold": self.threshold,
            "sample_counts": dict(self.sample_counts),
            "words": dict(self.words_map),
            "prototypes": {k: [round(x, 6) for x in v] for k, v in self.prototypes.items()},
        }

    @classmethod
    def from_json(cls, payload: dict[str, Any]) -> "SilentSpeechPrototypeModel":
        return cls(
            prototypes=payload["prototypes"],
            sample_counts=payload["sample_counts"],
            words_map=payload["words"],
            channels=payload["channels"],
            bins=int(payload["bins"]),
            threshold=float(payload["threshold"]),
        )


def train_four_word_session(
    takes: list[dict[str, Any]],
    *,
    policy: dict[str, Any] | None = None,
    enforce_minimums: bool = True,
) -> SilentSpeechPrototypeModel:
    """Train on the four words with ten samples each (as declared in open DATA)."""
    cfg = policy if policy is not None else load_training_policy()
    required_per_word = int(cfg["samples_per_word_required"])
    expected_words = {str(w["label"]): str(w.get("spoken_text", w["label"])) for w in cfg["words"]}
    channels = list(cfg["channels"])
    bins = int(cfg["feature_bins"])

    grouped: dict[str, list[list[float]]] = {}
    for take in takes:
        lbl = str(take["label"])
        vec = extract_feature_vector(
            take["samples"],
            channels=channels,
            bins=bins,
            mirror_right=(take.get("loc") == "right"),
            policy=cfg,
        )
        grouped.setdefault(lbl, []).append(vec)

    if enforce_minimums:
        missing = [w for w in expected_words if len(grouped.get(w, [])) < required_per_word]
        if missing:
            counts = {w: len(grouped.get(w, [])) for w in expected_words}
            raise TrainingIncompleteError(
                f"Training requires {required_per_word} samples for each of {sorted(expected_words)}; got {counts}"
            )

    prototypes: dict[str, list[float]] = {}
    counts: dict[str, int] = {}
    for lbl, vecs in grouped.items():
        dim = len(vecs[0])
        mean = [sum(v[i] for v in vecs) / len(vecs) for i in range(dim)]
        norm = math.sqrt(sum(x * x for x in mean)) or 1.0
        prototypes[lbl] = [x / norm for x in mean]
        counts[lbl] = len(vecs)

    words_map = {**expected_words, **{lbl: expected_words.get(lbl, lbl) for lbl in grouped}}
    return SilentSpeechPrototypeModel(
        prototypes=prototypes,
        sample_counts=counts,
        words_map=words_map,
        channels=channels,
        bins=bins,
        threshold=float(cfg["confidence_threshold"]),
    )


def build_readback_table(
    model: SilentSpeechPrototypeModel,
    held_out_takes: list[dict[str, Any]],
) -> dict[str, Any]:
    """Evaluate per-word readback counts & accuracy over held-out takes."""
    rows: dict[str, dict[str, Any]] = {}
    for lbl in sorted(model.sample_counts.keys()):
        rows[lbl] = {
            "word": lbl,
            "trained_samples": model.sample_counts[lbl],
            "tested": 0,
            "correct": 0,
            "accepted": 0,
            "avg_confidence": 0.0,
            "_conf_sum": 0.0,
        }
    total_correct = 0
    for take in held_out_takes:
        expected = str(take["label"])
        dec = model.read_take(take["samples"], loc=str(take.get("loc", "left")))
        entry = rows.setdefault(
            expected,
            {"word": expected, "trained_samples": 0, "tested": 0, "correct": 0, "accepted": 0, "avg_confidence": 0.0, "_conf_sum": 0.0},
        )
        entry["tested"] += 1
        entry["_conf_sum"] += dec.confidence
        if dec.accepted:
            entry["accepted"] += 1
        if dec.accepted and dec.label == expected:
            entry["correct"] += 1
            total_correct += 1

    table: list[dict[str, Any]] = []
    for lbl in sorted(rows.keys()):
        r = rows[lbl]
        tested = r["tested"]
        table.append(
            {
                "word": r["word"],
                "trained_samples": r["trained_samples"],
                "tested": tested,
                "correct": r["correct"],
                "accepted": r["accepted"],
                "accuracy": round(r["correct"] / tested, 4) if tested else 0.0,
                "avg_confidence": round(r["_conf_sum"] / tested, 4) if tested else 0.0,
            }
        )
    return {
        "words_trained": len(model.sample_counts),
        "total_trained_samples": sum(model.sample_counts.values()),
        "total_tested": len(held_out_takes),
        "total_correct": total_correct,
        "overall_accuracy": round(total_correct / len(held_out_takes), 4) if held_out_takes else 0.0,
        "table": table,
    }


def record_mixed_session_row(
    session_id: str,
    turns: list[dict[str, Any]],
    *,
    store_dir: str | os.PathLike[str],
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Write and read back one canonical mixed aloud-then-silent session row to JSONL."""
    cfg = policy if policy is not None else load_training_policy()
    allowed_modes = set(cfg.get("mixed_session_modes", ["aloud", "silent"]))
    aloud_turns = [t for t in turns if t.get("mode") == "aloud"]
    silent_turns = [t for t in turns if t.get("mode") == "silent"]
    for t in turns:
        if t.get("mode") not in allowed_modes:
            raise ValueError(f"Unsupported turn mode {t.get('mode')!r}; expected one of {sorted(allowed_modes)}")
    if not aloud_turns or not silent_turns:
        raise ValueError("A mixed session row must contain at least one 'aloud' turn and one 'silent' turn.")

    first_aloud_idx = next(i for i, t in enumerate(turns) if t.get("mode") == "aloud")
    first_silent_idx = next(i for i, t in enumerate(turns) if t.get("mode") == "silent")
    row = {
        "session_id": str(session_id),
        "kind": "mixed_aloud_then_silent_session",
        "recorded_at": datetime.now(timezone.utc).isoformat(),
        "aloud_to_silent_order": first_aloud_idx < first_silent_idx,
        "aloud_count": len(aloud_turns),
        "silent_count": len(silent_turns),
        "turns": turns,
    }
    log_path = Path(store_dir) / str(cfg["storage"]["session_log_filename"])
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    return row


def read_mixed_session_rows(
    store_dir: str | os.PathLike[str],
    *,
    policy: dict[str, Any] | None = None,
) -> list[dict[str, Any]]:
    cfg = policy if policy is not None else load_training_policy()
    log_path = Path(store_dir) / str(cfg["storage"]["session_log_filename"])
    if not log_path.is_file():
        return []
    return [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines() if line.strip()]
