"""One agent acts on this computer at a time (xdive's acting lock).

The lock itself is the registry tool check-an-action-before-an-ai-takes-it (do-work/one_actor_at_a_time.py), loaded from
the copy in tools/. This file keeps xdive's choices: the lock file's place (a fixed file in the user's home, whatever
data_dir says, so a run cannot pick another lock with --data-dir) and the refusal texts it passes in.
"""

from __future__ import annotations

from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

from ..tools_root import root as _tools_root

_TOOL = _tools_root() / "check-an-action-before-an-ai-takes-it" / "do-work" / "one_actor_at_a_time.py"
_spec = spec_from_file_location("xdive_tool_one_actor_at_a_time", _TOOL)
_lock = module_from_spec(_spec)
_spec.loader.exec_module(_lock)

AgentActing = _lock.AgentActing
AppNotAllowed = _lock.AppNotAllowed
LockUnavailable = _lock.LockUnavailable
check_app_allowed = _lock.check_app_allowed
load_app_allow_list = _lock.load_app_allow_list
FILE_NAME = "acting.lock"
MESSAGE = _lock._texts()["busy"]
UNAVAILABLE = _lock._texts()["unavailable"]


def lock_path() -> Path:
    """Fixed per user: a run cannot pick another lock with --data-dir."""
    return Path.home() / ".xdive" / FILE_NAME


def acting(*, app: str | None = None, actor: str = "default", allow_list=None, killswitch=None):
    """Hold the acting lock for the block; AgentActing at once if another run holds it, LockUnavailable if the lock
    file cannot be opened, AppNotAllowed if `app` is outside `actor`'s per-app allow list (V72-10a)."""
    return _lock.acting(
        lock_path(),
        MESSAGE,
        UNAVAILABLE,
        app=app,
        actor=actor,
        allow_list=allow_list,
        killswitch=killswitch,
    )
