"""xdive run | doctor | replay | bench | serve | mcp | update"""

from __future__ import annotations

import argparse
import asyncio
import errno
import json
import os
import shutil
import socket
import sys
import time
from contextlib import aclosing
from pathlib import Path
from typing import TextIO

from . import __version__, app_status, cli_platform
from ._budag import rust_daemon_op


from .config import Config, ConfigError, load_config, split_spec
from . import vendors as _vendors
from .vendors import app_name_table, cli_key_env_table, live_default, ping_table


def _os() -> cli_platform.CliPlatformAdapter:
    return cli_platform.adapter_for(sys.platform)


DEFAULT_PING_MODELS = ping_table()
_KEY_VENDOR_MAP = {name: row["key_vendor"] for name, row in _vendors.TABLE.items() if "key_vendor" in row}


# --------------------------------------------------------------------- helpers
# The narrowest terminal the report still reads on. Below this the wrap is
# tighter than a sentence, and a hanging indent costs more than it gives.
_REPORT_MIN_WIDTH = 24


def report_width() -> int:
    """How wide to print: COLUMNS when the shell sets it, the terminal's own
    width when it has one, 80 when there is nothing to ask (a pipe, a log)."""
    try:
        columns = shutil.get_terminal_size((80, 24)).columns
    except (OSError, ValueError):
        columns = 80
    return max(_REPORT_MIN_WIDTH, columns)


def report_lines(text: str, first: str = "", rest: str | None = None) -> list[str]:
    """Wrap report text to terminal width via Rust `xdive-daemon` (`doctor.rs`)."""
    return list(rust_daemon_op("doctor_report_lines", text=text, first=first, rest=rest, width=report_width())["lines"])


def print_report(text: str, first: str = "", rest: str | None = None) -> None:
    for line in report_lines(text, first, rest):
        print(line)


def _apply_key_envs(cfg: Config, pairs: list[str] | None) -> None:
    if not pairs:
        return
    try:
        parsed = rust_daemon_op("cli_parse_key_envs", pairs=list(pairs))["pairs"]
    except ValueError as exc:
        raise SystemExit(str(exc)) from None
    for vendor, env in parsed:
        cfg.set_key_env(vendor, env)


def _config_from_args(args) -> Config:
    raw_args = {
        k: getattr(args, k, None)
        for k in (
            "provider",
            "decider",
            "max_turns",
            "fps",
            "display",
            "stt",
            "stt_language",
            "answer_routes",
            "runs_dir",
            "pointer",
            "app_provider",
        )
    }
    ext = rust_daemon_op("cli_extract_config_overrides", args=raw_args)
    cfg = load_config(getattr(args, "config", None), ext["overrides"], **ext["extra"])
    from .audio.stt import normalize_language

    try:
        cfg.stt_language = normalize_language(cfg.stt_language)
    except ValueError as exc:
        raise SystemExit(str(exc)) from None
    if getattr(args, "exclude_app", None):
        cfg.exclude_bundle_ids = list(cfg.exclude_bundle_ids) + list(args.exclude_app)
    _apply_key_envs(cfg, getattr(args, "key_env", None))
    return cfg


def _key_vendor(spec: str) -> str | None:
    """The vendor whose key a spec needs (None = no key needed; delegated to Rust `doctor.rs`)."""
    return rust_daemon_op("doctor_key_vendor", spec=spec, key_vendor_map=_KEY_VENDOR_MAP).get("vendor")


def _vendor_has_key(cfg: Config, spec: str) -> bool:
    key_vendor = _key_vendor(spec)
    return key_vendor is None or cfg.api_key(key_vendor) is not None


# ---------------------------------------------------------------------- doctor
def _perm_checks_windows() -> list[tuple[str, str, str]]:
    """Windows has no TCC-style permission prompts; report what applies."""
    try:
        import ctypes

        elevated = bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        elevated = False
    mic_state = "ok"
    try:
        import sounddevice
    except ImportError:
        mic_state = "import_error"
    except Exception:
        mic_state = "portaudio_error"
    else:
        try:
            _call_with_timeout(
                lambda: sounddevice.check_input_settings(samplerate=16000, channels=1, dtype="int16"),
                _MIC_QUERY_TIMEOUT_S,
            )
        except TimeoutError:
            mic_state = "timeout"
        except Exception:
            mic_state = "unsupported"
    rows = rust_daemon_op(
        "cli_format_windows_perms", elevated=elevated, mic_state=mic_state, timeout_s=_MIC_QUERY_TIMEOUT_S
    )["rows"]
    return [(str(a), str(b), str(c)) for a, b, c in rows]


# A stuck audio driver can block PortAudio's format query forever; doctor gives up after this.
_MIC_QUERY_TIMEOUT_S = 5.0


def _call_with_timeout(fn, timeout_s: float) -> None:
    """Run fn on a daemon thread; raise TimeoutError if it has not returned in time.

    A hung C call cannot be cancelled, so the thread is left behind; being a daemon,
    it does not keep the process alive. An exception raised by fn is re-raised here.
    """
    import threading

    done = threading.Event()
    failure: list[BaseException] = []

    def run() -> None:
        try:
            fn()
        except BaseException as exc:  # noqa: BLE001 - handed back to the caller
            failure.append(exc)
        finally:
            done.set()

    threading.Thread(target=run, name="doctor-mic-query", daemon=True).start()
    if not done.wait(timeout_s):
        raise TimeoutError(f"no answer within {timeout_s:g} s")
    if failure:
        raise failure[0]


def _perm_checks_macos() -> list[tuple[str, str, str]]:
    payload: dict = {}
    try:
        import Quartz as Q

        payload.update(
            screen_ok=bool(Q.CGPreflightScreenCaptureAccess()),
            input_ok=bool(Q.CGPreflightListenEventAccess()),
            post_ok=bool(Q.CGPreflightPostEventAccess()),
        )
    except Exception as exc:
        payload["quartz_error"] = str(exc)
    from .act.ax import is_trusted

    payload["ax_ok"] = bool(is_trusted())
    try:
        import AVFoundation as AV

        payload["mic_status"] = int(AV.AVCaptureDevice.authorizationStatusForMediaType_(AV.AVMediaTypeAudio))
    except Exception as exc:
        payload["mic_error_type"] = type(exc).__name__
    rows = rust_daemon_op("cli_format_macos_perms", **payload)["rows"]
    return [(str(a), str(b), str(c)) for a, b, c in rows]


def _perm_checks() -> list[tuple[str, str, str]]:
    return _os().perm_checks(_perm_checks_macos, _perm_checks_windows)


def _ping_specs(cfg: Config) -> list[str]:
    from .providers import VENDORS

    selected, _ = split_spec(cfg.provider)
    return list(
        rust_daemon_op(
            "cli_ping_specs",
            provider=cfg.provider,
            selected_adapter=VENDORS.get(selected),
            vendor_adapters=VENDORS,
            default_ping_models=[[v, d] for v, d in DEFAULT_PING_MODELS.items()],
            active_key_vendors=[v for v in DEFAULT_PING_MODELS if cfg.api_key(v)],
        )["specs"]
    )


async def _ping(spec: str, cfg: Config) -> tuple[bool, str]:
    from .providers import get_provider
    from .providers.base import Message

    try:
        p = get_provider(spec, cfg)
        t0, first, text = time.perf_counter(), None, ""
        async for chunk in p.stream([Message("user", "Reply with the single word: ok")], max_tokens=20):
            if first is None:
                first = (time.perf_counter() - t0) * 1000
            text += chunk
        res = rust_daemon_op(
            "cli_format_ping_result", text=text, first_ms=first or 0.0, total_ms=(time.perf_counter() - t0) * 1000
        )
    except Exception as exc:
        res = rust_daemon_op("cli_format_ping_result", exc_type=type(exc).__name__, exc_msg=str(exc))
    return bool(res["ping_ok"]), str(res["message"])


def _is_loopback(url: str) -> bool:
    return bool(rust_daemon_op("doctor_is_loopback", url=url)["loopback"])


def _local_server_status(r, url: str) -> str:
    body = r.text if getattr(r, "status_code", 0) == 200 else ""
    return str(
        rust_daemon_op("doctor_local_server_status", status_code=int(r.status_code), body=body, url=url)["status"]
    )


