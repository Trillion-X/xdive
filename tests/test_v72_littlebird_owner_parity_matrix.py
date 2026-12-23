"""V72 Littlebird V2 feature table vs owners: OwnerParityMatrix regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "owner_parity_matrix.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_owner_parity_matrix", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


opm = _load_mod()


def test_v72_littlebird_owner_parity_matrix_and_invariants(tmp_path: Path) -> None:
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
        "littlebird",
    ):
        assert banned not in src

    store_file = tmp_path / "parity-matrix.json"
    matrix = opm.OwnerParityMatrix(store_file)

    # All 7 Littlebird V2 seed rows are accounted for: 4 covered, 2 partial, 1 gap_unowned
    summary = matrix.product_summary("littlebird-v2")
    assert summary["covered"] == 4
    assert summary["partial"] == 2
    assert summary["gap_unowned"] == 1

    gaps = matrix.gaps_for_product("littlebird-v2")
    assert gaps == frozenset(
        {
            "littlebird-v2:meeting-bot-join",
            "littlebird-v2:botless-meeting-recording",
            "littlebird-v2:gated-purchase-checkout",
        }
    )

    # Claiming covered without a registered owner tool ID fails closed
    with pytest.raises(opm.ParityMatrixError) as exc_own:
        matrix.upsert_row(
            feature_id="littlebird-v2:ghost-feature",
            subject_product="littlebird-v2",
            capability="Invented capability",
            coverage_state="covered",
            owner_tool_id="tool:unregistered-imaginary-tool",
        )
    assert exc_own.value.code == "covered_requires_registered_owner"

    # Declaring gap_unowned without a follow-up gap_task_id fails closed
    with pytest.raises(opm.ParityMatrixError) as exc_gap:
        matrix.upsert_row(
            feature_id="littlebird-v2:untracked-gap",
            subject_product="littlebird-v2",
            capability="Untracked gap",
            coverage_state="gap_unowned",
            gap_task_id="",
        )
    assert exc_gap.value.code == "gap_cannot_claim_covered"

    # Registering a new owner tool and closing a gap persists atomically
    matrix.register_owner("tool:join-a-meeting-as-bot")
    matrix.upsert_row(
        feature_id="littlebird-v2:meeting-bot-join",
        subject_product="littlebird-v2",
        capability="Dedicated meeting bot that joins video calls",
        coverage_state="covered",
        owner_tool_id="tool:join-a-meeting-as-bot",
    )
    assert matrix.product_summary("littlebird-v2")["covered"] == 5
    assert "littlebird-v2:meeting-bot-join" in matrix.features_by_owner("tool:join-a-meeting-as-bot")

    reloaded = opm.OwnerParityMatrix(store_file)
    assert reloaded.digest == matrix.digest
    assert reloaded.product_summary("littlebird-v2")["covered"] == 5


def test_v72_owner_parity_matrix_sub_1ms_benchmark() -> None:
    matrix = opm.OwnerParityMatrix()
    for i in range(400):
        matrix.upsert_row(
            feature_id=f"bench-prod:feat-{i:03d}",
            subject_product="bench-prod",
            capability=f"Capability {i}",
            coverage_state="covered" if i % 4 != 0 else "gap_unowned",
            owner_tool_id="tool:dictate" if i % 4 != 0 else "",
            gap_task_id="" if i % 4 != 0 else f"gap-{i:03d}",
            persist=False,
        )

    for _ in range(100):
        matrix.product_summary("littlebird-v2")
        matrix.gaps_for_product("bench-prod")
        matrix.features_by_owner("tool:dictate")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        s = matrix.product_summary("littlebird-v2")
        g = matrix.gaps_for_product("bench-prod")
        o = matrix.features_by_owner("tool:dictate")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert s["covered"] == 4 and len(g) == 100 and len(o) == 301
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V72 owner_parity_matrix 1000-iter (407 rows): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
