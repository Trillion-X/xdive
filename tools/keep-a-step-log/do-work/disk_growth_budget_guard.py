"""Disk-space byte budget & runaway-growth circuit-breaker guard.

Enforces declared per-directory byte caps, retired legacy-home write bans,
rolling daily growth-rate limits, and minimum volume free-space floors from
open DATA JSON. Evaluates write admission in O(1) from decide-once pre-built
scope state, fails closed before runaway writers exhaust disk, and persists
offender telemetry atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "disk-growth-budget-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_BYTES_PER_GIB = float(1024 ** 3)


class DiskBudgetError(ValueError):
    """Raised fail-closed when a write or directory breaches disk safety budgets."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_disk_budget_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class DiskGrowthBudgetGuard:
    """Decide-once O(1) disk growth circuit-breaker and offender detector."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_disk_budget_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._min_free_bytes: int = int(float(self.policy["min_volume_free_gib"]) * _BYTES_PER_GIB)
        self._max_daily_growth_bytes: float = float(self.policy["max_daily_growth_gib_per_dir"]) * _BYTES_PER_GIB
        self.store_path = Path(store_path) if store_path is not None else None

        self._scopes: dict[str, dict[str, Any]] = {}
        self._usage_bytes: dict[str, int] = {}
        self._daily_rate_bytes: dict[str, float] = {}
        self._offenders: frozenset[str] = frozenset()
        self._volume_free_bytes: int = self._min_free_bytes * 4
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for sc in self.policy["scopes"]:
                sid = str(sc["scope_id"])
                self._scopes[sid] = {
                    "scope_id": sid,
                    "path_label": str(sc["path_label"]),
                    "max_bytes": int(float(sc["max_gib"]) * _BYTES_PER_GIB),
                    "retired": bool(sc.get("retired", False)),
                    "remediation": str(sc.get("remediation", "")),
                }
                self._usage_bytes[sid] = 0
                self._daily_rate_bytes[sid] = 0.0
            self._rebuild_state()

    @property
    def digest(self) -> str:
        return self._digest

    def _rebuild_state(self) -> None:
        offenders: set[str] = set()
        for sid, sc in self._scopes.items():
            used = self._usage_bytes.get(sid, 0)
            rate = self._daily_rate_bytes.get(sid, 0.0)
            if (sc["retired"] and used > 0) or used > sc["max_bytes"] or rate > self._max_daily_growth_bytes:
                offenders.add(sid)
        self._offenders = frozenset(offenders)
        raw = json.dumps(
            {
                "scopes": [self._scopes[k] for k in sorted(self._scopes)],
                "usage": {k: self._usage_bytes[k] for k in sorted(self._usage_bytes)},
                "rates": {k: round(self._daily_rate_bytes[k], 2) for k in sorted(self._daily_rate_bytes)},
                "volume_free_bytes": self._volume_free_bytes,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def record_observation(
        self,
        *,
        scope_id: str,
        current_bytes: int,
        previous_bytes: int,
        elapsed_hours: float,
        volume_free_bytes: int | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Record a directory size sample, compute daily growth rate, and refresh offender set."""
        if scope_id not in self._scopes:
            raise DiskBudgetError(
                self._reasons["unknown_scope"],
                code="unknown_scope",
                details={"scope_id": scope_id},
            )
        if current_bytes < 0 or previous_bytes < 0 or elapsed_hours <= 0.0:
            raise DiskBudgetError(
                self._reasons["invalid_observation"],
                code="invalid_observation",
                details={
                    "current_bytes": current_bytes,
                    "previous_bytes": previous_bytes,
                    "elapsed_hours": elapsed_hours,
                },
            )
        delta = max(0, current_bytes - previous_bytes)
        daily_rate = (delta / elapsed_hours) * 24.0
        self._usage_bytes[scope_id] = current_bytes
        self._daily_rate_bytes[scope_id] = daily_rate
        if volume_free_bytes is not None:
            self._volume_free_bytes = int(volume_free_bytes)
        self._revision += 1
        self._rebuild_state()
        if persist and self.store_path is not None:
            self.save()
        return {
            "scope_id": scope_id,
            "current_gib": round(current_bytes / _BYTES_PER_GIB, 4),
            "daily_growth_gib": round(daily_rate / _BYTES_PER_GIB, 4),
            "is_offender": scope_id in self._offenders,
        }

    def check_write_allowed(self, scope_id: str, proposed_write_bytes: int) -> dict[str, Any]:
        """O(1) fail-closed admission check before writing bytes into a tracked scope."""
        sc = self._scopes.get(scope_id)
        if sc is None:
            raise DiskBudgetError(
                self._reasons["unknown_scope"],
                code="unknown_scope",
                details={"scope_id": scope_id},
            )
        if sc["retired"]:
            raise DiskBudgetError(
                self._reasons["retired_legacy_home_blocked"],
                code="retired_legacy_home_blocked",
                details={"scope_id": scope_id, "remediation": sc["remediation"]},
            )
        if self._volume_free_bytes - proposed_write_bytes < self._min_free_bytes:
            raise DiskBudgetError(
                self._reasons["volume_free_space_critical"],
                code="volume_free_space_critical",
                details={
                    "scope_id": scope_id,
                    "volume_free_gib": round(self._volume_free_bytes / _BYTES_PER_GIB, 2),
                    "min_free_gib": round(self._min_free_bytes / _BYTES_PER_GIB, 2),
                },
            )
        rate = self._daily_rate_bytes.get(scope_id, 0.0)
        if rate > self._max_daily_growth_bytes:
            raise DiskBudgetError(
                self._reasons["runaway_growth_blocked"],
                code="runaway_growth_blocked",
                details={
                    "scope_id": scope_id,
                    "daily_growth_gib": round(rate / _BYTES_PER_GIB, 2),
                    "remediation": sc["remediation"],
                },
            )
        projected = self._usage_bytes.get(scope_id, 0) + proposed_write_bytes
        if projected > sc["max_bytes"]:
            raise DiskBudgetError(
                self._reasons["disk_budget_exceeded"],
                code="disk_budget_exceeded",
                details={
                    "scope_id": scope_id,
                    "projected_gib": round(projected / _BYTES_PER_GIB, 2),
                    "max_gib": round(sc["max_bytes"] / _BYTES_PER_GIB, 2),
                    "remediation": sc["remediation"],
                },
            )
        return {
            "allowed": True,
            "scope_id": scope_id,
            "remaining_scope_bytes": sc["max_bytes"] - projected,
        }

    def active_offenders(self) -> frozenset[str]:
        """O(1) pre-computed set of scopes currently violating budget or growth rate."""
        return self._offenders

    def remediation_plan(self) -> list[dict[str, Any]]:
        """Deterministic list of remediation actions for all active offending scopes."""
        plan: list[dict[str, Any]] = []
        for sid in sorted(self._offenders):
            sc = self._scopes[sid]
            plan.append(
                {
                    "scope_id": sid,
                    "path_label": sc["path_label"],
                    "current_gib": round(self._usage_bytes[sid] / _BYTES_PER_GIB, 2),
                    "daily_growth_gib": round(self._daily_rate_bytes[sid] / _BYTES_PER_GIB, 2),
                    "retired": sc["retired"],
                    "remediation": sc["remediation"],
                }
            )
        return plan

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "volume_free_bytes": self._volume_free_bytes,
            "scopes": [self._scopes[k] for k in sorted(self._scopes)],
            "usage_bytes": {k: self._usage_bytes[k] for k in sorted(self._usage_bytes)},
            "daily_rate_bytes": {k: self._daily_rate_bytes[k] for k in sorted(self._daily_rate_bytes)},
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".diskbud-", suffix=".tmp")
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
        self._volume_free_bytes = int(payload.get("volume_free_bytes", self._min_free_bytes * 4))
        self._scopes = {str(s["scope_id"]): dict(s) for s in payload.get("scopes", [])}
        self._usage_bytes = {str(k): int(v) for k, v in payload.get("usage_bytes", {}).items()}
        self._daily_rate_bytes = {str(k): float(v) for k, v in payload.get("daily_rate_bytes", {}).items()}
        self._rebuild_state()
