"""V46-tl568: Instant-load pre-baked snapshot store and sub-millisecond budget gate.

Enforces decide-once pre-baked snapshots per workspace surface (loading, canvas,
media, files, history, progress, settings, do_this_now), blocks read-time
recomputation fail-closed, and records measured open latency against the <= 1.0 ms
load budget.
"""

from __future__ import annotations

import hashlib
import json
import os
import time
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "instant-load-budget-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class InstantLoadError(ValueError):
    """Raised fail-closed when a surface violates instant-load or decide-once rules."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_instant_budget_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class InstantLoadBudgetGate:
    """Decide-once pre-baked surface snapshot cache with live sub-1 ms latency gating."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_instant_budget_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_surfaces = frozenset(self.policy["allowed_surfaces"])
        self._target_ms = float(self.policy["target_open_ms"])
        self._max_bytes = int(self.policy["max_payload_bytes"])
        self._allow_recompute = bool(self.policy.get("allow_read_time_recomputation", False))

        self._snapshots: dict[str, dict[str, Any]] = {}
        self._latencies_ms: dict[str, list[float]] = {}

    def _check_surface(self, surface: str) -> None:
        if surface not in self._allowed_surfaces:
            raise InstantLoadError(
                self._reasons["unknown_surface"],
                code="unknown_surface",
                details={"surface": surface},
            )

    def publish_snapshot(
        self,
        *,
        surface: str,
        payload: dict[str, Any],
        revision: int,
    ) -> dict[str, Any]:
        """Pre-bake and validate a surface snapshot once on write."""
        self._check_surface(surface)
        prev = self._snapshots.get(surface)
        if prev is not None and revision <= prev["revision"]:
            raise InstantLoadError(
                self._reasons["invalid_revision"],
                code="invalid_revision",
                details={"surface": surface, "previous_revision": prev["revision"], "revision": revision},
            )
        encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
        byte_len = len(encoded)
        if byte_len > self._max_bytes:
            raise InstantLoadError(
                self._reasons["payload_too_large"],
                code="payload_too_large",
                details={"surface": surface, "byte_len": byte_len, "max_bytes": self._max_bytes},
            )
        digest = hashlib.sha256(encoded).hexdigest()
        record = {
            "surface": surface,
            "revision": revision,
            "byte_len": byte_len,
            "digest": digest,
            "payload": payload,
            "baked_at_ns": time.monotonic_ns(),
        }
        self._snapshots[surface] = record
        self._latencies_ms.setdefault(surface, [])
        return {
            "surface": surface,
            "revision": revision,
            "byte_len": byte_len,
            "digest": digest,
        }

    def open_surface(
        self,
        surface: str,
        *,
        recompute_on_read: bool = False,
        simulated_extra_ms: float = 0.0,
    ) -> dict[str, Any]:
        """Serve pre-baked snapshot in O(1) and enforce sub-1 ms budget fail-closed."""
        t0 = time.perf_counter()
        self._check_surface(surface)
        if recompute_on_read and not self._allow_recompute:
            raise InstantLoadError(
                self._reasons["read_time_recomputation_blocked"],
                code="read_time_recomputation_blocked",
                details={"surface": surface},
            )
        snap = self._snapshots.get(surface)
        if snap is None:
            raise InstantLoadError(
                self._reasons["snapshot_not_prebaked"],
                code="snapshot_not_prebaked",
                details={"surface": surface},
            )
        measured_ms = (time.perf_counter() - t0) * 1000.0 + float(simulated_extra_ms)
        if measured_ms > self._target_ms:
            raise InstantLoadError(
                self._reasons["load_budget_exceeded"],
                code="load_budget_exceeded",
                details={"surface": surface, "measured_ms": round(measured_ms, 6), "target_ms": self._target_ms},
            )
        self._latencies_ms[surface].append(measured_ms)
        return {
            "surface": surface,
            "revision": snap["revision"],
            "digest": snap["digest"],
            "payload": snap["payload"],
            "measured_open_ms": measured_ms,
            "within_budget": True,
        }

    def surface_latency_summary(self, surface: str) -> dict[str, Any]:
        self._check_surface(surface)
        samples = sorted(self._latencies_ms.get(surface, []))
        if not samples:
            return {"surface": surface, "samples": 0, "p50_ms": None, "p99_ms": None, "max_ms": None}
        n = len(samples)
        return {
            "surface": surface,
            "samples": n,
            "p50_ms": samples[n // 2],
            "p99_ms": samples[min(n - 1, int(n * 0.99))],
            "max_ms": samples[-1],
            "target_ms": self._target_ms,
            "passing": samples[-1] <= self._target_ms,
        }

    def audit_all_surfaces(self) -> dict[str, Any]:
        """Report pre-baked status and measured latency across all registered surfaces."""
        reports = {}
        missing = []
        for surface in sorted(self._allowed_surfaces):
            if surface not in self._snapshots:
                missing.append(surface)
            reports[surface] = self.surface_latency_summary(surface)
        return {
            "all_prebaked": len(missing) == 0,
            "missing_surfaces": missing,
            "target_open_ms": self._target_ms,
            "surfaces": reports,
        }
