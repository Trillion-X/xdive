"""V46-tl646: Open-DATA hook library scorer and selection receipt generator.

Loads hook archetypes, scoring weights, minimum library floor (>= 180 hooks), and weak-opener
penalties from ``read-data/hook-library-scoring-policy.json``. Ensures every piece's hook step
actually reads the hook library, scores the recorded opening strictly as one candidate alongside
library hooks (never auto-accepting raw openings), and emits a deterministic SHA-256 selection
receipt.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "hook-library-scoring-policy.json"
_WORD_RE = re.compile(r"[a-z0-9']+")
_NUMBER_RE = re.compile(r"\b\d+(?:\.\d+)?%?\b")
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class HookLibraryError(ValueError):
    """Raised fail-closed when hook-library coverage or scoring requirements fail."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_hook_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class HookRow:
    hook_id: str
    template: str
    archetype: str
    tags: tuple[str, ...] = ()
    teaching_source: str = ""
    source_kind: str = "library"


class HookLibraryScorer:
    """Indexes an open hook library and scores openings + library candidates deterministically."""

    def __init__(
        self,
        library_rows: list[dict[str, Any]] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_hook_policy(policy_path)
        self._min_library_size = int(self.policy["min_library_size"])
        self._min_candidates = int(self.policy["min_candidates_evaluated"])
        self._weights: dict[str, float] = {
            k: float(v) for k, v in self.policy["scoring_weights"].items()
        }
        self._max_words_opt = int(self.policy["max_opening_words_optimal"])
        self._max_words_hard = int(self.policy["max_opening_words_hard_limit"])
        self._max_sec_opt = float(self.policy["max_opening_seconds_optimal"])
        self._min_winning = float(self.policy["min_winning_score"])
        self._weak_openers = tuple(
            s.strip().casefold() for s in self.policy.get("weak_filler_openers", ())
        )
        self._weak_penalty = float(self.policy.get("weak_opener_penalty", 0.25))
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._archetype_terms: dict[str, tuple[str, ...]] = {
            name: tuple(t.casefold() for t in spec.get("signal_terms", ()))
            for name, spec in self.policy["hook_archetypes"].items()
        }
        self._rows: list[HookRow] = []
        self._by_tag: dict[str, list[int]] = {}
        self._by_archetype: dict[str, list[int]] = {}
        self._library_digest = ""
        if library_rows is not None:
            self.load_library(library_rows)

    @property
    def library_size(self) -> int:
        return len(self._rows)

    @property
    def library_digest(self) -> str:
        return self._library_digest

    def load_library(self, rows: list[dict[str, Any]]) -> dict[str, Any]:
        """Decide-once ingest and inverted-index build over the hook library rows."""
        if len(rows) < self._min_library_size:
            raise HookLibraryError(
                self.policy["reason_codes"]["library_too_small"],
                code="library_too_small",
                details={"received": len(rows), "required": self._min_library_size},
            )
        parsed: list[HookRow] = []
        by_tag: dict[str, list[int]] = {}
        by_arch: dict[str, list[int]] = {}
        hasher = hashlib.sha256()

        for idx, raw in enumerate(rows):
            hid = str(raw.get("hook_id") or raw.get("id") or f"hook-{idx}").strip()
            text = str(raw.get("template") or raw.get("text") or "").strip()
            if not text:
                raise HookLibraryError(
                    self.policy["reason_codes"]["empty_candidate_text"],
                    code="empty_candidate_text",
                    details={"hook_id": hid},
                )
            arch = str(raw.get("archetype") or "curiosity_loop").strip().casefold()
            tags = tuple(
                sorted({str(t).strip().casefold() for t in raw.get("tags", ()) if str(t).strip()})
            )
            teaching = str(raw.get("teaching_source") or "").strip()
            row = HookRow(
                hook_id=hid,
                template=text,
                archetype=arch,
                tags=tags,
                teaching_source=teaching,
                source_kind="library",
            )
            parsed.append(row)
            by_arch.setdefault(arch, []).append(idx)
            for tag in tags:
                by_tag.setdefault(tag, []).append(idx)
            hasher.update(f"{hid}|{arch}|{text}\n".encode("utf-8"))

        self._rows = parsed
        self._by_tag = by_tag
        self._by_archetype = by_arch
        self._library_digest = hasher.hexdigest()
        return {
            "library_size": len(self._rows),
            "library_digest": self._library_digest,
            "archetype_count": len(self._by_archetype),
            "indexed_tags": len(self._by_tag),
        }

    def score_candidate(
        self,
        *,
        candidate_id: str,
        text: str,
        topic_terms: tuple[str, ...] = (),
        visual_cue: str = "",
        duration_sec: float | None = None,
        source_kind: str = "library",
        archetype_hint: str = "",
    ) -> dict[str, Any]:
        cleaned = text.strip()
        if not cleaned:
            raise HookLibraryError(
                self.policy["reason_codes"]["empty_candidate_text"],
                code="empty_candidate_text",
                details={"candidate_id": candidate_id},
            )
        lowered = cleaned.casefold()
        words = _WORD_RE.findall(lowered)
        word_set = set(words)
        word_count = len(words)

        # 1. Context lean: topic relevance + concrete specificity (numbers / concrete nouns)
        topic_hits = sum(1 for t in topic_terms if t and t.casefold() in lowered)
        topic_ratio = min(1.0, topic_hits / max(1, len(topic_terms))) if topic_terms else 0.6
        has_number = 1.0 if _NUMBER_RE.search(cleaned) else 0.0
        context_lean = min(1.0, 0.45 + 0.35 * topic_ratio + 0.20 * has_number)

        # 2. Curiosity gap & archetype match
        best_arch = archetype_hint.strip().casefold() or "curiosity_loop"
        best_hits = 0
        for arch, terms in self._archetype_terms.items():
            hits = sum(1 for term in terms if term in lowered)
            if hits > best_hits:
                best_hits = hits
                best_arch = arch
        has_question = 0.2 if "?" in cleaned else 0.0
        curiosity_gap = min(1.0, 0.30 + min(0.55, best_hits * 0.28) + has_question)

        # 3. Visual-verbal alignment
        visual_words = set(_WORD_RE.findall(visual_cue.casefold())) if visual_cue else set()
        if visual_words:
            overlap = len(word_set & visual_words)
            visual_verbal = min(1.0, 0.55 + 0.22 * overlap)
        else:
            visual_verbal = 0.40

        # 4. Stakes / contrast signal
        stakes_terms = self._archetype_terms.get("stakes_warning", ()) + self._archetype_terms.get(
            "contrarian_claim", ()
        )
        stakes_hits = sum(1 for term in stakes_terms if term in lowered)
        stakes_contrast = min(1.0, 0.35 + stakes_hits * 0.30)

        # 5. Tempo & conciseness
        if word_count <= self._max_words_opt:
            tempo = 1.0
        elif word_count <= self._max_words_hard:
            span = max(1, self._max_words_hard - self._max_words_opt)
            tempo = max(0.35, 1.0 - 0.65 * ((word_count - self._max_words_opt) / span))
        else:
            tempo = 0.20
        if duration_sec is not None and duration_sec > self._max_sec_opt:
            tempo = max(0.15, tempo - min(0.40, (duration_sec - self._max_sec_opt) * 0.08))

        raw_score = (
            context_lean * self._weights["context_lean"]
            + curiosity_gap * self._weights["curiosity_gap"]
            + visual_verbal * self._weights["visual_verbal_alignment"]
            + stakes_contrast * self._weights["stakes_contrast"]
            + tempo * self._weights["tempo_conciseness"]
        )

        weak_hits = [w for w in self._weak_openers if lowered.startswith(w) or w in lowered]
        penalty = self._weak_penalty if weak_hits else 0.0
        total = round(max(0.0, min(1.0, raw_score - penalty)), 4)

        return {
            "candidate_id": candidate_id,
            "source_kind": source_kind,
            "archetype": best_arch,
            "text": cleaned,
            "word_count": word_count,
            "weak_opener_hits": weak_hits,
            "dimensions": {
                "context_lean": round(context_lean, 4),
                "curiosity_gap": round(curiosity_gap, 4),
                "visual_verbal_alignment": round(visual_verbal, 4),
                "stakes_contrast": round(stakes_contrast, 4),
                "tempo_conciseness": round(tempo, 4),
            },
            "score": total,
        }

    def select_library_candidates(
        self,
        *,
        topic_tags: list[str] | tuple[str, ...] = (),
        limit: int = 8,
    ) -> list[HookRow]:
        if len(self._rows) < self._min_library_size:
            raise HookLibraryError(
                self.policy["reason_codes"]["library_too_small"],
                code="library_too_small",
                details={"received": len(self._rows), "required": self._min_library_size},
            )
        selected_indices: list[int] = []
        seen: set[int] = set()
        for tag in topic_tags:
            for idx in self._by_tag.get(tag.strip().casefold(), ()):
                if idx not in seen:
                    seen.add(idx)
                    selected_indices.append(idx)
                if len(selected_indices) >= limit:
                    break
            if len(selected_indices) >= limit:
                break

        # Round-robin across archetypes to guarantee diverse library coverage
        if len(selected_indices) < limit:
            arch_lists = list(self._by_archetype.values())
            cursor = 0
            while len(selected_indices) < limit and arch_lists:
                progressed = False
                for idxs in arch_lists:
                    if cursor < len(idxs):
                        idx = idxs[cursor]
                        if idx not in seen:
                            seen.add(idx)
                            selected_indices.append(idx)
                        progressed = True
                        if len(selected_indices) >= limit:
                            break
                if not progressed:
                    break
                cursor += 1

        return [self._rows[i] for i in selected_indices[:limit]]

    def score_opening_against_library(
        self,
        *,
        piece_id: str,
        recorded_opening: str,
        topic_terms: list[str] | tuple[str, ...] = (),
        topic_tags: list[str] | tuple[str, ...] = (),
        visual_cue: str = "",
        opening_duration_sec: float | None = None,
        candidate_limit: int = 8,
        made_by: dict[str, str] | None = None,
        auto_accept_opening: bool = False,
    ) -> dict[str, Any]:
        if auto_accept_opening and not bool(self.policy["allow_unscored_opening_auto_accept"]):
            raise HookLibraryError(
                self.policy["reason_codes"]["opening_not_scored"],
                code="opening_not_scored",
                details={"piece_id": piece_id},
            )
        actor = made_by or {"actor_id": "actor:system", "actor_kind": "system"}
        if actor.get("actor_kind") not in self._allowed_actors:
            raise HookLibraryError(
                self.policy["reason_codes"]["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor.get("actor_kind")},
            )

        lib_picks = self.select_library_candidates(
            topic_tags=topic_tags, limit=max(candidate_limit, self._min_candidates)
        )
        if len(lib_picks) < self._min_candidates:
            raise HookLibraryError(
                self.policy["reason_codes"]["insufficient_candidates"],
                code="insufficient_candidates",
                details={"evaluated": len(lib_picks), "required": self._min_candidates},
            )

        terms_tuple = tuple(str(t).strip() for t in topic_terms if str(t).strip())
        scored: list[dict[str, Any]] = [
            self.score_candidate(
                candidate_id="recorded-opening",
                text=recorded_opening,
                topic_terms=terms_tuple,
                visual_cue=visual_cue,
                duration_sec=opening_duration_sec,
                source_kind="recorded_opening",
            )
        ]
        for row in lib_picks:
            scored.append(
                self.score_candidate(
                    candidate_id=row.hook_id,
                    text=row.template,
                    topic_terms=terms_tuple,
                    visual_cue=visual_cue,
                    source_kind="library",
                    archetype_hint=row.archetype,
                )
            )

        scored.sort(key=lambda c: (-c["score"], c["source_kind"] != "library", c["candidate_id"]))
        winner = scored[0]
        if winner["score"] < self._min_winning:
            raise HookLibraryError(
                self.policy["reason_codes"]["below_min_winning_score"],
                code="below_min_winning_score",
                details={"best_score": winner["score"], "required": self._min_winning},
            )

        opening_rank = next(
            i + 1 for i, c in enumerate(scored) if c["candidate_id"] == "recorded-opening"
        )
        receipt_body = json.dumps(
            {
                "piece_id": piece_id,
                "library_size": len(self._rows),
                "library_digest": self._library_digest,
                "winner_id": winner["candidate_id"],
                "winner_score": winner["score"],
                "opening_rank": opening_rank,
            },
            sort_keys=True,
        )
        receipt_sha256 = hashlib.sha256(receipt_body.encode("utf-8")).hexdigest()

        return {
            "passed": True,
            "piece_id": piece_id,
            "library_size_read": len(self._rows),
            "library_digest": self._library_digest,
            "candidates_evaluated": len(scored),
            "chosen_hook": winner,
            "recorded_opening_rank": opening_rank,
            "ranked_candidates": scored,
            "made_by": actor,
            "receipt_sha256": receipt_sha256,
        }
