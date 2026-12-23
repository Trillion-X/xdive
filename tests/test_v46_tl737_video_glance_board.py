"""V46-tl737: VideoGlanceBoard regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "video_glance_board.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_video_glance", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


vgb = _load_mod()


def test_v46_tl737_minimal_glance_board_and_no_extra_text(tmp_path: Path) -> None:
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

    store_file = tmp_path / "glance.json"
    board = vgb.VideoGlanceBoard(store_file)

    # Extra text / prose fields fail closed
    with pytest.raises(vgb.VideoGlanceBoardError) as exc_extra:
        board.upsert_video(
            {
                "video_id": "v-bad",
                "title": "Clip 1",
                "stage": "editing",
                "duration_sec": 35,
                "description": "Long paragraph of extra text that clutters the glance page",
            }
        )
    assert exc_extra.value.code == "extra_text_field_blocked"

    # Oversized title (> 72 chars) fails closed
    with pytest.raises(vgb.VideoGlanceBoardError) as exc_len:
        board.upsert_video(
            {
                "video_id": "v-long",
                "title": "A" * 80,
                "stage": "idea",
                "duration_sec": 20,
            }
        )
    assert exc_len.value.code == "title_too_long"

    # Valid videos grouped cleanly into in_progress and done
    board.bulk_upsert(
        [
            {
                "video_id": "v1",
                "title": "Forehand rhythm cut",
                "stage": "editing",
                "duration_sec": 42,
                "thumbnail_ref": "b3:111",
                "updated_at": "2026-12-20T09:00:00Z",
            },
            {
                "video_id": "v2",
                "title": "Serve toss breakdown",
                "stage": "review",
                "duration_sec": 55,
                "thumbnail_ref": "b3:222",
                "updated_at": "2026-12-20T08:00:00Z",
            },
            {
                "video_id": "v3",
                "title": "Footwork opener",
                "stage": "done",
                "duration_sec": 38,
                "thumbnail_ref": "b3:333",
                "updated_at": "2026-12-19T17:00:00Z",
            },
        ]
    )

    snap = board.get_board()
    assert snap["total_videos"] == 3
    assert snap["in_progress_count"] == 2
    assert snap["done_count"] == 1
    assert [c["video_id"] for c in snap["in_progress"]] == ["v1", "v2"]
    assert [c["video_id"] for c in snap["done"]] == ["v3"]

    # Reload preserves exact board & digest
    reloaded = vgb.VideoGlanceBoard(store_file)
    assert reloaded.get_board()["digest"] == snap["digest"]
    assert reloaded.get_board(group="done")["count"] == 1


def test_v46_tl737_video_glance_board_sub_1ms_benchmark() -> None:
    board = vgb.VideoGlanceBoard()
    stages = ("idea", "scripting", "filming", "editing", "review", "done")
    cards = [
        {
            "video_id": f"vid-{i:04d}",
            "title": f"Piece {i:04d}",
            "stage": stages[i % len(stages)],
            "duration_sec": 30 + (i % 60),
            "thumbnail_ref": f"b3:{i:08x}",
            "updated_at": f"2026-12-{(i % 20) + 1:02d}T12:00:00Z",
        }
        for i in range(600)
    ]
    board.bulk_upsert(cards, persist=False)

    for _ in range(100):
        board.get_board()

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        snap = board.get_board()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert snap["total_videos"] == 600
        assert snap["done_count"] == 100
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl737 video_glance_board 1000-iter (600 videos): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
