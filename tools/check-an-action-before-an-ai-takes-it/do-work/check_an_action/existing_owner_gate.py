"""V46-tl744: Hooks-independent gate requiring a verified search over existing workflows, skills, and tools
before authoring new code.

All thresholds, required scopes, stop words, and failure codes come from open BUDAG DATA in
``read-data/existing-owner-gate.json``. Treats every actor (human, script, or automated agent) identically
and caches tokenized catalog indices on catalog revision (decide once on change, never re-scan per check).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "existing-owner-gate.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_TOKEN_RE = re.compile(r"[a-z0-9]+")


class ExistingOwnerSkipError(PermissionError):
    """Raised fail-closed when an actor attempts to write new code without searching existing owners
    or while duplicating an existing workflow, skill, or tool."""

    def __init__(self, reason_code: str, message: str, *, matches: list[dict[str, Any]] | None = None) -> None:
        super().__init__(message)
        self.reason_code = reason_code
        self.matches = matches or []


def load_existing_owner_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _tokenize(text: str, *, min_len: int, stop_words: frozenset[str]) -> frozenset[str]:
    return frozenset(
        tok for tok in _TOKEN_RE.findall(text.casefold()) if len(tok) >= min_len and tok not in stop_words
    )


@dataclass(frozen=True)
class OwnerCatalogEntry:
    owner_id: str
    kind: str  # "tools" | "skills" | "workflows"
    name: str
    summary: str
    location: str
    capabilities: tuple[str, ...] = ()


@dataclass(frozen=True)
class SearchBeforeWriteReceipt:
    receipt_id: str
    actor_id: str
    query: str
    scopes_searched: tuple[str, ...]
    catalog_digest: str
    searched_at: float
    matched_owner_ids: tuple[str, ...] = ()


@dataclass
class ExistingOwnerCatalog:
    """In-memory or file-loaded registry of existing tools, skills, and workflows with revision digest."""

    entries: list[OwnerCatalogEntry] = field(default_factory=list)
    _digest_cache: str | None = field(default=None, init=False, repr=False)

    def add(self, entry: OwnerCatalogEntry) -> None:
        self.entries.append(entry)
        self._digest_cache = None

    def load_tools_directory(self, tools_dir: str | os.PathLike[str]) -> int:
        root = Path(tools_dir)
        added = 0
        if not root.is_dir():
            return 0
        for child in sorted(root.iterdir()):
            if not child.is_dir() or child.name.startswith("."):
                continue
            manifest = child / "what-this-tool-does-and-how-to-run-it.json"
            summary = child.name.replace("-", " ")
            if manifest.is_file():
                try:
                    raw = json.loads(manifest.read_text(encoding="utf-8"))
                    summary = str(raw.get("summary") or raw.get("description") or raw.get("what") or summary)
                except (OSError, ValueError):
                    pass
            self.add(
                OwnerCatalogEntry(
                    owner_id=f"tool:{child.name}",
                    kind="tools",
                    name=child.name,
                    summary=summary,
                    location=str(child),
                )
            )
            added += 1
        return added

    def digest(self) -> str:
        if self._digest_cache is None:
            h = hashlib.sha256()
            for e in sorted(self.entries, key=lambda x: (x.kind, x.owner_id)):
                h.update(f"{e.kind}|{e.owner_id}|{e.name}|{e.summary}|{' '.join(e.capabilities)}\n".encode("utf-8"))
            self._digest_cache = h.hexdigest()[:16]
        return self._digest_cache


class ExistingOwnerGate:
    """Fail-closed gate ensuring every actor checks existing workflows, skills, and tools before writing code."""

    def __init__(
        self,
        catalog: ExistingOwnerCatalog,
        *,
        policy: dict[str, Any] | None = None,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.catalog = catalog
        self.cfg = policy if policy is not None else load_existing_owner_policy()
        self._clock = clock or time.monotonic
        self._stop_words = frozenset(str(w).casefold() for w in self.cfg.get("stop_words", []))
        self._min_len = int(self.cfg.get("min_token_length", 3))
        self._required_scopes = frozenset(self.cfg.get("min_catalog_scopes_required", ["tools", "skills", "workflows"]))
        self._overlap_threshold = float(self.cfg.get("duplicate_overlap_threshold", 0.55))
        self._ttl_s = float(self.cfg.get("search_receipt_ttl_seconds", 900))
        self._write_exts = frozenset(str(e).casefold() for e in self.cfg.get("write_target_extensions", []))
        self._indexed_digest: str | None = None
        self._token_index: list[tuple[OwnerCatalogEntry, frozenset[str]]] = []

    def _ensure_index(self) -> list[tuple[OwnerCatalogEntry, frozenset[str]]]:
        cur = self.catalog.digest()
        if self._indexed_digest != cur:
            self._token_index = [
                (
                    entry,
                    _tokenize(
                        f"{entry.name} {entry.summary} {' '.join(entry.capabilities)}",
                        min_len=self._min_len,
                        stop_words=self._stop_words,
                    ),
                )
                for entry in self.catalog.entries
            ]
            self._indexed_digest = cur
        return self._token_index

    def search_existing(
        self,
        *,
        actor_id: str,
        query: str,
        scopes: list[str] | tuple[str, ...] | None = None,
    ) -> tuple[SearchBeforeWriteReceipt, list[dict[str, Any]]]:
        chosen_scopes = tuple(sorted(set(scopes or self._required_scopes)))
        q_tokens = _tokenize(query, min_len=self._min_len, stop_words=self._stop_words)
        matches = self._score_tokens(q_tokens, allowed_scopes=frozenset(chosen_scopes))
        now = float(self._clock())
        digest = self.catalog.digest()
        rid = hashlib.sha256(f"{actor_id}|{query}|{digest}|{now}".encode("utf-8")).hexdigest()[:16]
        receipt = SearchBeforeWriteReceipt(
            receipt_id=f"owner-search:{rid}",
            actor_id=str(actor_id),
            query=str(query),
            scopes_searched=chosen_scopes,
            catalog_digest=digest,
            searched_at=now,
            matched_owner_ids=tuple(m["owner_id"] for m in matches),
        )
        return receipt, matches

    def _score_tokens(
        self,
        q_tokens: frozenset[str],
        *,
        allowed_scopes: frozenset[str] | None = None,
    ) -> list[dict[str, Any]]:
        if not q_tokens:
            return []
        hits: list[dict[str, Any]] = []
        for entry, e_tokens in self._ensure_index():
            if allowed_scopes is not None and entry.kind not in allowed_scopes:
                continue
            if not e_tokens:
                continue
            shared = q_tokens & e_tokens
            if not shared:
                continue
            overlap = len(shared) / float(min(len(q_tokens), len(e_tokens)))
            if overlap >= self._overlap_threshold:
                hits.append(
                    {
                        "owner_id": entry.owner_id,
                        "kind": entry.kind,
                        "name": entry.name,
                        "location": entry.location,
                        "overlap": round(overlap, 4),
                        "shared_tokens": sorted(shared),
                    }
                )
        hits.sort(key=lambda h: (-h["overlap"], h["owner_id"]))
        return hits

    def verify_before_write(
        self,
        *,
        actor_id: str,
        target_path: str,
        proposed_purpose: str,
        receipt: SearchBeforeWriteReceipt | None,
        extension_justification: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        ext = Path(target_path).suffix.casefold()
        if self._write_exts and ext and ext not in self._write_exts:
            return {"allowed": True, "skipped_non_code_ext": ext, "collisions": []}

        codes = self.cfg["fail_closed_reason_codes"]
        if receipt is None or receipt.actor_id != str(actor_id):
            raise ExistingOwnerSkipError("missing_search_receipt", codes["missing_search_receipt"])

        now = float(self._clock())
        if (now - receipt.searched_at) > self._ttl_s or receipt.catalog_digest != self.catalog.digest():
            raise ExistingOwnerSkipError("stale_search_receipt", codes["stale_search_receipt"])

        if not self._required_scopes.issubset(set(receipt.scopes_searched)):
            raise ExistingOwnerSkipError("incomplete_search_scope", codes["incomplete_search_scope"])

        p_tokens = _tokenize(
            f"{Path(target_path).stem} {proposed_purpose}",
            min_len=self._min_len,
            stop_words=self._stop_words,
        )
        collisions = self._score_tokens(p_tokens)
        if collisions:
            if extension_justification:
                cited = str(extension_justification.get("owner_id", "")).strip()
                gap = str(extension_justification.get("gap_reason", "")).strip()
                extends_existing = bool(extension_justification.get("extends_existing", False))
                collision_ids = {c["owner_id"] for c in collisions}
                if extends_existing and cited in collision_ids and len(gap) >= 12:
                    return {
                        "allowed": True,
                        "receipt_id": receipt.receipt_id,
                        "extended_owner_id": cited,
                        "collisions": collisions,
                    }
            raise ExistingOwnerSkipError(
                "duplicate_existing_owner",
                f"{codes['duplicate_existing_owner']} Colliding owner: {collisions[0]['owner_id']}",
                matches=collisions,
            )

        return {
            "allowed": True,
            "receipt_id": receipt.receipt_id,
            "extended_owner_id": None,
            "collisions": [],
        }

    def run_gated_write(
        self,
        *,
        actor_id: str,
        target_path: str,
        proposed_purpose: str,
        receipt: SearchBeforeWriteReceipt | None,
        write_fn: Callable[[], Any],
        extension_justification: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        verdict = self.verify_before_write(
            actor_id=actor_id,
            target_path=target_path,
            proposed_purpose=proposed_purpose,
            receipt=receipt,
            extension_justification=extension_justification,
        )
        return {"verdict": verdict, "result": write_fn()}
