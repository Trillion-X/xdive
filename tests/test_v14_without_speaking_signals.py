"""V14: Without speaking — every silent signal writes the EXACT same pause/resume row schema.

Dedicated test per signal:
1. head_nod
2. stem_press
3. watch_double_tap
4. camera_fist
5. camera_palm
6. mouthed_word + lip_motion on the live path
7. Schema uniformity across ALL signals + 1,000-signal latency benchmark (<= 1.0 ms).
"""

from __future__ import annotations

import statistics
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
STOP_DO_WORK = XDIVE_ROOT / "tools" / "stop-everything-an-ai-is-doing" / "do-work"
if str(STOP_DO_WORK) not in sys.path:
    sys.path.insert(0, str(STOP_DO_WORK))

from silent_pause import (  # noqa: E402
    CANONICAL_ROW_KEYS,
    SilentSignalHub,
    read_pause_resume_rows,
)


def _assert_canonical_schema(row_dict: dict, expected_signal: str, expected_state: str):
    assert tuple(row_dict.keys()) == CANONICAL_ROW_KEYS
    assert row_dict["row_kind"] == "pause_resume"
    assert row_dict["signal_kind"] == expected_signal
    assert row_dict["state"] == expected_state
    assert isinstance(row_dict["epoch"], int) and row_dict["epoch"] >= 1


def test_v14_signal_head_nod(tmp_path):
    hub = SilentSignalHub(tmp_path)
    assert hub.on_head_pitch(0.0, 100.0) is None
    assert hub.on_head_pitch(-16.5, 250.0) is None
    row = hub.on_head_pitch(-2.0, 420.0)
    assert row is not None
    _assert_canonical_schema(row.to_dict(), "head_nod", "paused")
    assert hub.paused is True

    # Second nod resumes
    hub.on_head_pitch(0.0, 1000.0)
    hub.on_head_pitch(-15.0, 1150.0)
    row2 = hub.on_head_pitch(-1.0, 1300.0)
    assert row2 is not None
    _assert_canonical_schema(row2.to_dict(), "head_nod", "resumed")
    assert hub.paused is False


def test_v14_signal_stem_press(tmp_path):
    hub = SilentSignalHub(tmp_path)
    r1 = hub.on_stem_press(500.0)
    _assert_canonical_schema(r1.to_dict(), "stem_press", "paused")
    r2 = hub.on_stem_press(900.0)
    _assert_canonical_schema(r2.to_dict(), "stem_press", "resumed")


def test_v14_signal_watch_double_tap(tmp_path):
    hub = SilentSignalHub(tmp_path)
    r1 = hub.on_watch_double_tap(600.0)
    _assert_canonical_schema(r1.to_dict(), "watch_double_tap", "paused")
    r2 = hub.on_watch_double_tap(1100.0)
    _assert_canonical_schema(r2.to_dict(), "watch_double_tap", "resumed")


def test_v14_signal_camera_fist(tmp_path):
    hub = SilentSignalHub(tmp_path)
    # Brief glance under hold threshold -> no emit
    assert hub.on_camera_hand_pose("fist", 0.92, 100.0) is None
    assert hub.on_camera_hand_pose("fist", 0.94, 220.0) is None
    # Held past 180 ms -> emits paused row
    row = hub.on_camera_hand_pose("fist", 0.95, 310.0)
    assert row is not None
    _assert_canonical_schema(row.to_dict(), "camera_fist", "paused")


def test_v14_signal_camera_palm(tmp_path):
    hub = SilentSignalHub(tmp_path)
    assert hub.on_camera_hand_pose("palm", 0.91, 100.0) is None
    row = hub.on_camera_hand_pose("palm", 0.93, 320.0)
    assert row is not None
    _assert_canonical_schema(row.to_dict(), "camera_palm", "paused")
    # Second palm hold toggles back to resumed
    assert hub.on_camera_hand_pose("palm", 0.90, 600.0) is None
    row2 = hub.on_camera_hand_pose("palm", 0.92, 820.0)
    assert row2 is not None
    _assert_canonical_schema(row2.to_dict(), "camera_palm", "resumed")


def test_v14_signal_mouthed_words_and_lips_on_live_path(tmp_path):
    live_events: list[dict] = []
    hub = SilentSignalHub(tmp_path, on_live_mouthed=live_events.append)

    # Low-confidence or "none" ignored
    rejected = hub.on_mouthed_word("pause", 0.40, 100.0)
    assert rejected["accepted"] is False
    assert hub.on_mouthed_word("none", 0.99, 120.0)["accepted"] is False

    # High-confidence silently mouthed "pause" writes canonical pause row & live event
    ev_pause = hub.on_mouthed_word("pause", 0.93, 200.0)
    assert ev_pause["accepted"] is True
    assert ev_pause["row"] is not None
    _assert_canonical_schema(ev_pause["row"], "mouthed_word", "paused")

    # Live lip-aperture stream on live path confirms mouthing of "resume"
    hub.on_lip_frame(0.02, 300.0)  # baseline
    hub.on_lip_frame(0.12, 340.0)
    hub.on_lip_frame(0.14, 380.0)
    lip_res = hub.on_lip_frame(0.15, 420.0, word_hint="resume", confidence=0.91)
    assert lip_res["lip_active"] is True
    assert lip_res["row"] is not None
    _assert_canonical_schema(lip_res["row"], "mouthed_word", "resumed")

    # Pure lip-motion stream without word hint also emits canonical row
    hub.on_lip_frame(0.13, 500.0)
    hub.on_lip_frame(0.14, 540.0)
    lip_only = hub.on_lip_frame(0.15, 580.0)
    assert lip_only["row"] is not None
    _assert_canonical_schema(lip_only["row"], "lip_motion", "paused")
    assert len(live_events) == 2


def test_v14_all_signals_share_one_log_and_sub_1ms_benchmark(tmp_path):
    hub = SilentSignalHub(tmp_path)
    # Fire all 6 distinct signal kinds into the exact same shared file
    hub.on_head_pitch(0.0, 10.0)
    hub.on_head_pitch(-18.0, 50.0)
    hub.on_head_pitch(-1.0, 100.0)
    hub.on_stem_press(200.0)
    hub.on_watch_double_tap(300.0)
    hub.on_camera_hand_pose("fist", 0.95, 400.0)
    hub.on_camera_hand_pose("fist", 0.95, 650.0)
    hub.on_camera_hand_pose("palm", 0.95, 800.0)
    hub.on_camera_hand_pose("palm", 0.95, 1050.0)
    hub.on_mouthed_word("pause", 0.92, 1200.0)

    persisted = read_pause_resume_rows(tmp_path)
    assert len(persisted) == 6
    signal_kinds = [r["signal_kind"] for r in persisted]
    assert signal_kinds == [
        "head_nod",
        "stem_press",
        "watch_double_tap",
        "camera_fist",
        "camera_palm",
        "mouthed_word",
    ]
    # Every row has identical canonical schema keys
    for r in persisted:
        assert tuple(r.keys()) == CANONICAL_ROW_KEYS

    # 1,000-signal in-memory dispatch benchmark
    bench_hub = SilentSignalHub()
    samples_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        bench_hub.on_stem_press(float(i * 10))
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V14 BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
