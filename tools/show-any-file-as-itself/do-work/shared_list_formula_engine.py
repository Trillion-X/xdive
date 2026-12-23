"""V46-tl583: One shared lists and formula engine for Media and Files.

Provides a single canonical decide-once inverted facet index, filter evaluator,
and formula aggregator used by both Media and Files views, rejecting separate
side-copy engines or custom view-specific narrowing fail-closed.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "shared-list-formula-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class SharedListFormulaError(ValueError):
    """Raised fail-closed when a view bypasses or violates the shared engine."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_shared_engine_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class SharedListFormulaEngine:
    """Canonical decide-once list filter and formula engine shared by Media and Files."""

    def __init__(self, *, policy_path: str | os.PathLike[str] | None = None) -> None:
        self.policy = load_shared_engine_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._engine_id: str = self.policy["canonical_engine_id"]
        self._supported_views = frozenset(self.policy["supported_views"])
        self._fields: dict[str, str] = self.policy["canonical_fields"]
        self._facet_fields = tuple(self.policy["indexed_facet_fields"])
        self._operators = frozenset(self.policy["allowed_operators"])
        self._formulas = frozenset(self.policy["allowed_formulas"])

        self._records: dict[str, dict[str, Any]] = {}
        self._ordered: tuple[dict[str, Any], ...] = ()
        self._facet_postings: dict[str, dict[Any, tuple[dict[str, Any], ...]]] = {}
        self._facet_counts: dict[str, dict[Any, int]] = {}
        self._view_bindings: dict[str, str] = {}
        self._revision: int = 0
        self._digest: str = hashlib.sha256(b"[]").hexdigest()

    @property
    def engine_id(self) -> str:
        return self._engine_id

    @property
    def digest(self) -> str:
        return self._digest

    def bind_view(
        self,
        *,
        view_name: str,
        engine_id: str,
        uses_custom_narrowing: bool = False,
    ) -> dict[str, Any]:
        """Bind a view (media or files) strictly to the one canonical shared engine."""
        if view_name not in self._supported_views:
            raise SharedListFormulaError(
                self._reasons["unknown_view"],
                code="unknown_view",
                details={"view_name": view_name},
            )
        if engine_id != self._engine_id and not self.policy.get("allow_separate_copy_engine", False):
            raise SharedListFormulaError(
                self._reasons["separate_engine_copy_blocked"],
                code="separate_engine_copy_blocked",
                details={
                    "view_name": view_name,
                    "supplied_engine_id": engine_id,
                    "canonical_engine_id": self._engine_id,
                },
            )
        if uses_custom_narrowing and not self.policy.get("allow_custom_view_narrowing", False):
            raise SharedListFormulaError(
                self._reasons["custom_narrowing_blocked"],
                code="custom_narrowing_blocked",
                details={"view_name": view_name},
            )
        self._view_bindings[view_name] = self._engine_id
        return {
            "ok": True,
            "view_name": view_name,
            "engine_id": self._engine_id,
            "uses_custom_narrowing": False,
        }

    def upsert_records(self, records: list[dict[str, Any]]) -> int:
        """Validate canonical fields and rebuild decide-once facet postings once on write."""
        for rec in records:
            rid = str(rec.get("id") or "").strip()
            name = str(rec.get("name") or "").strip()
            ftype = str(rec.get("file_type") or "").strip()
            if not rid or not name or not ftype:
                raise SharedListFormulaError(
                    self._reasons["invalid_record"],
                    code="invalid_record",
                    details={"id": rid},
                )
            normalized = {
                "id": rid,
                "name": name,
                "file_type": ftype,
                "mime_group": str(rec.get("mime_group") or "other"),
                "size_bytes": int(rec.get("size_bytes", 0)),
                "recorded_day": str(rec.get("recorded_day") or ""),
                "owner_id": str(rec.get("owner_id") or ""),
                "has_thumbnail": bool(rec.get("has_thumbnail", False)),
            }
            self._records[rid] = normalized

        ordered = sorted(self._records.values(), key=lambda r: (r["recorded_day"], r["id"]), reverse=True)
        self._ordered = tuple(ordered)

        postings: dict[str, dict[Any, list[dict[str, Any]]]] = {f: {} for f in self._facet_fields}
        for rec in ordered:
            for f in self._facet_fields:
                postings[f].setdefault(rec[f], []).append(rec)

        self._facet_postings = {
            f: {val: tuple(items) for val, items in buckets.items()} for f, buckets in postings.items()
        }
        self._facet_counts = {
            f: {val: len(items) for val, items in buckets.items()} for f, buckets in self._facet_postings.items()
        }
        self._revision += 1
        raw = json.dumps(ordered, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()
        return len(records)

    def _matches(self, rec: dict[str, Any], flt: dict[str, Any]) -> bool:
        field = flt["field"]
        op = flt["op"]
        val = flt["value"]
        actual = rec[field]
        if op == "eq":
            return actual == val
        if op == "neq":
            return actual != val
        if op == "in":
            return actual in val
        if op == "gte":
            return actual >= val
        if op == "lte":
            return actual <= val
        if op == "contains":
            return str(val).casefold() in str(actual).casefold()
        return False

    def facet_counts(self, *, view_name: str, field: str) -> dict[Any, int]:
        """O(1) read of pre-computed facet counts (e.g. file_type counts)."""
        if view_name not in self._supported_views:
            raise SharedListFormulaError(
                self._reasons["unknown_view"], code="unknown_view", details={"view_name": view_name}
            )
        if field not in self._facet_counts:
            raise SharedListFormulaError(self._reasons["unknown_field"], code="unknown_field", details={"field": field})
        return dict(self._facet_counts[field])

    def query(
        self,
        *,
        view_name: str,
        filters: list[dict[str, Any]] | None = None,
        sort_by: str | None = None,
        descending: bool = True,
        limit: int = 50,
    ) -> dict[str, Any]:
        """Execute a filter+sort query for either Media or Files through the one shared engine."""
        if view_name not in self._supported_views:
            raise SharedListFormulaError(
                self._reasons["unknown_view"],
                code="unknown_view",
                details={"view_name": view_name},
            )
        active_filters = filters or []
        indexed_pools: list[tuple[dict[str, Any], ...]] = []
        residual: list[dict[str, Any]] = []

        for flt in active_filters:
            field = str(flt.get("field") or "")
            op = str(flt.get("op") or "")
            if field not in self._fields:
                raise SharedListFormulaError(
                    self._reasons["unknown_field"], code="unknown_field", details={"field": field}
                )
            if op not in self._operators:
                raise SharedListFormulaError(
                    self._reasons["unknown_operator"], code="unknown_operator", details={"op": op}
                )
            if op == "eq" and field in self._facet_postings:
                indexed_pools.append(self._facet_postings[field].get(flt["value"], ()))
            else:
                residual.append(flt)

        if not indexed_pools:
            pool: tuple[dict[str, Any], ...] = self._ordered
        elif len(indexed_pools) == 1:
            pool = indexed_pools[0]
        else:
            indexed_pools.sort(key=len)
            smallest = indexed_pools[0]
            eq_checks = [f for f in active_filters if f["op"] == "eq" and f["field"] in self._facet_postings]
            pool = tuple(r for r in smallest if all(r[f["field"]] == f["value"] for f in eq_checks))

        if residual:
            matched = [r for r in pool if all(self._matches(r, f) for f in residual)]
        else:
            matched = list(pool)

        if sort_by is not None:
            if sort_by not in self._fields:
                raise SharedListFormulaError(
                    self._reasons["unknown_field"], code="unknown_field", details={"field": sort_by}
                )
            matched.sort(key=lambda r: r[sort_by], reverse=descending)

        return {
            "engine_id": self._engine_id,
            "view_name": view_name,
            "total": len(matched),
            "items": matched[:limit],
            "revision": self._revision,
            "digest": self._digest,
        }

    def evaluate_formula(
        self,
        *,
        view_name: str,
        formula: str,
        field: str | None = None,
        filters: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        """Evaluate a canonical formula over a filtered Media or Files view."""
        if formula not in self._formulas:
            raise SharedListFormulaError(
                self._reasons["unknown_formula"],
                code="unknown_formula",
                details={"formula": formula},
            )
        if field is not None and field not in self._fields:
            raise SharedListFormulaError(
                self._reasons["unknown_field"],
                code="unknown_field",
                details={"field": field},
            )
        res = self.query(view_name=view_name, filters=filters, limit=len(self._ordered) or 1)
        items = res["items"]
        if formula == "count":
            value: float | int = len(items)
        elif formula == "sum":
            if field is None:
                raise SharedListFormulaError(
                    self._reasons["unknown_field"], code="unknown_field", details={"formula": formula}
                )
            value = sum(int(r[field]) for r in items)
        elif formula == "distinct_count":
            if field is None:
                raise SharedListFormulaError(
                    self._reasons["unknown_field"], code="unknown_field", details={"formula": formula}
                )
            value = len({r[field] for r in items})
        else:  # ratio
            total_all = len(self._ordered)
            value = round(len(items) / total_all, 6) if total_all > 0 else 0.0
        return {
            "engine_id": self._engine_id,
            "view_name": view_name,
            "formula": formula,
            "field": field,
            "value": value,
            "matched_rows": len(items),
        }
