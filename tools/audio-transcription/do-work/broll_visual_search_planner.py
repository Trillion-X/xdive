"""V46-tl688: B-roll visual-search planner over indexed Files moments.

Indexes visual-search moments from Files (with content hash and byte-range bounds)
into a decide-once inverted tag index, resolves B-roll beat queries in sub-1 ms
without local full-file copies, prevents duplicate moment reuse within one piece,
and blocks unindexed local paths fail-closed.
"""

from __future__ import annotations

import hashlib
import heapq
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "broll-visual-search-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class BrollVisualSearchError(ValueError):
    """Raised fail-closed when B-roll provenance, byte-range bounds, or visual matching fails."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_broll_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class BrollVisualSearchPlanner:
    """Decide-once inverted visual-tag index over Files moments for sub-1 ms B-roll matching."""

    def __init__(
        self,
        moments: list[dict[str, Any]] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_broll_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._weights: dict[str, float] = self.policy["scoring_weights"]
        self._min_score = float(self.policy["min_visual_match_score"])
        self._min_ms = int(self.policy["min_clip_duration_ms"])
        self._max_ms = int(self.policy["max_clip_duration_ms"])
        self._top_k = int(self.policy["top_k_candidates"])

        self._moments: list[dict[str, Any]] = []
        self._tag_sets: list[frozenset[str]] = []
        self._inverted: dict[str, list[int]] = {}
        if moments:
            for m in moments:
                self.index_moment(m)

    @property
    def indexed_count(self) -> int:
        return len(self._moments)

    def index_moment(self, raw: dict[str, Any]) -> dict[str, Any]:
        """Validate Files visual-index provenance & byte-range bounds, then index once."""
        if raw.get("local_file_path") and not self.policy.get("allow_unindexed_local_path", False):
            raise BrollVisualSearchError(
                self._reasons["unindexed_local_path_blocked"],
                code="unindexed_local_path_blocked",
                details={"local_file_path": str(raw["local_file_path"])},
            )
        content_hash = str(raw.get("content_hash") or "").strip()
        if not content_hash:
            raise BrollVisualSearchError(
                self._reasons["missing_content_hash"],
                code="missing_content_hash",
                details={"moment_id": str(raw.get("moment_id") or "")},
            )
        byte_range = raw.get("byte_range")
        if self.policy.get("require_byte_range_streaming", True):
            if not isinstance(byte_range, dict) or int(byte_range.get("end_byte", -1)) <= int(
                byte_range.get("start_byte", 0)
            ):
                raise BrollVisualSearchError(
                    self._reasons["missing_byte_range"],
                    code="missing_byte_range",
                    details={"moment_id": str(raw.get("moment_id") or "")},
                )
        start_ms = int(raw["start_ms"])
        end_ms = int(raw["end_ms"])
        dur_ms = end_ms - start_ms
        if dur_ms < self._min_ms or dur_ms > self._max_ms:
            raise BrollVisualSearchError(
                self._reasons["invalid_moment_window"],
                code="invalid_moment_window",
                details={"duration_ms": dur_ms, "min_ms": self._min_ms, "max_ms": self._max_ms},
            )

        tags = frozenset(str(t).strip().casefold() for t in raw.get("visual_tags", ()) if str(t).strip())
        record = {
            "moment_id": str(raw["moment_id"]).strip(),
            "file_id": str(raw["file_id"]).strip(),
            "content_hash": content_hash,
            "start_ms": start_ms,
            "end_ms": end_ms,
            "duration_ms": dur_ms,
            "byte_range": {
                "start_byte": int(byte_range["start_byte"]),
                "end_byte": int(byte_range["end_byte"]),
            },
            "visual_tags": sorted(tags),
            "visual_confidence": max(0.0, min(1.0, float(raw.get("visual_confidence", 0.8)))),
            "source_origin": "files_visual_index",
        }
        idx = len(self._moments)
        self._moments.append(record)
        self._tag_sets.append(tags)
        for tag in tags:
            self._inverted.setdefault(tag, []).append(idx)
        return record

    def match_beat(
        self,
        *,
        query_tags: list[str],
        target_duration_ms: int = 3000,
        used_moment_ids: set[str] | None = None,
    ) -> dict[str, Any]:
        """Match one B-roll timeline beat against indexed Files moments in sub-1 ms."""
        q_tags = frozenset(str(t).strip().casefold() for t in query_tags if str(t).strip())
        if not q_tags:
            raise BrollVisualSearchError(
                self._reasons["no_matching_broll"],
                code="no_matching_broll",
                details={"query_tags": []},
            )

        # Narrow candidates via inverted postings (intersection first, fallback to union)
        posting_lists = [self._inverted[t] for t in q_tags if t in self._inverted]
        if not posting_lists:
            raise BrollVisualSearchError(
                self._reasons["no_matching_broll"],
                code="no_matching_broll",
                details={"query_tags": sorted(q_tags)},
            )
        posting_lists.sort(key=len)
        candidates: set[int] = set(posting_lists[0])
        for pl in posting_lists[1:]:
            inter = candidates.intersection(pl)
            if inter:
                candidates = inter
            else:
                candidates.update(pl)

        blocked_ids = (
            used_moment_ids
            if (used_moment_ids and self.policy.get("prevent_same_moment_reuse_in_piece", True))
            else set()
        )
        w_tag = self._weights["tag_overlap"]
        w_conf = self._weights["visual_confidence"]
        w_dur = self._weights["duration_fit"]
        q_len = float(len(q_tags))

        scored: list[tuple[float, int]] = []
        for idx in candidates:
            m = self._moments[idx]
            if m["moment_id"] in blocked_ids:
                continue
            overlap = len(q_tags.intersection(self._tag_sets[idx])) / q_len
            dur_diff = abs(m["duration_ms"] - target_duration_ms) / max(float(target_duration_ms), 1.0)
            dur_fit = max(0.0, 1.0 - min(dur_diff, 1.0))
            score = round(w_tag * overlap + w_conf * m["visual_confidence"] + w_dur * dur_fit, 6)
            if score >= self._min_score:
                scored.append((score, idx))

        if not scored:
            raise BrollVisualSearchError(
                self._reasons["no_matching_broll"],
                code="no_matching_broll",
                details={"query_tags": sorted(q_tags)},
            )

        top = heapq.nlargest(self._top_k, scored, key=lambda item: (item[0], -item[1]))
        best_score, best_idx = top[0]
        selected = self._moments[best_idx]
        receipt = hashlib.sha256(
            f"{selected['moment_id']}:{selected['content_hash']}:{best_score:.6f}".encode("utf-8")
        ).hexdigest()
        return {
            "selected_moment": selected,
            "match_score": best_score,
            "stream_mode": "byte_range_only",
            "local_copy_made": False,
            "alternatives": [{"moment_id": self._moments[i]["moment_id"], "score": sc} for sc, i in top[1:]],
            "receipt_sha256": receipt,
        }

    def plan_broll_sequence(self, beats: list[dict[str, Any]]) -> dict[str, Any]:
        """Resolve an entire list of B-roll beats without repeating moments in the same piece."""
        used: set[str] = set()
        resolved: list[dict[str, Any]] = []
        for beat in beats:
            hit = self.match_beat(
                query_tags=list(beat["query_tags"]),
                target_duration_ms=int(beat.get("target_duration_ms", 3000)),
                used_moment_ids=used,
            )
            used.add(hit["selected_moment"]["moment_id"])
            resolved.append(
                {
                    "beat_id": str(beat["beat_id"]),
                    "moment_id": hit["selected_moment"]["moment_id"],
                    "file_id": hit["selected_moment"]["file_id"],
                    "byte_range": hit["selected_moment"]["byte_range"],
                    "start_ms": hit["selected_moment"]["start_ms"],
                    "end_ms": hit["selected_moment"]["end_ms"],
                    "match_score": hit["match_score"],
                }
            )
        return {
            "beat_count": len(resolved),
            "unique_moment_count": len(used),
            "local_copy_made": False,
            "placements": resolved,
        }
