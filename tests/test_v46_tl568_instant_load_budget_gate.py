"""V46-tl568: InstantLoadBudgetGate regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "instant_load_budget_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_instant_load", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ilg = _load_mod()


def test_v46_tl568_prebaked_snapshots_and_fail_closed_budget() -> None:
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

    gate = ilg.InstantLoadBudgetGate()

    # Unbaked surface fails closed
    with pytest.raises(ilg.InstantLoadError) as exc_cold:
        gate.open_surface("media")
    assert exc_cold.value.code == "snapshot_not_prebaked"

    # Pre-bake all workspace surfaces once on write
    surfaces = ["loading", "canvas", "media", "files", "history", "progress", "settings", "do_this_now"]
    for idx, surf in enumerate(surfaces, start=1):
        rec = gate.publish_snapshot(
            surface=surf,
            payload={"surface": surf, "items": [{"id": f"{surf}-1"}], "count": 1},
            revision=idx,
        )
        assert rec["byte_len"] > 0

    # Read-time recomputation fails closed
    with pytest.raises(ilg.InstantLoadError) as exc_recomp:
        gate.open_surface("canvas", recompute_on_read=True)
    assert exc_recomp.value.code == "read_time_recomputation_blocked"

    # Budget overrun (> 1.0 ms) fails closed
    with pytest.raises(ilg.InstantLoadError) as exc_slow:
        gate.open_surface("media", simulated_extra_ms=1.5)
    assert exc_slow.value.code == "load_budget_exceeded"

    # Oversized payload (> 256 KB) fails closed
    with pytest.raises(ilg.InstantLoadError) as exc_big:
        gate.publish_snapshot(surface="media", payload={"blob": "x" * 300_000}, revision=99)
    assert exc_big.value.code == "payload_too_large"

    # Opening every pre-baked surface passes sub-1 ms budget
    for surf in surfaces:
        opened = gate.open_surface(surf)
        assert opened["within_budget"] is True
        assert opened["measured_open_ms"] < 1.0

    audit = gate.audit_all_surfaces()
    assert audit["all_prebaked"] is True
    assert audit["missing_surfaces"] == []
    for surf in surfaces:
        assert audit["surfaces"][surf]["passing"] is True


def test_v46_tl568_instant_load_sub_1ms_benchmark() -> None:
    gate = ilg.InstantLoadBudgetGate()
    for surf in ("loading", "canvas", "media", "files", "history", "progress", "settings", "do_this_now"):
        gate.publish_snapshot(surface=surf, payload={"surface": surf, "rows": list(range(50))}, revision=1)

    for _ in range(100):
        gate.open_surface("media")

    samples_ms: list[float] = []
    targets = ("loading", "canvas", "media", "files")
    for i in range(1000):
        surf = targets[i % len(targets)]
        t0 = time.perf_counter()
        res = gate.open_surface(surf)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["within_budget"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl568 instant_load_budget_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
