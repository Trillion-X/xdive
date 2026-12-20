"""V46-tl535: Dedicated Progress checklist tab router and decide-once ring counter.

Places the progress checklist circle ("N of M steps") strictly in its own dedicated
progress tab, blocks mounting it inside History fail-closed, and maintains completion
counts incrementally on write (decide-once) so reads are O(1) sub-millisecond.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "progress-checklist-tab-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ProgressChecklistTabError(ValueError):
    """Raised fail-closed when progress tab isolation or step invariants fail."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_progress_tab_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class ProgressChecklistTabRouter:
    """Decide-once progress checklist circle isolated in its own dedicated tab."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_progress_tab_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._widget_id: str = self.policy["widget_id"]
        self._dedicated_tab_id: str = self.policy["dedicated_tab_id"]
        self._dedicated_tab_label: str = self.policy["dedicated_tab_label"]
        self._forbidden_tabs = frozenset(self.policy["forbidden_tabs"])
        self._allowed_statuses = frozenset(self.policy["allowed_step_statuses"])
        self._completed_statuses = frozenset(self.policy["completed_statuses"])
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._steps: dict[str, dict[str, Any]] = {}
        self._status_counts: dict[str, int] = {s: 0 for s in self._allowed_statuses}
        self._completed_count: int = 0
        self._total_count: int = 0
        self._revision: int = 0
        self._cached_summary: dict[str, Any] = {}
        self._recompute_summary()

        if self.store_path is not None and self.store_path.exists():
            self.load()

    def validate_tab_placement(self, *, tab_id: str, widget_id: str | None = None) -> dict[str, Any]:
        """Allow progress checklist only in its dedicated tab; refuse History fail-closed."""
        target_widget = widget_id or self._widget_id
        if tab_id in self._forbidden_tabs:
            raise ProgressChecklistTabError(
                self._reasons["forbidden_tab_mount"],
                code="forbidden_tab_mount",
                details={"tab_id": tab_id, "widget_id": target_widget, "required_tab": self._dedicated_tab_id},
            )
        if tab_id != self._dedicated_tab_id:
            raise ProgressChecklistTabError(
                self._reasons["wrong_tab_target"],
                code="wrong_tab_target",
                details={"tab_id": tab_id, "required_tab": self._dedicated_tab_id},
            )
        return {
            "ok": True,
            "tab_id": self._dedicated_tab_id,
            "tab_label": self._dedicated_tab_label,
            "widget_id": target_widget,
        }

    def validate_workspace_tabs(self, tab_widgets: dict[str, list[str]]) -> dict[str, Any]:
        """Verify workspace tabs keep progress checklist out of History and inside Progress."""
        for tab_id, widgets in tab_widgets.items():
            if self._widget_id in widgets:
                self.validate_tab_placement(tab_id=tab_id, widget_id=self._widget_id)
        if self._dedicated_tab_id not in tab_widgets or self._widget_id not in tab_widgets[self._dedicated_tab_id]:
            raise ProgressChecklistTabError(
                self._reasons["wrong_tab_target"],
                code="wrong_tab_target",
                details={"required_tab": self._dedicated_tab_id, "widget_id": self._widget_id},
            )
        return {"ok": True, "dedicated_tab_id": self._dedicated_tab_id}

    def _recompute_summary(self) -> None:
        total = self._total_count
        completed = self._completed_count
        ratio = round((completed / total), 6) if total > 0 else 0.0
        percent = round(ratio * 100.0, 2)
        digest_src = f"{self._revision}:{completed}:{total}:{sorted(self._status_counts.items())}".encode("utf-8")
        digest = hashlib.sha256(digest_src).hexdigest()
        self._cached_summary = {
            "tab_id": self._dedicated_tab_id,
            "tab_label": self._dedicated_tab_label,
            "widget_id": self._widget_id,
            "completed_steps": completed,
            "total_steps": total,
            "circle_label": f"{completed} of {total} steps",
            "completion_ratio": ratio,
            "completion_percent": percent,
            "status_counts": dict(self._status_counts),
            "revision": self._revision,
            "digest": digest,
        }

    def add_step(
        self,
        *,
        step_id: str,
        title: str,
        status: str = "todo",
        actor_kind: str = "human",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Register one checklist step and update counters incrementally."""
        sid = step_id.strip()
        if not sid or sid in self._steps:
            raise ProgressChecklistTabError(
                self._reasons["duplicate_step_id"],
                code="duplicate_step_id",
                details={"step_id": sid},
            )
        clean_title = title.strip()
        if not clean_title:
            raise ProgressChecklistTabError(
                self._reasons["empty_step_title"],
                code="empty_step_title",
                details={"step_id": sid},
            )
        if status not in self._allowed_statuses:
            raise ProgressChecklistTabError(
                self._reasons["unknown_step_status"],
                code="unknown_step_status",
                details={"status": status},
            )
        if actor_kind not in self._allowed_actors:
            raise ProgressChecklistTabError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        row = {
            "step_id": sid,
            "title": clean_title,
            "status": status,
            "updated_by_kind": actor_kind,
        }
        self._steps[sid] = row
        self._total_count += 1
        self._status_counts[status] = self._status_counts.get(status, 0) + 1
        if status in self._completed_statuses:
            self._completed_count += 1
        self._revision += 1
        self._recompute_summary()
        if persist and self.store_path is not None:
            self.save()
        return row

    def set_step_status(
        self,
        *,
        step_id: str,
        status: str,
        actor_kind: str = "human",
        persist: bool = True,
    ) -> dict[str, Any]:
        """Update one step's status and adjust counters in O(1)."""
        if step_id not in self._steps:
            raise ProgressChecklistTabError(
                self._reasons["unknown_step_id"],
                code="unknown_step_id",
                details={"step_id": step_id},
            )
        if status not in self._allowed_statuses:
            raise ProgressChecklistTabError(
                self._reasons["unknown_step_status"],
                code="unknown_step_status",
                details={"status": status},
            )
        if actor_kind not in self._allowed_actors:
            raise ProgressChecklistTabError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        row = self._steps[step_id]
        old_status = row["status"]
        if old_status != status:
            self._status_counts[old_status] -= 1
            self._status_counts[status] = self._status_counts.get(status, 0) + 1
            was_done = old_status in self._completed_statuses
            now_done = status in self._completed_statuses
            if now_done and not was_done:
                self._completed_count += 1
            elif was_done and not now_done:
                self._completed_count -= 1
            row["status"] = status
            row["updated_by_kind"] = actor_kind
            self._revision += 1
            self._recompute_summary()
            if persist and self.store_path is not None:
                self.save()
        return row

    def get_progress_tab_view(self) -> dict[str, Any]:
        """O(1) read of the pre-computed progress checklist circle summary."""
        return self._cached_summary

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "steps": list(self._steps.values()),
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".prog-", suffix=".tmp")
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
        self._steps = {}
        self._status_counts = {s: 0 for s in self._allowed_statuses}
        self._completed_count = 0
        self._total_count = 0
        for row in data.get("steps", []):
            self.add_step(
                step_id=row["step_id"],
                title=row["title"],
                status=row["status"],
                actor_kind=row.get("updated_by_kind", "human"),
                persist=False,
            )
        self._revision = int(data.get("revision", self._revision))
        self._recompute_summary()
