"""Centralized canonical BUDAG tool loader & runtime hook binder for xdive.

Zero capability logic lives here: every helper resolves a tool folder under
`xdive.tools_root.root()` (with optional `XDIVE_TOOL_REGISTRY` / `TOOL_REGISTRY_DIR`
override), loads its module once, and keeps `sys.modules` and sibling `_runtime`
caches pointing at the exact same module object.
"""

from __future__ import annotations

import ctypes
import importlib
import importlib.util
import json
import os
import sys
from importlib.resources import files
from pathlib import Path
from types import ModuleType
from typing import Any

from . import tools_root

_FILE_CACHE: dict[tuple[str, str], ModuleType] = {}
_VOICE_TURN_CONFIGURED = False
_LIVE_CONFIGURED = False
_RUST_DAEMON_LIB: Any = None


def rust_daemon_op(op: str, **payload: Any) -> dict[str, Any]:
    """Call native arm64 `libxdive_daemon.dylib` (`xdive_daemon_screen_layer_op_json`)."""
    global _RUST_DAEMON_LIB
    lib = _RUST_DAEMON_LIB
    if lib is None:
        ext = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
        prefix = "" if sys.platform == "win32" else "lib"
        fname = f"{prefix}xdive_daemon.{ext}"
        cands: list[Path] = []
        if env_p := os.environ.get("XDIVE_DAEMON_DYLIB"):
            cands.append(Path(env_p))
        for base in (Path(sys.executable).resolve(), tools_root.root().resolve(), Path(__file__).resolve()):
            for anc in list(base.parents)[:6]:
                cands.append(anc / "Contents" / "Frameworks" / fname)
                cands.append(anc / "Frameworks" / fname)
                cands.append(anc / "crates" / "xdive-daemon" / "target" / "release" / fname)
                cands.append(anc / "crates" / "xdive-daemon" / "target" / "debug" / fname)
        for p in cands:
            if not p.is_file():
                continue
            try:
                loaded = ctypes.CDLL(str(p))
                loaded.xdive_daemon_screen_layer_op_json.argtypes = [ctypes.c_char_p]
                loaded.xdive_daemon_screen_layer_op_json.restype = ctypes.c_void_p
                loaded.xdive_daemon_free_string.argtypes = [ctypes.c_void_p]
                loaded.xdive_daemon_free_string.restype = None
                lib = _RUST_DAEMON_LIB = loaded
                break
            except (OSError, AttributeError):
                continue
    if lib is None:
        raise RuntimeError("libxdive_daemon.dylib is not built or staged")
    raw_in = json.dumps({"op": op, **payload}, ensure_ascii=False, default=str).encode("utf-8")
    ptr = lib.xdive_daemon_screen_layer_op_json(raw_in)
    if not ptr:
        raise RuntimeError(f"xdive_daemon_screen_layer_op_json({op!r}) returned null")
    try:
        out = json.loads(ctypes.string_at(ptr).decode("utf-8"))
    finally:
        lib.xdive_daemon_free_string(ptr)
    if not out.get("ok"):
        raise ValueError(out.get("error") or f"rust_daemon_op({op!r}) failed")
    return out


def tool_dir(tool_name: str) -> Path:
    """Resolve `tools/<tool_name>` from repo/bundled `tools_root` or `XDIVE_TOOL_REGISTRY`."""
    local = tools_root.root() / tool_name
    if local.is_dir():
        return local.resolve()
    for env_name in ("XDIVE_TOOL_REGISTRY", "TOOL_REGISTRY_DIR"):
        env_val = os.environ.get(env_name)
        if env_val:
            cand = Path(env_val) / "tools" / tool_name
            if cand.is_dir():
                return cand.resolve()
    fallback = Path.home() / "dev" / "tool-registry" / "tools" / tool_name
    if fallback.is_dir():
        return fallback.resolve()
    return local


def ensure_tool_path(tool_name: str, subpath: str = "do-work") -> Path:
    """Ensure `<tool>/<subpath>` is on `sys.path` and return its Path."""
    path = (tool_dir(tool_name) / subpath).resolve()
    s = str(path)
    if path.is_dir() and s not in sys.path:
        sys.path.insert(0, s)
    return path


