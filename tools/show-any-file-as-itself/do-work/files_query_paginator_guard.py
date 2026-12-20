"""Generic Files search normalization, cursor pagination, and byte-store preflight guard.

Fixes three recurring Files access defects in generic software:
1. Footage/media queries returning false no_files by expanding normalized
   synonyms and media-extension postings via decide-once inverted indexes.
2. Silent 200-name truncation in list_files by providing deterministic
   cursor-based pagination across arbitrarily large directories.
3. Unhandled byte-store HTTP 403 / InvalidAccessKeyId failures via
   fail-closed credential preflight and error-code classification.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "files-search-pagination-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class FilesAccessGuardError(ValueError):
    """Raised fail-closed on refused byte-store credentials or invalid pagination state."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_files_guard_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _extract_tokens(text: str) -> tuple[str, ...]:
    cleaned = "".join(ch if ch.isalnum() else " " for ch in text.casefold())
    return tuple(tok for tok in cleaned.split() if tok)


class FilesQueryPaginatorGuard:
    """Decide-once media search index, cursor paginator, and byte-store preflight guard."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_files_guard_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._default_page_size: int = int(self.policy["default_page_size"])
        self._max_page_size: int = int(self.policy["max_page_size"])
        self._synonyms: dict[str, frozenset[str]] = {
            k.casefold(): frozenset(v.casefold() for v in vals)
            for k, vals in self.policy["media_query_synonyms"].items()
        }
        self._media_exts: frozenset[str] = frozenset(
            str(ext).casefold() for ext in self.policy["media_extensions"]
        )
        self._error_sigs: dict[str, str] = dict(self.policy["byte_store_error_signatures"])
        self._req_cred_fields: tuple[str, ...] = tuple(self.policy["required_credential_fields"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._entries: tuple[dict[str, Any], ...] = ()
        self._token_postings: dict[str, frozenset[int]] = {}
        self._media_indices: frozenset[int] = frozenset()
        self._single_token_cache: dict[str, tuple[bool, tuple[dict[str, Any], ...]]] = {}
        self._prefix_entries: dict[str, tuple[dict[str, Any], ...]] = {}
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def digest(self) -> str:
        return self._digest

    def index_entries(self, entries: list[dict[str, Any]], *, persist: bool = True) -> dict[str, Any]:
        """Ingest file rows and build decide-once inverted token, media, & prefix caches."""
        ordered = sorted(entries, key=lambda r: str(r["name"]))
        self._entries = tuple(dict(r) for r in ordered)
        postings: dict[str, set[int]] = {}
        media_idx: set[int] = set()
        prefixes: dict[str, list[dict[str, Any]]] = {}

        for idx, rec in enumerate(self._entries):
            name = str(rec["name"])
            ext = Path(name).suffix.casefold()
            is_media = ext in self._media_exts or str(rec.get("kind", "")).casefold() in {"video", "footage", "clip"}
            if is_media:
                media_idx.add(idx)

            tokens = set(_extract_tokens(name))
            for tag in rec.get("tags", ()):
                tokens.update(_extract_tokens(str(tag)))
            if rec.get("kind"):
                tokens.update(_extract_tokens(str(rec["kind"])))

            for tok in tokens:
                postings.setdefault(tok, set()).add(idx)

            parts = [p for p in name.split("/") if p]
            if parts:
                pref = "/" + parts[0]
                prefixes.setdefault(pref, []).append(rec)

        self._token_postings = {k: frozenset(v) for k, v in postings.items()}
        self._media_indices = frozenset(media_idx)
        self._prefix_entries = {k: tuple(v) for k, v in prefixes.items()}

        # Precompute decide-once sorted result tuples for all single tokens and media synonyms
        single_cache: dict[str, tuple[bool, tuple[dict[str, Any], ...]]] = {}
        for tok in set(self._token_postings.keys()) | set(self._synonyms.keys()):
            hit_set = set(self._token_postings.get(tok, ()))
            used_fb = False
            syns = self._synonyms.get(tok)
            if syns:
                for s in syns:
                    s_hits = self._token_postings.get(s)
                    if s_hits:
                        hit_set.update(s_hits)
                        used_fb = True
                if self._media_indices:
                    hit_set.update(self._media_indices)
                    used_fb = True
            single_cache[tok] = (used_fb, tuple(self._entries[i] for i in sorted(hit_set)))
        self._single_token_cache = single_cache

        raw = json.dumps(list(self._entries), sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()
        if persist and self.store_path is not None:
            self.save()
        return {"indexed_count": len(self._entries), "media_count": len(self._media_indices), "digest": self._digest}

    def search_files(self, query: str, *, limit: int = 50) -> dict[str, Any]:
        """O(1)-posting lookup with precomputed synonym + media-extension fallback preventing false no_files."""
        lim = max(1, int(limit))
        norm_single = query.strip().casefold()
        if norm_single.isalnum():
            cached = self._single_token_cache.get(norm_single)
            if cached is not None:
                used_fb, rows = cached
                return {
                    "query": query,
                    "total_matches": len(rows),
                    "used_media_fallback": used_fb,
                    "items": rows[:lim],
                }
            return {"query": query, "total_matches": 0, "used_media_fallback": False, "items": ()}

        q_tokens = _extract_tokens(query)
        matched: set[int] = set()
        used_fallback = False

        for tok in q_tokens:
            direct = self._token_postings.get(tok)
            if direct:
                matched.update(direct)
            syns = self._synonyms.get(tok)
            if syns:
                for s in syns:
                    s_hits = self._token_postings.get(s)
                    if s_hits:
                        matched.update(s_hits)
                        used_fallback = True
                if self._media_indices:
                    matched.update(self._media_indices)
                    used_fallback = True

        ordered_ids = sorted(matched)[:lim]
        return {
            "query": query,
            "total_matches": len(matched),
            "used_media_fallback": used_fallback,
            "items": tuple(self._entries[i] for i in ordered_ids),
        }

    def list_files_page(
        self,
        *,
        prefix: str = "",
        page_size: int | None = None,
        cursor: str | None = None,
    ) -> dict[str, Any]:
        """Cursor-paginated directory listing without silent 200-name truncation (O(1) slice)."""
        size = self._default_page_size if page_size is None else int(page_size)
        if size < 1 or size > self._max_page_size:
            raise FilesAccessGuardError(
                self._reasons["invalid_page_size"],
                code="invalid_page_size",
                details={"page_size": size, "max_page_size": self._max_page_size},
            )

        if prefix:
            norm_pref = prefix if prefix.startswith("/") else "/" + prefix
            bucket = self._prefix_entries.get(norm_pref, ())
        else:
            bucket = self._entries

        offset = 0
        if cursor is not None:
            if not cursor.startswith("off:"):
                raise FilesAccessGuardError(
                    self._reasons["invalid_pagination_cursor"],
                    code="invalid_pagination_cursor",
                    details={"cursor": cursor},
                )
            try:
                offset = int(cursor[4:])
            except ValueError as exc:
                raise FilesAccessGuardError(
                    self._reasons["invalid_pagination_cursor"],
                    code="invalid_pagination_cursor",
                    details={"cursor": cursor},
                ) from exc
            if offset < 0 or offset > len(bucket):
                raise FilesAccessGuardError(
                    self._reasons["invalid_pagination_cursor"],
                    code="invalid_pagination_cursor",
                    details={"cursor": cursor, "total": len(bucket)},
                )

        page_items = bucket[offset : offset + size]
        next_offset = offset + len(page_items)
        has_more = next_offset < len(bucket)
        next_cursor = f"off:{next_offset}" if has_more else None

        return {
            "prefix": prefix,
            "total_in_prefix": len(bucket),
            "returned_count": len(page_items),
            "has_more": has_more,
            "next_cursor": next_cursor,
            "items": page_items,
        }

    def preflight_byte_store_access(
        self,
        *,
        credential_meta: dict[str, Any],
        http_status: int | None = None,
        error_code: str | None = None,
    ) -> dict[str, Any]:
        """Fail-closed byte-store credential & HTTP 403 InvalidAccessKeyId preflight guard."""
        missing = [f for f in self._req_cred_fields if not str(credential_meta.get(f, "")).strip()]
        if missing:
            raise FilesAccessGuardError(
                self._reasons["incomplete_credential_preflight"],
                code="incomplete_credential_preflight",
                details={"missing_fields": missing},
            )
        if error_code and error_code in self._error_sigs:
            mapped = self._error_sigs[error_code]
            raise FilesAccessGuardError(
                self._reasons[mapped],
                code=mapped,
                details={
                    "http_status": http_status,
                    "provider_error_code": error_code,
                    "bucket": credential_meta["bucket"],
                },
            )
        if http_status == 403:
            raise FilesAccessGuardError(
                self._reasons["byte_store_key_refused"],
                code="byte_store_key_refused",
                details={"http_status": 403, "bucket": credential_meta["bucket"]},
            )
        return {
            "preflight_ok": True,
            "bucket": credential_meta["bucket"],
            "key_fingerprint": credential_meta["key_fingerprint"],
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "entries": self._entries,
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
        self.index_entries(list(raw["entries"]), persist=False)
