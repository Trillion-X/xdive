"""V46-tl777: Single-owner canonical workflow registry and splinter-copy detector/merger.

Reads similarity thresholds, stop-words, canonical job aliases, and fail-closed reason codes from
open DATA in ``read-data/canonical-workflow-registry.json``. Enforces one canonical workflow per
job, refuses splinter copies by exact slug, alias map, normalized intent overlap, or structural
step-sequence overlap, and generates deterministic merge sweep plans with SHA-256 receipts.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "canonical-workflow-registry.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_TOKEN_RE = re.compile(r"[a-z0-9]+")


class SplinterWorkflowError(ValueError):
    """Raised fail-closed when a splinter workflow attempts to duplicate a canonical job owner."""

    def __init__(self, message: str, *, code: str, canonical_id: str, details: dict[str, Any]) -> None:
        super().__init__(message)
        self.code = code
        self.canonical_id = canonical_id
        self.details = details


def load_workflow_registry_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def _norm_slug(raw: str) -> str:
    return "-".join(_TOKEN_RE.findall(raw.casefold()))


def _tokenize(text: str, stop_words: frozenset[str]) -> frozenset[str]:
    return frozenset(tok for tok in _TOKEN_RE.findall(text.casefold()) if len(tok) > 1 and tok not in stop_words)


def _jaccard(a: frozenset[str], b: frozenset[str]) -> float:
    if not a or not b:
        return 0.0
    inter = len(a & b)
    if inter == 0:
        return 0.0
    return inter / float(len(a | b))


@dataclass(frozen=True)
class CanonicalWorkflowSpec:
    workflow_id: str
    job_slug: str
    intent: str
    steps: tuple[str, ...]
    owner_scope: str = "shared"

    @property
    def step_tokens(self) -> frozenset[str]:
        return frozenset(_norm_slug(s) for s in self.steps if s.strip())

    @property
    def fingerprint_sha256(self) -> str:
        payload = json.dumps(
            {
                "workflow_id": self.workflow_id,
                "job_slug": _norm_slug(self.job_slug),
                "steps": [_norm_slug(s) for s in self.steps],
            },
            sort_keys=True,
            separators=(",", ":"),
        )
        return hashlib.sha256(payload.encode("utf-8")).hexdigest()


class SplinterWorkflowGuard:
    """Decide-once canonical job index blocking splinter workflow copies and planning merges."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_workflow_registry_policy(policy_path)
        self._stop_words = frozenset(self.policy.get("stop_words", ()))
        self._aliases: dict[str, str] = {
            _norm_slug(k): _norm_slug(v)
            for k, v in (self.policy.get("canonical_job_aliases") or {}).items()
        }
        self._intent_thresh = float(self.policy.get("intent_similarity_threshold", 0.65))
        self._step_thresh = float(self.policy.get("step_overlap_threshold", 0.70))
        self._canonical_by_slug: dict[str, CanonicalWorkflowSpec] = {}
        self._canonical_by_id: dict[str, CanonicalWorkflowSpec] = {}
        self._intent_index: dict[str, frozenset[str]] = {}
        self._step_index: dict[str, frozenset[str]] = {}

    def resolve_slug(self, job_slug: str) -> str:
        norm = _norm_slug(job_slug)
        return self._aliases.get(norm, norm)

    def register_canonical(self, spec: CanonicalWorkflowSpec) -> dict[str, Any]:
        """Register one canonical job owner; raises SplinterWorkflowError on any duplicate."""
        if not spec.workflow_id.strip() or not spec.job_slug.strip():
            raise SplinterWorkflowError(
                self.policy["reason_codes"]["missing_canonical_id"],
                code="missing_canonical_id",
                canonical_id="",
                details={},
            )
        verdict = self.check_candidate(spec)
        if not verdict["allowed"]:
            raise SplinterWorkflowError(
                verdict["message"],
                code=verdict["code"],
                canonical_id=verdict["canonical_id"],
                details=verdict,
            )
        norm_slug = self.resolve_slug(spec.job_slug)
        self._canonical_by_slug[norm_slug] = spec
        self._canonical_by_id[spec.workflow_id] = spec
        self._intent_index[spec.workflow_id] = _tokenize(spec.intent, self._stop_words)
        self._step_index[spec.workflow_id] = spec.step_tokens
        return {
            "registered": True,
            "workflow_id": spec.workflow_id,
            "canonical_slug": norm_slug,
            "fingerprint_sha256": spec.fingerprint_sha256,
        }

    def check_candidate(self, candidate: CanonicalWorkflowSpec) -> dict[str, Any]:
        """Check whether a candidate workflow is novel or a splinter copy of a canonical owner."""
        raw_slug = _norm_slug(candidate.job_slug)
        resolved = self.resolve_slug(raw_slug)

        # Updating the exact same canonical workflow ID in place is allowed (owner extension).
        if candidate.workflow_id in self._canonical_by_id:
            return {
                "allowed": True,
                "code": "canonical_owner_update",
                "canonical_id": candidate.workflow_id,
                "message": "Updating existing canonical workflow owner in place.",
            }

        if resolved in self._canonical_by_slug:
            owner = self._canonical_by_slug[resolved]
            code = "alias_job_collision" if resolved != raw_slug else "exact_job_collision"
            return {
                "allowed": False,
                "code": code,
                "canonical_id": owner.workflow_id,
                "canonical_slug": resolved,
                "candidate_id": candidate.workflow_id,
                "message": self.policy["reason_codes"][code],
            }

        cand_intent_tokens = _tokenize(candidate.intent, self._stop_words)
        cand_step_tokens = candidate.step_tokens

        for owner_id, owner_spec in self._canonical_by_id.items():
            intent_score = _jaccard(cand_intent_tokens, self._intent_index[owner_id])
            if intent_score >= self._intent_thresh:
                return {
                    "allowed": False,
                    "code": "intent_splinter_detected",
                    "canonical_id": owner_spec.workflow_id,
                    "candidate_id": candidate.workflow_id,
                    "intent_similarity": round(intent_score, 4),
                    "message": self.policy["reason_codes"]["intent_splinter_detected"],
                }
            step_score = _jaccard(cand_step_tokens, self._step_index[owner_id])
            if step_score >= self._step_thresh:
                return {
                    "allowed": False,
                    "code": "step_fingerprint_splinter_detected",
                    "canonical_id": owner_spec.workflow_id,
                    "candidate_id": candidate.workflow_id,
                    "step_overlap": round(step_score, 4),
                    "message": self.policy["reason_codes"]["step_fingerprint_splinter_detected"],
                }

        return {
            "allowed": True,
            "code": "novel_canonical_job",
            "canonical_id": candidate.workflow_id,
            "message": "Candidate introduces a distinct canonical job.",
        }

    def plan_splinter_sweep(self, workflows: list[CanonicalWorkflowSpec]) -> dict[str, Any]:
        """Sweep a catalog of workflows, keeping one canonical owner per job and planning merges."""
        canonical: list[dict[str, Any]] = []
        merges: list[dict[str, Any]] = []
        for spec in workflows:
            verdict = self.check_candidate(spec)
            if verdict["allowed"]:
                reg = self.register_canonical(spec)
                canonical.append(reg)
            else:
                merges.append(
                    {
                        "splinter_id": spec.workflow_id,
                        "merge_into_canonical_id": verdict["canonical_id"],
                        "reason_code": verdict["code"],
                        "splinter_fingerprint_sha256": spec.fingerprint_sha256,
                        "action": "fold_unique_steps_then_retire_splinter",
                    }
                )
        plan_body = {"canonical": canonical, "merges": merges}
        receipt_sha = hashlib.sha256(
            json.dumps(plan_body, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        return {
            "canonical_count": len(canonical),
            "splinter_count": len(merges),
            "canonical": canonical,
            "merges": merges,
            "sweep_receipt_sha256": receipt_sha,
        }
