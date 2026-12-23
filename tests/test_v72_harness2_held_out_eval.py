"""V72-6a Held-Out Eval Harness (Harness2 Pathfinder adapter): regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "held_out_eval_harness.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_held_out_eval_harness", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


heh = _load_mod()


def test_v72_held_out_eval_harness_leakage_guard_and_scoring(tmp_path: Path) -> None:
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
        "harness2",
        "pathfinder",
        "gemini",
    ):
        assert banned not in src

    store_file = tmp_path / "held-out-harness.json"
    harness = heh.HeldOutEvalHarness(store_file)

    # Tuning loop allowed on tune cases
    tune_ok = harness.authorize_tuning_access(["pf-tune-01", "pf-tune-02"])
    assert tune_ok["allowed"] is True

    # Tuning loop attempting to read a held_out case fails closed
    with pytest.raises(heh.EvalLeakageError) as exc_leak:
        harness.authorize_tuning_access(["pf-tune-01", "pf-held-01"])
    assert exc_leak.value.code == "held_out_leakage_blocked"

    # Registering a held_out case whose content duplicates a tune case fails closed
    with pytest.raises(heh.EvalLeakageError) as exc_dup:
        harness.register_case(
            case_id="pf-held-dup",
            split="held_out",
            prompt_summary="Route local dictation turn under 1 ms decision budget",
            expected_label="local_route",
        )
    assert exc_dup.value.code == "content_hash_overlap"

    # Final evaluation fails closed if a tune case is mixed in
    with pytest.raises(heh.EvalLeakageError) as exc_mix:
        harness.evaluate_held_out(
            loadout_id="loadout-v1",
            predictor=lambda c: c["expected_label"],
            case_ids=["pf-held-01", "pf-held-02", "pf-tune-01"],
        )
    assert exc_mix.value.code == "non_held_out_in_final_eval"

    # Clean held-out evaluation runs exclusively on untouched held_out fixtures and persists atomically
    expected_map = {
        "pf-held-01": "block_copy",
        "pf-held-02": "preserve_pauses",
        "pf-held-03": "active_device",
        "pf-held-04": "block_egress",
    }
    receipt = harness.evaluate_held_out(
        loadout_id="loadout-v2",
        predictor=lambda c: expected_map[c["case_id"]],
    )
    assert receipt["split"] == "held_out"
    assert receipt["total_cases"] == 4
    assert receipt["passed_cases"] == 4
    assert receipt["pass_rate"] == 1.0

    reloaded = heh.HeldOutEvalHarness(store_file)
    assert reloaded.digest == harness.digest


def test_v72_held_out_eval_harness_sub_1ms_benchmark() -> None:
    harness = heh.HeldOutEvalHarness()
    expected_map = {
        "pf-held-01": "block_copy",
        "pf-held-02": "preserve_pauses",
        "pf-held-03": "active_device",
        "pf-held-04": "block_egress",
    }

    for _ in range(100):
        harness.authorize_tuning_access(["pf-tune-01", "pf-tune-02"])

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        ok = harness.authorize_tuning_access(["pf-tune-01", "pf-tune-02"])
        rec = harness.evaluate_held_out(
            loadout_id="bench-loadout",
            predictor=lambda c: expected_map[c["case_id"]],
            persist=False,
        )
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert ok["allowed"] is True and rec["pass_rate"] == 1.0
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V72-6a held_out_eval_harness 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
