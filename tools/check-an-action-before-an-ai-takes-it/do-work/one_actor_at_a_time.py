"""One actor acts on this computer at a time: an exclusive lock on a file.

A run that moves the pointer or types holds an exclusive lock on one file path. Another run that would act while it is
held is refused at once, with AgentActing; a file that cannot be opened is refused with LockUnavailable. The lock is flock
on macOS and Linux and msvcrt.locking on Windows. Both belong to the open file, so a process that crashes or is killed
lets go at once, and two holders in one process exclude each other like two processes do.

The path and the refusal texts are the caller's: the path is passed to acting(), and the texts default to read-data/
acting-lock.json. Carried from Freefall src/freefall/safety/acting.py (origin/main 9a81e12), behaviour unchanged.
"""

from __future__ import annotations

import json
import os
import re
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator, Mapping, Sequence

try:
    import fcntl
except ImportError:  # Windows: msvcrt.locking below instead
    fcntl = None
try:
    import msvcrt
except ImportError:  # macOS and Linux: fcntl.flock above
    msvcrt = None

DATA = Path(__file__).resolve().parent.parent / "read-data" / "acting-lock.json"


def _texts() -> dict:
    return json.loads(DATA.read_text(encoding="utf-8"))


class AgentActing(ValueError):
    """Another holder has the lock. A ValueError, so callers get its message."""

    def __init__(self, message: str | None = None):
        super().__init__(_texts()["busy"] if message is None else message)


class LockUnavailable(AgentActing):
    """The lock file cannot be created or opened: the run refuses, since it could not tell whether another one acts."""

    def __init__(self, exc: OSError, template: str | None = None):
        why = exc.strerror or type(exc).__name__
        text = _texts()["unavailable"] if template is None else template
        super().__init__(text.format(why=why))


class AppNotAllowed(AgentActing):
    """V72-10a: AI actor tried to act in an app outside its per-app allow list."""

    def __init__(
        self,
        app: str,
        actor: str = "default",
        allowed: Sequence[str] = (),
        *,
        data_path: Path = DATA,
    ):
        texts = json.loads(Path(data_path).read_text(encoding="utf-8"))
        self.app = app
        self.actor = actor
        self.allowed = tuple(allowed)
        if self.allowed:
            tpl = texts["app_not_allowed"]
            msg = tpl.format(actor=actor, app=app, allowed=", ".join(self.allowed))
        else:
            tpl = texts["app_allow_list_empty"]
            msg = tpl.format(actor=actor, app=app)
        super().__init__(msg)


def _norm_app_token(value: str) -> str:
    return re.sub(r"[^a-z0-9]+", "", value.strip().lower())


def _app_matches_entry(app: str, entry: str) -> bool:
    a = app.strip().lower()
    e = entry.strip().lower()
    if not a or not e:
        return False
    if e == "*":
        return True
    if a == e:
        return True
    a_tail = a.rsplit(".", 1)[-1]
    e_tail = e.rsplit(".", 1)[-1]
    an, en = _norm_app_token(a), _norm_app_token(e)
    atn, etn = _norm_app_token(a_tail), _norm_app_token(e_tail)
    if an == en or atn == etn:
        return True
    if "." in a and "." not in e and len(en) >= 4 and atn.startswith(en):
        return True
    if "." in e and "." not in a and len(an) >= 4 and etn.startswith(an):
        return True
    return False


def load_app_allow_list(data_path: Path = DATA) -> dict[str, list[str]]:
    """Read per-actor app allow lists from DATA (`read-data/acting-lock.json`)."""
    raw = json.loads(Path(data_path).read_text(encoding="utf-8")).get("per_app_allow_list") or {}
    out: dict[str, list[str]] = {}
    if isinstance(raw, Mapping):
        for k, v in raw.items():
            if str(k).startswith("_"):
                continue
            if isinstance(v, list):
                out[str(k)] = [str(item).strip() for item in v if str(item).strip()]
    return out


def check_app_allowed(
    app: str,
    actor: str = "default",
    *,
    allow_list: Mapping[str, Sequence[str]] | Sequence[str] | None = None,
    data_path: Path = DATA,
    killswitch: Any | None = None,
) -> bool:
    """V72-10a: Verify kill switch is clear and `app` is in `actor`'s per-app allow list.

    Raises AgentActing if `killswitch.stopped` is True, or AppNotAllowed (with words from
    `read-data/acting-lock.json`) if `app` is not permitted for `actor`.
    """
    if killswitch is not None and getattr(killswitch, "stopped", False):
        texts = json.loads(Path(data_path).read_text(encoding="utf-8"))
        raise AgentActing(texts.get("stopped", "Stopped by kill switch"))
    if allow_list is None:
        table = load_app_allow_list(data_path)
        allowed = list(table.get(actor, table.get("default", ())))
    elif isinstance(allow_list, Mapping):
        allowed = [str(x).strip() for x in allow_list.get(actor, allow_list.get("default", ())) if str(x).strip()]
    else:
        allowed = [str(x).strip() for x in allow_list if str(x).strip()]

    if any(_app_matches_entry(app, entry) for entry in allowed):
        return True
    raise AppNotAllowed(app, actor=actor, allowed=allowed, data_path=data_path)


def _try_lock(fd: int) -> bool:
    if fcntl is not None:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        return True
    if msvcrt is not None:
        os.lseek(fd, 0, os.SEEK_SET)
        try:
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        except OSError:
            return False
        return True
    return True  # no lock call on this system


@contextmanager
def acting(
    path: Path,
    busy: str | None = None,
    unavailable: str | None = None,
    *,
    app: str | None = None,
    actor: str = "default",
    allow_list: Mapping[str, Sequence[str]] | Sequence[str] | None = None,
    data_path: Path = DATA,
    killswitch: Any | None = None,
) -> Iterator[None]:
    """Hold the lock at `path` for the block; AgentActing at once if another holder has it, LockUnavailable if the
    file cannot be opened. When `app` is given (or `killswitch` is active), enforces V72-10a per-app allow list
    and stop-everything kill switch before taking the lock."""
    if killswitch is not None and getattr(killswitch, "stopped", False):
        texts = json.loads(Path(data_path).read_text(encoding="utf-8"))
        raise AgentActing(texts.get("stopped", "Stopped by kill switch"))
    if app is not None:
        check_app_allowed(app, actor=actor, allow_list=allow_list, data_path=data_path, killswitch=killswitch)
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    except OSError as exc:
        raise LockUnavailable(exc, unavailable) from None
    try:
        if not _try_lock(fd):
            raise AgentActing(busy)
        try:
            yield
        finally:
            if fcntl is None and msvcrt is not None:
                os.lseek(fd, 0, os.SEEK_SET)
                msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
    finally:
        os.close(fd)  # closing releases a flock
