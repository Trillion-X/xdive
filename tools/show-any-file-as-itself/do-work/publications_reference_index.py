"""V71: Unified publications, design-reference, and PDF archive index.

Unifies publications, design references, and PDF archives into one searchable
decide-once inverted token/kind/tag index with atomic JSON persistence and a
fail-closed source-confirmation gate preventing unconfirmed OG-only leads from
being promoted without primary verification evidence.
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
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "publications-reference-index-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_TOKEN_RE = re.compile(r"[a-z0-9]+")


class PublicationsIndexError(ValueError):
    """Raised fail-closed when index ingestion, promotion, or query contracts fail."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_index_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _tokenize(text: str) -> set[str]:
    return set(_TOKEN_RE.findall(text.casefold()))


def _compute_digest(rows: list[dict[str, Any]]) -> str:
    raw = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class PublicationsReferenceIndex:
    """Decide-once unified index across publications, design references, and PDF archives."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_index_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._allowed_kinds = frozenset(self.policy["allowed_corpus_kinds"])
        self._allowed_statuses = frozenset(self.policy["allowed_source_statuses"])
        self._default_limit = int(self.policy["default_limit"])
        self._max_limit = int(self.policy["max_limit"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._entries_by_id: dict[str, dict[str, Any]] = {}
        self._ordered: tuple[dict[str, Any], ...] = ()
        self._by_kind: dict[str, tuple[dict[str, Any], ...]] = {
            k: () for k in self.policy["allowed_corpus_kinds"]
        }
        self._by_kind_ids: dict[str, frozenset[str]] = {
            k: frozenset() for k in self.policy["allowed_corpus_kinds"]
        }
        self._confirmed_ids: frozenset[str] = frozenset()
        self._by_token: dict[str, frozenset[str]] = {}
        self._by_tag: dict[str, frozenset[str]] = {}
        self._kind_counts: dict[str, int] = {
            k: 0 for k in self.policy["allowed_corpus_kinds"]
        }
        self._digest: str = ""
        self._revision: int = 0

        if self.store_path is not None and self.store_path.exists():
            self.load()
        else:
            for row in self.policy.get("seed_entries", []):
                norm = self._validate_entry(row)
                self._entries_by_id[norm["entry_id"]] = norm
            self._rebuild_index()

    @property
    def digest(self) -> str:
        return self._digest

    @property
    def entry_count(self) -> int:
        return len(self._ordered)

    def _validate_entry(self, entry: dict[str, Any], *, allow_existing: bool = False) -> dict[str, Any]:
        eid = str(entry.get("entry_id") or "").strip()
        if not eid or (not allow_existing and eid in self._entries_by_id):
            raise PublicationsIndexError(
                self._reasons["duplicate_entry_id"],
                code="duplicate_entry_id",
                details={"entry_id": eid},
            )
        title = str(entry.get("title") or "").strip()
        if not title:
            raise PublicationsIndexError(
                self._reasons["empty_title"],
                code="empty_title",
                details={"entry_id": eid},
            )
        kind = str(entry.get("corpus_kind") or "").strip()
        if kind not in self._allowed_kinds:
            raise PublicationsIndexError(
                self._reasons["unknown_corpus_kind"],
                code="unknown_corpus_kind",
                details={"entry_id": eid, "corpus_kind": kind},
            )
        status = str(entry.get("source_status") or "unconfirmed_og_only").strip()
        if status not in self._allowed_statuses:
            raise PublicationsIndexError(
                self._reasons["unknown_source_status"],
                code="unknown_source_status",
                details={"entry_id": eid, "source_status": status},
            )
        tags = sorted({str(t).strip().casefold() for t in (entry.get("tags") or []) if str(t).strip()})
        return {
            "entry_id": eid,
            "title": title,
            "corpus_kind": kind,
            "source_url": str(entry.get("source_url") or "").strip(),
            "source_status": status,
            "licence_status": str(entry.get("licence_status") or "unverified").strip(),
            "verification_ref": str(entry.get("verification_ref") or "").strip(),
            "tags": tags,
            "notes": str(entry.get("notes") or "").strip(),
        }

    def _rebuild_index(self) -> None:
        ordered = sorted(self._entries_by_id.values(), key=lambda x: x["entry_id"])
        self._ordered = tuple(ordered)
        by_kind: dict[str, list[dict[str, Any]]] = {
            k: [] for k in self.policy["allowed_corpus_kinds"]
        }
        by_kind_ids: dict[str, list[str]] = {
            k: [] for k in self.policy["allowed_corpus_kinds"]
        }
        confirmed_ids: list[str] = []
        by_token: dict[str, list[str]] = {}
        by_tag: dict[str, list[str]] = {}
        for item in ordered:
            eid = item["entry_id"]
            by_kind[item["corpus_kind"]].append(item)
            by_kind_ids[item["corpus_kind"]].append(eid)
            if item["source_status"] == "confirmed":
                confirmed_ids.append(eid)
            tokens = _tokenize(item["title"]) | _tokenize(item["notes"])
            for t in item["tags"]:
                by_tag.setdefault(t, []).append(eid)
                tokens |= _tokenize(t)
            for tok in tokens:
                by_token.setdefault(tok, []).append(eid)
        self._by_kind = {k: tuple(v) for k, v in by_kind.items()}
        self._by_kind_ids = {k: frozenset(v) for k, v in by_kind_ids.items()}
        self._confirmed_ids = frozenset(confirmed_ids)
        self._kind_counts = {k: len(v) for k, v in by_kind.items()}
        self._by_token = {k: frozenset(v) for k, v in by_token.items()}
        self._by_tag = {k: frozenset(v) for k, v in by_tag.items()}
        self._digest = _compute_digest(ordered)

    def bulk_add(self, entries: list[dict[str, Any]], *, persist: bool = True) -> int:
        """Add multiple entries across publications/design-references/PDF archives with one rebuild."""
        validated: list[dict[str, Any]] = []
        seen: set[str] = set()
        for entry in entries:
            norm = self._validate_entry(entry)
            eid = norm["entry_id"]
            if eid in seen:
                raise PublicationsIndexError(
                    self._reasons["duplicate_entry_id"],
                    code="duplicate_entry_id",
                    details={"entry_id": eid},
                )
            seen.add(eid)
            validated.append(norm)
        for norm in validated:
            self._entries_by_id[norm["entry_id"]] = norm
        self._revision += 1
        self._rebuild_index()
        if persist and self.store_path is not None:
            self.save()
        return len(validated)

    def confirm_source(
        self,
        entry_id: str,
        *,
        licence_status: str,
        verification_ref: str,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Promote an unconfirmed lead to confirmed status only with primary verification proof."""
        existing = self._entries_by_id.get(entry_id)
        if existing is None:
            raise PublicationsIndexError(
                self._reasons["unknown_entry_id"],
                code="unknown_entry_id",
                details={"entry_id": entry_id},
            )
        if not licence_status.strip() or licence_status.strip().casefold() == "unverified" or not verification_ref.strip():
            raise PublicationsIndexError(
                self._reasons["unconfirmed_source_cannot_promote"],
                code="unconfirmed_source_cannot_promote",
                details={"entry_id": entry_id, "licence_status": licence_status},
            )
        updated = dict(existing)
        updated["source_status"] = "confirmed"
        updated["licence_status"] = licence_status.strip()
        updated["verification_ref"] = verification_ref.strip()
        self._entries_by_id[entry_id] = updated
        self._revision += 1
        self._rebuild_index()
        if persist and self.store_path is not None:
            self.save()
        return updated

    def search(
        self,
        *,
        query: str | None = None,
        corpus_kind: str | None = None,
        tag: str | None = None,
        confirmed_only: bool = False,
        limit: int | None = None,
    ) -> dict[str, Any]:
        """Search unified publications, design references, and PDF archives in sub-1 ms."""
        max_out = self._default_limit if limit is None else int(limit)
        if max_out <= 0 or max_out > self._max_limit:
            raise PublicationsIndexError(
                self._reasons["invalid_limit"],
                code="invalid_limit",
                details={"limit": max_out, "max_limit": self._max_limit},
            )
        if corpus_kind is not None and corpus_kind not in self._allowed_kinds:
            raise PublicationsIndexError(
                self._reasons["unknown_corpus_kind"],
                code="unknown_corpus_kind",
                details={"corpus_kind": corpus_kind},
            )

        id_sets: list[frozenset[str]] = []
        if tag is not None:
            id_sets.append(self._by_tag.get(tag.strip().casefold(), frozenset()))
        if corpus_kind is not None:
            id_sets.append(self._by_kind_ids[corpus_kind])
        if confirmed_only:
            id_sets.append(self._confirmed_ids)
        if query:
            tokens = _tokenize(query)
            if not tokens:
                id_sets.append(frozenset())
            else:
                for tok in tokens:
                    id_sets.append(self._by_token.get(tok, frozenset()))

        if id_sets:
            id_sets.sort(key=len)
            matched: frozenset[str] = id_sets[0]
            for s in id_sets[1:]:
                matched = matched & s
                if not matched:
                    break
            matched_sorted = sorted(matched)
            total = len(matched_sorted)
            items = tuple(self._entries_by_id[eid] for eid in matched_sorted[:max_out])
        else:
            total = len(self._ordered)
            items = self._ordered[:max_out]

        return {
            "index_id": self.policy["index_id"],
            "total": total,
            "kind_counts": self._kind_counts,
            "items": items,
            "revision": self._revision,
            "digest": self._digest,
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "index_id": self.policy["index_id"],
            "revision": self._revision,
            "digest": self._digest,
            "entries": list(self._ordered),
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".pubidx-", suffix=".tmp")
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
        if self.store_path is None or not self.store_path.exists():
            return
        data = json.loads(self.store_path.read_text(encoding="utf-8"))
        self._entries_by_id = {}
        self._revision = int(data.get("revision", 0))
        for entry in data.get("entries", []):
            norm = self._validate_entry(entry, allow_existing=True)
            self._entries_by_id[norm["entry_id"]] = norm
        self._rebuild_index()