async def _local_servers(cfg: Config, transport=None) -> list[tuple[str, str]]:
    import httpx

    out = []
    # Loopback servers skip HTTP(S)_PROXY: a proxy cannot reach this Mac's localhost.
    async with (
        httpx.AsyncClient(timeout=0.5, trust_env=False, transport=transport) as local_c,
        httpx.AsyncClient(timeout=0.5, transport=transport) as remote_c,
    ):
        for vendor in ("ollama", "lmstudio", "vllm"):
            try:
                url = cfg.base_url(vendor)
            except ValueError as exc:
                out.append((vendor, f"misconfigured: {exc}"))
                continue
            c = local_c if _is_loopback(url) else remote_c
            # A gateway that asks for a key (public #1283): the vendor's own key,
            # to that vendor's configured address only.
            key = cfg.api_key(vendor)
            headers = {"authorization": f"Bearer {key}"} if key else None
            try:
                r = await c.get(f"{url}/models", headers=headers)
                out.append((vendor, _local_server_status(r, url)))
            except Exception:
                out.append((vendor, f"not running ({url})"))
    return out


def _local_up(local: list[tuple[str, str]]) -> set[str]:
    """Local servers that answered with at least one model (delegated to Rust `doctor.rs`)."""
    return set(rust_daemon_op("doctor_local_up", local=[[v, s] for v, s in local])["up"])


KEY_ENV_FOR = cli_key_env_table()

# xdive.app: provider names in Settings -> brain vendor. Keys live in the
# login Keychain (service ai.xdive.app, account = env var name) and reach
# only the brain the app starts, as that process's environment.
APP_ID = "ai.xdive.app"
APP_PROVIDERS = app_name_table()
# Set by xdive.app on the brain it starts: the key env var names it supplied
# from the Keychain (names only, never values). Present = the app started us.
APP_KEYS_ENV = "XDIVE_APP_KEYS"


def app_keychain_service() -> str:
    return os.environ.get("XDIVE_KEYCHAIN_SERVICE") or APP_ID


def _run_quiet(argv: list[str]):
    import subprocess

    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None


def app_selection(run=_run_quiet) -> tuple[str | None, bool | None]:
    """(provider picked in xdive.app, is its key saved in the Keychain)."""
    r = run(["/usr/bin/defaults", "read", APP_ID, "provider"])
    parsed = rust_daemon_op(
        "cli_parse_app_selection",
        returncode=None if r is None else int(r.returncode),
        stdout="" if r is None else r.stdout,
        app_providers=APP_PROVIDERS,
        key_env_for=KEY_ENV_FOR,
    )
    name, account = parsed.get("name"), parsed.get("account")
    if name is None or account is None:
        return name, None
    k = run(["/usr/bin/security", "find-generic-password", "-s", app_keychain_service(), "-a", account])
    return name, (None if k is None else k.returncode == 0)


def selected_key_report(cfg: Config, app_provider: str | None, app_key_saved: bool | None) -> list[str]:
    """Plain words: the selected model, and whether its key is available. Never a key value."""
    kv = _key_vendor(cfg.provider)
    return list(
        rust_daemon_op(
            "doctor_selected_key_report",
            provider=cfg.provider,
            key_vendor=kv,
            key_envs=list(cfg.key_envs.get(kv, [])) if kv else [],
            api_key_source=cfg.api_key_source(kv) if kv else None,
            app_provider=app_provider,
            app_key_saved=app_key_saved,
            app_providers=APP_PROVIDERS,
            key_env_for=KEY_ENV_FOR,
        )["lines"]
    )


def _host_app() -> str:
    """Plain name of the app that owns this terminal's permissions."""
    return str(rust_daemon_op("doctor_host_app", term_program=os.environ.get("TERM_PROGRAM", ""))["host_app"])


def doctor_fixes(
    perms: list[tuple[str, str, str]],
    key_vendors: set[str],
    local_up: set[str],
    cfg: Config,
    host_app: str = "your terminal app",
    app: tuple[str | None, bool | None] = (None, None),
    app_installed: bool = False,
) -> list[str]:
    """Plain-word fixes for what `doctor` found (delegated to Rust `doctor.rs`)."""
    vendor, _ = split_spec(cfg.provider)
    try:
        base_url = cfg.base_url(vendor) if vendor in ("ollama", "lmstudio", "vllm") else None
    except ValueError:
        base_url = None
    return list(
        rust_daemon_op(
            "doctor_fixes",
            perms=[[n, s, w] for n, s, w in perms],
            key_vendors=sorted(key_vendors),
            local_up=sorted(local_up),
            provider=cfg.provider,
            provider_key_vendor=_key_vendor(cfg.provider),
            provider_has_key=_vendor_has_key(cfg, cfg.provider),
            provider_base_url=base_url,
            host_app=host_app,
            app_name=app[0],
            app_key_saved=app[1],
            app_installed=bool(app_installed),
            no_model_fix=_os().no_model_fix(),
            key_env_for=KEY_ENV_FOR,
            default_ping_models=[[k, v] for k, v in DEFAULT_PING_MODELS.items()],
            app_providers=APP_PROVIDERS,
        )["fixes"]
    )


CLI_TRY = 'xdive run --text "open the Downloads folder"'


def all_good_line(has_app: bool, terminal_ready: bool) -> str:
    return str(
        rust_daemon_op("doctor_all_good_line", has_app=bool(has_app), terminal_ready=bool(terminal_ready))["line"]
    )


def terminal_permission_fixes(perms: list[tuple[str, str, str]], host_app: str) -> list[str]:
    return list(
        rust_daemon_op("doctor_terminal_permission_fixes", perms=[[n, s, w] for n, s, w in perms], host_app=host_app)[
            "fixes"
        ]
    )


def doctor_notes(cfg: Config) -> list[str]:
    """Things that work but could be better. Not problems."""
    kv = _key_vendor(cfg.decider)
    return list(
        rust_daemon_op(
            "doctor_notes",
            decider=cfg.decider,
            decider_has_key=_vendor_has_key(cfg, cfg.decider),
            decider_key_vendor=kv,
            decider_key_envs=list(cfg.key_envs.get(kv or "openai", [])),
            key_env_for=KEY_ENV_FOR,
        )["notes"]
    )


def pointer_check(cfg: Config, probe=None) -> tuple[str, str | None]:
    """(status line, fix or None) for the pointer lane. Sends no frames."""
    if not cfg.pointer or cfg.pointer.strip().lower() in ("off", "none"):
        out = rust_daemon_op("cli_pointer_check_format", pointer=cfg.pointer or "")
        return str(out["line"]), out.get("fix")
    from .cursors import PointerError, cleartext_remote, pointer_url
    from .cursors import probe as dexter_probe

    url = url_error = probe_error = status = None
    try:
        url = pointer_url(cfg.pointer, cfg)
        status = asyncio.run((probe or dexter_probe)(url, cfg.api_key("dexter")))
    except PointerError as exc:
        if url is None:
            url_error = str(exc)
        else:
            probe_error = str(exc)
    out = rust_daemon_op(
        "cli_pointer_check_format",
        pointer=cfg.pointer,
        url=url,
        url_error=url_error,
        probe_error=probe_error,
        status=status,
        cleartext_remote=bool(url and probe_error is None and cleartext_remote(url)),
    )
    return str(out["line"]), out.get("fix")


def voice_check(cfg: Config, probe=None) -> tuple[str, str | None]:
    """(status line, fix or None) for speech-to-text. Sends no audio."""
    from .audio import local_speech
    from .audio.stt import LOCAL_VENDOR, language_name, probe_local

    vendor, _ = split_spec(cfg.stt)
    is_local = vendor not in ("fake", "off") and local_speech.is_local(cfg.stt)
    local_issue = local_speech.problem(cfg.stt) if is_local else None
    stt_kv = _key_vendor(cfg.stt) if (vendor not in ("fake", "off", LOCAL_VENDOR) and not is_local) else None
    base = (
        cfg.base_url_unchecked(LOCAL_VENDOR)
        if (vendor == LOCAL_VENDOR and not is_local)
        else (cfg.base_url(vendor) if (vendor not in ("fake", "off") and not is_local) else None)
    )
    local_probe = asyncio.run((probe or probe_local)(base)) if (vendor == LOCAL_VENDOR and not is_local) else None
    out = rust_daemon_op(
        "doctor_voice_check_format",
        stt=cfg.stt,
        vendor=vendor,
        stt_language=cfg.stt_language,
        language_name=language_name(cfg.stt_language) if cfg.stt_language else None,
        is_local_speech=is_local,
        local_speech_issue=local_issue,
        base_url=base,
        stt_key_vendor=stt_kv,
        stt_key_missing=bool(stt_kv is not None and cfg.api_key(stt_kv) is None),
        local_probe_status=local_probe,
        local_vendor=LOCAL_VENDOR,
        key_env_for=KEY_ENV_FOR,
    )
    return str(out["line"]), out.get("fix")


