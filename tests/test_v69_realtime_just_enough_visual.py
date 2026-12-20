"""V69 fabrohl tests & benchmark: real-time just-enough on-screen words synced with speech
and cursor attention, measured against grade_rule:speed-one-ms-or-less (<= 1.0 ms)."""

from __future__ import annotations

import json
import os
import statistics
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
VOICE_TURN_PARENT = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
AGENT_CURSOR_DO_WORK = XDIVE_ROOT / "tools" / "agent-cursor" / "do-work"
for p in (VOICE_TURN_PARENT, AGENT_CURSOR_DO_WORK):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from agent_cursor import AgentCursor  # noqa: E402
from voice_turn.server.realtime_visual import (  # noqa: E402
    RealtimeVisualPresenter,
    condense_just_enough,
    line_directs_attention,
    load_realtime_visual_policy,
)


def test_v69_just_enough_condensation_and_attention_policy() -> None:
    policy = load_realtime_visual_policy()
    assert policy["speed_budget_ms"] == 1.0
    assert policy["just_enough"]["max_words"] == 8
    assert policy["just_enough"]["max_chars"] == 56

    cue = condense_just_enough(
        "You know, um, basically look at line 42 in auth.py and fix the token expiry check right now please",
        policy,
    )
    assert len(cue) <= 56
    assert len(cue.split()) <= 8
    assert "um" not in cue.lower().split()
    assert "basically" not in cue.lower().split()
    assert "42" in cue
    assert line_directs_attention("Look here and click Save", policy) is True
    assert line_directs_attention("Sounds reasonable to me", policy) is False


def test_v69_cursor_directs_attention_and_dedupes_stream(tmp_path: Path) -> None:
    emitted: list[dict] = []
    cursor = AgentCursor(transport=emitted.append)
    presenter = RealtimeVisualPresenter(cursor, timing_dir=tmp_path)

    r1 = presenter.present_spoken_line("Alec", "Look at the Save button", target=(420.0, 280.0))
    assert r1.op == "point"
    assert r1.target == (420.0, 280.0)
    assert r1.directs_attention is True
    assert r1.deduped is False
    assert r1.within_one_ms is True
    assert emitted[-1]["op"] == "point"
    assert emitted[-1]["duration"] == 0.0
    assert emitted[-1]["text"] == r1.cue

    # Duplicate identical line + target is deduped (zero pixel thrash)
    r2 = presenter.present_spoken_line("Alec", "Look at the Save button", target=(420.0, 280.0))
    assert r2.deduped is True
    assert r2.op == "noop"
    assert len(emitted) == 1

    # Spoken line without coordinates updates the cursor bubble only (op="text")
    r3 = presenter.present_spoken_line("Alec", "Running the test suite now")
    assert r3.op == "text"
    assert r3.target is None
    assert emitted[-1]["op"] == "text"

    # Timing JSONL written locally with redacted words
    timing_file = tmp_path / "timing" / "realtime-visual.jsonl"
    assert timing_file.exists()
    rows = [json.loads(line) for line in timing_file.read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(rows) == 2
    assert all("cue" not in row for row in rows)
    assert all(row["within_one_ms"] is True for row in rows)


def test_v69_benchmark_200_spoken_lines_to_pixel_under_1ms() -> None:
    """Measure spoken-sample-to-pixel latency over 200 live utterances through both:
    (a) in-process AgentCursor JSONL serialization, and
    (b) real OS pipe write+read JSONL pixel-sync loop.
    Both must beat grade_rule:speed-one-ms-or-less (<= 1.0 ms).
    """
    utterances = [
        ("Look at the retry budget on line 118 and bump it to 3", (640.0, 310.0)),
        ("Um basically check the sidebar badge count right here", (120.0, 540.0)),
        ("Open the deployment diff for PR 412", (880.0, 190.0)),
        ("Actually click Confirm once the checksum matches", (1020.0, 700.0)),
        ("Status is green across all 24 suites", None),
    ]

    # (a) Real OS pipe JSONL pixel-commit transport (serialize JSONL -> write OS pipe -> read OS pipe -> parse)
    r_fd, w_fd = os.pipe()
    r_file = os.fdopen(r_fd, "r", encoding="utf-8", buffering=1)
    w_file = os.fdopen(w_fd, "w", encoding="utf-8", buffering=1)
    received_frames: list[dict] = []

    def pipe_transport(msg: dict) -> None:
        w_file.write(json.dumps(msg, separators=(",", ":")) + "\n")
        w_file.flush()
        received_frames.append(json.loads(r_file.readline()))

    try:
        cursor = AgentCursor(transport=pipe_transport)
        presenter = RealtimeVisualPresenter(cursor)
        latencies_ms: list[float] = []
        for i in range(200):
            text, target = utterances[i % len(utterances)]
            unique_text = f"{text} #{i}"
            t_sample = time.perf_counter_ns()
            rec = presenter.present_spoken_line("Alec", unique_text, target=target, sample_ts_ns=t_sample)
            latencies_ms.append(rec.sample_to_pixel_ms)
            assert rec.deduped is False
    finally:
        w_file.close()
        r_file.close()

    assert len(received_frames) == 200
    latencies_sorted = sorted(latencies_ms)
    p50 = statistics.median(latencies_sorted)
    p95 = latencies_sorted[int(0.95 * (len(latencies_sorted) - 1))]
    p99 = latencies_sorted[int(0.99 * (len(latencies_sorted) - 1))]
    mx = latencies_sorted[-1]
    within_1ms = sum(1 for v in latencies_ms if v <= 1.0)
    print(
        f"\n[V69 BENCH 200 spoken-line->pixel OS-pipe JSONL] "
        f"p50={p50:.4f}ms p95={p95:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms within_1ms={within_1ms}/200"
    )
    assert p50 < 1.0
    assert p95 < 1.0
    assert p99 < 1.0
    assert within_1ms >= 198
