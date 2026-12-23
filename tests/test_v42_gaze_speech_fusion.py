"""V42: GazeSpeechFusionResolver + candidate benchmark regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "agent-cursor" / "do-work" / "gaze_speech_fusion.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v42_gaze_speech_fusion", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


gsf = _load_mod()


def test_v42_gaze_plus_speech_that_one_and_candidate_benchmark_table() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "youtube",
        "iphone",
        "mediapipe",
    ):
        assert banned not in src

    resolver = gsf.GazeSpeechFusionResolver()
    targets = [
        {"target_id": "btn-save", "label": "Save", "rect": {"x": 100.0, "y": 100.0, "w": 120.0, "h": 44.0}},
        {"target_id": "btn-export", "label": "Export", "rect": {"x": 520.0, "y": 100.0, "w": 140.0, "h": 44.0}},
        {"target_id": "btn-share", "label": "Share", "rect": {"x": 900.0, "y": 100.0, "w": 120.0, "h": 44.0}},
    ]

    # 1. Push steady gaze fixation on btn-export and say "click that one"
    for dt, gx, gy in ((1000, 585, 118), (1040, 592, 122), (1080, 588, 120), (1120, 590, 121)):
        resolver.push_gaze_sample(t_ms=dt, x=gx, y=gy, confidence=0.92)

    hit = resolver.resolve_deictic_target(
        utterance="Click that one",
        utterance_t_ms=1200.0,
        targets=targets,
    )
    assert hit["resolved"] is True
    assert hit["matched_phrase"] == "that one"
    assert hit["selected_target"]["target_id"] == "btn-export"
    assert hit["selected_target"]["inside"] is True

    # 2. Non-deictic speech fails closed
    with pytest.raises(gsf.GazeResolutionError) as exc_nd:
        resolver.resolve_deictic_target(utterance="Open calendar", utterance_t_ms=1200.0, targets=targets)
    assert exc_nd.value.code == "not_deictic_utterance"

    # 3. High saccade dispersion fails closed
    scattered = gsf.GazeSpeechFusionResolver()
    for dt, gx, gy in ((2000, 100, 100), (2030, 600, 300), (2060, 1100, 500)):
        scattered.push_gaze_sample(t_ms=dt, x=gx, y=gy, confidence=0.9)
    with pytest.raises(gsf.GazeResolutionError) as exc_disp:
        scattered.resolve_deictic_target(utterance="Open that one", utterance_t_ms=2100.0, targets=targets)
    assert exc_disp.value.code == "gaze_dispersion_too_high"

    # 4. Ambiguous midpoint between two identical adjacent buttons fails closed for disambiguation
    ambig = gsf.GazeSpeechFusionResolver()
    for dt in (3000, 3030, 3060, 3090):
        ambig.push_gaze_sample(t_ms=dt, x=300.0, y=120.0, confidence=0.9)
    twin_targets = [
        {"target_id": "btn-left", "rect": {"x": 200.0, "y": 100.0, "w": 90.0, "h": 40.0}},
        {"target_id": "btn-right", "rect": {"x": 310.0, "y": 100.0, "w": 90.0, "h": 40.0}},
    ]
    with pytest.raises(gsf.GazeResolutionError) as exc_amb:
        ambig.resolve_deictic_target(utterance="Select that one", utterance_t_ms=3150.0, targets=twin_targets)
    assert exc_amb.value.code == "ambiguous_gaze_target"

    # 5. Same-input candidate benchmark picks winner deterministically
    trials = [
        {"trial_id": "t1", "true_x": 580.0, "true_y": 120.0, "true_target_id": "btn-export"},
        {"trial_id": "t2", "true_x": 160.0, "true_y": 120.0, "true_target_id": "btn-save"},
        {"trial_id": "t3", "true_x": 960.0, "true_y": 120.0, "true_target_id": "btn-share"},
    ]
    candidates = [
        {
            "candidate_id": "tracker-alpha",
            "predictions": [
                {"trial_id": "t1", "x": 584.0, "y": 123.0, "latency_ms": 6.5, "selected_target_id": "btn-export"},
                {"trial_id": "t2", "x": 156.0, "y": 119.0, "latency_ms": 7.0, "selected_target_id": "btn-save"},
                {"trial_id": "t3", "x": 965.0, "y": 122.0, "latency_ms": 6.8, "selected_target_id": "btn-share"},
            ],
        },
        {
            "candidate_id": "tracker-beta",
            "predictions": [
                {"trial_id": "t1", "x": 650.0, "y": 180.0, "latency_ms": 28.0, "selected_target_id": "btn-export"},
                {"trial_id": "t2", "x": 280.0, "y": 160.0, "latency_ms": 31.0, "selected_target_id": "btn-export"},
                {"trial_id": "t3", "x": 860.0, "y": 170.0, "latency_ms": 29.5, "selected_target_id": "btn-share"},
            ],
        },
    ]
    table = gsf.benchmark_gaze_candidates(candidates=candidates, ground_truth_trials=trials)
    assert table["winner"]["candidate_id"] == "tracker-alpha"
    assert table["winner"]["top1_hit_rate"] == 1.0
    assert len(table["comparison_rows"]) == 2


def test_v42_gaze_speech_fusion_sub_1ms_benchmark() -> None:
    resolver = gsf.GazeSpeechFusionResolver()
    for i in range(10):
        resolver.push_gaze_sample(t_ms=1000.0 + i * 20.0, x=588.0 + (i % 3), y=120.0, confidence=0.93)
    targets = [
        {"target_id": f"btn-{i}", "rect": {"x": float(i * 180), "y": 100.0, "w": 120.0, "h": 44.0}} for i in range(8)
    ]
    for _ in range(20):
        resolver.resolve_deictic_target(utterance="Click that one", utterance_t_ms=1220.0, targets=targets)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = resolver.resolve_deictic_target(utterance="Click that one", utterance_t_ms=1220.0, targets=targets)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["resolved"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V42 benchmark] 1000 iters (gaze+speech fusion): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
