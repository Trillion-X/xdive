"""V61->V53 one-pass act benchmark registry: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "route-model-calls" / "do-work" / "one_pass_act_benchmark_registry.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v61_one_pass_act_registry", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


reg_mod = _load_mod()


def test_v61_one_pass_act_registry_appended_numbers_and_gates(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "skysurf",
        "astra",
        "nvidia",
        "a100",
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

    store_file = tmp_path / "one-pass-act-registry.json"
    registry = reg_mod.OnePassActBenchmarkRegistry(store_file)

    # V61 numbers (136 ms, 10 Hz, weights unreleased) are recorded in the V53 registry
    v61 = registry.get_candidate("v61-skysurf-astra-ref")
    assert v61["latency_ms"] == 136.0
    assert v61["action_hz"] == 10.0
    assert v61["weights_public"] is False
    assert v61["status"] == "reference_only_no_public_weights"

    # Promoting a candidate without public weights fails closed
    with pytest.raises(reg_mod.ActBenchmarkError) as exc_weights:
        registry.check_route_promotion("v61-skysurf-astra-ref")
    assert exc_weights.value.code == "missing_public_weights"

    # Active local winner skips reference-only candidates and selects executable local route
    active = registry.select_active_local_route()
    assert active["selected"] == "v53-local-baseline-act"
    assert active["reference_only_count"] == 1

    # Appending an over-budget local candidate fails closed
    with pytest.raises(reg_mod.ActBenchmarkError) as exc_budget:
        registry.append_candidate(
            {
                "candidate_id": "slow-local-cand",
                "latency_ms": 420.0,
                "action_hz": 6.0,
                "weights_public": True,
                "measured_locally": True,
                "status": "eligible_local",
            }
        )
    assert exc_budget.value.code == "over_latency_budget"

    # Appending a faster verified local candidate updates O(1) winner and persists atomically
    registry.append_candidate(
        {
            "candidate_id": "v53-fast-local-cand",
            "display_name": "Fast local quantized act model",
            "source_step": "V53",
            "source_reference": "local measurement",
            "latency_ms": 92.0,
            "action_hz": 10.8,
            "hardware_class": "unified_memory_workstation",
            "weights_public": True,
            "measured_locally": True,
            "status": "eligible_local",
        }
    )
    promoted = registry.check_route_promotion("v53-fast-local-cand")
    assert promoted["admitted"] is True
    assert promoted["is_best_local"] is True
    assert registry.select_active_local_route()["selected"] == "v53-fast-local-cand"

    reloaded = reg_mod.OnePassActBenchmarkRegistry(store_file)
    assert reloaded.digest == registry.digest
    assert reloaded.select_active_local_route()["selected"] == "v53-fast-local-cand"


def test_v61_one_pass_act_registry_sub_1ms_benchmark() -> None:
    registry = reg_mod.OnePassActBenchmarkRegistry()
    for _ in range(100):
        registry.select_active_local_route()
        registry.check_route_promotion("v53-local-baseline-act")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        active = registry.select_active_local_route()
        admit = registry.check_route_promotion("v53-local-baseline-act")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert active["selected"] == "v53-local-baseline-act"
        assert admit["admitted"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V61 one_pass_act_benchmark_registry 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
