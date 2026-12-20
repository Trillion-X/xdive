"""V46-tl665: SpeechPreservationGuard regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "speech_preservation_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_speech_preservation_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


spg = _load_mod()


def _sample_timeline() -> list[spg.TimelineSegment]:
    return [
        spg.TimelineSegment("seg-1", "word", "So", 0.0, 220.0, tags=("filler",)),
        spg.TimelineSegment("seg-2", "pause", "", 220.0, 560.0, tags=("natural_pause",)),
        spg.TimelineSegment("seg-3", "word", "um", 560.0, 740.0, tags=("filler",)),
        spg.TimelineSegment("seg-4", "word", "watch", 740.0, 1080.0),
        spg.TimelineSegment("seg-5", "word", "haha", 1080.0, 1340.0, tags=("comedic_beat",)),
        spg.TimelineSegment("seg-6", "breath", "", 1340.0, 1590.0, tags=("breath",)),
        spg.TimelineSegment("seg-7", "word", "wait-let-me-redo", 1590.0, 2100.0, tags=("restart",)),
        spg.TimelineSegment("seg-8", "word", "this", 2100.0, 2400.0),
    ]


def test_v46_tl665_fillers_slips_and_pauses_preserved_unless_person_named() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    guard = spg.SpeechPreservationGuard()
    timeline = _sample_timeline()

    # 1. Zero cuts keeps every filler ("So", "um"), comedic beat ("haha"), breath, restart, and pause
    clean = guard.enforce_recipe(timeline=timeline, cuts=[])
    assert clean["passed"] is True
    assert len(clean["preserved_segment_ids"]) == 8

    # 2. Auto-cutting "So", "um", or a natural pause fails closed
    bad_filler_cut = spg.CutOperation(op_id="cut-1", start_ms=0.0, end_ms=750.0)
    with pytest.raises(spg.SpeechPreservationError) as exc1:
        guard.enforce_recipe(timeline=timeline, cuts=[bad_filler_cut])
    codes = {v["code"] for v in exc1.value.violations}
    assert {"unnamed_speech_cut", "unnamed_pause_trim"}.issubset(codes)

    # 3. Citation from builder_brief or auto_cleanup fails closed
    brief_cut = spg.CutOperation(
        op_id="cut-2",
        start_ms=560.0,
        end_ms=740.0,
        citation_row_id="brief:99",
        citation_source="builder_brief",
        named_segment_ids=("seg-3",),
    )
    with pytest.raises(spg.SpeechPreservationError) as exc2:
        guard.enforce_recipe(timeline=timeline, cuts=[brief_cut])
    assert exc2.value.violations[0]["code"] == "forbidden_citation_source"

    # 4. Explicitly person-named cut with valid person_prompt citation passes, keeping all other fillers/pauses
    named_cut = spg.CutOperation(
        op_id="cut-3",
        start_ms=1590.0,
        end_ms=2100.0,
        citation_row_id="record:seed:person-edit-44",
        citation_source="person_prompt",
        named_segment_ids=("seg-7",),
        person_words="cut that false start at 1.6s, keep my So and laugh",
    )
    verdict = guard.enforce_recipe(timeline=timeline, cuts=[named_cut])
    assert verdict["passed"] is True
    assert verdict["approved_cuts"] == 1
    assert "seg-1" in verdict["preserved_segment_ids"]
    assert "seg-2" in verdict["preserved_segment_ids"]
    assert "seg-3" in verdict["preserved_segment_ids"]
    assert "seg-5" in verdict["preserved_segment_ids"]
    assert "seg-6" in verdict["preserved_segment_ids"]
    assert "seg-7" not in verdict["preserved_segment_ids"]


def test_v46_tl665_sub_1ms_benchmark() -> None:
    guard = spg.SpeechPreservationGuard()
    timeline = _sample_timeline()
    cuts = [
        spg.CutOperation(
            op_id="cut-named",
            start_ms=1590.0,
            end_ms=2100.0,
            citation_row_id="record:seed:person-44",
            citation_source="person_prompt",
            named_segment_ids=("seg-7",),
        )
    ]
    for _ in range(20):
        guard.evaluate_recipe(timeline=timeline, cuts=cuts)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = guard.evaluate_recipe(timeline=timeline, cuts=cuts)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl665 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
