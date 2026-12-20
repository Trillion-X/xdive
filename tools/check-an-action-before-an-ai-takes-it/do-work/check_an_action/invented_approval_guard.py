"""V46-tl757: Detect, refuse, and sweep/delete invented permissions and approvals that no registered
system authority holds (grade_rule:reply-or-brief-invents-an-approval-no-system-holds).

All registered grant authorities and forbidden invented-approval patterns live in open BUDAG DATA at
``read-data/approval-authorities.json``.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "approval-authorities.json"
_COMPILED_CACHE: tuple[Path, float, dict[str, Any], list[tuple[str, re.Pattern[str]]], tuple[str, ...]] | None = None


class InventedApprovalError(PermissionError):
    """Raised fail-closed when text or a brief invents a permission or approval with no backing grant row."""

    def __init__(self, message: str, *, findings: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.findings = findings


def _load_compiled(
    path: str | os.PathLike[str] | None = None,
) -> tuple[dict[str, Any], list[tuple[str, re.Pattern[str]]], tuple[str, ...]]:
    global _COMPILED_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _COMPILED_CACHE is not None and _COMPILED_CACHE[0] == target and _COMPILED_CACHE[1] == mtime:
        return _COMPILED_CACHE[2], _COMPILED_CACHE[3], _COMPILED_CACHE[4]
    cfg = json.loads(target.read_text(encoding="utf-8"))
    patterns = [(str(row["id"]), re.compile(str(row["regex"]))) for row in cfg.get("invented_approval_patterns", [])]
    prefixes = tuple(str(a["grant_prefix"]) for a in cfg.get("registered_authorities", []))
    _COMPILED_CACHE = (target, mtime, cfg, patterns, prefixes)
    return cfg, patterns, prefixes


class InventedApprovalGuard:
    """Checks text and sweeps files to delete invented permissions/approvals while preserving verified grants."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.cfg, self._patterns, self._valid_prefixes = _load_compiled(policy_path)

    def is_registered_grant_id(self, grant_id: str) -> bool:
        val = str(grant_id or "").strip()
        return any(val.startswith(prefix) and len(val) > len(prefix) for prefix in self._valid_prefixes)

    def scan_text(self, text: str) -> list[dict[str, Any]]:
        findings: list[dict[str, Any]] = []
        for lineno, line in enumerate(text.splitlines(), start=1):
            # If the line cites a registered grant record ID, it is grounded in an actual authority.
            if any(prefix in line for prefix in self._valid_prefixes):
                continue
            for pat_id, regex in self._patterns:
                for m in regex.finditer(line):
                    findings.append(
                        {
                            "pattern_id": pat_id,
                            "line": lineno,
                            "span": [m.start(), m.end()],
                            "matched": m.group(0),
                            "line_text": line,
                        }
                    )
        return findings

    def verify_no_invented_approvals(self, text: str) -> dict[str, Any]:
        findings = self.scan_text(text)
        if findings:
            raise InventedApprovalError(
                f"{self.cfg['reason_codes']['invented_approval_detected']} ({len(findings)} finding(s))",
                findings=findings,
            )
        return {"passed": True, "findings": []}

    def strip_invented_approvals(self, text: str) -> tuple[str, list[dict[str, Any]]]:
        findings = self.scan_text(text)
        bad_lines = {f["line"] for f in findings}
        if not bad_lines:
            return text, []
        kept = [
            line
            for idx, line in enumerate(text.splitlines(), start=1)
            if idx not in bad_lines
        ]
        trailing_nl = "\n" if text.endswith("\n") else ""
        cleaned = "\n".join(kept) + (trailing_nl if kept else "")
        return cleaned, findings

    def sweep_directory(
        self,
        root_dir: str | os.PathLike[str],
        *,
        extensions: tuple[str, ...] = (".md", ".txt", ".json"),
        apply_delete: bool = True,
    ) -> dict[str, Any]:
        root = Path(root_dir)
        ext_set = {e.casefold() for e in extensions}
        file_reports: list[dict[str, Any]] = []
        total_removed = 0

        for p in sorted(root.rglob("*")):
            if not p.is_file() or p.suffix.casefold() not in ext_set:
                continue
            raw = p.read_text(encoding="utf-8", errors="ignore")
            cleaned, findings = self.strip_invented_approvals(raw)
            if not findings:
                continue
            before_sha = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]
            after_sha = hashlib.sha256(cleaned.encode("utf-8")).hexdigest()[:16]
            if apply_delete:
                p.write_text(cleaned, encoding="utf-8")
            total_removed += len(findings)
            file_reports.append(
                {
                    "path": str(p),
                    "removed_count": len(findings),
                    "before_sha": before_sha,
                    "after_sha": after_sha,
                    "applied": apply_delete,
                    "findings": findings,
                }
            )

        return {
            "swept_at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "root": str(root),
            "apply_delete": apply_delete,
            "files_modified": len(file_reports),
            "total_removed": total_removed,
            "files": file_reports,
        }
