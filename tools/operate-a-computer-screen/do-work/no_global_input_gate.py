"""Fail-closed no-global-input policy gate & candidate rejection ledger.

Blocks any desktop automation action or external benchmark candidate that
requires global keyboard/mouse injection or cursor hijack on the host computer.
All forbidden mechanisms, allowed isolation modes, reason codes, and recorded
candidate verdicts live in open DATA JSON.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "no-global-input-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class GlobalInputPolicyError(ValueError):
    """Raised fail-closed when an action or candidate violates the no-global-input rule."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_no_global_input_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _compute_digest(rows: list[dict[str, Any]]) -> str:
    raw = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class NoGlobalInputGate:
    """Decide-once O(1) gate blocking global host keyboard/mouse injection."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_no_global_input_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._forbidden: frozenset[str] = frozenset(self.policy["forbidden_input_mechanisms"])
        self._allowed_modes: frozenset[str] = frozenset(self.policy["allowed_isolation_modes"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._candidates: dict[str, dict[str, Any]] = {}
        self._candidate_forbidden_hits: dict[str, tuple[str, ...]] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.policy["recorded_candidates"]:
                self._candidates[str(row["candidate_id"])] = dict(row)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _rebuild_indexes(self) -> None:
        hits: dict[str, tuple[str, ...]] = {}
        for cid, row in self._candidates.items():
            reqs = row.get("required_mechanisms", [])
            bad = tuple(sorted(m for m in reqs if m in self._forbidden))
            hits[cid] = bad
        self._candidate_forbidden_hits = hits
        self._digest = _compute_digest([self._candidates[k] for k in sorted(self._candidates)])

    def check_action(
        self,
        *,
        isolation_mode: str,
        mechanisms: tuple[str, ...] | list[str] = (),
    ) -> dict[str, Any]:
        """O(1) fail-closed check on a live automation action before execution."""
        if isolation_mode not in self._allowed_modes:
            raise GlobalInputPolicyError(
                self._reasons["unknown_isolation_mode"],
                code="unknown_isolation_mode",
                details={"isolation_mode": isolation_mode},
            )
        # Isolated virtual displays may run inside a sandboxed guest, never on the host
        if isolation_mode != "virtual_display_sandbox":
            for mech in mechanisms:
                if mech in self._forbidden:
                    raise GlobalInputPolicyError(
                        self._reasons["global_input_forbidden"],
                        code="global_input_forbidden",
                        details={"mechanism": mech, "isolation_mode": isolation_mode},
                    )
        return {
            "allowed": True,
            "isolation_mode": isolation_mode,
            "mechanisms_checked": len(mechanisms),
        }

    def check_candidate_for_host_run(self, candidate_id: str) -> dict[str, Any]:
        """O(1) check whether a benchmark candidate may execute on the live host."""
        row = self._candidates.get(candidate_id)
        if row is None:
            raise GlobalInputPolicyError(
                self._reasons["unknown_candidate"],
                code="unknown_candidate",
                details={"candidate_id": candidate_id},
            )
        bad = self._candidate_forbidden_hits.get(candidate_id, ())
        if bad or not row.get("host_execution_allowed", False):
            raise GlobalInputPolicyError(
                self._reasons["candidate_rejected_global_input"],
                code="candidate_rejected_global_input",
                details={
                    "candidate_id": candidate_id,
                    "forbidden_mechanisms": list(bad),
                    "decision": row.get("decision", ""),
                },
            )
        return {
            "allowed": True,
            "candidate_id": candidate_id,
            "isolation_mode": row["isolation_mode"],
            "decision": row["decision"],
        }

    def record_candidate_verdict(
        self,
        *,
        candidate_id: str,
        repository: str,
        spdx_licence: str,
        required_mechanisms: list[str],
        isolation_mode: str,
        recorded_at: str,
        rationale: str,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Record a candidate evaluation; global-input candidates are forced to rejected_paper_comparison_only."""
        if isolation_mode not in self._allowed_modes:
            raise GlobalInputPolicyError(
                self._reasons["unknown_isolation_mode"],
                code="unknown_isolation_mode",
                details={"isolation_mode": isolation_mode},
            )
        has_forbidden = any(m in self._forbidden for m in required_mechanisms)
        host_allowed = (not has_forbidden) and isolation_mode != "paper_comparison_only"
        decision = "approved_scoped_execution" if host_allowed else "rejected_paper_comparison_only"
        row = {
            "candidate_id": candidate_id,
            "repository": repository,
            "spdx_licence": spdx_licence,
            "required_mechanisms": sorted(required_mechanisms),
            "decision": decision,
            "host_execution_allowed": host_allowed,
            "isolation_mode": isolation_mode if host_allowed else "paper_comparison_only",
            "recorded_at": recorded_at,
            "rationale": rationale,
        }
        self._candidates[candidate_id] = row
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return row

    def get_candidate(self, candidate_id: str) -> dict[str, Any]:
        row = self._candidates.get(candidate_id)
        if row is None:
            raise GlobalInputPolicyError(
                self._reasons["unknown_candidate"],
                code="unknown_candidate",
                details={"candidate_id": candidate_id},
            )
        return dict(row)

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "recorded_candidates": [self._candidates[k] for k in sorted(self._candidates)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".noglob-", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(raw)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

    def load(self) -> None:
        assert self.store_path is not None
        payload = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._revision = int(payload.get("revision", 0))
        self._candidates = {str(r["candidate_id"]): dict(r) for r in payload.get("recorded_candidates", [])}
        self._rebuild_indexes()