def load_tool_file(
    tool_name: str,
    rel_file: str,
    *,
    module_name: str | None = None,
    alias: str | None = None,
    voice_turn_cache_key: str | None = None,
    add_parent_to_path: bool = False,
) -> ModuleType:
    """Load a standalone Python file from a canonical BUDAG tool once and alias it."""
    path = (tool_dir(tool_name) / rel_file).resolve()
    key = (tool_name, str(path))
    mod = _FILE_CACHE.get(key)
    if mod is None:
        if add_parent_to_path:
            parent = str(path.parent)
            if parent not in sys.path:
                sys.path.insert(0, parent)
        name = module_name or alias or f"xdive_budag_{tool_name.replace('-', '_')}_{path.stem}"
        spec = importlib.util.spec_from_file_location(name, path)
        if spec is None or spec.loader is None:
            raise FileNotFoundError(f"canonical tool module not found: {path}")
        mod = importlib.util.module_from_spec(spec)
        sys.modules[name] = mod
        try:
            spec.loader.exec_module(mod)
        except Exception:
            sys.modules.pop(name, None)
            raise
        _FILE_CACHE[key] = mod
    if alias:
        sys.modules[alias] = mod
    if voice_turn_cache_key:
        _register_voice_turn_sibling(voice_turn_cache_key, mod)
    return mod


def _register_voice_turn_sibling(cache_key: str, mod: ModuleType) -> None:
    """Share the loaded module instance with `voice_turn._runtime._LOADED_MODULES`."""
    vt_rt = sys.modules.get("voice_turn._runtime")
    if vt_rt is not None and hasattr(vt_rt, "_LOADED_MODULES"):
        vt_rt._LOADED_MODULES[cache_key] = mod


