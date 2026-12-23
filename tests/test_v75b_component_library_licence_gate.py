"""V75-B Component Library Licences: pre-copy gate regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "component_library_licence_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75b_component_licence_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


clg = _load_mod()


def test_v75b_component_library_licence_gate_and_persistence(tmp_path: Path) -> None:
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
        "shadcn",
        "evilcharts",
        "figma",
    ):
        assert banned not in src

    store_file = tmp_path / "component-licences.json"
    gate = clg.ComponentLibraryLicenceGate(store_file)

    # Verified MIT library passes copy check
    ok = gate.check_copy_allowed("shadcn-ui")
    assert ok["allowed"] is True
    assert ok["spdx_expression"] == "MIT"

    # Mixed library allows listed MIT free item, blocks unlisted/paid item fail-closed
    mixed_ok = gate.check_copy_allowed("mebius-design", "area-chart-basic")
    assert mixed_ok["allowed"] is True
    with pytest.raises(clg.ComponentLicenceError) as exc_paid:
        gate.check_copy_allowed("mebius-design", "pro-candlestick-stream")
    assert exc_paid.value.code == "mixed_item_not_in_free_subset"

    # Unresolved library fails closed until primary LICENSE is read and recorded
    assert "new-catalog-entry-01" in gate.unresolved_ids(batch="added_2026_12_18")
    with pytest.raises(clg.ComponentLicenceError) as exc_unres:
        gate.check_copy_allowed("new-catalog-entry-01")
    assert exc_unres.value.code == "unresolved_licence_blocked"

    # Verification without primary proof URL fails closed
    with pytest.raises(clg.ComponentLicenceError) as exc_proof:
        gate.record_verified_licence(
            library_id="new-catalog-entry-01",
            host="example-components.invalid",
            license_status="permissive_verified",
            spdx_expression="MIT",
            licence_source_url="",
            verified_at="2026-12-20T16:45:00Z",
        )
    assert exc_proof.value.code == "missing_licence_proof"

    # Recording verified MIT proof unblocks copy and updates unresolved index + atomic disk state
    gate.record_verified_licence(
        library_id="new-catalog-entry-01",
        host="example-components.invalid",
        batch="added_2026_12_18",
        license_status="permissive_verified",
        spdx_expression="MIT",
        licence_source_url="https://example-components.invalid/LICENSE",
        verified_at="2026-12-20T16:45:00Z",
    )
    assert "new-catalog-entry-01" not in gate.unresolved_ids()
    assert gate.check_copy_allowed("new-catalog-entry-01")["allowed"] is True

    # Commercial paid library fails closed
    gate.record_verified_licence(
        library_id="paid-ui-pro",
        host="paid-ui.invalid",
        batch="added_2026_12_18",
        license_status="commercial_paid",
        spdx_expression="LicenseRef-Commercial",
        licence_source_url="https://paid-ui.invalid/terms",
        verified_at="2026-12-20T16:45:00Z",
    )
    with pytest.raises(clg.ComponentLicenceError) as exc_comm:
        gate.check_copy_allowed("paid-ui-pro")
    assert exc_comm.value.code == "commercial_paid_blocked"

    reloaded = clg.ComponentLibraryLicenceGate(store_file)
    assert reloaded.digest == gate.digest
    assert reloaded.status_summary()["permissive_verified"] == 3
    assert reloaded.status_summary()["commercial_paid"] == 1


def test_v75b_component_library_licence_gate_sub_1ms_benchmark() -> None:
    gate = clg.ComponentLibraryLicenceGate()
    for i in range(250):
        gate.register_unresolved(
            library_id=f"catalog-lib-{i:03d}",
            host=f"lib-{i:03d}.invalid",
            batch="added_2026_12_18",
            persist=False,
        )

    for _ in range(100):
        gate.check_copy_allowed("shadcn-ui")
        gate.check_copy_allowed("mebius-design", "radar-chart-basic")
        gate.unresolved_ids(batch="added_2026_12_18")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        r1 = gate.check_copy_allowed("shadcn-ui")
        r2 = gate.check_copy_allowed("mebius-design", "radar-chart-basic")
        unres = gate.unresolved_ids(batch="added_2026_12_18")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert r1["allowed"] is True and r2["allowed"] is True and len(unres) == 251
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-B component_library_licence_gate 1000-iter (254 libs): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
