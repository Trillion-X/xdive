"""Executor: runs validated commands as OS input (live) or records them (dry-run)."""

from __future__ import annotations

import asyncio
import os
import signal
import sys
import time
from copy import deepcopy
from dataclasses import dataclass, field
from typing import Any, Callable

from .events import HeldState, OSEvent, plan_events, release_all
from .mapping import Mapping

INPUT_VERBS = {"move", "click", "double", "drag", "scroll", "type", "press", "hold", "release", "wait"}
ELEMENT_VERBS = {"el_press", "el_type", "el_focus"}
DEFAULT_AGENT = "assistant"


class _NullKillSwitch:
    """Default no-op kill switch when a caller does not inject one."""

    stopped: bool = False


class _MonotonicClock:
    def now(self) -> float:
        return time.monotonic()


def type_refusal(n: int, limit: int) -> str | None:
    """Why a type line of `n` characters is refused where one line types at
    most `limit`, else None."""
    if n <= limit:
        return None
    return (
        f"type of {n} characters refused: this computer types at most {limit} characters in one "
        f"type line. Nothing was typed. Split the text into type lines of at most {limit} characters each."
    )


@dataclass(frozen=True)
class AppSnapshot:
    """Running apps and frontmost app captured at run start or end (V76-18c)."""

    running_apps: tuple[str, ...]
    frontmost_app: str | None
    taken_at: float = field(default_factory=time.monotonic)


@dataclass
class CleanupReport:
    """Result of end-of-run cleanup and start-vs-end app state verification (V76-18c)."""

    released_events: list[OSEvent] = field(default_factory=list)
    leftover_held_keys: list[str] = field(default_factory=list)
    leftover_held_button: str | None = None
    terminated_pids: list[int] = field(default_factory=list)
    leftover_owned_pids: list[int] = field(default_factory=list)
    added_apps: list[str] = field(default_factory=list)
    removed_apps: list[str] = field(default_factory=list)
    frontmost_changed: bool = False
    start_frontmost: str | None = None
    end_frontmost: str | None = None

    @property
    def leftover_held_count(self) -> int:
        return len(self.leftover_held_keys) + (1 if self.leftover_held_button else 0)

    @property
    def apps_changed_count(self) -> int:
        return len(self.added_apps) + len(self.removed_apps) + (1 if self.frontmost_changed else 0)

    @property
    def clean(self) -> bool:
        return (
            self.leftover_held_count == 0
            and not self.leftover_owned_pids
            and self.apps_changed_count == 0
        )


def snapshot_running_apps() -> AppSnapshot:
    """Capture regular running apps and the frontmost app on macOS (non-intrusive read-only)."""
    if sys.platform == "darwin":
        try:
            from AppKit import NSApplicationActivationPolicyRegular, NSWorkspace

            ws = NSWorkspace.sharedWorkspace()
            apps = sorted(
                {
                    str(app.bundleIdentifier() or app.localizedName() or "")
                    for app in ws.runningApplications()
                    if app.activationPolicy() == NSApplicationActivationPolicyRegular
                    and (app.bundleIdentifier() or app.localizedName())
                }
            )
            front = ws.frontmostApplication()
            front_name = str(front.bundleIdentifier() or front.localizedName()) if front else None
            return AppSnapshot(tuple(apps), front_name)
        except Exception:
            pass
    return AppSnapshot((), None)


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _terminate_pid(pid: int, timeout_s: float = 0.5) -> bool:
    """Terminate an owned child PID cleanly (SIGTERM, then SIGKILL if still alive). Returns True if gone."""
    if not _pid_alive(pid):
        return True
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except OSError:
        return not _pid_alive(pid)
    deadline = time.monotonic() + max(0.05, timeout_s)
    while time.monotonic() < deadline:
        try:
            os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            pass
        if not _pid_alive(pid):
            return True
        time.sleep(0.01)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return True
    except OSError:
        pass
    try:
        os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        pass
    time.sleep(0.02)
    return not _pid_alive(pid)


@dataclass
class ExecResult:
    command: Any
    events: list[OSEvent] = field(default_factory=list)
    posted_t: float | None = None  # session time the last OS event was posted
    # A remote client's own clock when it posted the input (its ack's `at`),
    # comparable with frames' `captured`; None for local input.
    posted_client_t: float | None = None
    injected: bool = False
    error: str | None = None
    opened_app: str | None = None
    point: tuple[float, float] | None = None  # where the act's first pointer event went (screen points)


