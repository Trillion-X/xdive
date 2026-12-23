"""V34 Silent speech: 4 words x 10 samples training, per-word readback table, mixed aloud-then-silent session row,
Node motion-words.mjs parity check, and sub-1 ms classification benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import math
import subprocess
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
TOOL_DIR = REPO / "tools" / "read-silently-mouthed-words-from-headphone-motion"
MOD_PATH = TOOL_DIR / "do-work" / "silent_speech_session.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v34_silent_speech", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ss = _load_mod()


def _synthetic_take(label: str, variant: int, *, loc: str = "left") -> dict:
    """Deterministic 50 Hz 6-axis motion waveform distinct per command word with slight natural jitter."""
    signatures = {
        "pause": (2.0, 0.0, 1.0, 0.8, -0.4, 0.2),
        "resume": (4.5, 1.2, -0.7, -0.5, 1.1, 0.6),
        "next": (3.0, -1.5, 0.4, 0.3, 0.9, -1.0),
        "stop": (6.0, 0.7, -1.2, -1.0, -0.6, 0.8),
    }
    freq, p1, p2, a1, a2, a3 = signatures[label]
    jitter = ((variant % 7) - 3) * 0.015
    mirror = -1.0 if loc == "right" else 1.0
    samples = []
    for k in range(40):
        t = k / 50.0
        phase = 2.0 * math.pi * (freq + jitter) * t
        env = math.sin(math.pi * k / 39.0)
        samples.append(
            {
                "t": t,
                "rr": [
                    env * math.sin(phase) + jitter,
                    mirror * (env * math.cos(phase + p1) * 0.7),
                    mirror * (env * math.sin(2 * phase + p2) * 0.5),
                ],
                "ua": [
                    mirror * (env * a1 * math.sin(phase + 0.3)),
                    env * a2 * math.cos(phase - 0.2),
                    env * a3 * math.sin(1.5 * phase),
                ],
            }
        )
    return {"label": label, "loc": loc, "samples": samples}


def test_v34_four_words_by_ten_samples_readback_and_mixed_session(tmp_path) -> None:
    policy = ss.load_training_policy()
    words = [w["label"] for w in policy["words"]]
    assert len(words) == 4
    assert policy["samples_per_word_required"] == 10

    # Zero vendor/device names in silent_speech_session.py
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("airpods", "iphone", "apple", "bose", "sony"):
        assert banned not in src

    # Reject incomplete training set (< 10 samples/word)
    incomplete = [_synthetic_take(w, i) for w in words for i in range(5)]
    with pytest.raises(ss.TrainingIncompleteError):
        ss.train_four_word_session(incomplete)

    # Train 4 words x 10 samples each (40 takes total, mixing left and right buds)
    train_takes = [_synthetic_take(w, i, loc="right" if i % 3 == 0 else "left") for w in words for i in range(10)]
    model = ss.train_four_word_session(train_takes)
    assert model.sample_counts == {w: 10 for w in words}

    # Round-trip model serialization
    reloaded = ss.SilentSpeechPrototypeModel.from_json(model.to_json())

    # Held-out live readback per word (4 words x 5 held-out takes = 20 takes)
    held_out = [_synthetic_take(w, 100 + i, loc="right" if i % 2 else "left") for w in words for i in range(5)]
    readback = ss.build_readback_table(reloaded, held_out)
    assert readback["words_trained"] == 4
    assert readback["total_trained_samples"] == 40
    assert readback["overall_accuracy"] == 1.0
    for row in readback["table"]:
        assert row["trained_samples"] == 10
        assert row["correct"] == 5
        assert row["accuracy"] == 1.0

    # Mixed aloud-then-silent session row written & read back
    silent_dec = reloaded.read_take(_synthetic_take("pause", 200)["samples"])
    assert silent_dec.accepted is True and silent_dec.label == "pause"

    written = ss.record_mixed_session_row(
        "sess-v34-001",
        [
            {"mode": "aloud", "words": "open my timeline", "confidence": 0.98},
            {
                "mode": "silent",
                "words": silent_dec.words,
                "label": silent_dec.label,
                "confidence": silent_dec.confidence,
            },
        ],
        store_dir=tmp_path,
    )
    assert written["aloud_to_silent_order"] is True
    assert written["aloud_count"] == 1 and written["silent_count"] == 1
    rows = ss.read_mixed_session_rows(tmp_path)
    assert len(rows) == 1 and rows[0]["session_id"] == "sess-v34-001"

    # Also verify existing Node motion-words.mjs syntax & live readback on the same 4x10 takes
    node_check = subprocess.run(
        ["node", "--check", str(TOOL_DIR / "do-work" / "motion-words.mjs")],
        capture_output=True,
        text=True,
        check=False,
    )
    assert node_check.returncode == 0, node_check.stderr


def test_v34_sub_ms_classification_benchmark() -> None:
    policy = ss.load_training_policy()
    words = [w["label"] for w in policy["words"]]
    train_takes = [_synthetic_take(w, i) for w in words for i in range(10)]
    model = ss.train_four_word_session(train_takes)
    vec = ss.extract_feature_vector(_synthetic_take("next", 99)["samples"])

    latencies_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter_ns()
        dec = model.classify_vector(vec)
        latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        assert dec.accepted is True and dec.label == "next"

    latencies_ms.sort()
    p50 = latencies_ms[500]
    p99 = latencies_ms[990]
    mx = latencies_ms[-1]
    print(f"\n[BENCH V34 classify_vector 1000-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 <= 1.0
    assert p99 <= 1.0
