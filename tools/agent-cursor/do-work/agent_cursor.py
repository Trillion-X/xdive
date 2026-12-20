"""Generic Python client for the `agent-cursor` cubic-Bézier cursor overlay helper.

Speaks the JSONL protocol of `build/agent-cursor` and reads reusable skins from
`read-data/cursor-collection.json`. Supports N x N visibility filtering
(`all`, `none`, `only`, `hide`, `show`), per-actor skins/groups, and an optional
row-writer hook for persisting actor cursor positions.
"""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import time
from pathlib import Path
from typing import Any, Callable

TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BINARY = TOOL_ROOT / "build" / "agent-cursor"
DEFAULT_COLLECTION = TOOL_ROOT / "read-data" / "cursor-collection.json"
TRAVEL_S = 0.32
DEFAULT_AGENT = "assistant"
VISIBILITY_MODES = frozenset({"all", "none", "only", "hide", "show"})


def load_cursor_collection(path: str | os.PathLike | None = None) -> dict[str, Any]:
    """Load the reusable cursor skin collection JSON from `read-data/cursor-collection.json`."""
    target = Path(path) if path is not None else DEFAULT_COLLECTION
    if not target.exists():
        return {"version": 1, "defaultPreset": "indigo", "presets": {}}
    return json.loads(target.read_text(encoding="utf-8"))


class AgentCursor:
    def __init__(
        self,
        binary: str | os.PathLike | None = None,
        *,
        env_var: str = "AGENT_CURSOR_BIN",
        default_agent: str = DEFAULT_AGENT,
        row_writer: Callable[[str, float, float], None] | None = None,
        transport: Callable[[dict[str, Any]], None] | None = None,
    ):
        env_bin = os.environ.get(env_var) if env_var else None
        self.binary = Path(binary or env_bin or DEFAULT_BINARY)
        self.default_agent = default_agent
        self._row_writer = row_writer
        self._transport = transport
        self.proc: subprocess.Popen | None = None

    def start(self) -> None:
        if self._transport is not None:
            return
        if self.proc is not None and self.proc.poll() is None:
            return
        if not self.binary.exists():
            raise FileNotFoundError(f"agent cursor helper not built: {self.binary} (run build.sh)")
        self.proc = subprocess.Popen(
            [str(self.binary)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        ready = self.proc.stdout.readline().strip()
        if ready != "ready":
            raise RuntimeError(f"agent cursor helper did not start (said {ready!r})")

    def _send(self, message: dict[str, Any]) -> None:
        if self._transport is not None:
            self._transport(message)
            return
        if self.proc is None or self.proc.poll() is not None:
            self.start()
        self.proc.stdin.write(json.dumps(message, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

    async def point(
        self,
        agent: str,
        x: float,
        y: float,
        text: str,
        *,
        preset: str | None = None,
        skin: dict[str, Any] | None = None,
        groups: list[str] | None = None,
        persist: bool | None = None,
        idle_timeout: float | None = None,
        duration: float | None = None,
    ) -> None:
        """Glide `agent`'s pointer to (x, y), emit cursor row via `row_writer` if set, and wait."""
        self.move(
            agent,
            x,
            y,
            text,
            preset=preset,
            skin=skin,
            groups=groups,
            persist=persist,
            idle_timeout=idle_timeout,
            duration=duration,
        )
        if self._row_writer is not None:
            self._row_writer(agent, x, y)
        wait_s = TRAVEL_S if duration is None else max(0.06, min(float(duration), 2.0))
        await asyncio.sleep(wait_s)

    def move(
        self,
        agent: str,
        x: float,
        y: float,
        text: str,
        *,
        preset: str | None = None,
        skin: dict[str, Any] | None = None,
        groups: list[str] | None = None,
        persist: bool | None = None,
        idle_timeout: float | None = None,
        duration: float | None = None,
    ) -> None:
        """Glide `agent`'s pointer to (x, y) without waiting and without writing rows."""
        msg: dict[str, Any] = {
            "op": "point",
            "agent": agent,
            "x": float(x),
            "y": float(y),
            "text": text,
        }
        if preset is not None:
            msg["preset"] = preset
        if skin is not None:
            msg["skin"] = skin
        if groups is not None:
            msg["groups"] = list(groups)
        if persist is not None:
            msg["persist"] = bool(persist)
        if idle_timeout is not None:
            msg["idleTimeout"] = float(idle_timeout)
        if duration is not None:
            msg["duration"] = float(duration)
        self._send(msg)

    def say(self, agent: str, text: str) -> None:
        """Change the bubble of `agent` without moving its pointer."""
        self._send({"op": "text", "agent": agent, "text": text})

    def present_spoken_cue(
        self,
        agent: str,
        text: str,
        *,
        x: float | None = None,
        y: float | None = None,
        preset: str | None = None,
        duration: float = 0.0,
    ) -> float:
        """Emit a real-time spoken-line visual cue (V69) and return dispatch latency in ms."""
        t0 = time.perf_counter_ns()
        if x is not None and y is not None:
            msg: dict[str, Any] = {
                "op": "point",
                "agent": agent,
                "x": float(x),
                "y": float(y),
                "text": text,
                "duration": float(duration),
            }
            if preset is not None:
                msg["preset"] = preset
            self._send(msg)
        else:
            msg = {"op": "text", "agent": agent, "text": text}
            if preset is not None:
                msg["preset"] = preset
            self._send(msg)
        return (time.perf_counter_ns() - t0) / 1_000_000.0

    def style(
        self,
        agent: str | None = None,
        *,
        preset: str | None = None,
        skin: dict[str, Any] | None = None,
        groups: list[str] | None = None,
        persist: bool | None = None,
        idle_timeout: float | None = None,
    ) -> None:
        """Customize an actor's cursor preset, skin, groups, or persistence."""
        msg: dict[str, Any] = {"op": "style", "agent": self.default_agent if agent is None else agent}
        if preset is not None:
            msg["preset"] = preset
        if skin is not None:
            msg["skin"] = skin
        if groups is not None:
            msg["groups"] = list(groups)
        if persist is not None:
            msg["persist"] = bool(persist)
        if idle_timeout is not None:
            msg["idleTimeout"] = float(idle_timeout)
        self._send(msg)

    def group(self, agent: str, groups: list[str]) -> None:
        """Assign N x N visibility groups to `agent`."""
        self._send({"op": "group", "agent": agent, "groups": list(groups)})

    def visibility(
        self,
        mode: str,
        *,
        actors: list[str] | None = None,
        groups: list[str] | None = None,
        until: float | None = None,
    ) -> None:
        """Apply an N x N cursor visibility rule (`all`, `none`, `only`, `hide`, `show`)."""
        if mode not in VISIBILITY_MODES:
            raise ValueError(f"invalid visibility mode {mode!r}; expected one of {sorted(VISIBILITY_MODES)}")
        msg: dict[str, Any] = {"op": "visibility", "mode": mode}
        if actors is not None:
            msg["actors"] = list(actors)
        if groups is not None:
            msg["groups"] = list(groups)
        if until is not None:
            msg["until"] = float(until)
        self._send(msg)

    def hide(self, agent: str | None = None) -> None:
        self._send({"op": "hide", "agent": self.default_agent if agent is None else agent})

    @staticmethod
    def list_presets(path: str | os.PathLike | None = None) -> dict[str, dict[str, Any]]:
        """Return all named presets from `read-data/cursor-collection.json`."""
        return dict(load_cursor_collection(path).get("presets", {}))

    def close(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=5)
        self.proc = None
