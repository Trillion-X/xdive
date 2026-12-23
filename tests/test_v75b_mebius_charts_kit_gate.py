"""V75-B Mebius 10 MIT charts vs evilcharts: MixedKitSubsetGate regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "mixed_kit_subset_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75b_mixed_kit_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


mkg = _load_mod()


def test_v75b_mebius_charts_kit_isolation_and_comparison(tmp_path: Path) -> None:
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
        "mebius",
        "evilcharts",
        "shadcn",
        "figma",
    ):
        assert banned not in src

    store_file = tmp_path / "mixed-kits.json"
    gate = mkg.MixedKitSubsetGate(store_file)

    # All 10 MIT charts in mebius-charts are authorized for install
    cmp_res = gate.compare_kits("mebius-charts", "evilcharts")
    assert len(cmp_res["candidate_free_items"]) == 10
    assert cmp_res["winner"] == "evilcharts"
    assert cmp_res["baseline_score"] > cmp_res["candidate_score"]

    for free_item in cmp_res["candidate_free_items"]:
        res = gate.authorize_item_install("mebius-charts", free_item)
        assert res["allowed"] is True
        assert res["spdx"] == "MIT"

    # Paid items are strictly blocked fail-closed
    with pytest.raises(mkg.MixedKitError) as exc_paid:
        gate.authorize_item_install("mebius-charts", "pro-candlestick-stream")
    assert exc_paid.value.code == "paid_item_blocked"

    # CC BY 4.0 design asset cannot be installed as runtime code
    with pytest.raises(mkg.MixedKitError) as exc_design:
        gate.authorize_item_install("mebius-charts", "figma-kit-sample")
    assert exc_design.value.code == "design_asset_not_code"

    # Recording new measured metrics updates score and persists atomically
    new_score = gate.record_kit_measurement(
        kit_id="mebius-charts",
        metrics={
            "accessibility_score": 0.86,
            "interactivity_score": 0.85,
            "bundle_efficiency_score": 0.88,
            "licence_purity_score": 0.45,
        },
    )
    assert new_score > cmp_res["candidate_score"]

    reloaded = mkg.MixedKitSubsetGate(store_file)
    assert reloaded.digest == gate.digest
    assert reloaded.compare_kits("mebius-charts", "evilcharts")["candidate_score"] == new_score


def test_v75b_mixed_kit_subset_gate_sub_1ms_benchmark() -> None:
    gate = mkg.MixedKitSubsetGate()
    for _ in range(100):
        gate.authorize_item_install("mebius-charts", "line-chart-basic")
        gate.compare_kits("mebius-charts", "evilcharts")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        r1 = gate.authorize_item_install("mebius-charts", "line-chart-basic")
        r2 = gate.compare_kits("mebius-charts", "evilcharts")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert r1["allowed"] is True and r2["winner"] == "evilcharts"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-B mixed_kit_subset_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