def chatgpt_plan_check(cfg: Config, find=None, status=None) -> tuple[str, str | None]:
    """(status line, fix or None) for "Use my ChatGPT plan"."""
    from .providers import chatgpt

    codex = (find or chatgpt.find_codex)(cfg)
    selected = split_spec(cfg.provider)[0] in ("chatgpt", "codex")
    out = rust_daemon_op(
        "doctor_chatgpt_plan_format",
        codex=str(codex) if codex else None,
        selected=selected,
        ownership_issue=bool(not codex and chatgpt.ownership_issue()),
        state=(status or chatgpt.login_status)(codex) if codex else None,
        install_hint=chatgpt.INSTALL_HINT,
        sign_in_hint=chatgpt.SIGN_IN_HINT,
    )
    return str(out["line"]), out.get("fix")


def agent_accounts_check(detect=None) -> list[str]:
    """`codex login status`, `claude auth status` and `agy login --status`, at
    once, each with a deadline; categories only, no credential file opened."""
    from . import accounts

    return accounts.summary((detect or accounts.detect)())


def _port_open(host: str, port: int) -> bool:
    import socket

    with socket.socket() as s:
        s.settimeout(0.3)
        return s.connect_ex((host, port)) == 0


def cmd_doctor(args) -> int:
    from .datadir import report as data_folder_report

    cfg = _config_from_args(args)
    host_app = _host_app()
    perms = _perm_checks()
    app_lines, app_fixes, has_app = _os().app_status_check(app_status.check)
    disp_rows, cx, cy, disp_err = [], 0.0, 0.0, None
    try:
        from .screen import displays

        disp_rows = [
            {
                "display_id": d.display_id,
                "is_main": d.is_main,
                "x": d.x,
                "y": d.y,
                "width_pt": d.width_pt,
                "height_pt": d.height_pt,
                "scale": d.scale,
            }
            for d in displays.list_displays()
        ]
        cx, cy = displays.cursor_position()
    except Exception as exc:
        disp_err = str(exc)
    key_rows = [
        {"vendor": v, "source": cfg.api_key_source(v), "key_envs": list(cfg.key_envs.get(v, []))}
        for v in (
            "openai",
            "anthropic",
            "gemini",
            "openrouter",
            "deepseek",
            "vercel",
            "openai-compatible",
            "typesafe",
            "deepgram",
        )
    ]
    local = asyncio.run(_local_servers(cfg))
    selection = _os().app_selection(app_selection)
    ping_results, failed_pings = [], []
    if args.ping:
        for spec in args.ping_spec or _ping_specs(cfg):
            ok, message = asyncio.run(_ping(spec, cfg))
            ping_results.append({"spec": spec, "message": message})
            if not ok:
                failed_pings.append(spec)
    point_line, point_fix = pointer_check(cfg)
    voice_line, voice_fix = voice_check(cfg)
    plan_line, plan_fix = chatgpt_plan_check(cfg)
    up = _local_up(local) | ({"chatgpt"} if "signed in with ChatGPT" in plan_line else set())
    keys = {v for v in KEY_ENV_FOR if cfg.api_key(v)}
    base_fixes = doctor_fixes(perms, keys, up, cfg, host_app, selection, app_installed=has_app)
    term_fixes = terminal_permission_fixes(perms, host_app)
    fixes = list(
        rust_daemon_op(
            "cli_assemble_doctor_fixes",
            app_fixes=app_fixes,
            base_fixes=base_fixes,
            failed_pings=failed_pings,
            point_fix=point_fix,
            voice_fix=voice_fix,
            plan_fix=plan_fix,
        )["fixes"]
    )
    lines = rust_daemon_op(
        "cli_render_doctor_report",
        version=__version__,
        host_app=host_app,
        perms=[[n, s, w] for n, s, w in perms],
        app_lines=list(app_lines),
        displays=disp_rows,
        cursor_x=cx,
        cursor_y=cy,
        unit=_os().display_unit,
        display_error=disp_err,
        key_rows=key_rows,
        local=[[v, s] for v, s in local],
        data_lines=list(data_folder_report(cfg.data_dir)),
        provider=cfg.provider,
        decider=cfg.decider,
        stt=cfg.stt,
        selected_key_lines=selected_key_report(cfg, *selection),
        brain_up=_port_open("127.0.0.1", 8765),
        brain_start_hint=_os().brain_start_hint,
        ping_enabled=bool(args.ping),
        ping_results=ping_results,
        point_line=point_line,
        voice_line=voice_line,
        plan_line=plan_line,
        agent_account_lines=agent_accounts_check(),
        has_app=bool(has_app),
        terminal_perm_fixes=term_fixes,
        doctor_notes=doctor_notes(cfg),
        fixes=fixes,
        all_good_line=all_good_line(has_app, terminal_ready=not term_fixes),
        width=report_width(),
    )["lines"]
    for ln in lines:
        print(ln)
    return 0


# ------------------------------------------------------------------------- run
def watch_user_input(brain, executor, loop):
    """Connect the CLI input monitor to the brain. Returns the monitor's
    on_user_input hook: each event goes to brain.interrupt on the loop. A
    type line stops only on a takeover the brain did not ignore (not on the
    keys that answer a terminal confirmation, which the raw monitor count
    would include)."""
    executor.user_event_count = lambda: brain.takeovers

    def on_user_input(kind, keycode=None, at=None):
        # `at`: when the monitor saw the key (UserInputMonitor.handle), else
        # now, on the monitor's thread. The loop may be busy and handle it
        # much later (Brain._answers_prompt).
        loop.call_soon_threadsafe(brain.interrupt, f"user {kind}", keycode, time.monotonic() if at is None else at)

    return on_user_input


