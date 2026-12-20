"""Host runtime hooks and sibling-tool resolver for canonical voice-turn orchestration.

Keeps `voice_turn` 100% blind, universal, dumb, agnostic, and generic (BUDAG):
- Zero host-app branding or hardcoded app names.
- Resolves orthogonal sibling tools (screen capture, OS input, live audio, safety gate,
  model routing, secret redaction, telemetry, element tables, routines, step log, cursors,
  settings) from `tools_root()` by default, OR accepts explicit overrides via `configure(...)`.
- Routes all screen marks / drawing through a pluggable `marks` adapter (defaulting to a
  safe no-op adapter; host apps wire `tools/addressed-marks` at startup).
"""

from __future__ import annotations

import asyncio
import importlib
import importlib.util
import json
import os
import re
import sys
from contextlib import asynccontextmanager
from pathlib import Path
from types import ModuleType
from typing import Any, Callable

_TOOL_DIR = Path(__file__).resolve().parents[3]


class _NullDrawBudget:
    def allow(self, *args: Any, **kwargs: Any) -> bool:
        return True

    def record(self, *args: Any, **kwargs: Any) -> None:
        return None


class _NullMarks:
    """Default no-op marks adapter; host apps bind canonical `addressed-marks` via `configure(marks=...)`."""

    DRAW_VERBS: frozenset[str] = frozenset()
    ALL_DRAW_VERBS: frozenset[str] = frozenset()
    ELEMENT_DRAW_VERBS: frozenset[str] = frozenset()
    DRAW_ALIASES: dict[str, str] = {}
    EVENT_KINDS: frozenset[str] = frozenset({"cleared", "dismissed"})
    _ID = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
    DrawBudget = _NullDrawBudget

    @staticmethod
    def parse(*args: Any, **kwargs: Any) -> Any:
        return None

    @staticmethod
    def format_line(cmd: Any) -> str:
        return str(getattr(cmd, "raw", ""))

    @staticmethod
    def to_frame(cmd: Any, width: int, height: int) -> Any:
        return cmd

    @staticmethod
    def is_legacy(cmd: Any) -> bool:
        return False

    @staticmethod
    def feedback_line(kind: str, ids: list[str], by: str) -> str:
        joined = ", ".join(ids) if ids else "all"
        return f"marks {kind} ({joined}) by {by}"


def _default_tools_root() -> Path:
    return _TOOL_DIR.parent


_STATE: dict[str, Any] = {
    "tools_root": _default_tools_root,
    "registry_env_vars": ("TOOL_REGISTRY_DIR",),
    "assistant_name": "the assistant",
    "planner_name": "assistant",
    "brain_version": "voice-turn/0.1",
    "session_prefix": "voice-turn",
    "log_prefix": "[voice-turn]",
    "app_keys_env": "VOICE_TURN_APP_KEYS",
    "smart_turn_env": "VOICE_TURN_SMART_TURN",
    "span_cli_env": "VOICE_TURN_SPAN_CLI",
    "pointer_env": "VOICE_TURN_POINTER",
    "line_join_ms_env": "VOICE_TURN_LINE_JOIN_MS",
    "marks": _NullMarks,
    "hearing_data": None,
    "get_provider": None,
    "get_decider": None,
    "key_vendor": None,
    "load_settings": None,
    "get_pointer": None,
    "cursor_rows": None,
    "step_log_factory": None,
    "agent_cursor_cls": None,
    "wake_module": None,
    "extra_greeting_names": (),
}

_LOADED_MODULES: dict[str, ModuleType] = {}


def configure(**kwargs: Any) -> None:
    """Bind host-specific adapters and metadata once at startup."""
    for key, value in kwargs.items():
        if key not in _STATE:
            raise KeyError(f"unknown voice_turn runtime hook: {key!r}")
        _STATE[key] = value


def get(key: str) -> Any:
    return _STATE[key]


def tools_root() -> Path:
    fn: Callable[[], Path] = _STATE["tools_root"]
    return Path(fn())


def ensure_sibling_on_path(tool_name: str, subpath: str = "do-work") -> Path:
    """Add `<tools_root>/<tool_name>/<subpath>` to sys.path when present and return it."""
    candidates: list[Path] = []
    for env_name in _STATE["registry_env_vars"]:
        env_val = os.environ.get(env_name)
        if env_val:
            candidates.append(Path(env_val) / "tools" / tool_name / subpath)
    candidates.append(tools_root() / tool_name / subpath)
    for path in candidates:
        if path.is_dir():
            s = str(path.resolve())
            if s not in sys.path:
                sys.path.insert(0, s)
            return path
    return candidates[-1]


def load_sibling_file(cache_key: str, tool_name: str, rel_file: str) -> ModuleType:
    """Load a standalone Python file from a sibling tool once and cache it."""
    if cache_key in _LOADED_MODULES:
        return _LOADED_MODULES[cache_key]
    candidates: list[Path] = []
    for env_name in _STATE["registry_env_vars"]:
        env_val = os.environ.get(env_name)
        if env_val:
            candidates.append(Path(env_val) / "tools" / tool_name / rel_file)
    candidates.append(tools_root() / tool_name / rel_file)
    for path in candidates:
        if path.is_file():
            spec = importlib.util.spec_from_file_location(f"voice_turn_sibling_{cache_key}", path.resolve())
            if spec is None or spec.loader is None:
                continue
            mod = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = mod
            spec.loader.exec_module(mod)
            _LOADED_MODULES[cache_key] = mod
            return mod
    raise FileNotFoundError(f"sibling tool file not found: {tool_name}/{rel_file}")


def sibling_pkg(tool_name: str, pkg_name: str, subpath: str = "do-work") -> ModuleType:
    """Ensure sibling tool is on sys.path and import `pkg_name`."""
    ensure_sibling_on_path(tool_name, subpath)
    return importlib.import_module(pkg_name)


def hearing_data() -> dict[str, Any]:
    hook = _STATE["hearing_data"]
    if callable(hook):
        return hook()
    if isinstance(hook, dict):
        return hook
    path = tools_root() / "capture-and-play-live-audio" / "read-data" / "hearing.json"
    if path.is_file():
        return json.loads(path.read_text(encoding="utf-8"))
    return {
        "fresh_s": 180.0,
        "ask_which": "Which one did you mean: {names}?",
        "mic": {"pause_phrases": ["pause"], "resume_phrases": ["resume", "continue", "unpause"]},
        "stop_on_onset": {"loudspeaker_transports": ["bltn"], "confirm_ms": 250, "speech_threshold": 0.7, "speech_share": 0.6},
        "line_join": {"floor_quiet_ms": 200, "join_window_ms": 2500},
    }


def marks() -> Any:
    return _STATE["marks"]


@asynccontextmanager
async def timeout_ctx(seconds: float):
    timeout_fn = getattr(asyncio, "timeout", None)
    if timeout_fn is not None:
        async with timeout_fn(seconds):
            yield
        return
    loop = asyncio.get_running_loop()
    task = asyncio.current_task(loop)
    timed_out = False

    def _cancel() -> None:
        nonlocal timed_out
        timed_out = True
        if task is not None:
            task.cancel()

    handle = loop.call_later(seconds, _cancel)
    try:
        yield
    except asyncio.CancelledError:
        if timed_out:
            raise TimeoutError from None
        raise
    finally:
        handle.cancel()
