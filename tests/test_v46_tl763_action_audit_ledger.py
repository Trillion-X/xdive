"""V46-tl763: ActionAuditLedger regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import json
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "action_audit_ledger.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_action_audit_ledger", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


aal = _load_mod()


def test_v46_tl763_action_audit_ledger_and_chain_integrity(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    # 1. Local-only journal sinks (including ~/.local/state/wf) fail closed
    with pytest.raises(aal.AuditWriteError) as exc1:
        aal.ActionAuditLedger(table_sink_configured=False)
    assert exc1.value.code == "local_only_forbidden"

    with pytest.raises(aal.AuditWriteError) as exc2:
        aal.ActionAuditLedger(
            table_sink_configured=True,
            sink_path=str(tmp_path / ".local" / "state" / "wf" / "run.jsonl"),
        )
    assert exc2.value.code == "local_only_forbidden"

    # 2. Actor-uniform recording emits parameterized SQL rows with SHA-256 hash chaining
    ledger = aal.ActionAuditLedger(table_sink_configured=True)
    row1, stmt1 = ledger.record_action(
        action_id="act-001",
        actor_id="person:owner-1",
        actor_kind="person",
        action_kind="approve_cut",
        target_resource="piece:demo-01",
        decision="allowed",
        occurred_at="2026-12-20T15:50:00Z",
        metadata={"version": "v2"},
    )
    row2, stmt2 = ledger.record_action(
        action_id="act-002",
        actor_id="agent:seat-2",
        actor_kind="agent",
        action_kind="place_item",
        target_resource="board:main",
        decision="recorded",
        occurred_at="2026-12-20T15:50:01Z",
    )
    assert stmt1["table"] == "action_audit_log"
    assert "INSERT INTO action_audit_log" in stmt1["sql"]
    assert len(stmt1["params"]) == 11
    assert row2.prev_entry_sha256 == row1.entry_sha256
    assert ledger.verify_chain()["verified"] is True

    # Idempotent replay returns same row without mutating chain
    row1_dup, stmt1_dup = ledger.record_action(
        action_id="act-001",
        actor_id="person:owner-1",
        actor_kind="person",
        action_kind="approve_cut",
        target_resource="piece:demo-01",
        decision="allowed",
        occurred_at="2026-12-20T15:50:00Z",
    )
    assert stmt1_dup["idempotent_hit"] is True
    assert row1_dup.entry_sha256 == row1.entry_sha256
    assert ledger.row_count == 2

    # 3. Tampering with a row breaks chain verification fail-closed
    tampered = aal.AuditTableRow(
        action_id=row1.action_id,
        actor_id=row1.actor_id,
        actor_kind=row1.actor_kind,
        action_kind="tampered_action",
        target_resource=row1.target_resource,
        decision=row1.decision,
        occurred_at=row1.occurred_at,
        metadata=row1.metadata,
        payload_sha256=row1.payload_sha256,
        prev_entry_sha256=row1.prev_entry_sha256,
        entry_sha256=row1.entry_sha256,
    )
    with pytest.raises(aal.AuditChainError):
        ledger.verify_chain([tampered, row2])

    # 4. Legacy JSONL migration emits canonical relational rows
    legacy_file = tmp_path / "legacy-steps.jsonl"
    legacy_file.write_text(
        json.dumps({"actor_id": "script:nightly", "actor_kind": "script", "step": "sync", "target": "db:main"})
        + "\n",
        encoding="utf-8",
    )
    migrated = ledger.migrate_legacy_jsonl(legacy_file)
    assert len(migrated) == 1
    assert ledger.row_count == 3
    assert ledger.verify_chain()["row_count"] == 3


def test_v46_tl763_sub_1ms_benchmark() -> None:
    ledger = aal.ActionAuditLedger(table_sink_configured=True)
    for i in range(20):
        ledger.record_action(
            action_id=f"warm-{i}",
            actor_id="agent:bench",
            actor_kind="agent",
            action_kind="check",
            target_resource="res:bench",
            decision="allowed",
            occurred_at="2026-12-20T15:50:00Z",
        )

    times_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        _, stmt = ledger.record_action(
            action_id=f"bench-{i}",
            actor_id="agent:bench",
            actor_kind="agent",
            action_kind="check",
            target_resource="res:bench",
            decision="allowed",
            occurred_at="2026-12-20T15:50:00Z",
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert stmt["table"] == "action_audit_log"

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl763 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