async def _run_async(args, cfg: Config) -> int:
    from .act.backend import make_input_backend
    from .act.agent_cursor import AgentCursor
    from .act.executor import Executor
    from .brain import Brain, BrainConfig, Printer, timing_table
    from .screen import Capturer, ChangeGate, FrameRing, backends, displays
    from .clock import SessionClock
    from .decide import get_decider
    from .providers import get_provider
    from .providers._http import aclose_all
    from .room.step_log import StepLog
    from .safety import KillSwitch, SafetyGate, terminal_confirm
    from .tasks import TaskStore
    from .telemetry import Telemetry

    live = bool(args.live)
    clock = SessionClock()
    out = Printer(clock)
    tele = Telemetry(cfg.runs_dir, clock)
    mode = "LIVE" if live else "dry-run (nothing is injected)"
    out(f"xdive {__version__} | mode={mode} | session {tele.session_id}")

    provider = get_provider(cfg.provider, cfg)
    for note in cfg.kept_local:
        out(f"note: {note}")
    decider_spec = cfg.decider
    if not _vendor_has_key(cfg, decider_spec):
        from check_an_action.egress import preferred_local_decider

        fallback = preferred_local_decider()
        out(f"decider {decider_spec}: key missing, using offline '{fallback}' decider")
        decider_spec = fallback
    decider = get_decider(decider_spec, cfg)
    out(f"provider={provider.name} decider={getattr(decider, 'name', decider_spec)}")
    tele.event(
        "session",
        version=__version__,
        live=live,
        provider=provider.name,
        decider=decider_spec,
        config={k: v for k, v in cfg.public_dict().items() if k not in {"key_envs", "base_urls"}},
    )

    try:
        display = displays.pick_display(cfg.display)
        backend = backends.make_backend(args.capture_backend, cfg.exclude_bundle_ids)
    except Exception as exc:
        out(f"capture unavailable: {exc}")
        tele.close()
        return 2
    killswitch = KillSwitch()
    exec_backend = make_input_backend(live)
    executor = Executor(
        exec_backend,
        clock,
        killswitch,
        live=live,
        cursor=AgentCursor() if live else None,
        steps=StepLog(cfg.data_dir) if live else None,
    )
    call_soon = asyncio.get_running_loop().call_soon_threadsafe

    def capture_lost() -> None:
        # Block new input immediately. Release held input on the planner
        # thread even if the model never sends another token.
        killswitch.trigger("screen capture failed")
        call_soon(executor.release_all)

    ring = FrameRing(cfg.ring_size)
    capturer = Capturer(
        backend,
        display,
        clock,
        ring,
        fps=cfg.fps,
        max_edge=cfg.max_edge,
        jpeg_quality=cfg.jpeg_quality,
        gate=ChangeGate(cfg.change_threshold, cfg.heartbeat_s),
        on_capture_lost=capture_lost,
    )
    out(
        rust_daemon_op(
            "cli_format_capture_banner",
            backend_name=backend.name,
            display_id=display.display_id,
            width_pt=display.width_pt,
            height_pt=display.height_pt,
            unit=_os().display_unit,
            scale=display.scale,
            max_edge=cfg.max_edge,
            fps=cfg.fps,
        )["line"]
    )
    capturer.start()

    gate = SafetyGate(
        decider,
        threshold=cfg.risk_threshold,
        timeout_s=cfg.risk_timeout_s,
        mode=cfg.risk_check,
        confirm=terminal_confirm,
        live=live,
        confirmations=cfg.confirmations and not getattr(args, "no_confirm", False),
        fast_path=cfg.risk_fast_path,
    )
    tasks = TaskStore(Path(cfg.data_dir) / "tasks.sqlite", session=tele.session_id)
    from .act.ax import element_chain
    from .act.focus import make_front_app

    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=executor,
        gate=gate,
        clock=clock,
        telemetry=tele,
        tasks=tasks,
        killswitch=killswitch,
        printer=out,
        cursor=displays.cursor_position,
        ax_chain=_os().ax_chain(element_chain),
        # Keyboard lines after a terminal confirmation go back to the target
        # app first (issue #236). Live only: dry-run never asks.
        front_app=make_front_app() if live else None,
        config=BrainConfig(
            max_turns=cfg.turns_for("drive" if live else "dry-run"),
            max_seconds=cfg.max_seconds,
            max_tokens=cfg.max_tokens,
            frames_per_turn=cfg.frames_per_turn,
            app_response_timeout_s=cfg.app_response_timeout_s,
            coordinate_space=cfg.coordinate_space,
            language=cfg.stt_language,
            dry_run=not live,
            show_events=not args.quiet,
        ),
    )

    monitor = None
    if not args.no_tap:
        from .act.interrupt import UserInputMonitor

        loop = asyncio.get_running_loop()
        on_user_input = watch_user_input(brain, executor, loop)
        monitor = UserInputMonitor(
            killswitch,
            on_user_input=on_user_input if live else None,
            on_kill=lambda: loop.call_soon_threadsafe(out, "KILL SWITCH: Esc x2, stopping"),
        ).start()
        brain.user_idle = monitor.idle_for
        if monitor.error:
            out(f"warning: {monitor.error}; Esc x2 and user-input interruption are OFF")
            if live:
                out("refusing --live without the input monitor")
                monitor.stop()
                tasks.close()
                tele.close()
                await aclose_all()
                capturer.stop()
                return 2
        else:
            out(
                "input tap on: Esc twice within 1 s stops everything"
                + ("; your input pauses the agent" if live else "")
            )

    task_text = args.text
    voice_task = None
    try:
        if args.voice or args.voice_file:
            from .audio.voice import TranscriptionFailed, VoiceDecisionFailed

            try:
                task_text = await _voice_start(args, cfg, decider, brain, out)
            except Exception as exc:
                kind = (
                    "transcription_failed"
                    if isinstance(exc, TranscriptionFailed)
                    else ("voice_decision_failed" if isinstance(exc, VoiceDecisionFailed) else "generic")
                )
                vr = rust_daemon_op("cli_format_voice_run_error", kind=kind, exc=str(exc))
                out(vr["message"])
                return int(vr["exit_code"])
            if task_text is None:
                vr = rust_daemon_op("cli_format_voice_run_error", kind="empty_utterance")
                out(vr["message"])
                return int(vr["exit_code"])
            voice_task = brain._voice_task  # type: ignore[attr-defined]
        if not task_text:
            out("nothing to do: pass --text or --voice/--voice-file")
            return 2
        # The database outlives this process. A new request owns its notes,
        # even if a previous command left an unfinished task active.
        request = tasks.add(task_text, activate=True)
        brain.note_task_id = request.id
        out(f"task: {task_text}")
        result = await brain.run(task_text)
    except KeyboardInterrupt:
        killswitch.trigger("Ctrl+C")
        raise
    else:
        # The planner can activate another task or finish this one explicitly.
        if result.status == "done" and (record := tasks.get(request.id)) and record.status != "done":
            tasks.done(request.id)
    finally:
        executor.release_all()
        capturer.stop()
        if monitor:
            monitor.stop()
        if voice_task:
            voice_task.cancel()
        await aclose_all()

    cs = capturer.stats
    fmt = rust_daemon_op(
        "cli_format_run_result",
        status=result.status,
        turns=result.turns,
        commands=result.commands,
        summary=result.summary or "",
        error=result.error or "",
        live=live,
        grabs=cs["grabs"],
        kept=cs["kept"],
        grab_ms=cs["grab_ms"],
        encode_ms=cs["encode_ms"],
        errors=cs["errors"],
        last_error=capturer.last_error,
    )
    for ln in fmt["result_lines"]:
        out(ln)
    print(
        "\nPer-action clocks (ms): obs=observation net=transport inf=inference line=writing the line disp=dispatch app=app response fb=feedback"
    )
    print(timing_table(result.timings))
    print(fmt["capture_line"])
    print(f"log: {tele.path}")
    tele.close()
    tasks.close()
    return int(fmt["exit_code"])


async def _voice_start(args, cfg: Config, decider, brain, out):
    """Start the voice pipeline; return the first utterance addressed to us
    (possibly a partial, before the user finished speaking)."""
    from .audio import VoicePipeline, make_stt, mic_chunks, wav_chunks
    from .audio.stt import missing_key
    from .audio.voice import TranscriptionFailed, VoiceDecisionFailed
    from .audio.early import early_enabled

    if split_spec(cfg.stt)[0] == "off":
        raise SystemExit(rust_daemon_op("cli_format_voice_start_error", kind="off", provider=cfg.provider)["message"])
    try:
        stt = make_stt(cfg.stt, cfg)
    except ValueError as exc:  # unknown spec, or a local STT URL that is not loopback
        raise SystemExit(f"speech-to-text: {exc}") from None
    if missing_key(stt):
        vendor = split_spec(stt.name)[0]
        raise SystemExit(
            rust_daemon_op(
                "cli_format_voice_start_error",
                kind="missing_key",
                stt_name=stt.name,
                vendor=vendor,
                env_hint=KEY_ENV_FOR.get(vendor),
            )["message"]
        )
    first: asyncio.Future = asyncio.get_running_loop().create_future()

    def on_intent(text: str) -> None:
        out(f"voice intent: {text!r}")
        brain.task_from_partial = True
        if not first.done():
            first.set_result(text)

    def on_final(text: str) -> None:
        out(f"voice final: {text!r}")
        brain.add_utterance(text)

    pipe = VoicePipeline(
        stt,
        decider,
        partial_every_s=cfg.partial_every_s,
        on_intent=on_intent,
        on_final=on_final,
        early=early_enabled(cfg),
    )
    source = wav_chunks(args.voice_file, realtime=True) if args.voice_file else mic_chunks()
    out(f"voice: {'file ' + args.voice_file if args.voice_file else 'microphone'} -> VAD -> {stt.name}")

    async def mic_with_feedback():
        # A microphone has no end of file. Report each kind of final failure
        # once while waiting for the first request, then let the user retry.
        warned_stt = warned_decision = False
        async for chunk in source:
            yield chunk
            if first.done():
                continue
            if not warned_stt and pipe.stt_failures:
                out(f"speech-to-text failed ({pipe.stt_failures[-1]}). Check --stt. Still listening.")
                warned_stt = True
            if not warned_decision and pipe.had_final_decision_failure:
                out(
                    "voice decision failed. xdive could not tell if you were addressing it. "
                    "Check --decider. Still listening."
                )
                warned_decision = True

    async def run_pipe() -> None:
        try:
            async with aclosing(source):
                await pipe.run(source if args.voice_file else mic_with_feedback())
        except asyncio.CancelledError:
            first.cancel()
            raise
        except Exception as exc:
            if not first.done():
                first.set_exception(exc)
            elif not first.cancelled():
                out(f"voice input stopped: {exc}")
        else:
            if not first.done():
                if pipe.stt_failures:
                    msg = rust_daemon_op(
                        "cli_format_voice_start_error",
                        kind="transcription_failed",
                        stt_name=stt.name,
                        failures=list(pipe.stt_failures),
                    )["message"]
                    first.set_exception(TranscriptionFailed(msg))
                elif pipe.had_final_decision_failure:
                    first.set_exception(VoiceDecisionFailed())
                else:
                    first.set_result(None)

    worker = asyncio.create_task(run_pipe())
    brain._voice_task = worker  # type: ignore[attr-defined]
    try:
        return await first
    except asyncio.CancelledError:
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
        raise


