"""V46-tl737: Single-page Video Glance Board (every video in progress and done, zero extra text).

Compiles every video across lifecycle stages into a minimal at-a-glance status
board grouped into in_progress and done buckets on write (decide-once), rejecting
extra prose/description fields and oversized titles fail-closed.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "video-glance-board-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class VideoGlanceBoardError(ValueError):
    """Raised fail-closed when extra text or invalid video status cards are supplied."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_glance_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class VideoGlanceBoard:
    """Decide-once minimal at-a-glance board for every video in progress and done."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_glance_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._page_id: str = self.policy["page_id"]
        self._allowed_stages = frozenset(self.policy["allowed_stages"])
        self._in_progress_stages = frozenset(self.policy["in_progress_stages"])
        self._done_stages = frozenset(self.policy["done_stages"])
        self._allowed_fields = frozenset(self.policy["allowed_card_fields"])
        self._max_title = int(self.policy["max_title_chars"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._cards: dict[str, dict[str, Any]] = {}
        self._board_cache: dict[str, Any] = {}
        self._revision: int = 0
        self._rebuild_board()

        if self.store_path is not None and self.store_path.exists():
            self.load()

    def _validate_card(self, card: dict[str, Any]) -> dict[str, Any]:
        extra_keys = [k for k in card.keys() if k not in self._allowed_fields]
        if extra_keys and not self.policy.get("allow_extra_text_fields", False):
            raise VideoGlanceBoardError(
                self._reasons["extra_text_field_blocked"],
                code="extra_text_field_blocked",
                details={"extra_fields": extra_keys},
            )
        vid = str(card.get("video_id") or "").strip()
        if not vid:
            raise VideoGlanceBoardError(
                self._reasons["missing_video_id"],
                code="missing_video_id",
            )
        title = str(card.get("title") or "").strip()
        if not title:
            raise VideoGlanceBoardError(
                self._reasons["empty_title"],
                code="empty_title",
                details={"video_id": vid},
            )
        if len(title) > self._max_title:
            raise VideoGlanceBoardError(
                self._reasons["title_too_long"],
                code="title_too_long",
                details={"video_id": vid, "length": len(title), "max_title_chars": self._max_title},
            )
        stage = str(card.get("stage") or "").strip()
        if stage not in self._allowed_stages:
            raise VideoGlanceBoardError(
                self._reasons["unknown_stage"],
                code="unknown_stage",
                details={"video_id": vid, "stage": stage},
            )
        duration = card.get("duration_sec", 0)
        if not isinstance(duration, (int, float)) or isinstance(duration, bool) or duration < 0:
            raise VideoGlanceBoardError(
                self._reasons["invalid_duration"],
                code="invalid_duration",
                details={"video_id": vid, "duration_sec": duration},
            )
        return {
            "video_id": vid,
            "title": title,
            "stage": stage,
            "duration_sec": float(duration),
            "thumbnail_ref": str(card.get("thumbnail_ref") or ""),
            "updated_at": str(card.get("updated_at") or ""),
        }

    def _rebuild_board(self) -> None:
        ordered = sorted(
            self._cards.values(),
            key=lambda c: (c["updated_at"], c["video_id"]),
            reverse=True,
        )
        in_progress = tuple(c for c in ordered if c["stage"] in self._in_progress_stages)
        done = tuple(c for c in ordered if c["stage"] in self._done_stages)
        stage_counts = {s: 0 for s in self.policy["allowed_stages"]}
        for c in ordered:
            stage_counts[c["stage"]] += 1
        raw = json.dumps(ordered, sort_keys=True, separators=(",", ":")).encode("utf-8")
        digest = hashlib.sha256(raw).hexdigest()
        self._board_cache = {
            "page_id": self._page_id,
            "total_videos": len(ordered),
            "in_progress_count": len(in_progress),
            "done_count": len(done),
            "stage_counts": stage_counts,
            "in_progress": in_progress,
            "done": done,
            "revision": self._revision,
            "digest": digest,
        }

    def upsert_video(self, card: dict[str, Any], *, persist: bool = True) -> dict[str, Any]:
        """Validate a minimal video card and rebuild board buckets once on write."""
        clean = self._validate_card(card)
        self._cards[clean["video_id"]] = clean
        self._revision += 1
        self._rebuild_board()
        if persist and self.store_path is not None:
            self.save()
        return clean

    def bulk_upsert(self, cards: list[dict[str, Any]], *, persist: bool = True) -> int:
        validated = [self._validate_card(c) for c in cards]
        for clean in validated:
            self._cards[clean["video_id"]] = clean
        self._revision += 1
        self._rebuild_board()
        if persist and self.store_path is not None:
            self.save()
        return len(validated)

    def get_board(self, *, group: str | None = None) -> dict[str, Any]:
        """O(1) read of the pre-compiled at-a-glance video board."""
        if group is None:
            return self._board_cache
        if group == "in_progress":
            return {
                "page_id": self._page_id,
                "group": "in_progress",
                "count": self._board_cache["in_progress_count"],
                "items": self._board_cache["in_progress"],
                "digest": self._board_cache["digest"],
            }
        if group == "done":
            return {
                "page_id": self._page_id,
                "group": "done",
                "count": self._board_cache["done_count"],
                "items": self._board_cache["done"],
                "digest": self._board_cache["digest"],
            }
        raise VideoGlanceBoardError(
            self._reasons["unknown_stage"],
            code="unknown_stage",
            details={"group": group},
        )

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "videos": list(self._cards.values()),
        }
        raw = json.dumps(payload, indent=2, sort_keys=True) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".vgb-", suffix=".tmp")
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
        self._cards = {}
        self._revision = int(data.get("revision", 0))
        for card in data.get("videos", []):
            clean = self._validate_card(card)
            self._cards[clean["video_id"]] = clean
        self._rebuild_board()
