"""V22 The reply follows the person's active device mid-reply: monotonic attention row, keyed playback row, and offline outbox.

Exact behavioral parity with ``src/attention-row.mjs``, ``src/line-outbox.mjs``, and
``tools/stream-an-answer-in-keyed-parts/src/playback-row.mjs``, with open BUDAG DATA in
``read-data/reply-follow-policy.json``. Zero hardcoded device or vendor names.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "reply-follow-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_reply_follow_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class ReplyFollowCoordinator:
    """Coordinates monotonic attention, keyed reply parts, and offline outbox across any set of device surfaces."""

    def __init__(
        self,
        *,
        state: dict[str, Any] | None = None,
        policy: dict[str, Any] | None = None,
        persist_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_reply_follow_policy()
        self._refusals = dict(self.cfg["refusals"])
        self._persist_path = Path(persist_path) if persist_path is not None else None
        if state is not None:
            self.attention = state["attention"]
            self.outbox = state["outbox"]
            self.playback = state["playback"]
        elif self._persist_path is not None and self._persist_path.is_file():
            loaded = json.loads(self._persist_path.read_text(encoding="utf-8"))
            self.attention = loaded["attention"]
            self.outbox = loaded["outbox"]
            self.playback = loaded["playback"]
        else:
            self.attention = {"seq": 0, "holder": None, "touches": []}
            self.outbox = {"next": 1, "lines": [], "delivered_through": 0}
            self.playback = {"replies": {}}

    def save(self) -> None:
        if self._persist_path is None:
            return
        self._persist_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self._persist_path.with_suffix(self._persist_path.suffix + ".tmp")
        tmp.write_text(json.dumps(self.snapshot(), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        tmp.replace(self._persist_path)

    def snapshot(self) -> dict[str, Any]:
        return {
            "attention": self.attention,
            "outbox": self.outbox,
            "playback": self.playback,
        }

    # --- Attention row (monotonic seq, never wall clock) ---

    def touch(self, surface_id: str) -> dict[str, Any]:
        self.attention["seq"] += 1
        seq = self.attention["seq"]
        self.attention["holder"] = surface_id
        self.attention["touches"].append({"seq": seq, "device": surface_id})
        self.save()
        return {"ok": True, "seq": seq, "holder": surface_id}

    def holder(self) -> dict[str, Any]:
        return {"ok": True, "seq": self.attention["seq"], "holder": self.attention["holder"]}

    # --- Keyed playback row (mid-reply device handoff) ---

    def add_part(self, reply_id: str, text: str, voice: str = "") -> dict[str, Any]:
        reply = self.playback["replies"].setdefault(reply_id, {"parts": [], "acked": -1, "by": []})
        key = len(reply["parts"])
        reply["parts"].append({"key": key, "text": text, "voice": voice})
        self.save()
        return {"ok": True, "key": key}

    def next_part(self, reply_id: str, *, surface_id: str | None = None) -> dict[str, Any]:
        reply = self.playback["replies"].get(reply_id)
        if reply is None:
            return {"ok": False, "reason": self._refusals["no_such_reply"]}
        if (
            surface_id is not None
            and self.cfg.get("require_holder_match_for_play", True)
            and self.attention["holder"] is not None
            and self.attention["holder"] != surface_id
        ):
            return {
                "ok": False,
                "reason": self._refusals["not_attention_holder"],
                "holder": self.attention["holder"],
                "surface": surface_id,
            }
        nxt_idx = reply["acked"] + 1
        part = reply["parts"][nxt_idx] if nxt_idx < len(reply["parts"]) else None
        return {
            "ok": True,
            "acked": reply["acked"],
            "holder": self.attention["holder"],
            "seq": self.attention["seq"],
            "part": part,
        }

    def ack_part(self, reply_id: str, key: int, surface_id: str) -> dict[str, Any]:
        reply = self.playback["replies"].get(reply_id)
        if reply is None:
            return {"ok": False, "reason": self._refusals["no_such_reply"]}
        if (
            self.cfg.get("require_holder_match_for_play", True)
            and self.attention["holder"] is not None
            and self.attention["holder"] != surface_id
        ):
            return {
                "ok": False,
                "reason": self._refusals["not_attention_holder"],
                "holder": self.attention["holder"],
                "surface": surface_id,
            }
        if key < 0 or key >= len(reply["parts"]):
            return {"ok": False, "reason": self._refusals["no_such_part"], "key": key}
        if key <= reply["acked"]:
            return {"ok": False, "reason": self._refusals["already_played"], "key": key, "acked": reply["acked"]}
        if key != reply["acked"] + 1:
            return {"ok": False, "reason": self._refusals["out_of_order"], "key": key, "acked": reply["acked"]}
        reply["acked"] = key
        reply["by"].append({"key": key, "surface": surface_id, "attention_seq": self.attention["seq"]})
        self.save()
        return {"ok": True, "key": key, "acked": key, "surface": surface_id}

    # --- Offline line outbox ---

    def keep_offline_line(self, text: str, *, origin_surface: str | None = None) -> dict[str, Any]:
        seq = self.outbox["next"]
        self.outbox["next"] += 1
        entry: dict[str, Any] = {"seq": seq, "text": text}
        if origin_surface is not None:
            entry["surface"] = origin_surface
        self.outbox["lines"].append(entry)
        self.save()
        return {"ok": True, "seq": seq}

    def deliver_on_wake(self) -> dict[str, Any]:
        through = int(self.outbox["delivered_through"])
        due = sorted(
            (line for line in self.outbox["lines"] if int(line["seq"]) > through),
            key=lambda line: int(line["seq"]),
        )
        if due:
            self.outbox["delivered_through"] = int(due[-1]["seq"])
            self.save()
        return {
            "ok": True,
            "delivered": due,
            "delivered_through": self.outbox["delivered_through"],
        }
