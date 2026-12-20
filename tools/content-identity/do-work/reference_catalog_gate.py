"""V75-A Reference Catalog Gate: Motion & 3D reference rows with fail-closed licence guard.

Indexes reference catalog rows once on load/write (decide-once) by id, category,
and usage mode, enforcing inspiration-only boundaries fail-closed wherever a
source lacks a verified permissive code licence.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CATALOG_PATH = _TOOL_ROOT / "read-data" / "motion-3d-reference-catalog.json"
_CATALOG_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ReferenceCatalogError(ValueError):
    """Raised fail-closed when code reuse is attempted from an inspiration-only source."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_reference_catalog(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CATALOG_CACHE
    target = Path(path) if path is not None else DEFAULT_CATALOG_PATH
    mtime = target.stat().st_mtime
    if _CATALOG_CACHE is not None and _CATALOG_CACHE[0] == target and _CATALOG_CACHE[1] == mtime:
        return _CATALOG_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CATALOG_CACHE = (target, mtime, data)
    return data


class ReferenceCatalogGate:
    """Decide-once reference catalog index and fail-closed code-copy licence gate."""

    def __init__(self, *, catalog_path: str | os.PathLike[str] | None = None) -> None:
        data = load_reference_catalog(catalog_path)
        self.policy = data
        self._reasons: dict[str, str] = data["reason_codes"]
        self._allowed_modes = frozenset(data["allowed_usage_modes"])
        self._allowed_actions = frozenset(data["allowed_actions"])
        self._permissive_licences = frozenset(data["permissive_licences"])
        self._allow_copy_inspo = bool(data.get("allow_code_copy_from_inspiration_only", False))

        self._by_id: dict[str, dict[str, Any]] = {}
        self._by_category: dict[str, tuple[dict[str, Any], ...]] = {}
        self._by_mode: dict[str, tuple[dict[str, Any], ...]] = {}
        self._digest: str = ""

        for raw_entry in data.get("entries", []):
            norm = self._validate_entry(raw_entry, check_dup=True)
            self._by_id[norm["entry_id"]] = norm
        self._rebuild_index()

    @property
    def digest(self) -> str:
        return self._digest

    def _validate_entry(self, entry: dict[str, Any], *, check_dup: bool) -> dict[str, Any]:
        eid = str(entry.get("entry_id") or "").strip()
        if not eid or (check_dup and eid in self._by_id):
            raise ReferenceCatalogError(
                self._reasons["duplicate_entry_id"],
                code="duplicate_entry_id",
                details={"entry_id": eid},
            )
        url = str(entry.get("source_url") or "").strip()
        if self.policy.get("require_source_url", True) and not url.startswith("https://"):
            raise ReferenceCatalogError(
                self._reasons["missing_source_url"],
                code="missing_source_url",
                details={"entry_id": eid, "source_url": url},
            )
        mode = str(entry.get("usage_mode") or "").strip()
        if mode not in self._allowed_modes:
            raise ReferenceCatalogError(
                self._reasons["invalid_usage_mode"],
                code="invalid_usage_mode",
                details={"entry_id": eid, "usage_mode": mode},
            )
        licence = str(entry.get("licence_status") or "").strip()
        is_permissive = licence in self._permissive_licences
        allow_copy = bool(entry.get("allow_code_copy", False))
        if (mode == "code_reusable" or allow_copy) and not is_permissive:
            raise ReferenceCatalogError(
                self._reasons["unlicensed_code_reusable_blocked"],
                code="unlicensed_code_reusable_blocked",
                details={"entry_id": eid, "licence_status": licence, "usage_mode": mode},
            )
        categories = tuple(str(c).strip() for c in entry.get("categories", []) if str(c).strip())
        return {
            "entry_id": eid,
            "title": str(entry.get("title") or eid),
            "host": str(entry.get("host") or ""),
            "source_url": url,
            "categories": categories,
            "licence_status": licence,
            "usage_mode": mode,
            "allow_code_copy": bool(allow_copy and is_permissive and mode == "code_reusable"),
            "terms_summary": str(entry.get("terms_summary") or ""),
            "recorded_at": str(entry.get("recorded_at") or ""),
        }

    def _rebuild_index(self) -> None:
        ordered = [self._by_id[k] for k in sorted(self._by_id.keys())]
        by_cat: dict[str, list[dict[str, Any]]] = {}
        by_mode: dict[str, list[dict[str, Any]]] = {}
        for row in ordered:
            by_mode.setdefault(row["usage_mode"], []).append(row)
            for cat in row["categories"]:
                by_cat.setdefault(cat, []).append(row)
        self._by_category = {k: tuple(v) for k, v in by_cat.items()}
        self._by_mode = {k: tuple(v) for k, v in by_mode.items()}
        raw = json.dumps(ordered, sort_keys=True, separators=(",", ":"), default=list).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def register_source(self, entry: dict[str, Any]) -> dict[str, Any]:
        """Validate licence provenance and add a new reference source row."""
        norm = self._validate_entry(entry, check_dup=True)
        self._by_id[norm["entry_id"]] = norm
        self._rebuild_index()
        return norm

    def evaluate_usage(self, *, entry_id: str, action: str) -> dict[str, Any]:
        """Allow viewing references; block code copy fail-closed on inspiration-only rows."""
        if action not in self._allowed_actions:
            raise ReferenceCatalogError(
                self._reasons["unknown_action"],
                code="unknown_action",
                details={"action": action},
            )
        row = self._by_id.get(entry_id)
        if row is None:
            raise ReferenceCatalogError(
                self._reasons["unknown_entry"],
                code="unknown_entry",
                details={"entry_id": entry_id},
            )
        if action == "copy_code":
            if not row["allow_code_copy"] and not self._allow_copy_inspo:
                raise ReferenceCatalogError(
                    self._reasons["code_copy_forbidden"],
                    code="code_copy_forbidden",
                    details={
                        "entry_id": entry_id,
                        "usage_mode": row["usage_mode"],
                        "licence_status": row["licence_status"],
                    },
                )
        return {
            "allowed": True,
            "entry_id": entry_id,
            "action": action,
            "usage_mode": row["usage_mode"],
            "licence_status": row["licence_status"],
            "source_url": row["source_url"],
        }

    def list_by_category(self, category: str) -> tuple[dict[str, Any], ...]:
        """O(1) pre-indexed category lookup."""
        return self._by_category.get(category, ())

    def audit_catalog(self) -> dict[str, Any]:
        inspo = self._by_mode.get("inspiration_only", ())
        reusable = self._by_mode.get("code_reusable", ())
        return {
            "total_entries": len(self._by_id),
            "inspiration_only_count": len(inspo),
            "code_reusable_count": len(reusable),
            "entry_ids": sorted(self._by_id.keys()),
            "digest": self._digest,
        }