def cmd_run(args) -> int:
    cfg = _config_from_args(args)
    local_problem = None
    if args.voice or (args.voice_file and args.voice_file.strip()):
        from .audio import local_speech

        if local_speech.is_local(cfg.stt):
            local_problem = local_speech.problem(cfg.stt)
    val = rust_daemon_op(
        "cli_validate_run_args",
        voice=bool(args.voice),
        voice_file=args.voice_file,
        local_speech_problem=local_problem,
        live=bool(args.live),
        provider=cfg.provider,
        no_tap=bool(args.no_tap),
        tap_msg=_os().live_requires_tap_message,
        silent_model=getattr(args, "silent_model", None),
        text=args.text,
    )
    if val["error"] is not None:
        err = val["error"]
        if err["stream"] == "stderr":
            print(err["message"], file=sys.stderr)
        else:
            print(err["message"])
        return int(err["exit_code"])
    if getattr(args, "silent_model", None):
        from .audio.silent_words import SilentWordsFailed, read_silent_words

        print(f"mouth your task with no sound ({args.silent_seconds:g} s from your first movement)")
        try:
            args.text = read_silent_words(args.silent_model, args.silent_seconds)
        except SilentWordsFailed as exc:
            print(f"error: silent words: {exc}", file=sys.stderr)
            return 2
        print(f"heard: {args.text}")
        if not (args.text or "").strip():
            print("nothing to do: pass --text, --voice/--voice-file or --silent-model")
            return 2
    if args.live:
        cfg.dry_run = False
        if not args.yes_live:
            print("LIVE mode moves your mouse and types on this computer. Esc twice stops it.")
            from .safety.gate import ask_line

            try:
                chk = rust_daemon_op(
                    "cli_check_live_confirm", kind="answer", answer=ask_line("Type 'live' to continue: ")
                )
            except EOFError:
                chk = rust_daemon_op("cli_check_live_confirm", kind="eof")
            except Exception as exc:
                chk = rust_daemon_op("cli_check_live_confirm", kind="flush_error", exc=str(exc))
            if not chk["approved"]:
                print(chk["message"])
                return int(chk["exit_code"])
    from .safety.acting import AgentActing

    try:
        return asyncio.run(_run_async(args, cfg))
    except KeyboardInterrupt:
        print("\nstopped (Ctrl+C); held keys released")
        return 130
    except AgentActing as exc:
        print(f"refusing --live: {exc}", file=sys.stderr)
        return 2


# ---------------------------------------------------------------------- replay
def cmd_replay(args) -> int:
    from .brain import timing_table
    from .clock import ActionTiming

    def emit(text: str, *, file: TextIO = sys.stdout) -> None:
        try:
            print(text, file=file)
        except UnicodeEncodeError:
            safe = text.encode(file.encoding, errors="backslashreplace").decode(file.encoding)
            print(safe, file=file)

    res = rust_daemon_op("cli_replay", path=str(args.run))
    for ln in res["stderr_lines"]:
        emit(ln, file=sys.stderr)
    for ln in res["stdout_lines"]:
        emit(ln)
    timings = [ActionTiming(**{k: ev.get(k) for k in ActionTiming.__dataclass_fields__}) for ev in res["timings"]]
    if timings:
        emit("\n" + timing_table(timings))
    return int(res["exit_code"])


# ----------------------------------------------------------------------- bench
def cmd_bench(args) -> int:
    if args.target == "live":
        print("live benchmark harness is not bundled in xdive", file=sys.stderr)
        return 2
    from .screen import backends, displays, encode_jpeg

    cfg = _config_from_args(args)
    try:
        display = displays.pick_display(cfg.display)
        backend = backends.make_backend(args.capture_backend, cfg.exclude_bundle_ids)
    except Exception as exc:
        print(f"capture unavailable: {exc}", file=sys.stderr)
        return 2
    grabs, encs, sizes = [], [], []
    for _ in range(args.n):
        t0 = time.perf_counter()
        img = backend.grab(display, cfg.max_edge)
        t1 = time.perf_counter()
        jpeg = encode_jpeg(img, cfg.jpeg_quality)
        t2 = time.perf_counter()
        grabs.append((t1 - t0) * 1000)
        encs.append((t2 - t1) * 1000)
        sizes.append(len(jpeg))
    print(
        rust_daemon_op(
            "cli_format_bench",
            backend_name=backend.name,
            width=img.width,
            height=img.height,
            jpeg_quality=cfg.jpeg_quality,
            grabs=grabs,
            encs=encs,
            sizes=sizes,
        )["line"]
    )
    if args.provider:
        for _ in range(args.provider_n):
            _, message = asyncio.run(_ping(args.provider, cfg))
            print(f"{args.provider}: {message}")
    return 0


