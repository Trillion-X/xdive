"""Multi-phase security audit methodology comparator & deterministic scanner.

Compares named security audit phase sets defined in open DATA JSON in O(1)
via decide-once frozensets (overlap, unique phases per method, coverage ratio),
runs compiled static rule detectors on target source files, and atomically
persists comparison reports.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "security-audit-phase-comparison.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class AuditPhaseError(ValueError):
    """Raised fail-closed when audit method or target path is invalid."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_audit_phase_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class SecurityAuditPhaseComparator:
    """Decide-once phase comparator and deterministic static security checker."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_audit_phase_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self.store_path = Path(store_path) if store_path is not None else None

        self._methods: dict[str, dict[str, Any]] = {}
        self._phase_sets: dict[str, frozenset[str]] = {}
        self._detectors: tuple[tuple[dict[str, Any], re.Pattern[str]], ...] = ()
        self._reports: dict[str, dict[str, Any]] = {}
        self._revision: int = 0
        self._digest: str = ""

        for mid, mdata in self.policy["methods"].items():
            self._methods[mid] = dict(mdata)
            self._phase_sets[mid] = frozenset(str(p) for p in mdata.get("phases", []))

        compiled: list[tuple[dict[str, Any], re.Pattern[str]]] = []
        for det in self.policy.get("static_detectors", []):
            compiled.append((dict(det), re.compile(str(det["pattern"]))))
        self._detectors = tuple(compiled)

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            self._rebuild_digest()

    @property
    def digest(self) -> str:
        return self._digest

    def _rebuild_digest(self) -> None:
        raw = json.dumps(
            {
                "methods": {k: sorted(v) for k, v in sorted(self._phase_sets.items())},
                "reports": [self._reports[k] for k in sorted(self._reports)],
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def compare_phases(self, candidate_method_id: str, baseline_method_id: str) -> dict[str, Any]:
        """O(1) phase overlap & gap comparison using decide-once frozensets."""
        if candidate_method_id not in self._phase_sets:
            raise AuditPhaseError(
                self._reasons["unknown_method"],
                code="unknown_method",
                details={"method_id": candidate_method_id},
            )
        if baseline_method_id not in self._phase_sets:
            raise AuditPhaseError(
                self._reasons["unknown_method"],
                code="unknown_method",
                details={"method_id": baseline_method_id},
            )
        cand = self._phase_sets[candidate_method_id]
        base = self._phase_sets[baseline_method_id]
        shared = cand & base
        only_in_candidate = cand - base
        only_in_baseline = base - cand
        union = cand | base
        return {
            "candidate_method_id": candidate_method_id,
            "baseline_method_id": baseline_method_id,
            "shared_phases": sorted(shared),
            "candidate_only_phases": sorted(only_in_candidate),
            "baseline_only_phases": sorted(only_in_baseline),
            "jaccard_overlap": round(len(shared) / len(union), 4) if union else 1.0,
            "candidate_phase_count": len(cand),
            "baseline_phase_count": len(base),
        }

    def scan_text(self, text: str, *, method_id: str, file_label: str = "<memory>") -> list[dict[str, Any]]:
        """Run static detectors whose phase is covered by method_id against source text."""
        if method_id not in self._phase_sets:
            raise AuditPhaseError(
                self._reasons["unknown_method"],
                code="unknown_method",
                details={"method_id": method_id},
            )
        covered_phases = self._phase_sets[method_id]
        findings: list[dict[str, Any]] = []
        for det, regex in self._detectors:
            if det["phase"] not in covered_phases:
                continue
            for match in regex.finditer(text):
                line_no = text.count("\n", 0, match.start()) + 1
                findings.append(
                    {
                        "rule_id": det["rule_id"],
                        "phase": det["phase"],
                        "severity": det["severity"],
                        "file": file_label,
                        "line": line_no,
                    }
                )
        return findings

    def audit_directory(
        self,
        target_dir: str | os.PathLike[str],
        *,
        candidate_method_id: str,
        baseline_method_id: str,
        extensions: tuple[str, ...] = (".py", ".mjs", ".ts", ".js"),
        max_files: int = 200,
        report_id: str | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Run both audit methodologies on one repository directory and record the delta."""
        root = Path(target_dir)
        if not root.exists() or not root.is_dir():
            raise AuditPhaseError(
                self._reasons["missing_target_path"],
                code="missing_target_path",
                details={"target_dir": str(root)},
            )
        phase_diff = self.compare_phases(candidate_method_id, baseline_method_id)
        cand_findings: list[dict[str, Any]] = []
        base_findings: list[dict[str, Any]] = []
        scanned = 0
        for path in sorted(root.rglob("*")):
            if scanned >= max_files:
                break
            if not path.is_file() or path.suffix not in extensions:
                continue
            if any(part.startswith(".") or part in ("node_modules", "__pycache__", "target") for part in path.parts):
                continue
            scanned += 1
            rel = str(path.relative_to(root))
            try:
                content = path.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            cand_findings.extend(self.scan_text(content, method_id=candidate_method_id, file_label=rel))
            base_findings.extend(self.scan_text(content, method_id=baseline_method_id, file_label=rel))

        rid = report_id or f"{candidate_method_id}__vs__{baseline_method_id}"
        report = {
            "report_id": rid,
            "files_scanned": scanned,
            "phase_comparison": phase_diff,
            "candidate_finding_count": len(cand_findings),
            "baseline_finding_count": len(base_findings),
            "candidate_findings": cand_findings,
            "baseline_findings": base_findings,
        }
        self._reports[rid] = report
        self._revision += 1
        self._rebuild_digest()
        if persist and self.store_path is not None:
            self.save()
        return report

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "reports": [self._reports[k] for k in sorted(self._reports)],
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".secaudit-", suffix=".tmp")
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
        self._reports = {str(r["report_id"]): dict(r) for r in payload.get("reports", [])}
        self._rebuild_digest()
