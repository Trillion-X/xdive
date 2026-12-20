"""V46-tl521: Workspace-wide anchored comments and live talk-to-cursor hub.

Extends live workspace cursors across every surface kind (documents, timelines, code editors,
browsers, boards, screen layers) with anchored comment threads and direct voice-to-cursor
dispatch. Reads all limits, anchor kinds, and token/Host/Origin security guards from open DATA
in ``read-data/cursor-comments-policy.json``. Every actor (person, agent, device, script) uses the
same row format with ``made_by`` as a recorded fact.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import time
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "cursor-comments-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class CursorCommentError(ValueError):
    """Raised fail-closed when comment creation, security validation, or cursor dispatch fails."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_cursor_comments_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class CursorCommentHub:
    """Manages anchored workspace comments and spoken directives aimed at a live cursor."""

    def __init__(
        self,
        *,
        policy_path: str | os.PathLike[str] | None = None,
        expected_token: str | None = None,
        allowed_origins: tuple[str, ...] | None = None,
    ) -> None:
        self.policy = load_cursor_comments_policy(policy_path)
        self._actor_kinds = frozenset(self.policy["allowed_actor_kinds"])
        self._surfaces = frozenset(self.policy["allowed_surface_kinds"])
        self._anchors = frozenset(self.policy["allowed_anchor_kinds"])
        self._max_chars = int(self.policy["max_comment_chars"])
        self._allowed_hosts = frozenset(
            h.strip().casefold() for h in self.policy.get("allowed_hosts", ())
        )
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._expected_token = expected_token
        self._allowed_origins = (
            frozenset(o.strip().casefold() for o in allowed_origins)
            if allowed_origins is not None
            else None
        )
        self._seq = 0
        self._threads: dict[str, dict[str, Any]] = {}
        self._surface_index: dict[str, list[str]] = {}
        self._cursor_positions: dict[tuple[str, str], dict[str, Any]] = {}

    def verify_request_guard(
        self,
        *,
        token: str | None,
        host: str | None,
        origin: str | None = None,
    ) -> None:
        """Fail-closed token, Host, and Origin verification for remote/HTTP comment calls."""
        if self._expected_token is not None:
            if not token or not hmac.compare_digest(token, self._expected_token):
                raise CursorCommentError(
                    self._reasons["unauthorized_request"],
                    code="unauthorized_request",
                    details={"reason": "bad_token"},
                )
        if host is not None:
            bare_host = host.split(":", 1)[0].strip().casefold()
            if bare_host not in self._allowed_hosts:
                raise CursorCommentError(
                    self._reasons["unauthorized_request"],
                    code="unauthorized_request",
                    details={"reason": "disallowed_host", "host": host},
                )
        if self._allowed_origins is not None:
            norm_origin = (origin or "").strip().casefold()
            if norm_origin not in self._allowed_origins:
                raise CursorCommentError(
                    self._reasons["unauthorized_request"],
                    code="unauthorized_request",
                    details={"reason": "disallowed_origin", "origin": origin},
                )

    def track_cursor(
        self,
        *,
        surface_id: str,
        surface_kind: str,
        actor_id: str,
        actor_kind: str,
        x: float,
        y: float,
        element_id: str | None = None,
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        sk = surface_kind.strip().casefold()
        ak = actor_kind.strip().casefold()
        if sk not in self._surfaces:
            raise CursorCommentError(
                self._reasons["unsupported_surface_kind"],
                code="unsupported_surface_kind",
                details={"surface_kind": surface_kind},
            )
        if ak not in self._actor_kinds:
            raise CursorCommentError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        row = {
            "surface_id": surface_id,
            "surface_kind": sk,
            "actor_id": actor_id,
            "actor_kind": ak,
            "x": float(x),
            "y": float(y),
            "element_id": element_id,
            "ts_ms": int(ts_ms if ts_ms is not None else time.time() * 1000),
        }
        self._cursor_positions[(surface_id, actor_id)] = row
        return row

    def add_comment(
        self,
        *,
        surface_id: str,
        surface_kind: str,
        body: str,
        anchor_kind: str,
        anchor_payload: dict[str, Any],
        made_by: dict[str, str],
        target_actor_id: str | None = None,
        spoken_turn: bool = False,
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        sk = surface_kind.strip().casefold()
        ak_anchor = anchor_kind.strip().casefold()
        actor_kind = str(made_by.get("actor_kind") or "").strip().casefold()
        actor_id = str(made_by.get("actor_id") or "").strip()

        if sk not in self._surfaces:
            raise CursorCommentError(
                self._reasons["unsupported_surface_kind"],
                code="unsupported_surface_kind",
                details={"surface_kind": surface_kind},
            )
        if ak_anchor not in self._anchors:
            raise CursorCommentError(
                self._reasons["unsupported_anchor_kind"],
                code="unsupported_anchor_kind",
                details={"anchor_kind": anchor_kind},
            )
        if not actor_id or actor_kind not in self._actor_kinds:
            raise CursorCommentError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"made_by": made_by},
            )
        cleaned = body.strip()
        if not cleaned:
            raise CursorCommentError(
                self._reasons["empty_comment_body"],
                code="empty_comment_body",
            )
        if len(cleaned) > self._max_chars:
            raise CursorCommentError(
                self._reasons["comment_too_long"],
                code="comment_too_long",
                details={"length": len(cleaned), "max_chars": self._max_chars},
            )

        self._seq += 1
        thread_id = f"thread-{self._seq}"
        now = int(ts_ms if ts_ms is not None else time.time() * 1000)
        message = {
            "message_id": f"{thread_id}-m1",
            "body": cleaned,
            "spoken_turn": bool(spoken_turn),
            "made_by": {"actor_id": actor_id, "actor_kind": actor_kind},
            "ts_ms": now,
        }
        receipt = hashlib.sha256(
            json.dumps(
                {
                    "thread_id": thread_id,
                    "surface_id": surface_id,
                    "anchor_kind": ak_anchor,
                    "anchor": anchor_payload,
                    "body": cleaned,
                    "actor_id": actor_id,
                },
                sort_keys=True,
            ).encode("utf-8")
        ).hexdigest()

        thread = {
            "thread_id": thread_id,
            "surface_id": surface_id,
            "surface_kind": sk,
            "state": "open",
            "anchor_kind": ak_anchor,
            "anchor": dict(anchor_payload),
            "target_actor_id": target_actor_id,
            "messages": [message],
            "receipt_sha256": receipt,
            "created_ms": now,
            "updated_ms": now,
        }
        self._threads[thread_id] = thread
        self._surface_index.setdefault(surface_id, []).append(thread_id)
        return thread

    def speak_to_cursor(
        self,
        *,
        surface_id: str,
        target_cursor_actor_id: str,
        utterance: str,
        speaker: dict[str, str],
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        """Address a live cursor by voice, binding the utterance to the cursor's live coordinates."""
        cursor = self._cursor_positions.get((surface_id, target_cursor_actor_id))
        if cursor is None:
            raise CursorCommentError(
                self._reasons["target_cursor_not_found"],
                code="target_cursor_not_found",
                details={"surface_id": surface_id, "target_cursor_actor_id": target_cursor_actor_id},
            )
        anchor_payload: dict[str, Any] = {
            "x": cursor["x"],
            "y": cursor["y"],
            "cursor_actor_id": target_cursor_actor_id,
        }
        if cursor.get("element_id"):
            anchor_payload["element_id"] = cursor["element_id"]
        thread = self.add_comment(
            surface_id=surface_id,
            surface_kind=cursor["surface_kind"],
            body=utterance,
            anchor_kind="cursor_point",
            anchor_payload=anchor_payload,
            made_by=speaker,
            target_actor_id=target_cursor_actor_id,
            spoken_turn=True,
            ts_ms=ts_ms,
        )
        return {
            "dispatched": True,
            "target_cursor": cursor,
            "thread": thread,
            "dispatch_envelope": {
                "route": "cursor_voice_directive",
                "target_actor_id": target_cursor_actor_id,
                "surface_id": surface_id,
                "surface_kind": cursor["surface_kind"],
                "coords": {"x": cursor["x"], "y": cursor["y"]},
                "element_id": cursor.get("element_id"),
                "utterance": utterance.strip(),
                "thread_id": thread["thread_id"],
                "made_by": dict(speaker),
            },
        }

    def reply_comment(
        self,
        *,
        thread_id: str,
        body: str,
        made_by: dict[str, str],
        spoken_turn: bool = False,
        next_state: str | None = None,
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        thread = self._threads.get(thread_id)
        if thread is None:
            raise CursorCommentError(
                self._reasons["thread_not_found"],
                code="thread_not_found",
                details={"thread_id": thread_id},
            )
        cleaned = body.strip()
        if not cleaned:
            raise CursorCommentError(
                self._reasons["empty_comment_body"],
                code="empty_comment_body",
            )
        actor_kind = str(made_by.get("actor_kind") or "").strip().casefold()
        actor_id = str(made_by.get("actor_id") or "").strip()
        if not actor_id or actor_kind not in self._actor_kinds:
            raise CursorCommentError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"made_by": made_by},
            )
        now = int(ts_ms if ts_ms is not None else time.time() * 1000)
        msg_num = len(thread["messages"]) + 1
        thread["messages"].append(
            {
                "message_id": f"{thread_id}-m{msg_num}",
                "body": cleaned,
                "spoken_turn": bool(spoken_turn),
                "made_by": {"actor_id": actor_id, "actor_kind": actor_kind},
                "ts_ms": now,
            }
        )
        if next_state and next_state in self.policy["allowed_thread_states"]:
            thread["state"] = next_state
        thread["updated_ms"] = now
        return thread

    def list_surface_threads(self, surface_id: str) -> list[dict[str, Any]]:
        return [self._threads[tid] for tid in self._surface_index.get(surface_id, ())]

    def save_state(self, path: str | os.PathLike[str]) -> Path:
        out = Path(path)
        out.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "seq": self._seq,
            "threads": list(self._threads.values()),
            "cursors": list(self._cursor_positions.values()),
        }
        out.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        return out

    @classmethod
    def load_state(
        cls,
        path: str | os.PathLike[str],
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> CursorCommentHub:
        payload = json.loads(Path(path).read_text(encoding="utf-8"))
        hub = cls(policy_path=policy_path)
        hub._seq = int(payload.get("seq", 0))
        for cur in payload.get("cursors", []):
            hub._cursor_positions[(cur["surface_id"], cur["actor_id"])] = cur
        for th in payload.get("threads", []):
            hub._threads[th["thread_id"]] = th
            hub._surface_index.setdefault(th["surface_id"], []).append(th["thread_id"])
        return hub
