"""Mixed-licence UI/chart kit subset gate & head-to-head comparison engine.

Strictly isolates permissive free items from paid commercial or design-only
assets inside mixed kits, blocks paid items fail-closed in O(1), and computes
decide-once weighted comparison scores between candidate and baseline kits.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "mixed-kit-chart-comparison-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class MixedKitError(ValueError):
    """Raised fail-closed when a paid/non-installable kit item or invalid comparison is requested."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_mixed_kit_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _compute_digest(payload: Any) -> str:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class MixedKitSubsetGate:
    """Decide-once mixed-kit item isolator and weighted kit comparator."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_mixed_kit_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._installable: frozenset[str] = frozenset(self.policy["installable_tiers"])
        self._weights: dict[str, float] = {k: float(v) for k, v in self.policy["scoring_weights"].items()}
        self.store_path = Path(store_path) if store_path is not None else None

        self._kits: dict[str, dict[str, Any]] = {}
        self._item_index: dict[tuple[str, str], dict[str, Any]] = {}
        self._scores: dict[str, float] = {}
        self._free_lists: dict[str, tuple[str, ...]] = {}
        self._blocked_lists: dict[str, tuple[str, ...]] = {}
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for kit in self.policy["kits"]:
                self._kits[str(kit["kit_id"])] = dict(kit)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _score_kit(self, kit: dict[str, Any]) -> float:
        metrics = kit.get("metrics", {})
        total = 0.0
        for key, weight in self._weights.items():
            val = metrics.get(key)
            if not isinstance(val, (int, float)) or val < 0.0 or val > 1.0:
                raise MixedKitError(
                    self._reasons["kit_missing_metrics"],
                    code="kit_missing_metrics",
                    details={"kit_id": kit.get("kit_id"), "metric": key},
                )
            total += float(val) * weight
        return round(total, 6)

    def _rebuild_indexes(self) -> None:
        item_index: dict[tuple[str, str], dict[str, Any]] = {}
        scores: dict[str, float] = {}
        free_lists: dict[str, tuple[str, ...]] = {}
        blocked_lists: dict[str, tuple[str, ...]] = {}

        for kit_id, kit in self._kits.items():
            scores[kit_id] = self._score_kit(kit)
            free_ids: list[str] = []
            blocked_ids: list[str] = []
            for item in kit.get("items", []):
                iid = str(item["item_id"])
                item_index[(kit_id, iid)] = dict(item)
                if item["tier"] in self._installable:
                    free_ids.append(iid)
                else:
                    blocked_ids.append(iid)
            free_lists[kit_id] = tuple(sorted(free_ids))
            blocked_lists[kit_id] = tuple(sorted(blocked_ids))

        self._item_index = item_index
        self._scores = scores
        self._free_lists = free_lists
        self._blocked_lists = blocked_lists
        self._digest = _compute_digest([self._kits[k] for k in sorted(self._kits)])

    def authorize_item_install(self, kit_id: str, item_id: str) -> dict[str, Any]:
        """O(1) fail-closed gate verifying an item belongs to the installable permissive subset."""
        if kit_id not in self._kits:
            raise MixedKitError(
                self._reasons["unknown_kit"],
                code="unknown_kit",
                details={"kit_id": kit_id},
            )
        item = self._item_index.get((kit_id, item_id))
        if item is None:
            raise MixedKitError(
                self._reasons["unknown_item"],
                code="unknown_item",
                details={"kit_id": kit_id, "item_id": item_id},
            )
        tier = item["tier"]
        if tier == "paid_commercial":
            raise MixedKitError(
                self._reasons["paid_item_blocked"],
                code="paid_item_blocked",
                details={"kit_id": kit_id, "item_id": item_id, "spdx": item["spdx"]},
            )
        if tier not in self._installable:
            raise MixedKitError(
                self._reasons["design_asset_not_code"],
                code="design_asset_not_code",
                details={"kit_id": kit_id, "item_id": item_id, "tier": tier},
            )
        return {
            "allowed": True,
            "kit_id": kit_id,
            "item_id": item_id,
            "tier": tier,
            "spdx": item["spdx"],
        }

    def compare_kits(self, candidate_kit_id: str, baseline_kit_id: str) -> dict[str, Any]:
        """O(1) deterministic comparison between two registered kits using pre-computed scores."""
        if candidate_kit_id not in self._kits:
            raise MixedKitError(
                self._reasons["unknown_kit"],
                code="unknown_kit",
                details={"kit_id": candidate_kit_id},
            )
        if baseline_kit_id not in self._kits:
            raise MixedKitError(
                self._reasons["unknown_kit"],
                code="unknown_kit",
                details={"kit_id": baseline_kit_id},
            )
        cand_score = self._scores[candidate_kit_id]
        base_score = self._scores[baseline_kit_id]
        winner = candidate_kit_id if cand_score > base_score else baseline_kit_id
        return {
            "candidate_kit_id": candidate_kit_id,
            "baseline_kit_id": baseline_kit_id,
            "candidate_score": cand_score,
            "baseline_score": base_score,
            "delta": round(cand_score - base_score, 6),
            "winner": winner,
            "candidate_free_items": self._free_lists[candidate_kit_id],
            "candidate_blocked_items": self._blocked_lists[candidate_kit_id],
            "baseline_free_items": self._free_lists[baseline_kit_id],
        }

    def record_kit_measurement(
        self,
        *,
        kit_id: str,
        metrics: dict[str, float],
        persist: bool = True,
    ) -> float:
        """Update measured metrics for a kit, recompute its decide-once score, and persist."""
        if kit_id not in self._kits:
            raise MixedKitError(
                self._reasons["unknown_kit"],
                code="unknown_kit",
                details={"kit_id": kit_id},
            )
        updated = dict(self._kits[kit_id])
        updated["metrics"] = dict(metrics)
        score = self._score_kit(updated)
        self._kits[kit_id] = updated
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return score

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "kits": [self._kits[k] for k in sorted(self._kits)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".mixed-kit-", suffix=".tmp")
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
        self._kits = {str(k["kit_id"]): dict(k) for k in payload.get("kits", [])}
        self._rebuild_indexes()
