"""V46-tl638: ContentWorkflowStageGate regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "content_stage_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_content_stage_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


csg = _load_mod()


def _valid_stages() -> dict[str, dict[str, object]]:
    return {
        "audience": {"audience_segment_id": "seg:competitive-players", "pain_or_desire": "consistent serve"},
        "idea": {"idea_id": "idea:101", "angle": "single cue rhythm fix"},
        "hook": {
            "hook_id": "hook:22",
            "hook_library_candidate_ids": ["lib:014", "lib:089", "lib:142"],
            "chosen_hook_text": "Most players rush this half-second before contact.",
            "score": 0.88,
        },
        "script": {"script_id": "scr:101", "beats": ["hook", "demo", "drill", "payoff"]},
        "packaging": {"title": "Stop rushing contact", "thumbnail_concept": "split frame racket angle"},
        "edit": {
            "edit_run_id": "run:edit-9001",
            "recipe_head_id": "ver:head-03",
            "source_media_ids": ["file:blake3-abc123"],
        },
    }


def test_v46_tl638_full_pipeline_ordering_and_no_raw_aroll() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    gate = csg.ContentWorkflowStageGate()
    full = _valid_stages()

    # 1. Full pipeline passes both edit entry and finished deliverable checks
    entry_ok = gate.enforce_stage_entry(target_stage="edit", completed_stages=full)
    assert entry_ok["passed"] is True
    fin_ok = gate.enforce_finished_deliverable(completed_stages=full, deliverable_kind="edited_render")
    assert fin_ok["passed"] is True

    # 2. Starting 'edit' standalone without predecessor stages fails closed
    with pytest.raises(csg.StageGateViolationError) as exc1:
        gate.enforce_stage_entry(target_stage="edit", completed_stages={"audience": full["audience"]})
    assert exc1.value.code == "missing_predecessor_stage"

    # 3. Defaulting hook to raw A-roll opening fails closed
    bad_hook = dict(full)
    bad_hook["hook"] = {
        "hook_id": "hook:aroll",
        "hook_library_candidate_ids": ["aroll:0"],
        "chosen_hook_text": "Hey guys so today...",
        "score": 0.40,
        "defaulted_to_aroll_opening": True,
    }
    with pytest.raises(csg.StageGateViolationError) as exc2:
        gate.enforce_stage_entry(target_stage="edit", completed_stages=bad_hook)
    assert exc2.value.code == "hook_not_scored_against_library"

    # 4. Promoting raw A-roll as a finished video fails closed even if stages were filled
    with pytest.raises(csg.StageGateViolationError) as exc3:
        gate.enforce_finished_deliverable(
            completed_stages=full,
            deliverable_kind="raw_aroll",
            is_raw_aroll=True,
        )
    assert exc3.value.code == "raw_aroll_finished_forbidden"


def test_v46_tl638_sub_1ms_benchmark() -> None:
    gate = csg.ContentWorkflowStageGate()
    full = _valid_stages()
    for _ in range(20):
        gate.evaluate_finished_deliverable(completed_stages=full)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = gate.evaluate_finished_deliverable(completed_stages=full)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl638 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