def ensure_voice_turn() -> ModuleType:
    """Ensure `voice_turn` from `tools/talk-to-my-ais-by-voice` is on `sys.path` and configured."""
    global _VOICE_TURN_CONFIGURED
    ensure_tool_path("talk-to-my-ais-by-voice", "do-work/python")
    ensure_tool_path("route-model-calls", "src")
    if not _VOICE_TURN_CONFIGURED:
        _VOICE_TURN_CONFIGURED = True
        # Ensure vendors & config & redact are configured before voice_turn loads siblings.
        from . import marks_adapter
        from . import vendors as _vendors
        from . import redact as _redact
        from . import config as _config
        from . import platforms as _platforms
        from . import elements as _elements
        from . import app_notes as _app_notes
        from . import act as _act  # noqa: F401 (binds _XdiveExecutor with KillSwitch before voice_turn loads)
        from .safety import acting as _acting

        # Pre-configure live audio runtime WITHOUT importing xdive.audio (avoids circular import via decide -> providers -> commands).
        ensure_tool_path("capture-and-play-live-audio", "do-work")
        _audio_rt = importlib.import_module("capture_and_play_live_audio._runtime")
        _audio_rt.configure(
            tools_root=tools_root.root,
            hearing_data=lambda: json.loads(files("xdive").joinpath("hearing.json").read_text(encoding="utf-8")),
            voice_model_data=lambda: json.loads(
                files("xdive").joinpath("voice-model.json").read_text(encoding="utf-8")
            ),
            registry_env_vars=("XDIVE_TOOL_REGISTRY", "TOOL_REGISTRY_DIR"),
            models_dir_envs=("XDIVE_MODELS_DIR", "LIVE_AUDIO_MODELS_DIR"),
            models_dir_app_name="xdive",
            models_dir_dot_name=".xdive",
            speech_language_envs=("XDIVE_SPEECH_LANGUAGE", "LIVE_AUDIO_SPEECH_LANGUAGE"),
            earlybird_envs=("XDIVE_EARLYBIRD", "LIVE_AUDIO_EARLYBIRD"),
            people_prints_envs=("XDIVE_PEOPLE_PRINTS", "LIVE_AUDIO_PEOPLE_PRINTS"),
            log_prefix="[xdive]",
            cli_name="xdive",
            voice_extra_hint="install the voice extra ('xdive[voice]')",
            no_runtime_py_message=(
                "On-device speech needs Python 3.12 or 3.13; xdive runs on "
                "{major}.{minor} here. Install Python 3.13, delete the .venv folder in the xdive folder, then run: make app"
            ),
            no_runtime_extra_message=(
                "On-device speech is not part of this brain (the local-stt extra). xdive.dmg includes it; "
                "for a source install with Python 3.12 or 3.13, run in the xdive folder: make app"
            ),
            extra_polite_words=("xdive",),
            vendors=_vendors,
            config_cls=_config.Config,
            split_spec=_config.split_spec,
        )

        # Load voice_turn._runtime without triggering eager submodule evaluation if not yet imported,
        # then configure and sync module-level constants.
        vt_pkg = importlib.import_module("voice_turn")
        vt_rt = importlib.import_module("voice_turn._runtime")

        # Share exact module objects so monkeypatches on xdive.* hit voice_turn directly.
        vt_rt._LOADED_MODULES["redact"] = _redact
        vt_rt._LOADED_MODULES["settings_config"] = _config
        vt_rt._LOADED_MODULES["platforms"] = _platforms
        vt_rt._LOADED_MODULES["elements"] = _elements
        vt_rt._LOADED_MODULES["app_notes"] = _app_notes

        def _hearing_data() -> dict[str, Any]:
            return json.loads(files("xdive").joinpath("hearing.json").read_text(encoding="utf-8"))

        def _get_provider(*args: Any, **kwargs: Any) -> Any:
            from .providers import get_provider

            return get_provider(*args, **kwargs)

        def _get_decider(*args: Any, **kwargs: Any) -> Any:
            from .decide import get_decider

            return get_decider(*args, **kwargs)

        def _key_vendor(spec: str) -> Any:
            from .cli import _key_vendor as cli_key_vendor

            return cli_key_vendor(spec)

        def _load_settings(*args: Any, **kwargs: Any) -> Any:
            from .actors import load_settings

            return load_settings(*args, **kwargs)

        def _get_pointer(*args: Any, **kwargs: Any) -> Any:
            from .cursors import get_pointer

            return get_pointer(*args, **kwargs)

        class _LazyModule:
            def __init__(self, dotted: str) -> None:
                self._dotted = dotted
                self._mod: ModuleType | None = None

            def __getattr__(self, name: str) -> Any:
                if self._mod is None:
                    self._mod = importlib.import_module(self._dotted)
                return getattr(self._mod, name)

        from .cursors import rows as _load_cursor_rows

        def _step_log_factory(*args: Any, **kwargs: Any) -> Any:
            from .room.step_log import StepLog

            return StepLog(*args, **kwargs)

        def _agent_cursor_cls(*args: Any, **kwargs: Any) -> Any:
            from .act.agent_cursor import AgentCursor, DEFAULT_BINARY

            bin_path = Path(os.environ.get("XDIVE_AGENT_CURSOR") or DEFAULT_BINARY)
            return AgentCursor(*args, **kwargs) if bin_path.exists() else None

        vt_rt.configure(
            tools_root=tools_root.root,
            registry_env_vars=("XDIVE_TOOL_REGISTRY", "TOOL_REGISTRY_DIR"),
            assistant_name="xdive",
            planner_name="xdive",
            brain_version="xdive/0.3.0",
            session_prefix="xdive",
            log_prefix="[xdive]",
            app_keys_env="XDIVE_APP_KEYS",
            smart_turn_env="XDIVE_SMART_TURN",
            span_cli_env="XDIVE_SPAN_CLI",
            pointer_env="XDIVE_POINTER",
            line_join_ms_env="XDIVE_LINE_JOIN_MS",
            marks=marks_adapter,
            hearing_data=_hearing_data,
            get_provider=_get_provider,
            get_decider=_get_decider,
            key_vendor=_key_vendor,
            load_settings=_load_settings,
            get_pointer=_get_pointer,
            cursor_rows=_load_cursor_rows,
            step_log_factory=_step_log_factory,
            agent_cursor_cls=_agent_cursor_cls,
            wake_module=_LazyModule("xdive.server.wake"),
            extra_greeting_names=("xdive",),
        )

        # Sync import-time constants & shared singleton siblings on already-imported voice_turn submodules.
        vt_prompt = importlib.import_module("voice_turn.brain.prompt")
        vt_prompt._platforms = _platforms
        vt_prompt.local_platform = _platforms.local_platform
        vt_prompt.resolve_platform = _platforms.resolve_platform
        vt_conv = importlib.import_module("voice_turn.server.conversation")
        vt_conv.PLANNER_NAME = "xdive"
        vt_sess = importlib.import_module("voice_turn.server.session")
        vt_sess.PLANNER_NAME = "xdive"
        vt_sess._AgentCursor = vt_sess.__AgentCursor
        vt_sess.AgentActing = _acting.AgentActing
        vt_sess.LockUnavailable = _acting.LockUnavailable
        vt_sess._platforms = _platforms
        vt_sess.PLATFORMS = _platforms.PLATFORMS
        vt_sess.local_platform = _platforms.local_platform
        vt_sess.resolve_platform = _platforms.resolve_platform
        vt_disp = importlib.import_module("voice_turn.server.dispatch")
        vt_disp.resolve_platform = _platforms.resolve_platform
        vt_loop = importlib.import_module("voice_turn.brain.loop")
        vt_loop.acting = _acting.acting
        vt_loop.LockUnavailable = _acting.LockUnavailable
        vt_loop.resolve_platform = _platforms.resolve_platform
        vt_cmds = importlib.import_module("voice_turn.commands")
        vt_clock = importlib.import_module("voice_turn.clock")
        vt_cmds.INK_VERBS = marks_adapter.DRAW_VERBS
        vt_cmds.VERB_ALIASES.update(marks_adapter.DRAW_ALIASES)
        vt_cmds.SHOW_VERBS.update(marks_adapter.ALL_DRAW_VERBS)
        vt_cmds.ELEMENT_REF_VERBS.update(marks_adapter.ELEMENT_DRAW_VERBS)
        if hasattr(vt_cmds, "GUIDE_VERBS") and isinstance(vt_cmds.GUIDE_VERBS, set):
            vt_cmds.GUIDE_VERBS.update(marks_adapter.ALL_DRAW_VERBS)

        # Configure the canonical routines module loaded by voice_turn so replay uses real Command/RunResult/SafetyGate.
        _routines = vt_sess.routines
        from .safety import gate as _safety_gate

        _r_hooks = {
            "actionable": _elements.ACTIONABLE,
            "mutating": vt_cmds.MUTATING,
            "sensitive_field": _safety_gate.SENSITIVE_FIELD,
            "redact": _redact.redact,
            "element_name": _elements.element_name,
            "element_dialog": _elements.element_dialog,
            "quote": vt_cmds.quote,
            "fast_field": _safety_gate.SafetyGate.fast_field,
            "fast_name_ok": _safety_gate.fast_name_ok,
            "command_cls": vt_cmds.Command,
            "parse_line": vt_cmds.parse_line,
            "run_result_cls": vt_loop.RunResult,
            "action_timing_cls": vt_clock.ActionTiming,
            "recoverable": vt_disp.recoverable,
        }
        for _hk, _attr in (("readings", "readings"), ("command_element", "command_element")):
            _fn = getattr(_safety_gate, _attr, None) or getattr(_safety_gate, f"_{_attr}", None)
            if callable(_fn):
                _r_hooks[_hk] = _fn
        _routines.configure(**_r_hooks)
        _FILE_CACHE[
            (
                "run-work-later-or-on-a-repeat",
                str((tool_dir("run-work-later-or-on-a-repeat") / "do-work/python/routines.py").resolve()),
            )
        ] = _routines
        return vt_pkg
    return importlib.import_module("voice_turn")


