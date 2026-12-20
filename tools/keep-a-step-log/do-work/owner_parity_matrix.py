"""Owner-parity feature comparison matrix & explicit gap tracker.

Maps external product capabilities row-by-row against registered local tool
owners from open DATA JSON. Fails closed if a row claims covered/partial
without a registered owner tool ID, or if a gap row omits its tracking task ID.
Maintains decide-once O(1) pre-built indexes by product, state, and owner.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "competitor-owner-parity-matrix.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ParityMatrixError(ValueError):
    """Raised fail-closed when a parity row violates owner or gap invariants."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_parity_matrix_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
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


class OwnerParityMatrix:
    """Decide-once feature-to-owner parity table and gap index."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_parity_matrix_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_states: frozenset[str] = frozenset(self.policy["allowed_coverage_states"])
        self._known_owners: set[str] = set(self.policy["known_owners"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._rows: dict[str, dict[str, Any]] = {}
        self._by_product: dict[str, frozenset[str]] = {}
        self._by_state: dict[str, frozenset[str]] = {}
        self._by_owner: dict[str, frozenset[str]] = {}
        self._product_summaries: dict[str, dict[str, int]] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.policy["seed_rows"]:
                self._validate_row(row)
                self._rows[str(row["feature_id"])] = dict(row)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _validate_row(self, row: dict[str, Any]) -> None:
        state = str(row.get("coverage_state", ""))
        if state not in self._allowed_states:
            raise ParityMatrixError(
                self._reasons["invalid_coverage_state"],
                code="invalid_coverage_state",
                details={"feature_id": row.get("feature_id"), "coverage_state": state},
            )
        owner = str(row.get("owner_tool_id", ""))
        gap_task = str(row.get("gap_task_id", ""))
        if state in ("covered", "partial") and owner not in self._known_owners:
            raise ParityMatrixError(
                self._reasons["covered_requires_registered_owner"],
                code="covered_requires_registered_owner",
                details={"feature_id": row.get("feature_id"), "owner_tool_id": owner},
            )
        if state == "gap_unowned" and not gap_task.strip():
            raise ParityMatrixError(
                self._reasons["gap_cannot_claim_covered"],
                code="gap_cannot_claim_covered",
                details={"feature_id": row.get("feature_id")},
            )

    def _rebuild_indexes(self) -> None:
        by_product: dict[str, set[str]] = {}
        by_state: dict[str, set[str]] = {s: set() for s in self._allowed_states}
        by_owner: dict[str, set[str]] = {}
        summaries: dict[str, dict[str, int]] = {}

        for fid, row in self._rows.items():
            prod = str(row["subject_product"])
            state = str(row["coverage_state"])
            owner = str(row.get("owner_tool_id", ""))
            by_product.setdefault(prod, set()).add(fid)
            by_state.setdefault(state, set()).add(fid)
            if owner:
                by_owner.setdefault(owner, set()).add(fid)
            ps = summaries.setdefault(prod, {s: 0 for s in self._allowed_states})
            ps[state] = ps.get(state, 0) + 1

        self._by_product = {k: frozenset(v) for k, v in by_product.items()}
        self._by_state = {k: frozenset(v) for k, v in by_state.items()}
        self._by_owner = {k: frozenset(v) for k, v in by_owner.items()}
        self._product_summaries = summaries
        self._digest = _compute_digest([self._rows[k] for k in sorted(self._rows)])

    def register_owner(self, owner_tool_id: str) -> None:
        self._known_owners.add(owner_tool_id)

    def upsert_row(
        self,
        *,
        feature_id: str,
        subject_product: str,
        capability: str,
        coverage_state: str,
        owner_tool_id: str = "",
        gap_task_id: str = "",
        verification_mode: str = "owner_registry_checked",
        notes: str = "",
        persist: bool = True,
    ) -> dict[str, Any]:
        row = {
            "feature_id": feature_id,
            "subject_product": subject_product,
            "capability": capability,
            "coverage_state": coverage_state,
            "owner_tool_id": owner_tool_id,
            "gap_task_id": gap_task_id,
            "verification_mode": verification_mode,
            "notes": notes,
        }
        self._validate_row(row)
        self._rows[feature_id] = row
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return row

    def get_row(self, feature_id: str) -> dict[str, Any]:
        row = self._rows.get(feature_id)
        if row is None:
            raise ParityMatrixError(
                self._reasons["unknown_feature"],
                code="unknown_feature",
                details={"feature_id": feature_id},
            )
        return dict(row)

    def product_summary(self, subject_product: str) -> dict[str, int]:
        """O(1) pre-computed coverage summary for a product."""
        return dict(self._product_summaries.get(subject_product, {s: 0 for s in self._allowed_states}))

    def gaps_for_product(self, subject_product: str) -> frozenset[str]:
        """O(1) set intersection returning gap_unowned + partial feature IDs."""
        prod_ids = self._by_product.get(subject_product, frozenset())
        gap_ids = self._by_state.get("gap_unowned", frozenset()) | self._by_state.get("partial", frozenset())
        return prod_ids & gap_ids

    def features_by_owner(self, owner_tool_id: str) -> frozenset[str]:
        """O(1) lookup of all feature rows owned by owner_tool_id."""
        return self._by_owner.get(owner_tool_id, frozenset())

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "known_owners": sorted(self._known_owners),
            "rows": [self._rows[k] for k in sorted(self._rows)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".parity-", suffix=".tmp")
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
        self._known_owners = set(payload.get("known_owners", self.policy["known_owners"]))
        self._rows = {}
        for row in payload.get("rows", []):
            self._validate_row(row)
            self._rows[str(row["feature_id"])] = dict(row)
        self._rebuild_indexes()
