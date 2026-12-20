"""V37: Per-path time bounds, `first_sound_ms`, missed-stage attribution, and `bench_hot_path()`.

Verifies:
1. `first_response.write_row()` computes `first_sound_ms` from headers + CoreAudio route latency
   and attaches a `bounds` verdict evaluated against open DATA in `read-data/path-time-bounds.json`.
2. Every budget miss explicitly names the exact offending stage (`missed_stages`).
3. `bench_hot_path()` measures a direct fixed-command row (<= 1.0 ms per `grade_rule:speed-one-ms-or-less`)
   alongside live macOS CoreAudio output route latency.
"""

from __future__ import annotations

import sys
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
VOICE_PY = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
AUDIO_DO_WORK = XDIVE_ROOT / "tools" / "capture-and-play-live-audio" / "do-work"
for p in (VOICE_PY, AUDIO_DO_WORK):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from capture_and_play_live_audio.output_device import output_route_info  # noqa: E402
from voice_turn.server import first_response  # noqa: E402


def test_v37_first_sound_ms_and_missed_stage_attribution(tmp_path):
    # Passing answer path row
    ok_row = first_response.write_row(
        tmp_path,
        first_response.PATH_ANSWER,
        turn_ms=110.0,
        words_ms=85.0,
        routed_ms=42.0,
        first_sentence_ready_ms=210.0,
        say_request_ms=65.0,
        last_voiced_to_say_headers_ms=480.0,
        route_latency_ms=27.29,
    )
    assert ok_row["first_sound_ms"] == 507.29
    assert ok_row["bounds"]["within_budget"] is True
    assert ok_row["bounds"]["missed_stages"] == []

    # Slow row -> every missed stage is explicitly named!
    slow_row = first_response.write_row(
        tmp_path,
        first_response.PATH_ANSWER,
        turn_ms=340.0,  # > 250ms budget
        words_ms=90.0,
        routed_ms=190.0,  # > 120ms budget
        first_sentence_ready_ms=300.0,
        say_request_ms=80.0,
        last_voiced_to_say_headers_ms=860.0,
        route_latency_ms=27.29,
    )
    assert slow_row["first_sound_ms"] == 887.29
    assert slow_row["bounds"]["within_budget"] is False
    missed_names = {m["stage"] for m in slow_row["bounds"]["missed_stages"]}
    assert "turn_ms" in missed_names
    assert "routed_ms" in missed_names
    assert "first_sound_ms" in missed_names


def test_v37_bench_hot_path_direct_command_under_1ms_with_live_coreaudio_route(tmp_path):
    report = first_response.bench_hot_path(
        tmp_path,
        route_info_fn=output_route_info,
        iterations=200,
    )
    direct = report["direct_fixed_command"]
    print(
        f"\n[V37 BENCH] direct_fixed_command n={direct['iterations']} "
        f"p50={direct['p50_ms']:.4f}ms p99={direct['p99_ms']:.4f}ms "
        f"within_1ms={direct['within_1ms_count']}/{direct['iterations']} "
        f"route={report['route_info']}"
    )
    assert direct["p50_ms"] <= 1.0
    assert direct["p99_ms"] <= 1.0
    assert direct["bounds"]["within_budget"] is True

    rows = first_response.read_rows(tmp_path)
    assert len(rows) == 1
    assert rows[0]["path"] == first_response.PATH_DIRECT_COMMAND
    assert rows[0]["first_sound_ms"] <= 1.0
    if report["route_info"] is not None:
        assert rows[0]["route_name"] == report["route_info"]["device_name"]
        assert rows[0]["route_latency_ms"] == report["route_info"]["output_latency_ms"]
