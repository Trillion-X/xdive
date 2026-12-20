"""V46-tl744: Hooks-independent ExistingOwnerGate regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "check-an-action-before-an-ai-takes-it"
    / "do-work"
    / "check_an_action"
    / "existing_owner_gate.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_existing_owner_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


eog = _load_mod()


def test_v46_tl744_existing_owner_gate_fail_closed_and_extension() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    now = [2000.0]
    catalog = eog.ExistingOwnerCatalog()
    loaded = catalog.load_tools_directory(REPO / "tools")
    assert loaded >= 10
    catalog.add(
        eog.OwnerCatalogEntry(
            owner_id="workflow:keep-a-thing",
            kind="workflows",
            name="keep-a-thing",
            summary="Store bytes in Files once and record owner thing rows",
            location="db:workflows/keep-a-thing",
            capabilities=("store", "files", "blake3", "provenance"),
        )
    )
    catalog.add(
        eog.OwnerCatalogEntry(
            owner_id="skill:security",
            kind="skills",
            name="security",
            summary="Input validation SQL injection XSS secrets scoping",
            location="skills/security",
            capabilities=("validation", "secrets", "scoping"),
        )
    )

    gate = eog.ExistingOwnerGate(catalog, clock=lambda: now[0])

    # 1. Writing code without any prior search receipt fails closed (independent of hooks)
    with pytest.raises(eog.ExistingOwnerSkipError) as exc1:
        gate.verify_before_write(
            actor_id="actor:alpha",
            target_path="tools/new-thing/do-work/capture.py",
            proposed_purpose="Capture screen frames with policy",
            receipt=None,
        )
    assert exc1.value.reason_code == "missing_search_receipt"

    # 2. Incomplete search scope (only tools, skipping skills & workflows) fails closed
    partial_receipt, _ = gate.search_existing(
        actor_id="actor:alpha",
        query="capture screen frames",
        scopes=("tools",),
    )
    with pytest.raises(eog.ExistingOwnerSkipError) as exc2:
        gate.verify_before_write(
            actor_id="actor:alpha",
            target_path="tools/brand-new/do-work/widget.py",
            proposed_purpose="Unique novel spatial widget",
            receipt=partial_receipt,
        )
    assert exc2.value.reason_code == "incomplete_search_scope"

    # 3. Full search over tools+skills+workflows finds existing owner; duplicating it without justification is blocked
    receipt, hits = gate.search_existing(
        actor_id="actor:alpha",
        query="store bytes in files provenance blake3",
    )
    assert any(h["owner_id"] == "workflow:keep-a-thing" for h in hits)
    with pytest.raises(eog.ExistingOwnerSkipError) as exc3:
        gate.verify_before_write(
            actor_id="actor:alpha",
            target_path="scripts/store_files_blake3.py",
            proposed_purpose="Store bytes in Files with blake3 provenance",
            receipt=receipt,
        )
    assert exc3.value.reason_code == "duplicate_existing_owner"
    assert exc3.value.matches[0]["owner_id"] == "workflow:keep-a-thing"

    # 4. Extending an existing owner with explicit gap reason passes
    ext_verdict = gate.verify_before_write(
        actor_id="actor:alpha",
        target_path="tools/content-identity/do-work/blake3_range.py",
        proposed_purpose="Store bytes in Files with blake3 provenance",
        receipt=receipt,
        extension_justification={
            "owner_id": "workflow:keep-a-thing",
            "extends_existing": True,
            "gap_reason": "Adds streaming byte-range digest helper to existing owner",
        },
    )
    assert ext_verdict["allowed"] is True
    assert ext_verdict["extended_owner_id"] == "workflow:keep-a-thing"

    # 5. Distinct capability after full search runs cleanly
    ran = gate.run_gated_write(
        actor_id="actor:alpha",
        target_path="tools/novel/do-work/chromatic_calibrator.py",
        proposed_purpose="Calibrate spectral phosphor chromaticity matrix",
        receipt=receipt,
        write_fn=lambda: "written",
    )
    assert ran["result"] == "written"
    assert ran["verdict"]["allowed"] is True

    # 6. Expired receipt fails closed
    now[0] += 1000.0
    with pytest.raises(eog.ExistingOwnerSkipError) as exc4:
        gate.verify_before_write(
            actor_id="actor:alpha",
            target_path="tools/novel/do-work/chromatic_calibrator.py",
            proposed_purpose="Calibrate spectral phosphor chromaticity matrix",
            receipt=receipt,
        )
    assert exc4.value.reason_code == "stale_search_receipt"


def test_v46_tl744_sub_1ms_benchmark() -> None:
    catalog = eog.ExistingOwnerCatalog()
    catalog.load_tools_directory(REPO / "tools")
    gate = eog.ExistingOwnerGate(catalog)
    receipt, _ = gate.search_existing(actor_id="actor:bench", query="spectral calibrator")

    # Warmup
    for _ in range(20):
        gate.verify_before_write(
            actor_id="actor:bench",
            target_path="tools/novel/do-work/chromatic_calibrator.py",
            proposed_purpose="Calibrate spectral phosphor chromaticity matrix",
            receipt=receipt,
        )

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = gate.verify_before_write(
            actor_id="actor:bench",
            target_path="tools/novel/do-work/chromatic_calibrator.py",
            proposed_purpose="Calibrate spectral phosphor chromaticity matrix",
            receipt=receipt,
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["allowed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl744 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
