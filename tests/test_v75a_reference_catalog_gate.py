"""V75-A Reference Catalog Rows: ReferenceCatalogGate regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "reference_catalog_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75a_ref_catalog", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


rcg = _load_mod()


def test_v75a_reference_catalog_rows_and_inspiration_only_gate() -> None:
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
        "motionsites",
        "pdoom",
        "astra",
        "bakery",
    ):
        assert banned not in src

    gate = rcg.ReferenceCatalogGate()
    audit = gate.audit_catalog()

    # All 7 reference rows including the 3 newly added targets are present and inspiration-only
    assert audit["total_entries"] == 7
    assert audit["inspiration_only_count"] == 7
    assert audit["code_reusable_count"] == 0
    for expected_id in (
        "awesome-gpt-6.3-astra",
        "pdoom-video",
        "motionsites-bakery-tour",
        "motion-atlas",
        "profiles-gallery",
        "recent-design",
        "motionsites-directory",
    ):
        assert expected_id in audit["entry_ids"]
        viewed = gate.evaluate_usage(entry_id=expected_id, action="view_reference")
        assert viewed["allowed"] is True
        assert viewed["usage_mode"] == "inspiration_only"

        # Code copy fails closed on every inspiration-only row
        with pytest.raises(rcg.ReferenceCatalogError) as exc_copy:
            gate.evaluate_usage(entry_id=expected_id, action="copy_code")
        assert exc_copy.value.code == "code_copy_forbidden"

    # Registering code_reusable without permissive licence fails closed
    with pytest.raises(rcg.ReferenceCatalogError) as exc_unlic:
        gate.register_source(
            {
                "entry_id": "bad-reusable",
                "source_url": "https://example.org/demo",
                "categories": ["3d"],
                "licence_status": "all_rights_reserved",
                "usage_mode": "code_reusable",
                "allow_code_copy": True,
            }
        )
    assert exc_unlic.value.code == "unlicensed_code_reusable_blocked"

    # Registering a verified MIT row allows both view_reference and copy_code
    gate.register_source(
        {
            "entry_id": "open-mit-helper",
            "source_url": "https://example.org/open-mit",
            "categories": ["3d", "motion"],
            "licence_status": "MIT",
            "usage_mode": "code_reusable",
            "allow_code_copy": True,
        }
    )
    assert gate.evaluate_usage(entry_id="open-mit-helper", action="copy_code")["allowed"] is True
    assert len(gate.list_by_category("3d")) >= 4


def test_v75a_reference_catalog_sub_1ms_benchmark() -> None:
    gate = rcg.ReferenceCatalogGate()
    ids = ("awesome-gpt-6.3-astra", "pdoom-video", "motionsites-bakery-tour", "motion-atlas")

    for _ in range(100):
        gate.evaluate_usage(entry_id="pdoom-video", action="view_reference")
        gate.list_by_category("3d")

    samples_ms: list[float] = []
    for i in range(1000):
        eid = ids[i % len(ids)]
        t0 = time.perf_counter()
        res = gate.evaluate_usage(entry_id=eid, action="view_reference")
        cat = gate.list_by_category("3d")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["allowed"] is True
        assert len(cat) >= 3
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-A reference_catalog_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
