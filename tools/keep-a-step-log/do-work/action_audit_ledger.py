"""V46-tl763: Append-only relational-table action audit ledger with tamper-evident hash chaining.

Reads canonical schema columns, allowed actor kinds, allowed decisions, and parameterized SQL
templates from open DATA in ``read-data/action-audit-table-policy.json``. Every actor (human,
agent, script, device, system) flows through the identical table schema with zero separate stores,
refusing local-only untabled journal writes and verifying hash-chain integrity on readback.
"""

from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "action-audit-table-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class AuditWriteError(ValueError):
    """Raised when an action fails audit-table policy validation or attempts a local-only journal."""

    def __init__(self, message: str, code: str = "audit_write_refused") -> None:
        super().__init__(message)
        self.code = code


class AuditChainError(ValueError):
    """Raised when tamper-evident hash chain verification fails on stored audit rows."""

    def __init__(self, message: str, *, index: int, expected: str, actual: str) -> None:
        super().__init__(message)
        self.index = index
        self.expected = expected
        self.actual = actual


def load_audit_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def _canonical_json(obj: Any) -> str:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True)


def _sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


@dataclass(frozen=True)
class AuditTableRow:
    action_id: str
    actor_id: str
    actor_kind: str
    action_kind: str
    target_resource: str
    decision: str
    occurred_at: str
    metadata: dict[str, Any]
    payload_sha256: str
    prev_entry_sha256: str
    entry_sha256: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "action_id": self.action_id,
            "actor_id": self.actor_id,
            "actor_kind": self.actor_kind,
            "action_kind": self.action_kind,
            "target_resource": self.target_resource,
            "decision": self.decision,
            "occurred_at": self.occurred_at,
            "metadata": dict(self.metadata),
            "payload_sha256": self.payload_sha256,
            "prev_entry_sha256": self.prev_entry_sha256,
            "entry_sha256": self.entry_sha256,
        }

    def to_sql_params(self) -> tuple[Any, ...]:
        return (
            self.action_id,
            self.actor_id,
            self.actor_kind,
            self.action_kind,
            self.target_resource,
            self.decision,
            self.occurred_at,
            _canonical_json(self.metadata),
            self.payload_sha256,
            self.prev_entry_sha256,
            self.entry_sha256,
        )


