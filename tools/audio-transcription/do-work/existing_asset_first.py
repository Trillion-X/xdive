"""V46-tl680: Existing-asset-first resolver and library filing ledger.

Indexes existing library rows (sound effects, music tracks, motion templates, B-roll clips,
graphics) from open DATA and enforces reuse before net-new generation. Any net-new or archive-
extracted asset must be filed back into the library with SHA-256 deduplication and provenance.
"""

from __future__ import annotations

import hashlib
import heapq
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "existing-asset-first-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class AssetReuseViolationError(ValueError):
    """Raised fail-closed when an edit tries to generate a new asset despite an existing match."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_asset_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class ExistingAssetFirstResolver:
    """Decide-once inverted index over kept assets that enforces reuse-first and filing-on-create."""

    def __init__(
        self,
        initial_assets: list[dict[str, Any]] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_asset_policy(policy_path)
        self._kinds: dict[str, dict[str, Any]] = self.policy["asset_kinds"]
        self._required_filing = tuple(self.policy["required_filing_fields"])
        self._allowed_overrides = frozenset(self.policy["allowed_override_sources"])
        self._reasons: dict[str, str] = self.policy["reason_codes"]

        self._assets: list[dict[str, Any]] = []
        self._by_id: dict[str, int] = {}
        self._by_hash: dict[str, str] = {}
        # Inverted index: (kind, tag) -> list[asset_index]
        self._inverted: dict[tuple[str, str], list[int]] = {}
        self._by_kind: dict[str, list[int]] = {}
        if initial_assets:
            for item in initial_assets:
                self._index_asset(item, allow_duplicate_hash=True)

    @property
    def total_assets(self) -> int:
        return len(self._assets)

    def count_by_kind(self) -> dict[str, int]:
        return {k: len(v) for k, v in self._by_kind.items()}

    def _index_asset(self, raw: dict[str, Any], *, allow_duplicate_hash: bool = False) -> dict[str, Any]:
        kind = str(raw.get("kind") or "").strip().casefold()
        if kind not in self._kinds:
            raise AssetReuseViolationError(
                self._reasons["unknown_asset_kind"],
                code="unknown_asset_kind",
                details={"kind": kind},
            )
        aid = str(raw.get("asset_id") or "").strip()
        sha = str(raw.get("content_sha256") or "").strip().casefold()
        prov = str(raw.get("source_provenance") or "").strip()
        tags = tuple(
            sorted({str(t).strip().casefold() for t in raw.get("tags", ()) if str(t).strip()})
        )
        if not aid or not sha or not prov or not tags:
            raise AssetReuseViolationError(
                self._reasons["unfiled_new_asset"],
                code="unfiled_new_asset",
                details={"asset_id": aid, "missing_fields": True},
            )
        if not allow_duplicate_hash and sha in self._by_hash:
            raise AssetReuseViolationError(
                self._reasons["duplicate_content_hash"],
                code="duplicate_content_hash",
                details={"existing_asset_id": self._by_hash[sha], "content_sha256": sha},
            )

        record = {
            "asset_id": aid,
            "kind": kind,
            "tags": list(tags),
            "duration_sec": float(raw.get("duration_sec", 0.0)),
            "content_sha256": sha,
            "source_provenance": prov,
            "made_by": raw.get("made_by") or {"actor_id": "actor:system", "actor_kind": "system"},
        }
        idx = len(self._assets)
        self._assets.append(record)
        self._by_id[aid] = idx
        self._by_hash[sha] = aid
        self._by_kind.setdefault(kind, []).append(idx)
        for tag in tags:
            self._inverted.setdefault((kind, tag), []).append(idx)
        return record

    def search_existing(
        self,
        *,
        kind: str,
        tags: list[str] | tuple[str, ...],
        target_duration_sec: float | None = None,
        limit: int = 5,
    ) -> list[dict[str, Any]]:
        kind_key = kind.strip().casefold()
        if kind_key not in self._kinds:
            raise AssetReuseViolationError(
                self._reasons["unknown_asset_kind"],
                code="unknown_asset_kind",
                details={"kind": kind},
            )
        query_tags = tuple({str(t).strip().casefold() for t in tags if str(t).strip()})
        if not query_tags:
            return []

        hit_counts: dict[int, int] = {}
        postings = [self._inverted.get((kind_key, qt), ()) for qt in query_tags]
        # Fast-path: if there is an intersection of all query tags, only full-match candidates can reach top scores
        if len(postings) >= 2:
            postings.sort(key=len)
            if postings[0]:
                common = set(postings[0])
                for p in postings[1:]:
                    common.intersection_update(p)
                    if not common:
                        break
                if len(common) >= limit:
                    q_len_int = len(query_tags)
                    hit_counts = {idx: q_len_int for idx in common}

        if not hit_counts:
            for p in postings:
                for idx in p:
                    hit_counts[idx] = hit_counts.get(idx, 0) + 1

        max_dur_diff = float(self._kinds[kind_key]["max_duration_diff_sec"])
        inv_dur = 1.0 / max(0.001, max_dur_diff)
        q_len = float(len(query_tags))
        assets = self._assets
        scored: list[tuple[float, str, int]] = []
        for idx, overlap in hit_counts.items():
            asset = assets[idx]
            union = q_len + len(asset["tags"]) - overlap
            score = 0.65 * (overlap / q_len) + 0.35 * (overlap / max(1.0, union))
            if target_duration_sec is not None:
                dur = asset["duration_sec"]
                if dur > 0.0:
                    diff = abs(dur - target_duration_sec)
                    if diff <= max_dur_diff:
                        score = min(1.0, score + 0.15 * (1.0 - diff * inv_dur))
                    else:
                        score = max(0.0, score - 0.20)
            scored.append((round(score, 4), asset["asset_id"], idx))

        top = heapq.nsmallest(limit, scored, key=lambda item: (-item[0], item[1]))
        return [
            {
                "asset_id": aid,
                "kind": assets[idx]["kind"],
                "score": score,
                "tags": assets[idx]["tags"],
                "duration_sec": assets[idx]["duration_sec"],
                "source_provenance": assets[idx]["source_provenance"],
            }
            for score, aid, idx in top
        ]

    def resolve_asset_request(
        self,
        *,
        kind: str,
        tags: list[str] | tuple[str, ...],
        target_duration_sec: float | None = None,
        request_new_creation: bool = False,
        override: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        kind_key = kind.strip().casefold()
        matches = self.search_existing(
            kind=kind_key,
            tags=tags,
            target_duration_sec=target_duration_sec,
            limit=5,
        )
        min_score = float(self._kinds[kind_key]["min_reuse_score"])
        qualifying = [m for m in matches if m["score"] >= min_score]

        if qualifying:
            if request_new_creation:
                if override is None:
                    raise AssetReuseViolationError(
                        self._reasons["existing_asset_must_be_reused"],
                        code="existing_asset_must_be_reused",
                        details={"best_match": qualifying[0], "match_count": len(qualifying)},
                    )
                if override.get("source") not in self._allowed_overrides or not str(
                    override.get("citation_id") or ""
                ).strip():
                    raise AssetReuseViolationError(
                        self._reasons["invalid_override_source"],
                        code="invalid_override_source",
                        details={"override": override},
                    )
                return {
                    "decision": "create_new_with_override",
                    "override": dict(override),
                    "existing_matches": qualifying,
                    "must_file_into_library": bool(self.policy["require_filing_on_new_asset"]),
                }
            return {
                "decision": "reuse_existing",
                "selected_asset": qualifying[0],
                "existing_matches": qualifying,
                "must_file_into_library": False,
            }

        return {
            "decision": "create_new_allowed",
            "selected_asset": None,
            "existing_matches": matches,
            "must_file_into_library": bool(self.policy["require_filing_on_new_asset"]),
        }

    def register_new_asset(self, asset: dict[str, Any]) -> dict[str, Any]:
        """File a net-new or archive-extracted asset into the library with SHA-256 receipt."""
        filed = self._index_asset(asset, allow_duplicate_hash=False)
        receipt = hashlib.sha256(
            json.dumps(filed, sort_keys=True).encode("utf-8")
        ).hexdigest()
        return {
            "filed": True,
            "asset": filed,
            "library_total": len(self._assets),
            "receipt_sha256": receipt,
        }

    def save_library(self, path: str | os.PathLike[str]) -> Path:
        out = Path(path)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps({"assets": self._assets}, indent=2), encoding="utf-8")
        return out

    @classmethod
    def load_saved_library(
        cls,
        path: str | os.PathLike[str],
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> ExistingAssetFirstResolver:
        payload = json.loads(Path(path).read_text(encoding="utf-8"))
        return cls(initial_assets=payload.get("assets", []), policy_path=policy_path)
