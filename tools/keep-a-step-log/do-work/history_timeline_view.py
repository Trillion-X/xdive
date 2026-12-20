"""V46-tl527: Built History timeline view locator and decide-once chronological index.

Locates and verifies the built history timeline view binding, keeps chronological
entries pre-indexed by day bucket and facet on write (decide-once), and rejects
disallowed embedded widgets (such as progress checklists) fail-closed.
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
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "history-timeline-view-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None
_ISO_DAY_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})T\d{2}:\d{2}:\d{2}")


class HistoryTimelineError(ValueError):
    """Raised fail-closed when history timeline contracts are violated."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_history_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def _compute_digest(entries: list[dict[str, Any]]) -> str:
    payload = json.dumps(entries, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


class HistoryTimelineView:
    """Decide-once chronological timeline view index with fail-closed view verification."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_history_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._view_id: str = self.policy["view_id"]
        self._tab_id: str = self.policy["tab_id"]
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self._allowed_kinds = frozenset(self.policy["allowed_entry_kinds"])
        self._disallowed_widgets = frozenset(self.policy["disallowed_embedded_widgets"])
        self._default_page_size = int(self.policy["default_page_size"])
        self._max_page_size = int(self.policy["max_page_size"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._entries_by_id: dict[str, dict[str, Any]] = {}
        self._sorted_entries: tuple[dict[str, Any], ...] = ()
        self._by_day: dict[str, tuple[dict[str, Any], ...]] = {}
        self._by_actor: dict[str, tuple[dict[str, Any], ...]] = {}
        self._by_kind: dict[str, tuple[dict[str, Any], ...]] = {}
        self._day_order: tuple[str, ...] = ()
        self._digest: str = _compute_digest([])
        self._revision: int = 0

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def digest(self) -> str:
        return self._digest

    @property
    def revision(self) -> int:
        return self._revision

    @property
    def entry_count(self) -> int:
        return len(self._sorted_entries)

    def locate_view_binding(self, registered_views: list[dict[str, Any]]) -> dict[str, Any]:
        """Locate and verify the built history timeline view in a workspace registry."""
        for view in registered_views:
            if view.get("view_id") == self._view_id:
                tab_id = str(view.get("tab_id") or "")
                if tab_id != self._tab_id:
                    raise HistoryTimelineError(
                        self._reasons["view_binding_wrong_tab"],
                        code="view_binding_wrong_tab",
                        details={"expected_tab": self._tab_id, "actual_tab": tab_id},
                    )
                widgets = list(view.get("widgets") or [])
                self.validate_mounted_widgets(widgets)
                return {
                    "found": True,
                    "view_id": self._view_id,
                    "tab_id": self._tab_id,
                    "entry_point": view.get("entry_point", ""),
                    "widgets": widgets,
                }
        raise HistoryTimelineError(
            self._reasons["view_binding_missing"],
            code="view_binding_missing",
            details={"expected_view_id": self._view_id},
        )

    def validate_mounted_widgets(self, widgets: list[str]) -> dict[str, Any]:
        """Block disallowed widgets (such as progress checklists) from mounting in History."""
        forbidden = [w for w in widgets if w in self._disallowed_widgets]
        if forbidden:
            raise HistoryTimelineError(
                self._reasons["widget_forbidden_in_history"],
                code="widget_forbidden_in_history",
                details={"tab_id": self._tab_id, "forbidden_widgets": forbidden},
            )
        return {"ok": True, "tab_id": self._tab_id, "widget_count": len(widgets)}

    def _validate_entry(self, entry: dict[str, Any]) -> dict[str, Any]:
        entry_id = str(entry.get("entry_id") or "").strip()
        if not entry_id or entry_id in self._entries_by_id:
            raise HistoryTimelineError(
                self._reasons["duplicate_entry_id"],
                code="duplicate_entry_id",
                details={"entry_id": entry_id},
            )
        actor_kind = str(entry.get("actor_kind") or "")
        if actor_kind not in self._allowed_actors:
            raise HistoryTimelineError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        actor_id = str(entry.get("actor_id") or "").strip()
        if self.policy.get("require_actor_id", True) and not actor_id:
            raise HistoryTimelineError(
                self._reasons["missing_actor_id"],
                code="missing_actor_id",
                details={"entry_id": entry_id},
            )
        kind = str(entry.get("kind") or "")
        if kind not in self._allowed_kinds:
            raise HistoryTimelineError(
                self._reasons["unknown_entry_kind"],
                code="unknown_entry_kind",
                details={"kind": kind},
            )
        occurred_at = str(entry.get("occurred_at") or "").strip()
        m = _ISO_DAY_RE.match(occurred_at)
        if not m:
            raise HistoryTimelineError(
                self._reasons["invalid_timestamp"],
                code="invalid_timestamp",
                details={"occurred_at": occurred_at},
            )
        summary = str(entry.get("summary") or "").strip()
        if not summary:
            raise HistoryTimelineError(
                self._reasons["empty_summary"],
                code="empty_summary",
                details={"entry_id": entry_id},
            )
        return {
            "entry_id": entry_id,
            "occurred_at": occurred_at,
            "day": m.group(1),
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "kind": kind,
            "summary": summary,
            "ref_id": str(entry.get("ref_id") or ""),
        }

    def _rebuild_index(self) -> None:
        reverse = self.policy.get("sort_order", "newest_first") == "newest_first"
        ordered = sorted(
            self._entries_by_id.values(),
            key=lambda e: (e["occurred_at"], e["entry_id"]),
            reverse=reverse,
        )
        self._sorted_entries = tuple(ordered)

        by_day: dict[str, list[dict[str, Any]]] = {}
        by_actor: dict[str, list[dict[str, Any]]] = {}
        by_kind: dict[str, list[dict[str, Any]]] = {}
        for item in ordered:
            by_day.setdefault(item["day"], []).append(item)
            by_actor.setdefault(item["actor_id"], []).append(item)
            by_kind.setdefault(item["kind"], []).append(item)

        self._by_day = {k: tuple(v) for k, v in by_day.items()}
        self._by_actor = {k: tuple(v) for k, v in by_actor.items()}
        self._by_kind = {k: tuple(v) for k, v in by_kind.items()}
        self._day_order = tuple(by_day.keys())
        self._digest = _compute_digest(ordered)

    def record_entry(self, entry: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        """Validate and index one timeline entry (decide-once rebuild on write)."""
        normalized = self._validate_entry(entry)
        self._entries_by_id[normalized["entry_id"]] = normalized
        self._revision += 1
        self._rebuild_index()
        if persist and self.store_path is not None:
            self.save()
        return normalized

    def bulk_record(self, entries: list[dict[str, Any]], *, persist: bool = True) -> int:
        """Validate and index a batch of timeline entries with a single index rebuild."""
        validated: list[dict[str, Any]] = []
        seen_batch: set[str] = set()
        for entry in entries:
            norm = self._validate_entry(entry)
            eid = norm["entry_id"]
            if eid in seen_batch:
                raise HistoryTimelineError(
                    self._reasons["duplicate_entry_id"],
                    code="duplicate_entry_id",
                    details={"entry_id": eid},
                )
            seen_batch.add(eid)
            validated.append(norm)
        for norm in validated:
            self._entries_by_id[norm["entry_id"]] = norm
        self._revision += 1
        self._rebuild_index()
        if persist and self.store_path is not None:
            self.save()
        return len(validated)

    def render_timeline(
        self,
        *,
        day: str | None = None,
        actor_id: str | None = None,
        kind: str | None = None,
        offset: int = 0,
        limit: int | None = None,
    ) -> dict[str, Any]:
        """Return pre-indexed timeline slice in O(1)/O(k) without sorting on read."""
        page_size = self._default_page_size if limit is None else int(limit)
        if page_size <= 0 or page_size > self._max_page_size or offset < 0:
            raise HistoryTimelineError(
                self._reasons["invalid_page_size"],
                code="invalid_page_size",
                details={"offset": offset, "limit": page_size, "max_page_size": self._max_page_size},
            )

        # Pick smallest pre-built posting list when filtering
        candidates: list[tuple[dict[str, Any], ...]] = []
        if day is not None:
            candidates.append(self._by_day.get(day, ()))
        if actor_id is not None:
            candidates.append(self._by_actor.get(actor_id, ()))
        if kind is not None:
            candidates.append(self._by_kind.get(kind, ()))

        if not candidates:
            pool = self._sorted_entries
        elif len(candidates) == 1:
            pool = candidates[0]
        else:
            candidates.sort(key=len)
            base = candidates[0]
            pool = tuple(
                item
                for item in base
                if (day is None or item["day"] == day)
                and (actor_id is None or item["actor_id"] == actor_id)
                and (kind is None or item["kind"] == kind)
            )

        page = pool[offset : offset + page_size]
        next_offset = offset + len(page) if offset + len(page) < len(pool) else None
        return {
            "view_id": self._view_id,
            "tab_id": self._tab_id,
            "total": len(pool),
            "day_buckets": self._day_order,
            "items": page,
            "next_offset": next_offset,
            "revision": self._revision,
            "digest": self._digest,
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "digest": self._digest,
            "entries": list(self._sorted_entries),
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".hist-", suffix=".tmp")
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
            norm = self._validate_entry(entry)
            self._entries_by_id[norm["entry_id"]] = norm
        self._rebuild_index()
