"""V46-tl514: Record and project which step and which check an actor is on, and why it did each thing.

Reads all check statuses, plain labels, and branded Screen Look token references from open BUDAG DATA in
``read-data/step-check-view.json``. Mirrors into ``LocalFallbackStepLog`` when requested without modifying Rust
crates or ``tools/screens/``.
"""

from __future__ import annotations

import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_VIEW_POLICY = _TOOL_ROOT / "read-data" / "step-check-view.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_step_check_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_VIEW_POLICY
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class StepCheckLog:
    """Append-only step + check + reason log with branded screen and in-your-face card projections."""

    def __init__(
        self,
        data_dir: str | os.PathLike[str],
        *,
        policy: dict[str, Any] | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_step_check_policy()
        self._statuses = set(self.cfg["check_statuses"])
        self._path = Path(data_dir) / str(self.cfg["storage"]["filename"])

    def record(
        self,
        *,
        agent: str,
        step: str,
        check_name: str,
        reason: str,
        check_status: str | None = None,
        point: tuple[float, float] | list[float] | None = None,
        outcome: str = "done",
        error: str = "",
    ) -> dict[str, Any]:
        status = str(check_status or self.cfg["default_check_status"])
        if status not in self._statuses:
            raise ValueError(f"Unsupported check_status {status!r}; expected one of {sorted(self._statuses)}")
        now = datetime.now(timezone.utc)
        row = {
            "at": now.isoformat(timespec="milliseconds"),
            "day": now.strftime("%Y-%m-%d"),
            "agent": str(agent),
            "step": str(step),
            "check_name": str(check_name),
            "check_status": status,
            "reason": str(reason or ""),
            "point": None if point is None else [float(point[0]), float(point[1])],
            "outcome": str(outcome),
            "error": str(error or ""),
        }
        self._path.parent.mkdir(parents=True, exist_ok=True)
        with self._path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
        return row

    def read(self, *, agent: str | None = None) -> list[dict[str, Any]]:
        if not self._path.is_file():
            return []
        rows = [json.loads(line) for line in self._path.read_text(encoding="utf-8").splitlines() if line.strip()]
        if agent is not None:
            rows = [r for r in rows if r.get("agent") == agent]
        return rows

    def project_in_your_face_card(self, row: dict[str, Any]) -> dict[str, Any]:
        """Compact HUD/overlay card showing step, active check, status badge token, and why."""
        labels = self.cfg["plain_labels"]
        tokens = self.cfg["screen_look_tokens"]
        max_chars = int(self.cfg.get("max_card_chars", 160))
        why = (row.get("reason") or "").strip() or str(labels["no_reason_fallback"])
        status = str(row.get("check_status") or self.cfg["default_check_status"])
        headline = f"{labels['step_prefix']}: {row['step']} | {labels['check_prefix']}: {row['check_name']} ({status})"
        summary = f"{headline} — {labels['why_prefix']}: {why}"
        if len(summary) > max_chars:
            summary = summary[: max_chars - 1].rstrip() + "…"
        return {
            "agent": row["agent"],
            "step": row["step"],
            "check_name": row["check_name"],
            "check_status": status,
            "why": why,
            "headline": headline,
            "summary": summary,
            "point": row.get("point"),
            "tokens": {
                "surface": tokens["surface"],
                "border": tokens["border"],
                "text_primary": tokens["text_primary"],
                "text_secondary": tokens["text_secondary"],
                "badge": tokens["badge_by_status"].get(status, "status.neutral"),
            },
        }

    def project_branded_screen_rows(self, *, agent: str | None = None) -> list[dict[str, Any]]:
        """Project every stored row into branded Screen Look rows for desktop/web screens."""
        return [self.project_in_your_face_card(r) for r in self.read(agent=agent)]
