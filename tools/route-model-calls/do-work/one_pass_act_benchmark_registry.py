"""Generic one-pass action model benchmark registry & route eligibility gate.

Loads candidate latency/cadence records from open DATA JSON, enforces
fail-closed weight-availability and latency/Hz budget checks before route
promotion, caches decide-once rankings for O(1) lookups, and persists
updates atomically with a SHA-256 digest.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "one-pass-act-candidates.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ActBenchmarkError(ValueError):
    """Raised fail-closed on invalid metrics, missing weights, or policy violation."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_act_benchmark_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class OnePassActBenchmarkRegistry:
    """Decide-once candidate benchmark table and route admission gate."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_act_benchmark_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_statuses: frozenset[str] = frozenset(self.policy["allowed_statuses"])
        self._max_latency_ms: float = float(self.policy["max_local_latency_ms"])
        self._min_hz: float = float(self.policy["min_action_hz"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._candidates: dict[str, dict[str, Any]] = {}
        self._ranked_all: tuple[str, ...] = ()
        self._eligible_local: tuple[str, ...] = ()
        self._reference_only: frozenset[str] = frozenset()
        self._best_local_id: str | None = None
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.policy["candidates"]:
                self._store_row(dict(row), allow_replace=False)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _validate_row(self, row: dict[str, Any]) -> dict[str, Any]:
        cid = str(row["candidate_id"]).strip()
        latency_ms = float(row["latency_ms"])
        action_hz = float(row["action_hz"])
        if latency_ms <= 0.0 or action_hz <= 0.0:
            raise ActBenchmarkError(
                self._reasons["invalid_metrics"],
                code="invalid_metrics",
                details={"candidate_id": cid, "latency_ms": latency_ms, "action_hz": action_hz},
            )
        status = str(row["status"])
        if status not in self._allowed_statuses:
            raise ActBenchmarkError(
                self._reasons["invalid_status"],
                code="invalid_status",
                details={"candidate_id": cid, "status": status},
            )
        weights_public = bool(row["weights_public"])
        measured_locally = bool(row["measured_locally"])
        if status == "eligible_local" and not weights_public:
            raise ActBenchmarkError(
                self._reasons["missing_public_weights"],
                code="missing_public_weights",
                details={"candidate_id": cid},
            )
        if status == "eligible_local" and latency_ms > self._max_latency_ms:
            raise ActBenchmarkError(
                self._reasons["over_latency_budget"],
                code="over_latency_budget",
                details={"candidate_id": cid, "latency_ms": latency_ms, "max_ms": self._max_latency_ms},
            )
        if status == "eligible_local" and action_hz < self._min_hz:
            raise ActBenchmarkError(
                self._reasons["below_cadence_floor"],
                code="below_cadence_floor",
                details={"candidate_id": cid, "action_hz": action_hz, "min_hz": self._min_hz},
            )
        return {
            "candidate_id": cid,
            "display_name": str(row.get("display_name", cid)),
            "source_step": str(row.get("source_step", "")),
            "source_reference": str(row.get("source_reference", "")),
            "latency_ms": latency_ms,
            "action_hz": action_hz,
            "hardware_class": str(row.get("hardware_class", "unknown")),
            "weights_public": weights_public,
            "measured_locally": measured_locally,
            "status": status,
            "notes": str(row.get("notes", "")),
        }

    def _store_row(self, row: dict[str, Any], *, allow_replace: bool) -> dict[str, Any]:
        clean = self._validate_row(row)
        cid = clean["candidate_id"]
        if not allow_replace and cid in self._candidates:
            raise ActBenchmarkError(
                self._reasons["duplicate_candidate"],
                code="duplicate_candidate",
                details={"candidate_id": cid},
            )
        self._candidates[cid] = clean
        return clean

    def _rebuild_indexes(self) -> None:
        ordered = sorted(
            self._candidates.values(),
            key=lambda r: (r["latency_ms"], -r["action_hz"], r["candidate_id"]),
        )
        self._ranked_all = tuple(r["candidate_id"] for r in ordered)
        self._eligible_local = tuple(
            r["candidate_id"]
            for r in ordered
            if r["status"] == "eligible_local" and r["weights_public"] and r["measured_locally"]
        )
        self._reference_only = frozenset(
            r["candidate_id"]
            for r in ordered
            if r["status"] == "reference_only_no_public_weights"
        )
        self._best_local_id = self._eligible_local[0] if self._eligible_local else None
        payload = json.dumps(
            [self._candidates[k] for k in sorted(self._candidates)],
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(payload).hexdigest()

    def append_candidate(self, row: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        clean = self._store_row(row, allow_replace=False)
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return clean

    def get_candidate(self, candidate_id: str) -> dict[str, Any]:
        rec = self._candidates.get(candidate_id)
        if rec is None:
            raise ActBenchmarkError(
                self._reasons["unknown_candidate"],
                code="unknown_candidate",
                details={"candidate_id": candidate_id},
            )
        return rec

    def check_route_promotion(self, candidate_id: str) -> dict[str, Any]:
        """O(1) fail-closed check before promoting a candidate to the live local route."""
        rec = self.get_candidate(candidate_id)
        if not rec["weights_public"] or candidate_id in self._reference_only:
            raise ActBenchmarkError(
                self._reasons["missing_public_weights"],
                code="missing_public_weights",
                details={"candidate_id": candidate_id, "status": rec["status"]},
            )
        if rec["latency_ms"] > self._max_latency_ms:
            raise ActBenchmarkError(
                self._reasons["over_latency_budget"],
                code="over_latency_budget",
                details={"candidate_id": candidate_id, "latency_ms": rec["latency_ms"]},
            )
        if rec["action_hz"] < self._min_hz:
            raise ActBenchmarkError(
                self._reasons["below_cadence_floor"],
                code="below_cadence_floor",
                details={"candidate_id": candidate_id, "action_hz": rec["action_hz"]},
            )
        return {
            "admitted": True,
            "candidate_id": candidate_id,
            "latency_ms": rec["latency_ms"],
            "action_hz": rec["action_hz"],
            "is_best_local": candidate_id == self._best_local_id,
        }

    def select_active_local_route(self) -> dict[str, Any]:
        """O(1) lookup of the pre-ranked eligible local winner."""
        if self._best_local_id is None:
            return {"selected": None, "eligible_count": 0, "reference_only_count": len(self._reference_only)}
        rec = self._candidates[self._best_local_id]
        return {
            "selected": rec["candidate_id"],
            "latency_ms": rec["latency_ms"],
            "action_hz": rec["action_hz"],
            "eligible_count": len(self._eligible_local),
            "reference_only_count": len(self._reference_only),
        }

    def summary(self) -> dict[str, Any]:
        return {
            "total_candidates": len(self._candidates),
            "ranked_ids": list(self._ranked_all),
            "eligible_local_ids": list(self._eligible_local),
            "reference_only_ids": sorted(self._reference_only),
            "best_local_id": self._best_local_id,
            "digest": self._digest,
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "candidates": [self._candidates[k] for k in sorted(self._candidates)],
            "digest": self._digest,
        }
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2, sort_keys=True)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def load(self) -> None:
        if self.store_path is None or not self.store_path.exists():
            return
        raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._candidates.clear()
        for row in raw["candidates"]:
            self._store_row(row, allow_replace=False)
        self._rebuild_indexes()
