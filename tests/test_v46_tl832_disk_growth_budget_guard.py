"""V46-tl832 Disk Growth Budget Guard: regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "disk_growth_budget_guard.py"
GIB = 1024**3


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_tl832_disk_growth_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


dgb = _load_mod()


def test_v46_tl832_disk_growth_budget_guard_and_remediation(tmp_path: Path) -> None:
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
        "elestio",
    ):
        assert banned not in src

    store_file = tmp_path / "disk-budgets.json"
    guard = dgb.DiskGrowthBudgetGuard(store_file)

    # Retired legacy home always fails closed on write admission
    with pytest.raises(dgb.DiskBudgetError) as exc_ret:
        guard.check_write_allowed("legacy-dot-trillion", 1024)
    assert exc_ret.value.code == "retired_legacy_home_blocked"

    # Healthy write within scratch-renders budget succeeds
    ok = guard.check_write_allowed("scratch-renders", 2 * GIB)
    assert ok["allowed"] is True

    # Recording a 171 GiB legacy directory and a 100 GiB/day runaway scratch growth flags both offenders
    obs_legacy = guard.record_observation(
        scope_id="legacy-dot-trillion",
        current_bytes=171 * GIB,
        previous_bytes=171 * GIB,
        elapsed_hours=24.0,
        volume_free_bytes=250 * GIB,
    )
    assert obs_legacy["is_offender"] is True

    obs_runaway = guard.record_observation(
        scope_id="scratch-renders",
        current_bytes=25 * GIB,
        previous_bytes=0,
        elapsed_hours=6.0,  # 100 GiB/day growth rate > 25 GiB/day threshold
        volume_free_bytes=250 * GIB,
    )
    assert obs_runaway["is_offender"] is True
    assert obs_runaway["daily_growth_gib"] == 100.0
    assert guard.active_offenders() == frozenset({"legacy-dot-trillion", "scratch-renders"})

    # Runaway growth blocks further writes into scratch-renders fail-closed
    with pytest.raises(dgb.DiskBudgetError) as exc_run:
        guard.check_write_allowed("scratch-renders", 1 * GIB)
    assert exc_run.value.code == "runaway_growth_blocked"

    # Exceeding scope cap blocks writes fail-closed even when growth rate is slow
    guard.record_observation(
        scope_id="build-artifacts",
        current_bytes=29 * GIB,
        previous_bytes=28 * GIB,
        elapsed_hours=24.0,
        volume_free_bytes=250 * GIB,
    )
    with pytest.raises(dgb.DiskBudgetError) as exc_cap:
        guard.check_write_allowed("build-artifacts", 2 * GIB)
    assert exc_cap.value.code == "disk_budget_exceeded"

    # Low volume free space (< 100 GiB) blocks writes fail-closed across healthy scopes
    guard.record_observation(
        scope_id="step-logs-and-telemetry",
        current_bytes=1 * GIB,
        previous_bytes=1 * GIB,
        elapsed_hours=24.0,
        volume_free_bytes=40 * GIB,
    )
    with pytest.raises(dgb.DiskBudgetError) as exc_vol:
        guard.check_write_allowed("step-logs-and-telemetry", 1 * GIB)
    assert exc_vol.value.code == "volume_free_space_critical"

    plan = guard.remediation_plan()
    assert len(plan) == 2
    assert {p["scope_id"] for p in plan} == {"legacy-dot-trillion", "scratch-renders"}

    reloaded = dgb.DiskGrowthBudgetGuard(store_file)
    assert reloaded.digest == guard.digest
    assert reloaded.active_offenders() == guard.active_offenders()


def test_v46_tl832_disk_growth_budget_guard_sub_1ms_benchmark() -> None:
    guard = dgb.DiskGrowthBudgetGuard()
    guard.record_observation(
        scope_id="scratch-renders",
        current_bytes=5 * GIB,
        previous_bytes=4 * GIB,
        elapsed_hours=24.0,
        volume_free_bytes=500 * GIB,
        persist=False,
    )

    for _ in range(100):
        guard.check_write_allowed("scratch-renders", 10 * 1024 * 1024)
        guard.active_offenders()

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = guard.check_write_allowed("scratch-renders", 10 * 1024 * 1024)
        offenders = guard.active_offenders()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["allowed"] is True and len(offenders) == 0
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl832 disk_growth_budget_guard 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
