"""V46-tl646: HookLibraryScorer regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "hook_library_scorer.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_hook_library_scorer", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


hls = _load_mod()


def _build_190_hooks() -> list[dict]:
    archetypes = [
        ("contrarian_claim", "Stop doing {topic} wrong — 90% of players miss this exact adjustment."),
        ("specific_result_proof", "I measured {topic} across 40 sessions and cut latency by 50 percent."),
        ("curiosity_loop", "Why does nobody notice what happens to {topic} in the final 2 seconds?"),
        ("stakes_warning", "This single {topic} mistake is quietly ruining your consistency before point 3."),
        ("pattern_interrupt", "Freeze right here — watch what happens to {topic} on frame 4."),
        ("story_in_media_res", "The moment I changed this {topic} angle, everything clicked in 3 tries."),
    ]
    rows: list[dict] = []
    for i in range(190):
        arch, tpl = archetypes[i % len(archetypes)]
        topic = "forehand spin" if i % 3 == 0 else ("editing pace" if i % 3 == 1 else "audio mix")
        rows.append(
            {
                "hook_id": f"hook-{i:03d}",
                "archetype": arch,
                "template": tpl.format(topic=topic),
                "tags": [topic.split()[0], arch],
                "teaching_source": f"library-batch-{i // 30}",
            }
        )
    return rows


def test_v46_tl646_hook_library_enforces_180_plus_and_scores_recorded_opening() -> None:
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
        "kallaway",
        "youtube",
        "iphone",
    ):
        assert banned not in src

    # 1. Library smaller than 180 fails closed
    with pytest.raises(hls.HookLibraryError) as exc_small:
        hls.HookLibraryScorer(_build_190_hooks()[:50])
    assert exc_small.value.code == "library_too_small"

    scorer = hls.HookLibraryScorer(_build_190_hooks())
    assert scorer.library_size == 190
    assert len(scorer.library_digest) == 64

    # 2. Auto-accepting raw recorded opening without scoring fails closed
    with pytest.raises(hls.HookLibraryError) as exc_auto:
        scorer.score_opening_against_library(
            piece_id="piece-001",
            recorded_opening="Hey guys welcome back, so today we are going to talk about forehand spin.",
            auto_accept_opening=True,
        )
    assert exc_auto.value.code == "opening_not_scored"

    # 3. Weak filler recorded opening loses to strong library candidates; receipt proves 190 hooks read
    weak_res = scorer.score_opening_against_library(
        piece_id="piece-001",
        recorded_opening="Hey guys welcome back, in this video today we look at forehand spin.",
        topic_terms=("forehand", "spin"),
        topic_tags=("forehand",),
        visual_cue="frame 4 forehand contact slow motion",
        opening_duration_sec=7.5,
        made_by={"actor_id": "actor:editor-1", "actor_kind": "agent"},
    )
    assert weak_res["passed"] is True
    assert weak_res["library_size_read"] == 190
    assert weak_res["chosen_hook"]["source_kind"] == "library"
    assert weak_res["recorded_opening_rank"] > 1
    assert len(weak_res["receipt_sha256"]) == 64

    # 4. Crisp, high-stakes recorded opening with tight visual-verbal match beats library picks
    strong_res = scorer.score_opening_against_library(
        piece_id="piece-002",
        recorded_opening="Stop! Why does this 2-second grip angle change stop players from losing?",
        topic_terms=("grip", "angle", "change"),
        topic_tags=("forehand",),
        visual_cue="close-up grip angle change 2-second",
        opening_duration_sec=2.4,
        made_by={"actor_id": "actor:creator-1", "actor_kind": "person"},
    )
    assert strong_res["passed"] is True
    assert strong_res["chosen_hook"]["candidate_id"] == "recorded-opening"
    assert strong_res["recorded_opening_rank"] == 1


def test_v46_tl646_sub_1ms_benchmark() -> None:
    scorer = hls.HookLibraryScorer(_build_190_hooks())
    for _ in range(20):
        scorer.score_opening_against_library(
            piece_id="bench-piece",
            recorded_opening="Watch why this 3-second forehand spin fix stops players from missing.",
            topic_terms=("forehand", "spin"),
            topic_tags=("forehand",),
            visual_cue="forehand spin contact",
        )

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = scorer.score_opening_against_library(
            piece_id="bench-piece",
            recorded_opening="Watch why this 3-second forehand spin fix stops players from missing.",
            topic_terms=("forehand", "spin"),
            topic_tags=("forehand",),
            visual_cue="forehand spin contact",
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V46-tl646 benchmark] 1000 iters (190-hook lib): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
