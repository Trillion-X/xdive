"""Bounded fault-to-patch loop and deterministic live-oracle RL scorer.

Carries the bounded fault-to-patch recovery loop and live deterministic
oracle reward scoring into the action execution layer without adopting
unverified upstream code. Fails closed on forbidden code adoption,
unconfirmed footprint claims, unknown fault classes, and retry budget
exhaustion. Persists tamper-evident trajectory receipts atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "fault-to-patch-oracle-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class FaultPatchLoopError(ValueError):
    """Raised fail-closed on forbidden adoption, unconfirmed claims, or exhausted patch budget."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_fault_patch_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class FaultToPatchOracleLoop:
    """Bounded fault-to-patch controller with O(1) incremental trajectory digesting."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_fault_patch_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._provenance: dict[str, Any] = self.policy["source_provenance"]
        self._max_attempts: int = int(self.policy["max_patch_attempts"])
        self._max_ratio: float = float(self.policy["max_footprint_ratio_tolerance"])
        self._weights: dict[str, float] = {
            k: float(v) for k, v in self.policy["reward_weights"].items()
        }
        self._allowed_faults: frozenset[str] = frozenset(self.policy["allowed_fault_classes"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._episodes: dict[str, list[dict[str, Any]]] = {}
        self._chain_hash: str = hashlib.sha256(b"fault-to-patch-genesis").hexdigest()

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def digest(self) -> str:
        return self._chain_hash

    def verify_adoption_boundary(self, *, action: str) -> dict[str, Any]:
        """Fail closed if code adoption is attempted on an ideas-only provenance record."""
        decision = str(self._provenance["adoption_decision"])
        if action == "copy_code" and decision == "ideas_carried_no_code_adoption":
            raise FaultPatchLoopError(
                self._reasons["code_adoption_forbidden"],
                code="code_adoption_forbidden",
                details={"adoption_decision": decision},
            )
        return {
            "allowed": True,
            "action": action,
            "adoption_decision": decision,
            "carried_ideas": list(self._provenance["carried_ideas"]),
        }

    def verify_footprint_claim(
        self,
        *,
        claimed_kb: float,
        measured_kb: float,
    ) -> dict[str, Any]:
        """Fail closed when claimed footprint diverges from measured footprint beyond tolerance."""
        if claimed_kb <= 0.0 or measured_kb <= 0.0:
            raise FaultPatchLoopError(
                self._reasons["unconfirmed_footprint_claim"],
                code="unconfirmed_footprint_claim",
                details={"claimed_kb": claimed_kb, "measured_kb": measured_kb},
            )
        ratio = measured_kb / claimed_kb
        if ratio > self._max_ratio:
            raise FaultPatchLoopError(
                self._reasons["unconfirmed_footprint_claim"],
                code="unconfirmed_footprint_claim",
                details={"claimed_kb": claimed_kb, "measured_kb": measured_kb, "ratio": round(ratio, 3)},
            )
        return {"confirmed": True, "ratio": round(ratio, 3)}

    def record_patch_attempt(
        self,
        *,
        episode_id: str,
        fault_class: str,
        patch_id: str,
        oracle_passed: bool,
        introduced_regression: bool = False,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Apply one bounded fault->patch->oracle step and compute deterministic RL reward."""
        if fault_class not in self._allowed_faults:
            raise FaultPatchLoopError(
                self._reasons["unknown_fault_class"],
                code="unknown_fault_class",
                details={"fault_class": fault_class},
            )
        attempts = self._episodes.setdefault(episode_id, [])
        attempt_num = len(attempts) + 1
        if attempt_num > self._max_attempts:
            raise FaultPatchLoopError(
                self._reasons["patch_attempt_budget_exhausted"],
                code="patch_attempt_budget_exhausted",
                details={"episode_id": episode_id, "max_attempts": self._max_attempts},
            )

        reward = 0.0
        if oracle_passed:
            reward += self._weights["oracle_pass"]
        if introduced_regression:
            reward += self._weights["regression_penalty"]
        reward += self._weights["attempt_step_penalty"] * float(attempt_num - 1)
        reward = round(reward, 6)

        step = {
            "episode_id": episode_id,
            "attempt": attempt_num,
            "fault_class": fault_class,
            "patch_id": patch_id,
            "oracle_passed": bool(oracle_passed),
            "introduced_regression": bool(introduced_regression),
            "reward": reward,
            "status": "resolved" if (oracle_passed and not introduced_regression) else "retry_or_halt",
        }
        attempts.append(step)

        # O(1) incremental SHA-256 chain update
        raw = json.dumps(step, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._chain_hash = hashlib.sha256(self._chain_hash.encode("ascii") + b"|" + raw).hexdigest()

        if persist and self.store_path is not None:
            self.save()
        return step

    def episode_summary(self, episode_id: str) -> dict[str, Any]:
        steps = self._episodes.get(episode_id, [])
        total_reward = round(sum(s["reward"] for s in steps), 6)
        resolved = any(s["status"] == "resolved" for s in steps)
        return {
            "episode_id": episode_id,
            "attempts": len(steps),
            "resolved": resolved,
            "total_reward": total_reward,
            "remaining_budget": max(0, self._max_attempts - len(steps)),
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "episodes": self._episodes,
            "digest": self._chain_hash,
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
        self._episodes = {k: list(v) for k, v in raw["episodes"].items()}
        self._chain_hash = str(raw["digest"])