class ActionAuditLedger:
    """Actor-uniform relational audit ledger emitting parameterized SQL rows with hash-chain proofs."""

    def __init__(
        self,
        *,
        policy_path: str | os.PathLike[str] | None = None,
        table_sink_configured: bool = True,
        sink_path: str | None = None,
    ) -> None:
        self.policy = load_audit_policy(policy_path)
        self._allowed_actor_kinds = frozenset(self.policy["allowed_actor_kinds"])
        self._allowed_decisions = frozenset(self.policy["allowed_decisions"])
        self._forbidden_prefixes = tuple(self.policy.get("forbidden_local_journal_prefixes", ()))
        self._genesis_hash = str(self.policy["genesis_hash"])
        self._sql_template = str(self.policy["sql_insert_template"])
        self._table_name = str(self.policy["target_table"])
        self._table_sink_configured = bool(table_sink_configured)
        self._sink_path = sink_path
        self._rows: list[AuditTableRow] = []
        self._by_id: dict[str, AuditTableRow] = {}
        self._head_hash = self._genesis_hash
        self._validate_sink_config()

    def _validate_sink_config(self) -> None:
        allow_local = bool(self.policy.get("allow_local_only_journal", False))
        if not self._table_sink_configured and not allow_local:
            raise AuditWriteError(
                self.policy["reason_codes"]["local_only_forbidden"],
                code="local_only_forbidden",
            )
        if self._sink_path:
            normalized = self._sink_path.replace("\\", "/")
            for forbidden in self._forbidden_prefixes:
                if forbidden in normalized:
                    raise AuditWriteError(
                        f"{self.policy['reason_codes']['local_only_forbidden']} (path={self._sink_path})",
                        code="local_only_forbidden",
                    )

    @property
    def table_name(self) -> str:
        return self._table_name

    @property
    def head_hash(self) -> str:
        return self._head_hash

    @property
    def row_count(self) -> int:
        return len(self._rows)

    def record_action(
        self,
        *,
        action_id: str,
        actor_id: str,
        actor_kind: str,
        action_kind: str,
        target_resource: str,
        decision: str,
        occurred_at: str | None = None,
        metadata: dict[str, Any] | None = None,
    ) -> tuple[AuditTableRow, dict[str, Any]]:
        """Validate, hash-chain, and append one action row; return ``(row, sql_statement_bundle)``."""
        if not action_id or not actor_id or not action_kind or not target_resource:
            raise AuditWriteError(
                self.policy["reason_codes"]["missing_required_field"],
                code="missing_required_field",
            )
        if actor_kind not in self._allowed_actor_kinds:
            raise AuditWriteError(
                f"{self.policy['reason_codes']['invalid_actor_kind']}: {actor_kind!r}",
                code="invalid_actor_kind",
            )
        if decision not in self._allowed_decisions:
            raise AuditWriteError(
                f"{self.policy['reason_codes']['invalid_decision']}: {decision!r}",
                code="invalid_decision",
            )
        if action_id in self._by_id:
            existing = self._by_id[action_id]
            return existing, {
                "table": self._table_name,
                "sql": self._sql_template,
                "params": existing.to_sql_params(),
                "idempotent_hit": True,
            }

        ts = occurred_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        meta = dict(metadata) if metadata else {}
        payload_doc = {
            "action_id": action_id,
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "action_kind": action_kind,
            "target_resource": target_resource,
            "decision": decision,
            "occurred_at": ts,
            "metadata": meta,
        }
        payload_sha = _sha256_text(_canonical_json(payload_doc))
        prev_sha = self._head_hash
        entry_sha = _sha256_text(f"{prev_sha}:{payload_sha}")

        row = AuditTableRow(
            action_id=action_id,
            actor_id=actor_id,
            actor_kind=actor_kind,
            action_kind=action_kind,
            target_resource=target_resource,
            decision=decision,
            occurred_at=ts,
            metadata=meta,
            payload_sha256=payload_sha,
            prev_entry_sha256=prev_sha,
            entry_sha256=entry_sha,
        )
        self._rows.append(row)
        self._by_id[action_id] = row
        self._head_hash = entry_sha

        stmt = {
            "table": self._table_name,
            "sql": self._sql_template,
            "params": row.to_sql_params(),
            "idempotent_hit": False,
        }
        return row, stmt

    def verify_chain(self, rows: list[AuditTableRow] | None = None) -> dict[str, Any]:
        """Recompute and verify every link in the hash chain; raises AuditChainError on tampering."""
        target = self._rows if rows is None else rows
        expected_prev = self._genesis_hash
        for idx, row in enumerate(target):
            if row.prev_entry_sha256 != expected_prev:
                raise AuditChainError(
                    self.policy["reason_codes"]["chain_mismatch"],
                    index=idx,
                    expected=expected_prev,
                    actual=row.prev_entry_sha256,
                )
            payload_doc = {
                "action_id": row.action_id,
                "actor_id": row.actor_id,
                "actor_kind": row.actor_kind,
                "action_kind": row.action_kind,
                "target_resource": row.target_resource,
                "decision": row.decision,
                "occurred_at": row.occurred_at,
                "metadata": row.metadata,
            }
            recomputed_payload = _sha256_text(_canonical_json(payload_doc))
            if recomputed_payload != row.payload_sha256:
                raise AuditChainError(
                    self.policy["reason_codes"]["chain_mismatch"],
                    index=idx,
                    expected=recomputed_payload,
                    actual=row.payload_sha256,
                )
            recomputed_entry = _sha256_text(f"{expected_prev}:{recomputed_payload}")
            if recomputed_entry != row.entry_sha256:
                raise AuditChainError(
                    self.policy["reason_codes"]["chain_mismatch"],
                    index=idx,
                    expected=recomputed_entry,
                    actual=row.entry_sha256,
                )
            expected_prev = row.entry_sha256
        return {
            "verified": True,
            "row_count": len(target),
            "head_hash": expected_prev,
            "table": self._table_name,
        }

    def migrate_legacy_jsonl(self, jsonl_path: str | os.PathLike[str]) -> list[dict[str, Any]]:
        """Import legacy step-log JSONL lines into canonical parameterized SQL table rows."""
        path = Path(jsonl_path)
        statements: list[dict[str, Any]] = []
        for idx, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            line = raw_line.strip()
            if not line:
                continue
            item = json.loads(line)
            _, stmt = self.record_action(
                action_id=str(item.get("action_id") or f"migrated:{path.name}:{idx}"),
                actor_id=str(item.get("actor_id") or item.get("made_by") or "actor:unknown"),
                actor_kind=str(item.get("actor_kind") or "system"),
                action_kind=str(item.get("action_kind") or item.get("step") or "legacy_step"),
                target_resource=str(item.get("target_resource") or item.get("target") or "workspace:default"),
                decision=str(item.get("decision") or "recorded"),
                occurred_at=item.get("occurred_at") or item.get("timestamp"),
                metadata=item.get("metadata") if isinstance(item.get("metadata"), dict) else {"legacy_line": idx},
            )
            statements.append(stmt)
        return statements

    def export_rows(self) -> list[dict[str, Any]]:
        return [r.to_dict() for r in self._rows]