# ---------------------------------------------------------------------- models
def cmd_models(args) -> int:
    """Public model list of OpenRouter or Vercel AI Gateway, no key sent."""
    from . import catalog

    cfg = _config_from_args(args)
    try:
        cat = catalog.load(args.catalog_vendor, cfg, refresh=args.refresh)
    except (catalog.CatalogError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    models = cat.filtered(vision=args.vision, tools=args.tools)
    if args.json:
        print(json.dumps(catalog.to_json(cat, models), indent=1))
        return 0
    for ln in rust_daemon_op(
        "cli_format_models",
        vendor=cat.vendor,
        date=cat.date,
        source=cat.source,
        total_count=len(cat.models),
        models=[{"id": m.id, "vision": m.vision, "tools": m.tools, "tested": m.tested} for m in models],
        vision=bool(args.vision),
        tools=bool(args.tools),
    )["lines"]:
        print(ln)
    return 0


# ------------------------------------------------------------------------ main
STT_LANGUAGE_HELP = (
    "spoken language as an ISO 639-1 code (es, fr, de, pt-BR, ar, hi, zh, ja, ko, ru ...) "
    "or auto (default): sent to speech-to-text and named in the planner prompt"
)


class _ExactArgs(argparse.ArgumentParser):
    """No flag abbreviations: `--yes` is not `--yes-live` and `--no-c` is not
    `--no-confirm` (public #63: a shortened flag could turn a run's checks off
    past a rule that looks for the full name). Subcommands inherit it, since
    argparse builds them from the parent's class."""

    def __init__(self, *args, **kwargs):
        kwargs.setdefault("allow_abbrev", False)
        super().__init__(*args, **kwargs)


def build_parser() -> argparse.ArgumentParser:
    p = _ExactArgs(
        prog="xdive",
        description="Voice-and-screen computer-use agent for macOS and Windows",
    )
    p.add_argument("--version", action="version", version=f"xdive {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp):
        sp.add_argument("--config", help="TOML config path")
        sp.add_argument(
            "--key-env",
            action="append",
            metavar="VENDOR=ENV",
            help="read VENDOR's key from env var ENV (e.g. anthropic=MY_CLAUDE_KEY)",
        )
        sp.add_argument("--display", type=int, help="0 = display under cursor (default), N = Nth display")
        sp.add_argument(
            "--exclude-app", action="append", metavar="BUNDLE_ID", help="hide an app from capture (macOS only)"
        )
        sp.add_argument("--capture-backend", default="auto", choices=["auto", "sck", "mss"])

    r = sub.add_parser("run", help="run the agent loop")
    common(r)
    r.add_argument("--provider", help="vendor:model, e.g. openrouter:anthropic/claude-haiku-5.5")
    r.add_argument(
        "--decider",
        help="local | openai:gpt-6-luna | gemini-decision[:gemini-decision-2] | structured:<provider> | jev | nemotron",
    )
    r.add_argument("--text", help="task text")
    r.add_argument("--voice", action="store_true", help="listen on the microphone")
    r.add_argument("--voice-file", help="use a 16-bit WAV file as the microphone")
    r.add_argument(
        "--stt",
        help="speech-to-text spec, e.g. openai:gpt-4o-mini-transcribe, deepseek:asr, or parakeet:v3 or "
        "whisper-local to keep the audio on this Mac (setup: the README section Voice that stays on your Mac)",
    )
    r.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    r.add_argument(
        "--silent-model",
        metavar="MODEL.json",
        help="mouth the task with no sound, AirPods in: read from their head motion with this trained model "
        "(tools/read-silently-mouthed-words-from-headphone-motion)",
    )
    r.add_argument("--silent-seconds", type=float, default=3.0, help="length of the silent take (default 3)")
    mode = r.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", default=True, help="print commands, inject nothing (default)")
    mode.add_argument("--live", action="store_true", help="inject real input")
    r.add_argument("--yes-live", action="store_true", help="skip the interactive live-mode confirmation")
    r.add_argument("--max-turns", type=int, help="turn limit (default: 10 with --live, 6 in dry-run)")
    r.add_argument("--fps", type=float)
    r.add_argument("--runs-dir")
    r.add_argument("--no-tap", action="store_true", help="disable the input monitor (dry-run only on Windows)")
    r.add_argument(
        "--no-confirm", action="store_true", help="never ask before sending, deleting, paying or entering credentials"
    )
    r.add_argument("--quiet", action="store_true", help="hide mapped OS events")
    r.set_defaults(func=cmd_run)

    d = sub.add_parser("doctor", help="check permissions, keys and providers")
    common(d)
    d.add_argument("--ping", action="store_true", help="send a tiny request to each provider with a key")
    d.add_argument("--ping-spec", action="append", help="provider spec to ping (repeatable)")
    d.add_argument("--stt", help="check this speech-to-text spec instead of the configured one (e.g. whisper-local)")
    d.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    d.set_defaults(func=cmd_doctor)

    m = sub.add_parser("models", help="list a provider's public models (OpenRouter, Vercel AI Gateway); no key is sent")
    m.add_argument("--config", help="TOML config path")
    m.add_argument("--provider", dest="catalog_vendor", required=True, choices=["openrouter", "vercel"])
    m.add_argument("--vision", action="store_true", help="only models that take images")
    m.add_argument("--tools", action="store_true", help="only models that call tools")
    m.add_argument("--json", action="store_true", help="machine-readable output (for the app's model picker)")
    m.add_argument("--refresh", action="store_true", help="fetch now instead of using the cache (24 h)")
    m.set_defaults(func=cmd_models)

    rp = sub.add_parser("replay", help="print a recorded run (JSONL) with its timing table")
    rp.add_argument("run", nargs="?", default="runs", help="run file or runs/ directory (latest)")
    rp.set_defaults(func=cmd_replay)

    b = sub.add_parser("bench", help="measure capture and provider latency, or Live mode vs the planner (bench live)")
    common(b)
    b.add_argument("target", nargs="?", default="capture", choices=["capture", "live"])
    b.add_argument("-n", type=int, default=10)
    b.add_argument("--provider", help="also ping this provider")
    b.add_argument("--provider-n", type=int, default=3)
    lb = b.add_argument_group("bench live (FixtureApp, background mode, scripted WAV request)")
    lb.add_argument("--runs", type=int, default=10)
    lb.add_argument("--modes", default="live,planner", help="comma list: live, planner")
    lb.add_argument(
        "--clients",
        default="headless",
        help="comma list: headless, overlay (the client with the companion overlay the app shows)",
    )
    lb.add_argument("--live-provider", default=live_default())
    lb.add_argument(
        "--planner", default="gemini-computer-use:gemini-3.5-flash-lite", help="provider for the planner loop"
    )
    lb.add_argument("--decider", help="decider for the safety gate and check (default from config)")
    lb.add_argument("--stt", help="speech-to-text for the planner path")
    lb.add_argument("--xdive", help="path to the native client (default app/build/xdive-client)")
    lb.add_argument("--fixture", help="path to FixtureApp.app (default app/build/FixtureApp.app)")
    lb.add_argument("--wav", help="request WAV (16-bit mono); default: generated with `say`")
    lb.add_argument("--timeout", type=float, default=40.0, help="seconds per run")
    lb.add_argument("--pause", type=float, default=2.0, help="seconds between runs")
    lb.add_argument("--out-dir", help="logs and results.json (default: a temp dir)")
    lb.add_argument("--json", help="also copy results.json here")
    b.set_defaults(func=cmd_bench)
    serve = sub.add_parser("serve", help="listen for v1 app sessions")
    serve.add_argument("--host", default="127.0.0.1")
    serve.add_argument("--port", type=int, default=8765)
    for key in ("provider", "decider", "stt", "config"):
        serve.add_argument("--" + key)
    serve.add_argument(
        "--app-provider",
        metavar="SPEC",
        help="the app's model choice: used unless the config file or the environment sets provider",
    )
    serve.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    serve.add_argument(
        "--answer-routes", metavar="PATH", help="the answer routes file (its hearing entry is the local speech model)"
    )
    serve.add_argument("--runs-dir", help="write a JSONL timing log per app session here (local only)")
    serve.add_argument("--pointer", help="pointer lane for `point` lines: dexter or dexter:ws://host:port/ws")
    serve.add_argument(
        "--only-named-hosted",
        action="store_true",
        help="use a hosted safety checker or speech-to-text only when you named it (config file, "
        "XDIVE_DECIDER / XDIVE_STT or --decider / --stt), never just because its key is set",
    )
    serve.set_defaults(func=cmd_serve)
    speech = sub.add_parser("speech-model", help="on-device speech-to-text: download, check or remove the model")
    speech.add_argument("action", choices=["install", "status", "remove"])
    speech.add_argument(
        "model",
        nargs="?",
        default="parakeet:v3",
        choices=["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"],
    )
    speech.set_defaults(func=cmd_speech_model)
    voice = sub.add_parser("voice-model", help="the voice model the voice gate runs: download, check or remove it")
    voice.add_argument("action", choices=["install", "status", "remove"])
    voice.set_defaults(func=cmd_voice_model)
    mcp = sub.add_parser("mcp", help="expose local brain tools over stdio or HTTP")
    mcp.add_argument("--http", metavar="127.0.0.1:8766")
    mcp.set_defaults(func=cmd_mcp)

    attach = sub.add_parser(
        "attach-all",
        help="idempotently register the xdive MCP server across all installed local AI harnesses",
    )
    attach.add_argument("--dry-run", action="store_true", help="report changes without writing any harness config")
    attach.add_argument("--json", action="store_true", help="print machine-readable JSON output")
    attach.add_argument("--home", default=None, help="override home directory for harness config discovery")
    attach.add_argument("--harness", action="append", dest="harnesses", help="limit to one or more harness ids")
    attach.set_defaults(func=cmd_attach_all)

    notes = sub.add_parser("notes", help="per-app notes: instructions the model follows in one app only")
    notes.add_argument("--config", help="TOML config path")
    notes.add_argument("--json", action="store_true", help="one JSON object (xdive.app reads it)")
    nsub = notes.add_subparsers(dest="notes_cmd")
    nsub.add_parser("list", help="show every app's notes (the default)")
    na = nsub.add_parser("add", help='add a note for an app: xdive notes add Mail "Sign emails with Best, Sam"')
    na.add_argument("app")
    na.add_argument("text")
    nr = nsub.add_parser("remove", help="forget every note for an app")
    nr.add_argument("app")
    nsub.add_parser("clear", help="forget all notes for all apps")
    notes.set_defaults(func=cmd_notes)
    actors = sub.add_parser(
        "actors",
        help="every recently active AI session on this computer: name, chat, session, computer, model, provider",
    )
    actors.add_argument(
        "--json", action="store_true", help="one JSON array of the rows (the Mac panel and the web read it)"
    )
    actors.set_defaults(func=cmd_actors)

    share_surface = sub.add_parser(
        "share-surface",
        help="start a FaceTime-simple direct WebRTC P2P shared screen/surface room with pixel-locked remote drawing",
    )
    share_surface.add_argument(
        "--host", default="0.0.0.0", help="bind host for local signaling server (default 0.0.0.0)"
    )
    share_surface.add_argument(
        "--port", type=int, default=8788, help="bind port for local signaling server (default 8788)"
    )
    share_surface.add_argument(
        "--public-url", default=None, help="public HTTPS origin for invite links (e.g. https://signal.example.com)"
    )
    share_surface.add_argument("--host-actor", default="host", help="host actor id")
    share_surface.add_argument("--peer-actor", default="guest", help="remote peer actor id")
    share_surface.add_argument(
        "--peer-acl", default="draw", choices=["view", "draw", "control"], help="remote peer ACL mode"
    )
    share_surface.add_argument(
        "--bridge", action="store_true", help="also attach capture_bridge.py to ~/.xdive/control-8765.sock"
    )
    share_surface.add_argument("--socket", default=None, help="override xdive control socket path when --bridge is set")
    share_surface.set_defaults(func=cmd_share_surface)
    return p


def _running_apps() -> list[tuple[str, str]]:
    """(bundle file name, name macOS shows) for each running app; empty off
    macOS or without AppKit."""
    return _os().running_apps()


def cmd_actors(args) -> int:
    from .actors import actor_rows, read_producer

    try:
        rows = actor_rows(read_producer())
    except (RuntimeError, OSError, ValueError) as exc:
        print(f"error: the AI listing could not be read: {exc}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    for ln in rust_daemon_op("cli_format_actors_tsv", rows=rows)["lines"]:
        print(ln)
    return 0


def cmd_notes(args) -> int:
    from .app_notes import MAX_APPS, MAX_CHARS, MAX_LINES, AppNotes, AppNotesError, shown_name_hint

    try:
        cfg = _config_from_args(args)
    except ConfigError as exc:
        if not getattr(args, "json", False):
            raise
        res = rust_daemon_op("cli_notes_config_error_json", exc=str(exc))
        print(res["json_line"])
        return int(res["exit_code"])
    store = AppNotes.in_data_dir(cfg.data_dir)
    if getattr(args, "json", False):
        return _notes_json(args, cfg, store)
    try:
        action = args.notes_cmd or "list"
        if action == "add":
            app, lines = store.add(args.app, args.text)
            fmt = rust_daemon_op(
                "cli_format_notes_action",
                action="add",
                app=app,
                count=len(lines),
                max_lines=MAX_LINES,
                shown_hint=shown_name_hint(app, _running_apps()),
            )
        elif action == "remove":
            fmt = rust_daemon_op(
                "cli_format_notes_action", action="remove", app=store.remove(args.app), app_arg=args.app
            )
        elif action == "clear":
            store.clear()
            fmt = rust_daemon_op("cli_format_notes_action", action="clear")
        else:
            fmt = {
                "stdout_lines": rust_daemon_op(
                    "cli_format_notes_list",
                    notes=store.all(),
                    max_apps=MAX_APPS,
                    max_lines=MAX_LINES,
                    max_chars=MAX_CHARS,
                    store_path=str(store.path),
                    app_notes_enabled=bool(cfg.app_notes),
                )["lines"],
                "stderr_lines": [],
                "exit_code": 0,
            }
        for ln in fmt["stdout_lines"]:
            print(ln)
        for ln in fmt["stderr_lines"]:
            print(ln, file=sys.stderr)
        return int(fmt["exit_code"])
    except AppNotesError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


def _notes_json(args, cfg, store) -> int:
    """One ASCII-only JSON object for xdive.app (Settings > Privacy) via Rust `cli_ops.rs`."""
    from .app_notes import AppNotesError

    ok_flag, err, app, apps = True, None, None, {}
    try:
        match args.notes_cmd or "list":
            case "add":
                app, _ = store.add(args.app, args.text)
            case "remove":
                app = store.remove(args.app)
                if app is None:
                    ok_flag, err = False, f"no notes for {args.app.strip()}"
            case "clear":
                store.clear()
    except AppNotesError as exc:
        ok_flag, err = False, str(exc)
    try:
        apps = store.all()
    except AppNotesError as exc:
        ok_flag, err = False, (err or str(exc))
    res = rust_daemon_op(
        "cli_format_notes_json", ok_flag=ok_flag, error=err, app=app, apps=apps, enabled=bool(cfg.app_notes)
    )
    print(res["json_line"])
    return int(res["exit_code"])


def serve_notes(cfg: Config) -> list[str]:
    """Adjust cfg for an unattended brain and say what changed (delegated to Rust `doctor.rs`)."""
    from .audio.stt import LOCAL_VENDOR, LocalURLError, language_name, loopback_url

    prov_kv = _key_vendor(cfg.provider)
    prov_has_key = _vendor_has_key(cfg, cfg.provider)
    env_name = KEY_ENV_FOR.get(prov_kv or "", f"a {prov_kv} key")
    stt_local_url = stt_local_err = None
    if split_spec(cfg.stt)[0] == LOCAL_VENDOR:
        try:
            stt_local_url = loopback_url(cfg.base_url_unchecked(LOCAL_VENDOR))
        except LocalURLError as exc:
            stt_local_err = str(exc)
    out = rust_daemon_op(
        "doctor_serve_notes",
        kept_local=list(cfg.kept_local),
        provider=cfg.provider,
        provider_key_vendor=prov_kv,
        provider_has_key=prov_has_key,
        provider_key_source=cfg.api_key_source(prov_kv) if (prov_has_key and prov_kv) else None,
        decider=cfg.decider,
        decider_has_key=_vendor_has_key(cfg, cfg.decider),
        stt=cfg.stt,
        stt_has_key=_vendor_has_key(cfg, cfg.stt),
        stt_language=cfg.stt_language,
        stt_language_name=language_name(cfg.stt_language) if cfg.stt_language else None,
        stt_local_vendor=LOCAL_VENDOR,
        stt_local_loopback_url=stt_local_url,
        stt_local_error=stt_local_err,
        from_app=os.environ.get(APP_KEYS_ENV),
        missing_key_note=_os().missing_key_note(cfg.provider, env_name),
        key_env_for=KEY_ENV_FOR,
    )
    if out.get("new_decider") is not None:
        cfg.decider = str(out["new_decider"])
    if out.get("new_stt") is not None:
        cfg.stt = str(out["new_stt"])
    return list(out["notes"])


def interpreter_line(executable: str | None = None, prefix: str | None = None, base_prefix: str | None = None) -> str:
    """One startup line naming the Python that runs this brain (delegated to Rust `doctor.rs`)."""
    import platform

    return str(
        rust_daemon_op(
            "doctor_interpreter_line",
            executable=executable or sys.executable,
            prefix=prefix or sys.prefix,
            base_prefix=base_prefix or sys.base_prefix,
            python_version=platform.python_version(),
        )["line"]
    )


def exit_with_app(stdin=None) -> None:
    """xdive.app keeps our stdin open; when the app goes away (even a crash
    or force quit) stdin closes and the brain it started exits with it, so a
    stale brain with old keys never outlives the app."""
    import signal
    import threading

    stream = stdin or sys.stdin.buffer

    def watch():
        try:
            while stream.read(4096):
                pass
        except (OSError, ValueError):
            pass
        os.kill(os.getpid(), signal.SIGTERM)

    threading.Thread(target=watch, name="exit-with-app", daemon=True).start()


def cmd_serve(args):
    from .server import serve

    cfg = _config_from_args(args)
    if getattr(args, "runs_dir", None):
        cfg.log_sessions = True
    if getattr(args, "only_named_hosted", False):
        from .safety.egress import keep_unnamed_local

        cfg.kept_local += keep_unnamed_local(cfg, "this brain sends data only to hosted services you named")
    local_why = None
    from .audio import local_speech

    if local_speech.is_local(cfg.stt):
        local_why = local_speech.problem(cfg.stt)
    for ln in rust_daemon_op(
        "cli_format_serve_startup",
        interpreter_line=interpreter_line(),
        provider_note=cfg.provider_note,
        serve_notes=serve_notes(cfg),
        local_speech_problem=local_why,
    )["lines"]:
        print(ln, flush=True)
    if os.environ.get("XDIVE_EXIT_WITH_APP") == "1":
        exit_with_app()
    if local_speech.is_local(cfg.stt):
        local_speech.preload(cfg.stt)
    ptr_url = None
    if cfg.pointer and cfg.pointer.strip().lower() not in ("off", "none"):
        from .cursors import PointerError, pointer_url

        try:
            ptr_url = pointer_url(cfg.pointer, cfg)
        except PointerError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
    vp = rust_daemon_op("cli_validate_serve_port", port=int(args.port))
    if not vp["valid"]:
        print(vp["error"], file=sys.stderr)
        return 2
    for ln in rust_daemon_op(
        "cli_format_serve_startup",
        pointer=cfg.pointer if ptr_url else None,
        pointer_url=ptr_url,
        host=str(args.host),
        port=int(args.port),
        provider=cfg.provider,
        decider=cfg.decider,
    )["lines"]:
        print(ln, flush=True)
    try:
        asyncio.run(serve(args.host, args.port, cfg))
    except OSError as exc:
        addr_in_use = exc.errno in (errno.EADDRINUSE, getattr(errno, "WSAEADDRINUSE", None))
        msg = rust_daemon_op(
            "cli_format_serve_bind_error",
            host=str(args.host),
            port=int(args.port),
            addr_in_use=addr_in_use,
            check_cmd=_os().port_in_use_command(args.port) if addr_in_use else "",
            gai_msg=(exc.strerror or str(exc)) if isinstance(exc, socket.gaierror) else None,
        )["message"]
        if msg is not None:
            print(msg, file=sys.stderr)
            return 2
        raise
    except KeyboardInterrupt:
        return 0


def cmd_speech_model(args):
    """Short lines xdive.app reads. status: "unavailable" (wrong Python), or
    "needs-runtime" if the local-stt extra is missing, then "<spec>
    ready|missing" per model. install: "progress 0.42" lines, then "ready"
    or "error <why>". The local-stt extra ships with the brain; nothing here
    installs Python packages."""
    import signal
    import threading

    from .audio import local_speech

    if args.action == "remove":
        try:
            local_speech.remove(args.model)
        except local_speech.LocalSpeechError as exc:
            print(f"error {exc}", flush=True)
            return 1
        print("missing", flush=True)
        return 0
    runtime = local_speech.runtime_available()
    if args.action == "status":
        py_ok = local_speech.python_supported()
        models_info = (
            [
                {"spec": spec, "installed": bool(runtime and local_speech.installed(spec))}
                for spec in local_speech.MODELS
            ]
            if py_ok
            else []
        )
        st = rust_daemon_op(
            "cli_format_speech_model_status",
            python_supported=py_ok,
            runtime=bool(runtime),
            models=models_info,
            unsupported=local_speech.UNSUPPORTED,
        )
        for ln in st["stdout_lines"]:
            print(ln, flush=True)
        for ln in st["stderr_lines"]:
            print(ln, file=sys.stderr)
        return 0
    # Cancel in the app is a SIGTERM: exit through the cleanup, which deletes
    # the partial file.
    if threading.current_thread() is threading.main_thread():
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    shown = -1

    def progress(p):
        nonlocal shown
        if int(p * 100) > shown:
            shown = int(p * 100)
            print(f"progress {p:.2f}", flush=True)

    try:
        if not local_speech.python_supported():
            raise local_speech.LocalSpeechError(local_speech.UNSUPPORTED)
        if not runtime:
            raise local_speech.LocalSpeechError(local_speech.NO_RUNTIME)
        local_speech.install(args.model, progress)
    except local_speech.LocalSpeechError as exc:
        print(f"error {exc}", flush=True)
        return 1
    print("ready", flush=True)
    return 0


def cmd_voice_model(args):
    """Short lines, as speech-model prints them: "ready" or "missing" (status), "progress 0.42" then "ready" or
    "error <why>" (install), "missing" after remove. The file is fetched once, pinned to one revision and hash-checked."""
    from .audio import voice_model

    if args.action == "remove":
        try:
            import shutil

            shutil.rmtree(voice_model.folder(), ignore_errors=True)
        except OSError as exc:
            print(f"error {exc}", flush=True)
            return 1
        print("missing", flush=True)
        return 0
    if args.action == "status":
        print("ready" if voice_model.installed() else "missing", flush=True)
        return 0
    try:
        voice_model.install(lambda p: print(f"progress {p:.2f}", flush=True))
    except Exception as exc:  # local_speech.LocalSpeechError carries the user's words
        print(f"error {exc}", flush=True)
        return 1
    print("ready", flush=True)
    return 0


def _find_xdive_daemon_bin() -> str:
    """Locate the native pure-Rust `xdive-daemon` binary."""
    import shutil

    from . import tools_root

    exe = "xdive-daemon.exe" if sys.platform == "win32" else "xdive-daemon"
    cands: list[Path] = []
    if env_p := os.environ.get("XDIVE_DAEMON_BIN"):
        cands.append(Path(env_p))
    for base in (Path(sys.executable).resolve(), tools_root.root().resolve(), Path(__file__).resolve()):
        for anc in list(base.parents)[:6]:
            cands.append(anc / "Contents" / "MacOS" / exe)
            cands.append(anc / "crates" / "xdive-daemon" / "target" / "release" / exe)
            cands.append(anc / "crates" / "xdive-daemon" / "target" / "debug" / exe)
    for p in cands:
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    found = shutil.which(exe)
    if found:
        return found
    raise RuntimeError("xdive-daemon binary not found; build crates/xdive-daemon or set XDIVE_DAEMON_BIN")


def cmd_mcp(args):
    daemon_bin = _find_xdive_daemon_bin()
    if args.http:
        parsed = rust_daemon_op("mcp_parse_http_bind", http=args.http)
        host, port = str(parsed["host"]), int(parsed["port"])
        os.execv(daemon_bin, [daemon_bin, "serve", "--http-host", host, "--http-port", str(port)])
    os.execv(daemon_bin, [daemon_bin, "mcp"])


def cmd_attach_all(args) -> int:
    """Idempotently attach the xdive MCP server across all installed local harnesses."""
    from .server.harness_attach import attach_all_harnesses, invite_chat_line

    home = Path(args.home).expanduser() if getattr(args, "home", None) else None
    result = attach_all_harnesses(
        home=home,
        dry_run=bool(getattr(args, "dry_run", False)),
        harnesses=getattr(args, "harnesses", None),
    )
    if getattr(args, "json", False):
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    for ln in rust_daemon_op("cli_format_attach_all", result=result, invite_line=invite_chat_line())["lines"]:
        print(ln)
    return 0


def cmd_share_surface(args) -> int:
    """Launch canonical WebRTC P2P signaling room (+ optional desktop overlay bridge)."""
    import subprocess
    from .server import shared_surfaces

    argv = rust_daemon_op(
        "cli_build_share_surface_argv",
        signal_script=str(shared_surfaces.signal_server_path()),
        host=args.host,
        port=int(args.port),
        host_actor=args.host_actor,
        peer_actor=args.peer_actor,
        peer_acl=args.peer_acl,
        public_url=args.public_url,
    )["argv"]
    proc = subprocess.Popen(argv, stdout=subprocess.PIPE, text=True)
    bridge_proc = None
    try:
        assert proc.stdout is not None
        lines: list[str] = []
        boot_obj = None
        for line in proc.stdout:
            print(line, end="", flush=True)
            lines.append(line)
            parsed = rust_daemon_op("cli_extract_boot_json", lines=lines)
            if parsed["complete"]:
                boot_obj = parsed["boot"]
                break
        if args.bridge and boot_obj is not None:
            b_argv = rust_daemon_op(
                "cli_build_share_bridge_argv",
                py_exe=sys.executable,
                bridge_script=str((shared_surfaces.surface_tool_root() / "do-work" / "capture_bridge.py").resolve()),
                boot=boot_obj,
                socket=args.socket,
            )["argv"]
            bridge_proc = subprocess.Popen(b_argv, env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
        return proc.wait()
    except KeyboardInterrupt:
        return 0
    finally:
        if bridge_proc is not None and bridge_proc.poll() is None:
            bridge_proc.terminate()
        if proc.poll() is None:
            proc.terminate()


def main(argv: list[str] | None = None) -> int:
    sys.dont_write_bytecode = True
    os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    from .migrate import migrate_home_dirs

    migrate_home_dirs()
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args) or 0)
    except ConfigError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
