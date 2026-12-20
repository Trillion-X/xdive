"""V46-tl751: Deterministic, hooks-independent verifier ensuring every factual claim cites its concrete
file path + line number, database row ID, and timestamp, and contains zero banned vague nouns.

All banned terms, citation regexes, and reason codes are loaded from open BUDAG DATA in
``read-data/claim-evidence-rules.json`` and pre-compiled once per file mtime.
"""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_RULES_PATH = _TOOL_ROOT / "read-data" / "claim-evidence-rules.json"
_COMPILED_CACHE: tuple[Path, float, dict[str, Any], list[tuple[str, re.Pattern[str]]], dict[str, re.Pattern[str]]] | None = None
_BACKTICK_SPAN_RE = re.compile(r"`[^`]+`")


class UngroundedClaimError(ValueError):
    """Raised fail-closed when a factual claim omits concrete citations or uses banned vague wording."""

    def __init__(self, message: str, *, verdict: dict[str, Any]) -> None:
        super().__init__(message)
        self.verdict = verdict


@dataclass(frozen=True)
class ClaimViolation:
    code: str
    detail: str
    span: tuple[int, int] | None = None


def _load_compiled(
    path: str | os.PathLike[str] | None = None,
) -> tuple[dict[str, Any], list[tuple[str, re.Pattern[str]]], dict[str, re.Pattern[str]]]:
    global _COMPILED_CACHE
    target = Path(path) if path is not None else DEFAULT_RULES_PATH
    mtime = target.stat().st_mtime
    if _COMPILED_CACHE is not None and _COMPILED_CACHE[0] == target and _COMPILED_CACHE[1] == mtime:
        return _COMPILED_CACHE[2], _COMPILED_CACHE[3], _COMPILED_CACHE[4]
    cfg = json.loads(target.read_text(encoding="utf-8"))
    banned_compiled = [
        (term, re.compile(rf"(?<![A-Za-z0-9_-]){re.escape(term)}(?![A-Za-z0-9_-])", re.IGNORECASE))
        for term in cfg.get("banned_vague_terms", [])
    ]
    cit_compiled = {
        name: re.compile(pattern)
        for name, pattern in cfg.get("patterns", {}).items()
    }
    _COMPILED_CACHE = (target, mtime, cfg, banned_compiled, cit_compiled)
    return cfg, banned_compiled, cit_compiled


class ClaimEvidenceVerifier:
    """Verifies replies, receipts, and step-log claims against open BUDAG DATA evidence rules."""

    def __init__(self, *, rules_path: str | os.PathLike[str] | None = None) -> None:
        self._rules_path = rules_path
        self.cfg, self._banned, self._citations = _load_compiled(rules_path)

    def _strip_exempt_spans(self, text: str) -> str:
        if not self.cfg.get("exempt_backtick_code_spans", True):
            return text
        return _BACKTICK_SPAN_RE.sub(lambda m: " " * len(m.group(0)), text)

    def verify(
        self,
        text: str,
        *,
        required_citations: list[str] | tuple[str, ...] | None = None,
    ) -> dict[str, Any]:
        req = tuple(required_citations) if required_citations is not None else tuple(self.cfg.get("required_citations", []))
        prose = self._strip_exempt_spans(text)
        violations: list[dict[str, Any]] = []

        for term, pat in self._banned:
            for m in pat.finditer(prose):
                violations.append(
                    {
                        "code": "vague_term_used",
                        "term": term,
                        "matched": m.group(0),
                        "span": [m.start(), m.end()],
                        "detail": self.cfg["reason_codes"]["vague_term_used"],
                    }
                )

        found_citations: dict[str, list[str]] = {}
        for kind in req:
            pat = self._citations.get(kind)
            matches = pat.findall(text) if pat is not None else []
            found_citations[kind] = matches
            if not matches:
                violations.append(
                    {
                        "code": f"missing_{kind}",
                        "term": kind,
                        "matched": "",
                        "span": None,
                        "detail": self.cfg["reason_codes"].get(f"missing_{kind}", f"Missing {kind} citation."),
                    }
                )

        return {
            "passed": len(violations) == 0,
            "violations": violations,
            "citations": found_citations,
        }

    def enforce(
        self,
        text: str,
        *,
        required_citations: list[str] | tuple[str, ...] | None = None,
    ) -> dict[str, Any]:
        verdict = self.verify(text, required_citations=required_citations)
        if not verdict["passed"]:
            summary = "; ".join(f"{v['code']}({v['term']})" for v in verdict["violations"])
            raise UngroundedClaimError(f"Claim failed evidence check: {summary}", verdict=verdict)
        return verdict
