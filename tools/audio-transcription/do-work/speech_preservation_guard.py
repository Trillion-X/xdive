"""V46-tl665: Speech, filler, slip, comedic-moment, and natural-pause preservation guard.

Reads protected filler tokens, segment tags, pause-trim tolerance, and allowed/forbidden citation
sources from open DATA in ``read-data/speech-preservation-policy.json``. Evaluates any edit cut
recipe against the source spoken timeline so fillers ("um", "uh", "so"), restarts, slips, funny
moments, breaths, and natural pauses stay intact unless explicitly named by a person-authored row.
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "speech-preservation-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SpeechPreservationError(ValueError):
    """Raised fail-closed when an edit recipe strips unnamed spoken tokens or natural pauses."""

    def __init__(self, message: str, *, violations: list[dict[str, Any]]) -> None:
        super().__init__(message)
        self.violations = violations


def load_speech_preservation_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class TimelineSegment:
    segment_id: str
    kind: str  # "word" | "pause" | "breath"
    text: str
    start_ms: float
    end_ms: float
    tags: tuple[str, ...] = ()

    @property
    def duration_ms(self) -> float:
        return max(0.0, self.end_ms - self.start_ms)


@dataclass(frozen=True)
class CutOperation:
    op_id: str
    start_ms: float
    end_ms: float
    citation_row_id: str = ""
    citation_source: str = ""
    named_segment_ids: tuple[str, ...] = ()
    person_words: str = ""


class SpeechPreservationGuard:
    """Verifies edit cut recipes preserve fillers, slips, comedic moments, and natural pauses."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_speech_preservation_policy(policy_path)
        self._protected_fillers = frozenset(
            t.strip().casefold() for t in self.policy.get("protected_filler_tokens", ())
        )
        self._protected_tags = frozenset(
            t.strip().casefold() for t in self.policy.get("protected_segment_tags", ())
        )
        self._max_pause_trim = float(self.policy.get("max_unapproved_pause_trim_ms", 0.0))
        self._allowed_sources = frozenset(
            s.strip().casefold() for s in self.policy.get("allowed_citation_sources", ())
        )
        self._forbidden_sources = frozenset(
            s.strip().casefold() for s in self.policy.get("forbidden_citation_sources", ())
        )

    def _is_protected(self, seg: TimelineSegment) -> bool:
        if seg.kind in ("pause", "breath"):
            return True
        if seg.text.strip().casefold() in self._protected_fillers:
            return True
        for tag in seg.tags:
            if tag.strip().casefold() in self._protected_tags:
                return True
        # Every spoken word the speaker said is protected unless explicitly named.
        return seg.kind == "word" and bool(seg.text.strip())

    def evaluate_recipe(
        self,
        *,
        timeline: list[TimelineSegment],
        cuts: list[CutOperation],
    ) -> dict[str, Any]:
        """Audit every cut operation against source timeline segments; return structured verdict."""
        violations: list[dict[str, Any]] = []
        approved_cuts = 0

        for cut in cuts:
            src = cut.citation_source.strip().casefold()
            if src in self._forbidden_sources:
                violations.append(
                    {
                        "code": "forbidden_citation_source",
                        "op_id": cut.op_id,
                        "citation_source": cut.citation_source,
                        "message": self.policy["reason_codes"]["forbidden_citation_source"],
                    }
                )
                continue

            has_valid_citation = bool(cut.citation_row_id.strip()) and src in self._allowed_sources
            named_ids = set(cut.named_segment_ids)

            cut_violation_found = False
            for seg in timeline:
                overlap_start = max(cut.start_ms, seg.start_ms)
                overlap_end = min(cut.end_ms, seg.end_ms)
                overlap_ms = overlap_end - overlap_start
                if overlap_ms <= 0.0:
                    continue
                if not self._is_protected(seg):
                    continue

                explicitly_named = has_valid_citation and (seg.segment_id in named_ids)
                if explicitly_named:
                    continue

                if seg.kind in ("pause", "breath"):
                    if overlap_ms > self._max_pause_trim:
                        violations.append(
                            {
                                "code": "unnamed_pause_trim",
                                "op_id": cut.op_id,
                                "segment_id": seg.segment_id,
                                "segment_kind": seg.kind,
                                "trimmed_ms": round(overlap_ms, 2),
                                "message": self.policy["reason_codes"]["unnamed_pause_trim"],
                            }
                        )
                        cut_violation_found = True
                else:
                    violations.append(
                        {
                            "code": "unnamed_speech_cut",
                            "op_id": cut.op_id,
                            "segment_id": seg.segment_id,
                            "text": seg.text,
                            "tags": list(seg.tags),
                            "message": self.policy["reason_codes"]["unnamed_speech_cut"],
                        }
                    )
                    cut_violation_found = True

            if not cut_violation_found:
                approved_cuts += 1

        preserved_segments = [
            s.segment_id
            for s in timeline
            if not any(
                min(c.end_ms, s.end_ms) - max(c.start_ms, s.start_ms) > 0.0
                for c in cuts
            )
        ]

        return {
            "passed": len(violations) == 0,
            "timeline_segments": len(timeline),
            "cuts_evaluated": len(cuts),
            "approved_cuts": approved_cuts,
            "preserved_segment_ids": preserved_segments,
            "violations": violations,
        }

    def enforce_recipe(
        self,
        *,
        timeline: list[TimelineSegment],
        cuts: list[CutOperation],
    ) -> dict[str, Any]:
        verdict = self.evaluate_recipe(timeline=timeline, cuts=cuts)
        if not verdict["passed"]:
            raise SpeechPreservationError(
                verdict["violations"][0]["message"],
                violations=verdict["violations"],
            )
        return verdict