class Executor:
    def __init__(
        self,
        backend: Any,
        clock: Any = None,
        killswitch: Any = None,
        live: bool = False,
        cursor: Any = None,
        steps: Any = None,
        *,
        agent: str = DEFAULT_AGENT,
        client_label: str = "app client",
    ):
        self.backend = backend
        self.clock = clock if clock is not None else _MonotonicClock()
        self.killswitch = killswitch if killswitch is not None else _NullKillSwitch()
        self.live = live
        # The visible pointer of the actor acting here: it moves to each act's point before the act.
        self.cursor = cursor
        # The live edit room's step history: every act's row is kept here, refused acts too.
        self.steps = steps
        self.agent = agent
        self.client_label = client_label
        self.user_event_count: Callable[[], int] | None = None
        self.held = HeldState()
        # Where the last posted pointer event went, and where the held mouse
        # button went down: release_all lets go there.
        self.pointer: tuple[float, float] | None = None
        self.pressed_at: tuple[float, float] | None = None
        # V76-18c run-start snapshot + owned process tracking for end-of-run cleanup check.
        self._app_snapshot_fn: Callable[[], AppSnapshot] = snapshot_running_apps
        self.start_snapshot: AppSnapshot | None = None
        self._owned_processes: list[Any] = []

    def begin_run(self, app_snapshot_fn: Callable[[], AppSnapshot] | None = None) -> AppSnapshot:
        """Capture start-of-run app snapshot and reset owned-process tracking (V76-18c)."""
        if app_snapshot_fn is not None:
            self._app_snapshot_fn = app_snapshot_fn
        self._owned_processes.clear()
        self.start_snapshot = self._app_snapshot_fn()
        return self.start_snapshot

    def register_owned_process(self, proc_or_pid: Any) -> int:
        """Register a subprocess.Popen or integer PID owned by this run for end-of-run cleanup."""
        pid = int(proc_or_pid.pid) if hasattr(proc_or_pid, "pid") else int(proc_or_pid)
        self._owned_processes.append(proc_or_pid)
        return pid

    def end_of_run_cleanup(self, *, terminate_timeout_s: float = 0.5) -> CleanupReport:
        """V76-18c: Release all held inputs, clean up owned processes, and verify apps match start snapshot."""
        released = self.release_all()
        terminated: list[int] = []
        leftover_pids: list[int] = []

        for entry in list(self._owned_processes):
            pid = int(entry.pid) if hasattr(entry, "pid") else int(entry)
            if hasattr(entry, "poll") and entry.poll() is not None:
                continue
            if not hasattr(entry, "poll") and not _pid_alive(pid):
                continue
            if hasattr(entry, "terminate"):
                try:
                    entry.terminate()
                    entry.wait(timeout=max(0.05, terminate_timeout_s))
                    terminated.append(pid)
                    continue
                except Exception:
                    try:
                        entry.kill()
                        entry.wait(timeout=0.2)
                        terminated.append(pid)
                        continue
                    except Exception:
                        pass
            if _terminate_pid(pid, timeout_s=terminate_timeout_s):
                terminated.append(pid)
            else:
                leftover_pids.append(pid)
        self._owned_processes.clear()

        end_snap = self._app_snapshot_fn()
        start_snap = self.start_snapshot
        added: list[str] = []
        removed: list[str] = []
        front_changed = False
        if start_snap is not None:
            start_set = set(start_snap.running_apps)
            end_set = set(end_snap.running_apps)
            added = sorted(end_set - start_set)
            removed = sorted(start_set - end_set)
            front_changed = start_snap.frontmost_app != end_snap.frontmost_app

        return CleanupReport(
            released_events=released,
            leftover_held_keys=list(self.held.keys),
            leftover_held_button=self.held.button,
            terminated_pids=terminated,
            leftover_owned_pids=leftover_pids,
            added_apps=added,
            removed_apps=removed,
            frontmost_changed=front_changed,
            start_frontmost=start_snap.frontmost_app if start_snap else None,
            end_frontmost=end_snap.frontmost_app,
        )

    async def execute(self, cmd: Any, frame: Any) -> ExecResult:
        res = await self._execute(cmd, frame)
        if self.steps is not None:
            outcome = "refused" if res.error else "done"
            self.steps.keep(self.agent, cmd.summary(), res.point, outcome, res.error or "", cmd.reason)
        return res

    async def _execute(self, cmd: Any, frame: Any) -> ExecResult:
        res = ExecResult(cmd)
        if cmd.verb in ELEMENT_VERBS:
            # Only a client that sent the element table can act on its ids.
            res.error = "element commands need a client with an element table"
            return res
        if cmd.verb == "open" and self.live:
            # Opening apps and folders is done by the host app client.
            res.error = f"open needs the {self.client_label}"
            return res
        if cmd.verb == "copy" and self.live:
            res.error = f"copy needs the {self.client_label}"
            return res
        if cmd.verb not in INPUT_VERBS:
            res.posted_t = self.clock.now()
            return res
        limit = getattr(self.backend, "max_type_chars", None)
        if cmd.verb == "type" and limit is not None:
            # A backend that types one character at a time (Windows) takes at
            # most `limit` per line.
            res.error = type_refusal(len(cmd.args.get("text", "")), limit)
            if res.error:
                return res
        try:
            mapping = Mapping.for_frame(frame) if frame is not None else None
            res.events = plan_events(cmd, mapping, deepcopy(self.held))
        except Exception as exc:
            res.error = str(exc)
            return res
        target = next(((e.x, e.y) for e in res.events if e.x is not None and e.y is not None), None)
        res.point = target
        cursor_error = await self.show_cursor(cmd, target)
        if cursor_error:
            res.error = cursor_error
            self.release_all()
            return res
        try:
            await self._post_events(res)
        except BaseException:
            self.release_all()
            raise
        if res.error:
            self.release_all()
        res.posted_t = self.clock.now()
        res.injected = self.live and res.error is None
        return res

    async def show_cursor(self, cmd: Any, point: tuple[float, float] | None) -> str | None:
        """Move the acting actor's visible pointer to `point` (screen points) and show the line in its bubble.
        Without a point (typing) the bubble changes where the pointer already is. Returns an error text
        when the overlay is missing: the act is then refused, never done without its visible cursor."""
        if self.cursor is None:
            return None
        if point is None:
            point = self.pointer
        try:
            if point is None:
                self.cursor.say(self.agent, cmd.summary())
            else:
                await self.cursor.point(self.agent, point[0], point[1], cmd.summary())
        except Exception as exc:
            return f"agent cursor: {exc}"
        return None

    async def _post_events(self, res: ExecResult) -> None:
        prev: OSEvent | None = None
        count = self.user_event_count if self.live and res.command.verb == "type" else None
        before = count() if count is not None else 0
        posted = 0
        for index, ev in enumerate(res.events, 1):
            if self.killswitch.stopped:
                res.error = "stopped by kill switch"
                break
            if ev.kind == "sleep":
                await asyncio.sleep(ev.ms / 1000.0)
                continue
            if self.live and prev is not None and prev.kind == "mouse_move" and ev.kind == "mouse_down":
                await asyncio.sleep(0.015)  # let the target see hover before the press
            if self.killswitch.stopped:
                res.error = "stopped by kill switch"
                break
            self.backend.post(ev)
            posted = index
            if self.live and ev.kind == "unicode":
                # Backends pace each chunk synchronously. Let queued stops run
                # before the next chunk or a following command such as Enter.
                await asyncio.sleep(0)
                if self.killswitch.stopped:
                    res.error = "stopped by kill switch"
                    break
                if count is not None and count() != before:
                    res.error = "typing interrupted by user input"
                    break
            if ev.kind == "key_down" and ev.key not in self.held.keys:
                self.held.keys.append(ev.key)
            elif ev.kind == "key_up" and ev.key in self.held.keys:
                self.held.keys.remove(ev.key)
            elif ev.kind == "mouse_down":
                self.held.button = ev.button
                # `hold mouse` goes down where the last move left the pointer.
                self.pressed_at = (ev.x, ev.y) if ev.x is not None and ev.y is not None else self.pointer
            elif ev.kind == "mouse_up":
                self.held.button = None
                self.pressed_at = None
            if ev.x is not None and ev.y is not None:
                self.pointer = (ev.x, ev.y)
            prev = ev
        if self.live and res.error:
            # The CLI reports these events as posted. Omit the unsent tail.
            del res.events[posted:]

    def release_all(self) -> list[OSEvent]:
        """Let go of every held key and button: Esc twice, a stop, a failed
        line, a lost screen or the end of a run. A held mouse button is
        dragged back to where it went down and let go there, since a button
        fires where it is released. Posts even after the kill switch: it only
        lets go. A `release all` line from the planner is planned like any
        line and lets go where the pointer is."""
        back = self.pressed_at if self.held.button else None
        self.pressed_at = None
        evs = release_all(self.held)
        if back is not None:
            x, y = back
            evs = [OSEvent("mouse_drag", x, y, button=evs[0].button)] + [
                OSEvent("mouse_up", x, y, button=e.button) if e.kind == "mouse_up" else e for e in evs
            ]
            self.pointer = back
        for ev in evs:
            try:
                self.backend.post(ev)
            except Exception:
                pass
        return evs
