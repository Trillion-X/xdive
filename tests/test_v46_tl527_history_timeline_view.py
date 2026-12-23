"""V46-tl527: HistoryTimelineView regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "history_timeline_view.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_history_timeline", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


htv = _load_mod()


def test_v46_tl527_locate_index_and_widget_isolation(tmp_path: Path) -> None:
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
        "iphone",
        "macos",
    ):
        assert banned not in src

    store_file = tmp_path / "history.json"
    view = htv.HistoryTimelineView(store_file)

    # Locating built history timeline view succeeds when bound to history tab without forbidden widgets
    found = view.locate_view_binding(
        [
            {"view_id": "media_grid", "tab_id": "media", "widgets": ["thumb_grid"]},
            {
                "view_id": "history_timeline",
                "tab_id": "history",
                "entry_point": "timeline-view",
                "widgets": ["day_scrubber", "event_stream"],
            },
        ]
    )
    assert found["found"] is True
    assert found["tab_id"] == "history"

    # Missing binding fails closed
    with pytest.raises(htv.HistoryTimelineError) as exc_miss:
        view.locate_view_binding([{"view_id": "media_grid", "tab_id": "media", "widgets": []}])
    assert exc_miss.value.code == "view_binding_missing"

    # Embedding progress checklist inside History fails closed
    with pytest.raises(htv.HistoryTimelineError) as exc_widget:
        view.locate_view_binding(
            [
                {
                    "view_id": "history_timeline",
                    "tab_id": "history",
                    "widgets": ["event_stream", "progress_checklist_circle"],
                }
            ]
        )
    assert exc_widget.value.code == "widget_forbidden_in_history"

    # Record chronological entries across actors & days, verify newest-first + reload
    view.bulk_record(
        [
            {
                "entry_id": "e-001",
                "occurred_at": "2026-12-19T10:00:00Z",
                "actor_id": "actor-a",
                "actor_kind": "human",
                "kind": "edit",
                "summary": "Trimmed opener cut",
            },
            {
                "entry_id": "e-002",
                "occurred_at": "2026-12-20T09:15:00Z",
                "actor_id": "actor-b",
                "actor_kind": "agent",
                "kind": "voice_turn",
                "summary": "Answered route status query",
            },
            {
                "entry_id": "e-003",
                "occurred_at": "2026-12-20T09:20:00Z",
                "actor_id": "actor-a",
                "actor_kind": "human",
                "kind": "publish",
                "summary": "Accepted final timeline head",
            },
        ]
    )

    page = view.render_timeline(day="2026-12-20")
    assert page["total"] == 2
    assert [x["entry_id"] for x in page["items"]] == ["e-003", "e-002"]
    assert page["day_buckets"] == ("2026-12-20", "2026-12-19")

    # Reload from disk preserves index & digest
    reloaded = htv.HistoryTimelineView(store_file)
    assert reloaded.entry_count == 3
    assert reloaded.digest == view.digest
    filtered = reloaded.render_timeline(day="2026-12-20", actor_id="actor-a", kind="publish")
    assert filtered["total"] == 1
    assert filtered["items"][0]["entry_id"] == "e-003"


def test_v46_tl527_history_timeline_sub_1ms_benchmark() -> None:
    view = htv.HistoryTimelineView()
    batch = [
        {
            "entry_id": f"e-{i:04d}",
            "occurred_at": f"2026-12-{(i % 20) + 1:02d}T{(i % 24):02d}:{(i % 60):02d}:00Z",
            "actor_id": f"actor-{i % 5}",
            "actor_kind": "human" if i % 2 == 0 else "agent",
            "kind": "edit" if i % 3 == 0 else "voice_turn",
            "summary": f"Timeline step {i}",
        }
        for i in range(1000)
    ]
    view.bulk_record(batch, persist=False)

    for _ in range(100):
        view.render_timeline(day="2026-12-16", actor_id="actor-0", limit=25)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = view.render_timeline(day="2026-12-16", actor_id="actor-0", limit=25)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["view_id"] == "history_timeline"
        assert res["total"] > 0
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl527 history_timeline_view 1000-iter (1000 rows): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
