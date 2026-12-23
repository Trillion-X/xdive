"""V46-tl688: BrollVisualSearchPlanner regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import hashlib
import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "broll_visual_search_planner.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_broll_visual_search", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


bvs = _load_mod()


def _build_indexed_moments(count: int = 1200) -> list[dict]:
    tag_groups = [
        ("court", "serve", "outdoor", "daylight"),
        ("studio", "desk", "closeup", "hands"),
        ("whiteboard", "diagram", "marker", "indoor"),
        ("crowd", "stadium", "wide", "evening"),
        ("racket", "swing", "slowmo", "baseline"),
    ]
    out: list[dict] = []
    for i in range(count):
        tg = tag_groups[i % len(tag_groups)]
        out.append(
            {
                "moment_id": f"mom-{i:04d}",
                "file_id": f"file:vid-{i % 90:03d}",
                "content_hash": hashlib.sha256(f"mom-bytes-{i}".encode()).hexdigest(),
                "start_ms": (i % 10) * 1000,
                "end_ms": (i % 10) * 1000 + 2500 + (i % 4) * 500,
                "byte_range": {"start_byte": i * 4096, "end_byte": i * 4096 + 524288},
                "visual_tags": [tg[0], tg[1], tg[2], f"scene-{i % 30}"],
                "visual_confidence": 0.72 + (i % 25) * 0.01,
            }
        )
    return out


def test_v46_tl688_broll_comes_from_files_visual_index_with_byte_ranges() -> None:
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
        "backblaze",
        "youtube",
        "ethos",
    ):
        assert banned not in src

    planner = bvs.BrollVisualSearchPlanner(_build_indexed_moments(300))
    assert planner.indexed_count == 300

    # Multi-beat sequence picks distinct byte-range moments from Files visual index
    plan = planner.plan_broll_sequence(
        [
            {"beat_id": "b1", "query_tags": ["court", "serve", "scene-0"], "target_duration_ms": 3000},
            {"beat_id": "b2", "query_tags": ["court", "serve", "scene-0"], "target_duration_ms": 3000},
            {"beat_id": "b3", "query_tags": ["studio", "desk", "scene-1"], "target_duration_ms": 2500},
        ]
    )
    assert plan["beat_count"] == 3
    assert plan["unique_moment_count"] == 3
    assert plan["local_copy_made"] is False
    assert plan["placements"][0]["moment_id"] != plan["placements"][1]["moment_id"]

    # Unindexed local path fails closed
    with pytest.raises(bvs.BrollVisualSearchError) as exc_local:
        planner.index_moment(
            {
                "moment_id": "bad-local",
                "file_id": "local",
                "local_file_path": "/tmp/raw.mov",
                "content_hash": "abc",
                "start_ms": 0,
                "end_ms": 2000,
                "byte_range": {"start_byte": 0, "end_byte": 100},
                "visual_tags": ["court"],
            }
        )
    assert exc_local.value.code == "unindexed_local_path_blocked"

    # Missing byte range fails closed
    with pytest.raises(bvs.BrollVisualSearchError) as exc_br:
        planner.index_moment(
            {
                "moment_id": "bad-range",
                "file_id": "file:x",
                "content_hash": "abc",
                "start_ms": 0,
                "end_ms": 2000,
                "visual_tags": ["court"],
            }
        )
    assert exc_br.value.code == "missing_byte_range"


def test_v46_tl688_broll_visual_search_sub_1ms_benchmark() -> None:
    planner = bvs.BrollVisualSearchPlanner(_build_indexed_moments(1200))
    queries = [
        ["court", "serve", "scene-0"],
        ["studio", "desk", "scene-1"],
        ["whiteboard", "diagram", "scene-2"],
        ["crowd", "stadium", "scene-3"],
        ["racket", "swing", "scene-4"],
    ]
    for j in range(100):
        planner.match_beat(query_tags=queries[j % len(queries)], target_duration_ms=3000)

    samples_ms: list[float] = []
    for j in range(1000):
        q = queries[j % len(queries)]
        t0 = time.perf_counter()
        hit = planner.match_beat(query_tags=q, target_duration_ms=3000)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert hit["local_copy_made"] is False
        assert hit["stream_mode"] == "byte_range_only"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl688 broll_visual_search (1200 moments) 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
