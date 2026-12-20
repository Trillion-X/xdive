"""V46-tl630: Unified 'Do This Now' screen composer.

Joins one next task's today's prompts, script lines, and start-camera trigger into
a single focused screen payload per actor (uniform actor model), blocking missing
slots and multi-task sprawl fail-closed and serving reads in O(1).
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "do-this-now-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class DoThisNowError(ValueError):
    """Raised fail-closed when the single do-this-now screen contract is violated."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_do_this_now_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class DoThisNowComposer:
    """Decide-once composer joining prompts, script, and start-camera into one screen."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_do_this_now_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._screen_id: str = self.policy["screen_id"]
        self._max_primary = int(self.policy["max_primary_tasks"])
        self._max_prompts = int(self.policy["max_prompts"])
        self._camera_action_kind: str = self.policy["camera_action_kind"]
        self._required_slots = tuple(self.policy["required_slots"])
        self._allowed_actors = frozenset(self.policy["allowed_actor_kinds"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._screens_by_actor: dict[str, dict[str, Any]] = {}
        self._revision: int = 0

        if self.store_path is not None and self.store_path.exists():
            self.load()

    def validate_task_batch(self, tasks: list[dict[str, Any]]) -> None:
        """Fail closed if a caller attempts to cram more than one primary task onto the screen."""
        if len(tasks) > self._max_primary:
            raise DoThisNowError(
                self._reasons["multiple_primary_tasks_blocked"],
                code="multiple_primary_tasks_blocked",
                details={"supplied_tasks": len(tasks), "max_primary_tasks": self._max_primary},
            )

    def set_next_task(
        self,
        *,
        actor_id: str,
        actor_kind: str,
        task_id: str,
        headline: str,
        todays_prompts: list[str],
        script_lines: list[str],
        camera_target: str,
        camera_action_kind: str | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Compile and cache one unified do-this-now screen for an actor."""
        if actor_kind not in self._allowed_actors:
            raise DoThisNowError(
                self._reasons["unknown_actor_kind"],
                code="unknown_actor_kind",
                details={"actor_kind": actor_kind},
            )
        clean_prompts = [p.strip() for p in todays_prompts if isinstance(p, str) and p.strip()]
        if not clean_prompts:
            raise DoThisNowError(
                self._reasons["empty_prompts"],
                code="empty_prompts",
                details={"actor_id": actor_id},
            )
        if len(clean_prompts) > self._max_prompts:
            raise DoThisNowError(
                self._reasons["too_many_prompts"],
                code="too_many_prompts",
                details={"count": len(clean_prompts), "max_prompts": self._max_prompts},
            )

        clean_script = [s.strip() for s in script_lines if isinstance(s, str) and s.strip()]
        if self.policy.get("require_non_empty_script", True) and not clean_script:
            raise DoThisNowError(
                self._reasons["empty_script"],
                code="empty_script",
                details={"actor_id": actor_id},
            )

        action_kind = camera_action_kind or self._camera_action_kind
        clean_target = (camera_target or "").strip()
        if action_kind != self._camera_action_kind or (self.policy.get("require_camera_target", True) and not clean_target):
            raise DoThisNowError(
                self._reasons["camera_action_invalid"],
                code="camera_action_invalid",
                details={"camera_target": clean_target, "action_kind": action_kind},
            )

        self._revision += 1
        body = {
            "screen_id": self._screen_id,
            "actor_id": actor_id.strip(),
            "actor_kind": actor_kind,
            "task_id": task_id.strip(),
            "headline": headline.strip(),
            "todays_prompts": tuple(clean_prompts),
            "script": {
                "lines": tuple(clean_script),
                "line_count": len(clean_script),
            },
            "start_camera_action": {
                "kind": action_kind,
                "camera_target": clean_target,
                "state": "ready",
            },
            "slots_present": self._required_slots,
            "revision": self._revision,
        }
        raw = json.dumps(body, sort_keys=True, separators=(",", ":"), default=list).encode("utf-8")
        body["digest"] = hashlib.sha256(raw).hexdigest()
        self._screens_by_actor[body["actor_id"]] = body
        if persist and self.store_path is not None:
            self.save()
        return body

    def get_screen(self, actor_id: str) -> dict[str, Any]:
        """O(1) read of the actor's pre-compiled do-this-now screen."""
        screen = self._screens_by_actor.get(actor_id)
        if screen is None:
            raise DoThisNowError(
                self._reasons["actor_not_found"],
                code="actor_not_found",
                details={"actor_id": actor_id},
            )
        return screen

    def trigger_start_camera(self, actor_id: str, *, persist: bool = True) -> dict[str, Any]:
        """Start the camera directly from the unified screen and return a receipt."""
        screen = self.get_screen(actor_id)
        updated = dict(screen)
        action = dict(screen["start_camera_action"])
        action["state"] = "recording"
        updated["start_camera_action"] = action
        self._revision += 1
        updated["revision"] = self._revision
        raw = json.dumps(updated, sort_keys=True, separators=(",", ":"), default=list).encode("utf-8")
        updated["digest"] = hashlib.sha256(raw).hexdigest()
        self._screens_by_actor[actor_id] = updated
        if persist and self.store_path is not None:
            self.save()
        return {
            "ok": True,
            "actor_id": actor_id,
            "task_id": updated["task_id"],
            "camera_target": action["camera_target"],
            "state": action["state"],
            "digest": updated["digest"],
        }

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "revision": self._revision,
            "screens": {k: v for k, v in self._screens_by_actor.items()},
        }
        raw = json.dumps(payload, indent=2, sort_keys=True, default=list) + "\n"
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), prefix=".dtn-", suffix=".tmp")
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
        self._screens_by_actor = {}
        self._revision = int(data.get("revision", 0))
        for actor_id, sc in data.get("screens", {}).items():
            sc["todays_prompts"] = tuple(sc["todays_prompts"])
            sc["script"]["lines"] = tuple(sc["script"]["lines"])
            sc["slots_present"] = tuple(sc["slots_present"])
            self._screens_by_actor[actor_id] = sc
