"""Generic skill-rule diff comparator and gap-only merger.

Compares external permissive skill rule sets against locked local owner
baseline rules using decide-once normalized signature sets, merges strictly
verified non-duplicate gaps, blocks non-permissive sources and locked-rule
conflicts fail-closed, and persists deterministic merge receipts atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "taste-skill-rule-diff-ledger.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class RuleGapMergeError(ValueError):
    """Raised fail-closed on licence failure, locked-rule conflict, or invalid signature."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_rule_diff_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _norm_sig(sig: str) -> str:
    return " ".join(sig.strip().casefold().split())


class SkillRuleGapMerger:
    """Decide-once rule-signature set comparator and gap-only merger."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_rule_diff_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._permissive: frozenset[str] = frozenset(self.policy["permissive_spdx_ids"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._baseline_by_sig: dict[str, dict[str, Any]] = {}
        self._locked_sigs: frozenset[str] = frozenset()
        self._merged_gaps: dict[str, dict[str, Any]] = {}
        self._skipped_duplicates: list[dict[str, str]] = []
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for item in self.policy["baseline_rules"]:
                sig = _norm_sig(str(item["signature"]))
                self._baseline_by_sig[sig] = dict(item, signature=sig)
            self._rebuild_baseline_index()

    @property
    def digest(self) -> str:
        return self._digest

    def _rebuild_baseline_index(self) -> None:
        self._locked_sigs = frozenset(
            sig for sig, rec in self._baseline_by_sig.items() if bool(rec.get("locked", False))
        )
        self._recompute_digest()

    def _recompute_digest(self) -> None:
        raw = json.dumps(
            {
                "baseline": [self._baseline_by_sig[k] for k in sorted(self._baseline_by_sig)],
                "merged_gaps": [self._merged_gaps[k] for k in sorted(self._merged_gaps)],
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def compare_source(self, source: dict[str, Any]) -> dict[str, Any]:
        """Classify a candidate source's rules into novel gaps vs duplicates (O(R) set checks)."""
        source_id = str(source["source_id"])
        spdx = str(source.get("spdx_licence", "")).strip()
        if spdx not in self._permissive:
            raise RuleGapMergeError(
                self._reasons["non_permissive_source"],
                code="non_permissive_source",
                details={"source_id": source_id, "spdx_licence": spdx},
            )

        gaps: list[dict[str, Any]] = []
        duplicates: list[str] = []
        seen_local: set[str] = set()

        for rule in source.get("rules", ()):
            sig = _norm_sig(str(rule.get("signature", "")))
            if not sig:
                raise RuleGapMergeError(
                    self._reasons["empty_rule_signature"],
                    code="empty_rule_signature",
                    details={"source_id": source_id},
                )
            if bool(rule.get("contradicts_baseline", False)) and sig in self._locked_sigs:
                raise RuleGapMergeError(
                    self._reasons["conflicting_rule_directive"],
                    code="conflicting_rule_directive",
                    details={"source_id": source_id, "signature": sig},
                )
            if sig in self._baseline_by_sig or sig in self._merged_gaps or sig in seen_local:
                duplicates.append(sig)
                continue
            seen_local.add(sig)
            gaps.append(
                {
                    "signature": sig,
                    "source_id": source_id,
                    "repo": str(source.get("repo", "")),
                    "spdx_licence": spdx,
                    "summary": str(rule.get("summary", "")),
                }
            )

        return {
            "source_id": source_id,
            "spdx_licence": spdx,
            "gap_count": len(gaps),
            "duplicate_count": len(duplicates),
            "gaps": gaps,
            "duplicates": duplicates,
        }

    def merge_all_policy_sources(self, *, persist: bool = True) -> dict[str, Any]:
        """Compare all configured candidate sources and merge only non-duplicate gaps."""
        per_source: list[dict[str, Any]] = []
        newly_merged = 0
        duplicates_skipped = 0

        for src in self.policy["candidate_sources"]:
            diff = self.compare_source(src)
            per_source.append(
                {
                    "source_id": diff["source_id"],
                    "gap_count": diff["gap_count"],
                    "duplicate_count": diff["duplicate_count"],
                }
            )
            for gap in diff["gaps"]:
                self._merged_gaps[gap["signature"]] = gap
                newly_merged += 1
            for dup_sig in diff["duplicates"]:
                self._skipped_duplicates.append(
                    {"source_id": diff["source_id"], "signature": dup_sig}
                )
                duplicates_skipped += 1

        self._recompute_digest()
        if persist and self.store_path is not None:
            self.save()
        return {
            "baseline_count": len(self._baseline_by_sig),
            "merged_gap_count": len(self._merged_gaps),
            "newly_merged_count": newly_merged,
            "duplicates_skipped_count": duplicates_skipped,
            "sources_evaluated": len(per_source),
            "per_source": per_source,
            "digest": self._digest,
        }

    def has_rule(self, signature: str) -> bool:
        sig = _norm_sig(signature)
        return sig in self._baseline_by_sig or sig in self._merged_gaps

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "baseline_rules": [self._baseline_by_sig[k] for k in sorted(self._baseline_by_sig)],
            "merged_gaps": [self._merged_gaps[k] for k in sorted(self._merged_gaps)],
            "skipped_duplicates": self._skipped_duplicates,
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
        self._baseline_by_sig = {
            _norm_sig(str(r["signature"])): dict(r) for r in raw["baseline_rules"]
        }
        self._merged_gaps = {
            _norm_sig(str(r["signature"])): dict(r) for r in raw["merged_gaps"]
        }
        self._skipped_duplicates = list(raw.get("skipped_duplicates", []))
        self._rebuild_baseline_index()
