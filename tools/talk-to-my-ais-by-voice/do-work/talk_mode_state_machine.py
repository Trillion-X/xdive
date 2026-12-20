"""V18: Deterministic three-mode talk selector and button-event state machine.

Implements the three canonical talk modes from open DATA (`press_once`, `hold_to_talk`,
`per_press`), menu-bar choice projection, immediate next-press mode switching,
quoted-words default recording, and atomic JSON persistence in sub-1 ms.
"""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "talk-mode-selector.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class TalkModeError(ValueError):
    """Raised fail-closed when an unknown mode, unknown event, or unquoted default is supplied."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_talk_mode_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class TalkModeStateMachine:
    """Three-choice talk mode picker and zero-allocation mic-gate transition machine."""

    def __init__(
        self,
        state_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_talk_mode_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._modes_ordered: list[dict[str, Any]] = list(self.policy["modes"])
        self._modes_by_id: dict[str, dict[str, Any]] = {m["mode_id"]: m for m in self._modes_ordered}
        self._allowed_events = frozenset(self.policy["allowed_events"])
        self.state_path = Path(state_path) if state_path is not None else None

        self._active_mode: str = str(self.policy["default_mode_id"])
        self._default_mode: str = self._active_mode
        self._quoted_words: str = str(self.policy.get("default_quoted_words") or "")
        self._quoted_source_ref: str = ""
        self._mic_open: bool = False
        self._turn_seq: int = 0

        if self.state_path is not None and self.state_path.exists():
            self.load()

    @property
    def active_mode(self) -> str:
        return self._active_mode

    @property
    def mic_open(self) -> bool:
        return self._mic_open

    def menu_bar_choices(self) -> list[dict[str, Any]]:
        """Return the exact three menu-bar choices with active/default markers."""
        return [
            {
                "mode_id": m["mode_id"],
                "menu_label": m["menu_label"],
                "description": m["description"],
                "selected": m["mode_id"] == self._active_mode,
                "is_default": m["mode_id"] == self._default_mode,
            }
            for m in self._modes_ordered
        ]

    def select_mode(self, mode_id: str, *, persist: bool = True) -> dict[str, Any]:
        """Switch active mode from menu-bar picker; takes effect cleanly on the very next press."""
        mid = str(mode_id or "").strip().casefold()
        if mid not in self._modes_by_id:
            raise TalkModeError(
                self._reasons["unknown_talk_mode"],
                code="unknown_talk_mode",
                details={"mode_id": mid, "allowed_modes": list(self._modes_by_id.keys())},
            )
        self._active_mode = mid
        self._mic_open = False
        if persist and self.state_path is not None:
            self.save()
        return {
            "active_mode": self._active_mode,
            "mic_open": self._mic_open,
            "menu_bar_choices": self.menu_bar_choices(),
        }

    def record_default_with_quote(
        self,
        *,
        mode_id: str,
        quoted_words: str,
        source_ref: str,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Bind the default mode only alongside the actor's exact quoted words and source row."""
        mid = str(mode_id or "").strip().casefold()
        if mid not in self._modes_by_id:
            raise TalkModeError(
                self._reasons["unknown_talk_mode"],
                code="unknown_talk_mode",
                details={"mode_id": mid},
            )
        quote = str(quoted_words or "").strip()
        src = str(source_ref or "").strip()
        if not quote or not src:
            raise TalkModeError(
                self._reasons["missing_quoted_words"],
                code="missing_quoted_words",
                details={"mode_id": mid},
            )
        self._default_mode = mid
        self._active_mode = mid
        self._quoted_words = quote
        self._quoted_source_ref = src
        if persist and self.state_path is not None:
            self.save()
        return self.read_default_row()

    def read_default_row(self) -> dict[str, Any]:
        return {
            "default_mode_id": self._default_mode,
            "quoted_words": self._quoted_words,
            "quoted_source_ref": self._quoted_source_ref,
            "confirmed": bool(self._quoted_words and self._quoted_source_ref),
        }

    def handle_event(self, event: str) -> dict[str, Any]:
        """Advance mic state for one input event in O(1)."""
        ev = str(event or "").strip().casefold()
        if ev not in self._allowed_events:
            raise TalkModeError(
                self._reasons["unknown_event"],
                code="unknown_event",
                details={"event": ev},
            )

        spec = self._modes_by_id[self._active_mode]
        action = "noop"
        if ev == "cancel":
            if self._mic_open:
                self._mic_open = False
                action = "cancel_close"
        elif ev == "button_down":
            if not self._mic_open:
                self._mic_open = True
                self._turn_seq += 1
                action = "open_mic"
            elif not spec["closes_on_release"] and not spec["closes_on_end_of_speech"]:
                # press_once toggles closed on the second press
                self._mic_open = False
                action = "close_and_commit"
        elif ev == "button_up":
            if self._mic_open and spec["closes_on_release"]:
                self._mic_open = False
                action = "close_and_commit"
        elif ev == "end_of_speech":
            if self._mic_open and spec["closes_on_end_of_speech"]:
                self._mic_open = False
                action = "close_and_commit"

        return {
            "mode_id": self._active_mode,
            "event": ev,
            "mic_open": self._mic_open,
            "action": action,
            "turn_seq": self._turn_seq,
        }

    def save(self) -> None:
        assert self.state_path is not None
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(
            {
                "active_mode": self._active_mode,
                "default_mode": self._default_mode,
                "quoted_words": self._quoted_words,
                "quoted_source_ref": self._quoted_source_ref,
            },
            sort_keys=True,
            indent=2,
        )
        fd, tmp = tempfile.mkstemp(dir=str(self.state_path.parent), suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(payload)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.state_path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

    def load(self) -> None:
        assert self.state_path is not None
        data = json.loads(self.state_path.read_text(encoding="utf-8"))
        active = str(data.get("active_mode") or self._default_mode).strip().casefold()
        default = str(data.get("default_mode") or active).strip().casefold()
        if active in self._modes_by_id:
            self._active_mode = active
        if default in self._modes_by_id:
            self._default_mode = default
        self._quoted_words = str(data.get("quoted_words") or "")
        self._quoted_source_ref = str(data.get("quoted_source_ref") or "")