def ensure_live_configured() -> ModuleType:
    """Ensure `live` from `tools/route-model-calls/src` is on `sys.path` and configured."""
    global _LIVE_CONFIGURED
    ensure_tool_path("route-model-calls", "src")
    from . import vendors as _vendors  # noqa: F401 (configures vendors.json before live/__init__.py reads LIVE_VENDORS)

    live_rt = importlib.import_module("live._runtime")
    if not _LIVE_CONFIGURED:
        _LIVE_CONFIGURED = True
        from . import commands as _commands
        from . import config as _config
        from . import marks_adapter as _marks
        from . import redact as _redact

        def _get_provider(*args: Any, **kwargs: Any) -> Any:
            from .providers import get_provider

            return get_provider(*args, **kwargs)

        def _is_stop(text: str) -> bool:
            from .audio import utterance

            return utterance.is_stop(text)

        def _speech_speed_heard(text: str) -> Any:
            from .audio import speech_speed

            return speech_speed.heard(text)

        def _question_cls(*args: Any, **kwargs: Any) -> Any:
            from .decide import Question

            return Question(*args, **kwargs)

        live_rt.configure(
            assistant_name="xdive",
            log_prefix="[xdive]",
            note_prefix="[xdive note]",
            tools_root=tools_root.root,
            registry_env_vars=("XDIVE_TOOL_REGISTRY", "TOOL_REGISTRY_DIR"),
            draw_verbs=_marks.ALL_DRAW_VERBS,
            speech_speed_heard=_speech_speed_heard,
            is_stop=_is_stop,
            parse_line=_commands.parse_line,
            command_cls=_commands.Command,
            rejected_cls=_commands.Rejected,
            pointer_verbs=_commands.POINTER,
            verb_aliases=_commands.VERB_ALIASES,
            grid=_commands.GRID,
            norm1000=_commands.NORM1000,
            coordinate_space=_commands.coordinate_space,
            grid_to_frame=_commands.grid_to_frame,
            question_cls=_question_cls,
            get_provider=_get_provider,
            split_spec=_config.split_spec,
            ws_proxy=_config.ws_proxy,
            redact=_redact.redact,
        )
    return importlib.import_module("live")
