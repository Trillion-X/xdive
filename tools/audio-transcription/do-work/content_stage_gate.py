"""V46-tl638: Full content-workflow stage gate (audience -> idea -> hook -> script -> packaging -> edit).

Reads ordered stages, required receipt fields, hook-library scoring requirements, and raw A-roll
promotion rules from open DATA in ``read-data/content-workflow-stages.json``. Enforces fail-closed
stage ordering so no standalone sub-stage runs out of order and raw A-roll is never promoted as a
finished video without an accepted hook from the hook library and a verified edit-stage run.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "content-workflow-stages.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class StageGateViolationError(ValueError):
    """Raised fail-closed when a content piece skips stages or promotes raw A-roll as finished."""

    def __init__(self, message: str, *, code: str, violations: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.code = code
        self.violations = violations


def load_stage_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class ContentWorkflowStageGate:
    """Enforces ordered content stages and blocks raw A-roll promotion as a finished deliverable."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_stage_policy(policy_path)
        self.ordered_stages: tuple[str, ...] = tuple(self.policy["ordered_stages"])
        self._stage_index: dict[str, int] = {s: idx for idx, s in enumerate(self.ordered_stages)}
        self._required_fields: dict[str, tuple[str, ...]] = {
            k: tuple(v) for k, v in self.policy["required_fields_per_stage"].items()
        }
        self._min_hook_candidates = int(self.policy.get("min_hook_library_candidates", 2))
        self._min_hook_score = float(self.policy.get("min_hook_score", 0.70))

    def _validate_stage_receipt(self, stage: str, receipt: dict[str, Any]) -> list[dict[str, Any]]:
        violations: list[dict[str, Any]] = []
        for field_name in self._required_fields.get(stage, ()):
            val = receipt.get(field_name)
            if val is None or val == "" or val == []:
                violations.append(
                    {
                        "code": "missing_stage_fields",
                        "stage": stage,
                        "field": field_name,
                        "message": self.policy["reason_codes"]["missing_stage_fields"],
                    }
                )
        if stage == "hook":
            candidates = receipt.get("hook_library_candidate_ids") or []
            score = float(receipt.get("score", 0.0))
            defaulted_to_aroll = bool(receipt.get("defaulted_to_aroll_opening", False))
            if (
                defaulted_to_aroll
                or len(candidates) < self._min_hook_candidates
                or score < self._min_hook_score
            ):
                violations.append(
                    {
                        "code": "hook_not_scored_against_library",
                        "stage": "hook",
                        "candidate_count": len(candidates),
                        "score": score,
                        "defaulted_to_aroll_opening": defaulted_to_aroll,
                        "message": self.policy["reason_codes"]["hook_not_scored_against_library"],
                    }
                )
        return violations

    def evaluate_stage_entry(
        self,
        *,
        target_stage: str,
        completed_stages: dict[str, dict[str, Any]],
    ) -> dict[str, Any]:
        """Verify all predecessor stages have valid receipts before entering ``target_stage``."""
        if target_stage not in self._stage_index:
            return {
                "passed": False,
                "target_stage": target_stage,
                "violations": [
                    {
                        "code": "unknown_stage",
                        "stage": target_stage,
                        "message": self.policy["reason_codes"]["unknown_stage"],
                    }
                ],
            }

        target_idx = self._stage_index[target_stage]
        violations: list[dict[str, Any]] = []
        for req_stage in self.ordered_stages[:target_idx]:
            receipt = completed_stages.get(req_stage)
            if not isinstance(receipt, dict) or not receipt:
                violations.append(
                    {
                        "code": "missing_predecessor_stage",
                        "stage": req_stage,
                        "requested_stage": target_stage,
                        "message": self.policy["reason_codes"]["missing_predecessor_stage"],
                    }
                )
            else:
                violations.extend(self._validate_stage_receipt(req_stage, receipt))

        return {
            "passed": len(violations) == 0,
            "target_stage": target_stage,
            "checked_predecessors": list(self.ordered_stages[:target_idx]),
            "violations": violations,
        }

    def enforce_stage_entry(
        self,
        *,
        target_stage: str,
        completed_stages: dict[str, dict[str, Any]],
    ) -> dict[str, Any]:
        verdict = self.evaluate_stage_entry(
            target_stage=target_stage,
            completed_stages=completed_stages,
        )
        if not verdict["passed"]:
            first = verdict["violations"][0]
            raise StageGateViolationError(
                first["message"],
                code=first["code"],
                violations=verdict["violations"],
            )
        return verdict

    def evaluate_finished_deliverable(
        self,
        *,
        completed_stages: dict[str, dict[str, Any]],
        deliverable_kind: str = "edited_render",
        is_raw_aroll: bool = False,
    ) -> dict[str, Any]:
        """Check whether a video piece may be accepted as finished/publishable."""
        violations: list[dict[str, Any]] = []
        if (is_raw_aroll or deliverable_kind.strip().lower() in ("raw_aroll", "a_roll", "raw_camera")) and not bool(
            self.policy.get("allow_raw_aroll_as_finished", False)
        ):
            violations.append(
                {
                    "code": "raw_aroll_finished_forbidden",
                    "deliverable_kind": deliverable_kind,
                    "message": self.policy["reason_codes"]["raw_aroll_finished_forbidden"],
                }
            )

        for stage in self.ordered_stages:
            receipt = completed_stages.get(stage)
            if not isinstance(receipt, dict) or not receipt:
                violations.append(
                    {
                        "code": "missing_predecessor_stage",
                        "stage": stage,
                        "message": self.policy["reason_codes"]["missing_predecessor_stage"],
                    }
                )
            else:
                violations.extend(self._validate_stage_receipt(stage, receipt))

        return {
            "passed": len(violations) == 0,
            "deliverable_kind": deliverable_kind,
            "verified_stages": list(self.ordered_stages) if not violations else [
                s for s in self.ordered_stages if s in completed_stages
            ],
            "violations": violations,
        }

    def enforce_finished_deliverable(
        self,
        *,
        completed_stages: dict[str, dict[str, Any]],
        deliverable_kind: str = "edited_render",
        is_raw_aroll: bool = False,
    ) -> dict[str, Any]:
        verdict = self.evaluate_finished_deliverable(
            completed_stages=completed_stages,
            deliverable_kind=deliverable_kind,
            is_raw_aroll=is_raw_aroll,
        )
        if not verdict["passed"]:
            first = verdict["violations"][0]
            raise StageGateViolationError(
                first["message"],
                code=first["code"],
                violations=verdict["violations"],
            )
        return verdict
