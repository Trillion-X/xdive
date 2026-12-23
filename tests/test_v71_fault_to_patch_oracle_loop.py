"""V71->V53 fault-to-patch & live-oracle RL loop: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "operate-a-computer-screen" / "do-work" / "fault_to_patch_oracle_loop.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v71_fault_to_patch_oracle", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


fpl = _load_mod()


def test_v71_fault_to_patch_loop_gates_and_oracle_rewards(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "llm.asm",
        "alesha",
        "minicpm",
        "grpo",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "fault-patch-loop.json"
    loop = fpl.FaultToPatchOracleLoop(store_file)

    # Ideas-only provenance allows carrying ideas, blocks direct code copy fail-closed
    ok_idea = loop.verify_adoption_boundary(action="carry_idea")
    assert ok_idea["allowed"] is True
    assert "bounded_fault_to_patch_loop" in ok_idea["carried_ideas"]
    assert "live_oracle_deterministic_reward_scoring" in ok_idea["carried_ideas"]

    with pytest.raises(fpl.FaultPatchLoopError) as exc_copy:
        loop.verify_adoption_boundary(action="copy_code")
    assert exc_copy.value.code == "code_adoption_forbidden"

    # Unconfirmed footprint claim (113 KB claimed vs 1638 KB measured) fails closed
    with pytest.raises(fpl.FaultPatchLoopError) as exc_size:
        loop.verify_footprint_claim(claimed_kb=113, measured_kb=1638)
    assert exc_size.value.code == "unconfirmed_footprint_claim"

    # Accurate footprint passes
    assert loop.verify_footprint_claim(claimed_kb=1500, measured_kb=1638)["confirmed"] is True

    # Unknown fault class fails closed
    with pytest.raises(fpl.FaultPatchLoopError) as exc_fault:
        loop.record_patch_attempt(
            episode_id="ep-bad",
            fault_class="unlisted_fault",
            patch_id="p0",
            oracle_passed=False,
        )
    assert exc_fault.value.code == "unknown_fault_class"

    # Bounded 3-attempt fault->patch->oracle episode
    s1 = loop.record_patch_attempt(
        episode_id="ep-01",
        fault_class="selector_miss",
        patch_id="patch-a",
        oracle_passed=False,
        introduced_regression=False,
    )
    assert s1["reward"] == 0.0
    s2 = loop.record_patch_attempt(
        episode_id="ep-01",
        fault_class="timing_race",
        patch_id="patch-b",
        oracle_passed=True,
        introduced_regression=False,
    )
    assert s2["status"] == "resolved"
    assert s2["reward"] == 0.9

    # Regression penalty works
    s3 = loop.record_patch_attempt(
        episode_id="ep-01",
        fault_class="focus_drift",
        patch_id="patch-c",
        oracle_passed=False,
        introduced_regression=True,
    )
    assert s3["reward"] == -2.2

    # 4th attempt exceeds max_patch_attempts=3 and fails closed
    with pytest.raises(fpl.FaultPatchLoopError) as exc_budget:
        loop.record_patch_attempt(
            episode_id="ep-01",
            fault_class="focus_drift",
            patch_id="patch-d",
            oracle_passed=True,
        )
    assert exc_budget.value.code == "patch_attempt_budget_exhausted"

    summary = loop.episode_summary("ep-01")
    assert summary["attempts"] == 3
    assert summary["resolved"] is True
    assert summary["remaining_budget"] == 0

    reloaded = fpl.FaultToPatchOracleLoop(store_file)
    assert reloaded.digest == loop.digest
    assert reloaded.episode_summary("ep-01") == summary


def test_v71_fault_to_patch_loop_sub_1ms_benchmark() -> None:
    loop = fpl.FaultToPatchOracleLoop()
    for i in range(50):
        loop.record_patch_attempt(
            episode_id=f"warm-{i}",
            fault_class="selector_miss",
            patch_id="p1",
            oracle_passed=True,
            persist=False,
        )

    samples_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        boundary = loop.verify_adoption_boundary(action="carry_idea")
        step = loop.record_patch_attempt(
            episode_id=f"bench-{i}",
            fault_class="timing_race",
            patch_id="p-fast",
            oracle_passed=True,
            persist=False,
        )
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert boundary["allowed"] is True and step["status"] == "resolved"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V71 fault_to_patch_oracle_loop 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
