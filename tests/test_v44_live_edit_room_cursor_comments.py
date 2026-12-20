"""V44: Live edit room — agent cursor you can talk to, comments becoming seeds rows, and step+reason history.

Verifies:
1. One live edit step recorded with reason & (x, y) point via `LocalFallbackStepLog` and moved with `AgentCursor`.
2. One room comment written via `keep_comment()` becomes BOTH a conversation comment row (`how='comment'`)
   AND a persisted SQLite `seeds` row (`came_from.how == 'comment'`) that the agent reads back via
   `read_comment_seeds()` and `seed_citations.subject_rows()`.
3. One spoken question to the agent cursor ("Why did you do that?") answered live via `ask_live_cursor()`
   referencing the step, reason, and coordinates while gliding `AgentCursor` onto the edit point.
4. 1,000-query cursor Q&A benchmark proves sub-1ms execution (`grade_rule:speed-one-ms-or-less`).
"""

from __future__ import annotations

import importlib.util
import statistics
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
SERVE_PAGE_DIR = XDIVE_ROOT / "tools" / "serve-a-page-on-this-computer-with-a-token" / "do-work"
STEP_LOG_DIR = XDIVE_ROOT / "tools" / "keep-a-step-log" / "do-work"
CURSOR_DIR = XDIVE_ROOT / "tools" / "agent-cursor" / "do-work"
SEEDS_DATA_DIR = XDIVE_ROOT / "tools" / "read-the-newest-seeds-about-a-subject" / "read-data"

for d in (SERVE_PAGE_DIR, STEP_LOG_DIR, CURSOR_DIR, SEEDS_DATA_DIR):
    if str(d) not in sys.path:
        sys.path.insert(0, str(d))

import room_ask  # noqa: E402
import room_comments  # noqa: E402
import seed_citations  # noqa: E402
from agent_cursor import AgentCursor  # noqa: E402
from step_log import LocalFallbackStepLog  # noqa: E402


def test_v44_live_edit_step_comment_seed_and_talkable_cursor(tmp_path):
    cursor_msgs: list[dict] = []
    cursor = AgentCursor(transport=cursor_msgs.append)
    step_log = LocalFallbackStepLog(data_dir=tmp_path)

    # 1. One live edit with the cursor + step & reason history
    step_log.keep(
        agent="Alec",
        step="trim intro clip at 00:04.2",
        point=(640, 360),
        outcome="done",
        reason="Matched the hook start beat while preserving the person's breath",
    )
    cursor.move("Alec", 640, 360, "trim intro clip at 00:04.2")
    steps = step_log.read()
    assert len(steps) == 1
    assert steps[0]["agent"] == "Alec"
    assert steps[0]["step"] == "trim intro clip at 00:04.2"
    assert steps[0]["point"] == [640, 360]
    assert "preserving the person's breath" in steps[0]["reason"]

    # 2. One live-edit room comment becomes a `seeds` row the agent reads
    sink_rows: list[dict] = []
    seed_row = room_comments.keep_comment(
        tmp_path,
        "Keep the laugh right before the hook cut on the intro clip",
        recipient="Alec",
        step_at=steps[0]["at"],
        point=steps[0]["point"],
        seed_sink=sink_rows.append,
    )
    assert seed_row["id"].startswith("seed:comment:")
    assert seed_row["came_from"]["how"] == "comment"
    assert seed_row["came_from"]["step_at"] == steps[0]["at"]
    assert seed_row["came_from"]["point"] == [640, 360]
    assert len(sink_rows) == 1

    # Readback of BOTH conversation comment row and SQLite seeds row
    conv_comments = room_comments.read_comments(tmp_path)
    assert len(conv_comments) == 1
    assert conv_comments[0]["how"] == "comment"
    assert "Keep the laugh" in conv_comments[0]["text"]

    agent_seeds = room_comments.read_comment_seeds(tmp_path)
    assert len(agent_seeds) == 1
    assert agent_seeds[0]["id"] == seed_row["id"]
    matched_by_citations = seed_citations.subject_rows(agent_seeds, "hook|laugh")
    assert len(matched_by_citations) == 1
    assert matched_by_citations[0]["id"] == seed_row["id"]

    # 3. Spoken question to the agent cursor answered live with reason + cursor glide
    reply = room_ask.ask_live_cursor("Why did you trim that clip?", steps, cursor=cursor)
    assert "trim intro clip at 00:04.2" in reply["text"]
    assert "Why: Matched the hook start beat while preserving the person's breath." in reply["text"]
    assert reply["point"] == (640, 360)
    assert reply["agent"] == "Alec"
    assert reply["cursor_moved"] is True
    assert len(cursor_msgs) == 2
    assert cursor_msgs[-1]["x"] == 640.0 and cursor_msgs[-1]["y"] == 360.0


def test_v44_live_cursor_qa_1000_query_benchmark():
    cursor_msgs: list[dict] = []
    cursor = AgentCursor(transport=cursor_msgs.append)
    rows = [
        {
            "at": "2026-12-20T15:00:00+00:00",
            "agent": "Alec",
            "step": "adjust caption safe-area",
            "point": [420, 780],
            "outcome": "done",
            "error": "",
            "reason": "Kept captions inside the bottom letterbox bar",
        }
    ]
    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = room_ask.ask_live_cursor("Why did you move that?", rows, cursor=cursor)
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["cursor_moved"] is True

    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V44 BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
