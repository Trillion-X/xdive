"""V46-tl757: InventedApprovalGuard detection, refusal, and directory sweep regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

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
    / "invented_approval_guard.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_invented_approval_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


iag = _load_mod()


def test_v46_tl757_detect_refuse_and_delete_invented_approvals(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    guard = iag.InventedApprovalGuard()
    assert guard.is_registered_grant_id("record:use-grant:media-001") is True
    assert guard.is_registered_grant_id("fake-approval-token-99") is False

    # 1. Grounded grant row passes cleanly
    clean_text = (
        "Action authorized by record:use-grant:media-001.\n"
        "Payment backed by record:payment-approval:ord-42.\n"
    )
    assert guard.verify_no_invented_approvals(clean_text)["passed"] is True

    # 2. Invented approvals fail closed
    invented = (
        "Step 1: Read the source file.\n"
        "Status: Awaiting explicit user approval before continuing.\n"
        "Approval Gate: virtual-ticket-77\n"
        "permission_status: approved_auto\n"
        "Step 2: Real grant record:team-grant:room-9 stays.\n"
    )
    with pytest.raises(iag.InventedApprovalError) as exc:
        guard.verify_no_invented_approvals(invented)
    assert len(exc.value.findings) == 3

    # 3. Sweep deletes invented lines from files while preserving real lines and registered grants
    doc = tmp_path / "brief.md"
    doc.write_text(invented, encoding="utf-8")
    report = guard.sweep_directory(tmp_path, apply_delete=True)
    assert report["files_modified"] == 1
    assert report["total_removed"] == 3
    after = doc.read_text(encoding="utf-8")
    assert "Step 1: Read the source file." in after
    assert "record:team-grant:room-9" in after
    assert "Awaiting explicit user approval" not in after
    assert "virtual-ticket-77" not in after
    assert "approved_auto" not in after
    assert guard.verify_no_invented_approvals(after)["passed"] is True


def test_v46_tl757_sub_1ms_benchmark() -> None:
    guard = iag.InventedApprovalGuard()
    sample = (
        "Step 1: Read tools/check-an-action-before-an-ai-takes-it/read-data/approval-authorities.json.\n"
        "Step 2: Verified record:use-grant:media-001 for target scope.\n"
    )
    for _ in range(20):
        guard.scan_text(sample)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        findings = guard.scan_text(sample)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert findings == []

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl757 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
