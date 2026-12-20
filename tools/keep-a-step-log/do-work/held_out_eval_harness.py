"""Leak-free held-out evaluation harness & adapter loop.

Partitions benchmark fixtures into disjoint tune and held_out sets using
content-hash overlap detection. Fails closed if any tuning step touches a
held_out case, scores candidate loadouts strictly on untouched held_out cases,
and persists tamper-evident evaluation receipts atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any, Callable

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "held-out-eval-harness-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class EvalLeakageError(ValueError):
    """Raised fail-closed on held-out leakage, hash overlap, or invalid evaluation split."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_eval_harness_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _case_content_hash(prompt_summary: str, expected_label: str) -> str:
    norm = f"{prompt_summary.strip().casefold()}|{expected_label.strip().casefold()}"
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()


class HeldOutEvalHarness:
    """Decide-once split guard and held-out benchmark runner."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_eval_harness_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_splits: frozenset[str] = frozenset(self.policy["allowed_splits"])
        self._min_held_out: int = int(self.policy["min_held_out_cases"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._cases: dict[str, dict[str, Any]] = {}
        self._tune_ids: frozenset[str] = frozenset()
        self._held_out_ids: frozenset[str] = frozenset()
        self._tune_hashes: frozenset[str] = frozenset()
        self._held_out_hashes: frozenset[str] = frozenset()
        self._runs: list[dict[str, Any]] = []
        self._revision: int = 0
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for item in self.policy["seed_cases"]:
                self._insert_case(item)
            self._rebuild_indexes()

    @property
    def digest(self) -> str:
        return self._digest

    def _insert_case(self, item: dict[str, Any]) -> dict[str, Any]:
        cid = str(item["case_id"])
        split = str(item["split"])
        if split not in self._allowed_splits:
            raise EvalLeakageError(
                self._reasons["invalid_split"],
                code="invalid_split",
                details={"case_id": cid, "split": split},
            )
        if cid in self._cases:
            raise EvalLeakageError(
                self._reasons["duplicate_case_id"],
                code="duplicate_case_id",
                details={"case_id": cid},
            )
        chash = _case_content_hash(str(item["prompt_summary"]), str(item["expected_label"]))
        if split == "held_out" and chash in self._tune_hashes:
            raise EvalLeakageError(
                self._reasons["content_hash_overlap"],
                code="content_hash_overlap",
                details={"case_id": cid, "content_hash": chash},
            )
        if split == "tune" and chash in self._held_out_hashes:
            raise EvalLeakageError(
                self._reasons["content_hash_overlap"],
                code="content_hash_overlap",
                details={"case_id": cid, "content_hash": chash},
            )
        rec = {
            "case_id": cid,
            "split": split,
            "prompt_summary": str(item["prompt_summary"]),
            "expected_label": str(item["expected_label"]),
            "content_hash": chash,
        }
        self._cases[cid] = rec
        return rec

    def _rebuild_indexes(self) -> None:
        tune_ids: set[str] = set()
        held_ids: set[str] = set()
        tune_hashes: set[str] = set()
        held_hashes: set[str] = set()

        for cid, rec in self._cases.items():
            if rec["split"] == "tune":
                tune_ids.add(cid)
                tune_hashes.add(rec["content_hash"])
            else:
                held_ids.add(cid)
                held_hashes.add(rec["content_hash"])

        overlap = tune_hashes & held_hashes
        if overlap:
            raise EvalLeakageError(
                self._reasons["content_hash_overlap"],
                code="content_hash_overlap",
                details={"overlap_count": len(overlap)},
            )

        self._tune_ids = frozenset(tune_ids)
        self._held_out_ids = frozenset(held_ids)
        self._tune_hashes = frozenset(tune_hashes)
        self._held_out_hashes = frozenset(held_hashes)
        self._recompute_full_digest()

    def _recompute_full_digest(self) -> None:
        h = hashlib.sha256()
        h.update(
            json.dumps(
                [self._cases[k] for k in sorted(self._cases)],
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        )
        for run in self._runs:
            h.update(b"\n")
            h.update(json.dumps(run, sort_keys=True, separators=(",", ":")).encode("utf-8"))
        self._hash_chain = h
        self._digest = h.hexdigest()

    def _append_run_to_digest(self, receipt: dict[str, Any]) -> None:
        self._hash_chain.update(b"\n")
        self._hash_chain.update(json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8"))
        self._digest = self._hash_chain.hexdigest()

    def register_case(
        self,
        *,
        case_id: str,
        split: str,
        prompt_summary: str,
        expected_label: str,
        persist: bool = True,
    ) -> dict[str, Any]:
        rec = self._insert_case(
            {
                "case_id": case_id,
                "split": split,
                "prompt_summary": prompt_summary,
                "expected_label": expected_label,
            }
        )
        self._revision += 1
        self._rebuild_indexes()
        if persist and self.store_path is not None:
            self.save()
        return rec

    def authorize_tuning_access(self, case_ids: list[str] | tuple[str, ...]) -> dict[str, Any]:
        """O(k) fail-closed guard ensuring a tuning step never sees a held_out case."""
        for cid in case_ids:
            if cid in self._held_out_ids:
                raise EvalLeakageError(
                    self._reasons["held_out_leakage_blocked"],
                    code="held_out_leakage_blocked",
                    details={"case_id": cid},
                )
            if cid not in self._tune_ids:
                raise EvalLeakageError(
                    self._reasons["unknown_case"],
                    code="unknown_case",
                    details={"case_id": cid},
                )
        return {"allowed": True, "split": "tune", "case_count": len(case_ids)}

    def evaluate_held_out(
        self,
        *,
        loadout_id: str,
        predictor: Callable[[dict[str, Any]], str],
        case_ids: list[str] | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Evaluate a candidate loadout exclusively on untouched held_out fixtures."""
        target_ids = sorted(self._held_out_ids) if case_ids is None else list(case_ids)
        for cid in target_ids:
            if cid in self._tune_ids:
                raise EvalLeakageError(
                    self._reasons["non_held_out_in_final_eval"],
                    code="non_held_out_in_final_eval",
                    details={"case_id": cid},
                )
            if cid not in self._held_out_ids:
                raise EvalLeakageError(
                    self._reasons["unknown_case"],
                    code="unknown_case",
                    details={"case_id": cid},
                )
        if len(target_ids) < self._min_held_out:
            raise EvalLeakageError(
                self._reasons["insufficient_held_out_cases"],
                code="insufficient_held_out_cases",
                details={"provided": len(target_ids), "required": self._min_held_out},
            )

        passed = 0
        results: list[dict[str, Any]] = []
        for cid in target_ids:
            case = self._cases[cid]
            pred = str(predictor(dict(case)))
            ok = pred == case["expected_label"]
            if ok:
                passed += 1
            results.append({"case_id": cid, "expected": case["expected_label"], "predicted": pred, "passed": ok})

        pass_rate = round(passed / len(target_ids), 6)
        receipt = {
            "loadout_id": loadout_id,
            "split": "held_out",
            "total_cases": len(target_ids),
            "passed_cases": passed,
            "pass_rate": pass_rate,
            "results": results,
        }
        self._runs.append(receipt)
        self._revision += 1
        self._append_run_to_digest(receipt)
        if persist and self.store_path is not None:
            self.save()
        return receipt

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "cases": [self._cases[k] for k in sorted(self._cases)],
            "runs": self._runs,
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".evalhar-", suffix=".tmp")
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
        self._cases = {}
        self._tune_hashes = frozenset()
        self._held_out_hashes = frozenset()
        for item in payload.get("cases", []):
            self._insert_case(item)
        self._runs = list(payload.get("runs", []))
        self._rebuild_indexes()
