"""Thin L101 runtime delegating wake route/harness/command/message logic to Rust `xdive-daemon`.

Single authorities:
- Route tables, 22+ harness catalog merging, argv/wait/spawn resolution, SAFE_ID & where validation,
  and wake message/seeds compaction: `crates/xdive-daemon/src/wake.rs` (`libxdive_daemon.dylib`).
- Atomic per-worker mailbox coalescing & probe/spawn output parsing: `libwake_hearing_engine.dylib`.
- Async subprocess launching (`spawn_async`, `run`, `probe_busy`, `seeds_block`) stays here as thin I/O glue.
"""

from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import re
import shutil
import sys
import time
import uuid
from dataclasses import dataclass, field
from importlib.resources import files
from pathlib import Path
from typing import Any, Callable

from .. import tools_root
from .._budag import rust_daemon_op

RULES = json.loads(
    Path(os.environ["XDIVE_WAKE_RULES"]).read_text(encoding="utf-8")
    if os.environ.get("XDIVE_WAKE_RULES")
    else files("xdive").joinpath("wake.json").read_text(encoding="utf-8")
)
PROJECT_ROOT = Path(__file__).resolve().parents[3]
SAFE_ID = re.compile(r"^[A-Za-z0-9:._@/-]{1,200}$")
RUN_LIMIT_S = float(RULES.get("run_limit_s", 600))

_ORIG_WHICH = shutil.which
DEFAULT_BUSY_PROBE_CACHE_TTL_S = 1.0


def _load_rust_bridge():
    mod = sys.modules.get("xdive_wake_hearing_rust_bridge")
    if mod is not None:
        return mod
    for base in (tools_root.root(), PROJECT_ROOT / "tools"):
        path = base / "keep-and-wake-ai-sessions-on-this-computer" / "do-work" / "_rust_bridge.py"
        if path.is_file():
            spec = importlib.util.spec_from_file_location("xdive_wake_hearing_rust_bridge", path)
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec)
                sys.modules["xdive_wake_hearing_rust_bridge"] = mod
                spec.loader.exec_module(mod)
                return mod
    raise RuntimeError("keep-and-wake-ai-sessions-on-this-computer/do-work/_rust_bridge.py not found")


_RUST_BRIDGE = _load_rust_bridge()


def _daemon_ctx(*, catalog_path: Path | None = None) -> dict[str, Any]:
    return {
        "rules": RULES,
        "tools_roots": [str(tools_root.root())],
        "project_root": str(PROJECT_ROOT),
        "catalog_path": str(catalog_path) if catalog_path is not None else None,
        "env_catalog": os.environ.get("XDIVE_HARNESS_CATALOG"),
        "env_tool_registry": os.environ.get("XDIVE_TOOL_REGISTRY"),
    }


def _which_overrides(spawn: bool = False) -> dict[str, str | None] | None:
    """When tests monkeypatch `wake.shutil.which`, pre-resolve candidate binaries; otherwise Rust resolves natively."""
    if shutil.which is _ORIG_WHICH:
        return None
    sp = _search_path()
    bins = rust_daemon_op("wake_candidate_bins", spawn=bool(spawn), **_daemon_ctx())["bins"]
    return {b: shutil.which(b, path=sp) for b in bins}


def _harness_catalog_path(*, catalog_path: Path | None = None) -> Path | None:
    p = rust_daemon_op("wake_catalog_path", **_daemon_ctx(catalog_path=catalog_path)).get("path")
    return Path(p) if p else None


def load_harness_catalog(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Load canonical 22+ harness definitions from DATA `agent-harnesses.json` via Rust `xdive-daemon`."""
    return list(rust_daemon_op("wake_load_harness_catalog", **_daemon_ctx(catalog_path=catalog_path))["harnesses"])


def all_routes(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Unified route table (`wake.json` + `agent-harnesses.json`) via Rust `xdive-daemon`."""
    return list(rust_daemon_op("wake_all_routes", **_daemon_ctx(catalog_path=catalog_path))["routes"])


def all_spawn_routes(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Unified spawn routes (`wake.json` + `agent-harnesses.json`) via Rust `xdive-daemon`."""
    return list(rust_daemon_op("wake_all_spawn_routes", **_daemon_ctx(catalog_path=catalog_path))["spawn_routes"])


def _apply_wait_args(argv: list[str], route: dict[str, Any], *, wait: bool = True) -> list[str]:
    return list(rust_daemon_op("wake_apply_wait_args", argv=list(argv), route=route, wait=bool(wait))["argv"])


def resolve_harness(
    harness_id_or_alias: str,
    *,
    where: dict[str, str] | None = None,
    project: str | None = None,
    title: str = "Parallel task",
    wait: bool = True,
    catalog_path: Path | None = None,
) -> dict[str, Any] | None:
    """Resolve ANY harness from canonical `agent-harnesses.json` (+ `wake.json`) via Rust `xdive-daemon`."""
    return rust_daemon_op(
        "wake_resolve_harness",
        harness=harness_id_or_alias,
        where=where,
        project=project,
        title=title,
        wait=bool(wait),
        **_daemon_ctx(catalog_path=catalog_path),
    ).get("spec")


def list_harness_dispatch_specs(*, catalog_path: Path | None = None) -> list[dict[str, Any]]:
    """Return unified DATA dispatch specs for every harness in `agent-harnesses.json` via Rust."""
    return list(rust_daemon_op("wake_list_harness_dispatch_specs", **_daemon_ctx(catalog_path=catalog_path))["specs"])


def where_for_actor(actor: Any) -> dict[str, str]:
    """Derive a clean `where` env map for a `LiveActor` via Rust `xdive-daemon`."""
    return dict(
        rust_daemon_op(
            "wake_where_for_actor",
            where=getattr(actor, "where", None),
            session_id=getattr(actor, "session_id", None),
            harness_id=getattr(actor, "harness_id", None),
            provider=getattr(actor, "provider", None),
            **_daemon_ctx(),
        )["where"]
    )


def needs_keys() -> tuple[str, ...]:
    """Every environment/session key declared by `wake.json` + `agent-harnesses.json` via Rust."""
    return tuple(rust_daemon_op("wake_needs_keys", **_daemon_ctx())["keys"])


def where_of(env=os.environ) -> dict[str, str]:
    """The chat ids this process inherited that some route needs."""
    env_dict = {str(k): str(v) for k, v in dict(env).items() if isinstance(k, str) and isinstance(v, str)}
    return dict(rust_daemon_op("wake_where_of", env=env_dict, **_daemon_ctx())["where"])


def clean_where(where) -> dict[str, str]:
    return dict(rust_daemon_op("wake_clean_where", where=where)["where"])


def _search_path(env=None) -> str:
    src = os.environ if env is None else env
    return str(rust_daemon_op("wake_search_path", path_env=src.get("PATH", ""), **_daemon_ctx())["path"])


def route_for(where: dict[str, str], *, require_binary: bool = False) -> dict[str, Any] | None:
    if not isinstance(where, dict) or not where:
        return None
    return rust_daemon_op(
        "wake_route_for",
        where=where,
        require_binary=bool(require_binary),
        path_env=os.environ.get("PATH", ""),
        which_overrides=_which_overrides(spawn=False) if require_binary else None,
        **_daemon_ctx(),
    ).get("route")


def command(where: dict[str, str], *, wait: bool = True) -> list[str] | None:
    if not isinstance(where, dict) or not where:
        return None
    return rust_daemon_op(
        "wake_command",
        where=where,
        wait=bool(wait),
        path_env=os.environ.get("PATH", ""),
        which_overrides=_which_overrides(spawn=False),
        **_daemon_ctx(),
    ).get("argv")


def steer_command(where: dict[str, str]) -> list[str] | None:
    if not isinstance(where, dict) or not where:
        return None
    return rust_daemon_op(
        "wake_steer_command",
        where=where,
        path_env=os.environ.get("PATH", ""),
        which_overrides=_which_overrides(spawn=False),
        **_daemon_ctx(),
    ).get("argv")


def busy_probe_command(where: dict[str, str]) -> tuple[list[str], dict[str, Any]] | None:
    if not isinstance(where, dict) or not where:
        return None
    out = rust_daemon_op(
        "wake_busy_probe_command",
        where=where,
        path_env=os.environ.get("PATH", ""),
        which_overrides=_which_overrides(spawn=False),
        **_daemon_ctx(),
    )
    if not out.get("argv") or not isinstance(out.get("probe"), dict):
        return None
    return list(out["argv"]), dict(out["probe"])


def _interpret_probe_output(raw: str, probe_cfg: dict[str, Any]) -> bool | None:
    return _RUST_BRIDGE.mailbox_op(
        "interpret_probe_output",
        raw=raw or "",
        busy_statuses=[str(s) for s in (probe_cfg.get("busy_statuses") or ())],
        idle_statuses=[str(s) for s in (probe_cfg.get("idle_statuses") or ())],
        status_paths=[str(p) for p in (probe_cfg.get("status_paths") or ())],
    ).get("verdict")


async def _run_busy_probe(argv: list[str], timeout_s: float) -> str | None:
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError:
        return None
    try:
        async with asyncio.timeout(max(0.1, float(timeout_s))):
            out, _ = await proc.communicate()
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return None
    return out.decode(errors="replace") if proc.returncode == 0 else None


async def probe_busy(
    where: dict[str, str],
    *,
    chat: str | None = None,
    force: bool = False,
    timeout_s: float | None = None,
    cache_ttl_s: float = DEFAULT_BUSY_PROBE_CACHE_TTL_S,
) -> bool:
    """Real live busy check combining atomic mailbox state + optional DATA-declared harness status probe."""
    if chat and is_busy(chat) and not force:
        return True
    probe_spec = busy_probe_command(where)
    if probe_spec is None:
        return bool(chat and is_busy(chat))
    argv, cfg = probe_spec
    cache_key = "\0".join(argv)
    now = time.monotonic()
    if not force and cache_ttl_s > 0:
        hit = rust_daemon_op("wake_probe_cache_get", key=cache_key, now_s=now, ttl_s=cache_ttl_s)
        if hit["hit"]:
            probed = bool(hit["verdict"])
            if chat:
                if probed:
                    set_worker_busy(chat, True)
                return bool(probed or is_busy(chat))
            return probed

    eff_timeout = float(timeout_s if timeout_s is not None else cfg.get("timeout_s", 2.0))
    raw = await _run_busy_probe(argv, eff_timeout)
    verdict = _interpret_probe_output(raw or "", cfg) if raw is not None else None
    if verdict is not None:
        rust_daemon_op("wake_probe_cache_put", key=cache_key, now_s=now, verdict=bool(verdict))
        if chat:
            if verdict:
                set_worker_busy(chat, True)
            else:
                st = _RUST_BRIDGE.mailbox_op("is_busy", chat=chat)
                if st.get("external_busy") and not st.get("in_flight"):
                    await mark_worker_idle(chat)
        return bool(verdict or (chat and is_busy(chat)))
    return bool(chat and is_busy(chat))


def spawn_command(
    project: str | None = None,
    title: str = "Parallel task",
    harness: str | None = None,
) -> list[str] | None:
    """Command to start a fresh parallel agent worker via Rust `xdive-daemon`."""
    return rust_daemon_op(
        "wake_spawn_command",
        project=project,
        title=title,
        harness=harness,
        env_spawn_harness=os.environ.get("XDIVE_SPAWN_HARNESS"),
        env_spawn_project=os.environ.get("XDIVE_SPAWN_PROJECT"),
        path_env=os.environ.get("PATH", ""),
        which_overrides=_which_overrides(spawn=True),
        **_daemon_ctx(),
    ).get("argv")


@dataclass
class SpawnHandle:
    """Live tracking record for a non-blocking `spawn_async` parallel worker."""

    spawn_id: str
    actor: str
    argv: list[str]
    harness: str | None = None
    pid: int | None = None
    status: str = "starting"
    thread_id: str | None = None
    error: str | None = None
    started_at_ms: int = 0
    finished_at_ms: int | None = None
    task: asyncio.Task | None = field(default=None, repr=False)

    def snapshot(self) -> dict[str, Any]:
        for row in active_spawns(include_finished=True):
            if row.get("spawn_id") == self.spawn_id:
                return row
        return {"spawn_id": self.spawn_id, "actor": self.actor, "status": self.status}


_spawn_handles: dict[str, SpawnHandle] = {}


def active_spawns(*, include_finished: bool = True) -> list[dict[str, Any]]:
    return list(rust_daemon_op("wake_active_spawns", include_finished=bool(include_finished))["spawns"])


def reset_spawns() -> None:
    _spawn_handles.clear()
    rust_daemon_op("wake_reset_spawns")


def _parse_spawn_output(raw: str) -> str | None:
    return _RUST_BRIDGE.mailbox_op("parse_spawn_output", raw=raw or "").get("thread_id")


def is_busy(chat: str) -> bool:
    if _RUST_BRIDGE.mailbox_op("is_busy", chat=chat).get("busy"):
        return True
    return bool(rust_daemon_op("wake_spawn_is_busy", chat=chat)["busy"])


async def spawn_async(
    argv: list[str],
    words: str,
    *,
    actor: str = "worker",
    harness: str | None = None,
    timeout_s: float | None = None,
    on_complete: Callable[[SpawnHandle], Any] | None = None,
) -> SpawnHandle:
    """Non-blocking fire-and-track parallel worker spawn."""
    spawn_id = f"spawn-{uuid.uuid4().hex[:10]}"
    started_at = int(_clock_ms())
    handle = SpawnHandle(
        spawn_id=spawn_id,
        actor=actor or spawn_id,
        argv=list(argv),
        harness=harness,
        status="starting",
        started_at_ms=started_at,
    )
    _spawn_handles[spawn_id] = handle
    rust_daemon_op(
        "wake_spawn_register", spawn_id=spawn_id, actor=handle.actor, harness=harness, started_at_ms=started_at
    )
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        handle.status, handle.error, handle.finished_at_ms = "failed", type(exc).__name__, int(_clock_ms())
        rust_daemon_op(
            "wake_spawn_update",
            spawn_id=spawn_id,
            status="failed",
            error=handle.error,
            finished_at_ms=handle.finished_at_ms,
        )
        return handle

    handle.pid, handle.status = proc.pid, "running"
    rust_daemon_op("wake_spawn_update", spawn_id=spawn_id, pid=proc.pid, status="running")
    set_worker_busy(handle.actor, True)

    if proc.stdin is not None:
        try:
            proc.stdin.write(words.encode())
            await proc.stdin.drain()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            try:
                proc.stdin.close()
            except Exception:
                pass

    limit = float(timeout_s if timeout_s is not None else RUN_LIMIT_S)

    async def _track() -> None:
        try:
            async with asyncio.timeout(limit):
                out, err = await proc.communicate()
            if proc.returncode:
                handle.status = "failed"
                handle.error = str(
                    rust_daemon_op(
                        "wake_format_proc_error",
                        kind="exit",
                        returncode=proc.returncode,
                        stderr=err.decode(errors="replace"),
                    )["message"]
                )
            else:
                handle.thread_id = _parse_spawn_output(out.decode(errors="replace"))
                handle.status = "completed"
        except TimeoutError:
            proc.kill()
            await proc.wait()
            handle.status = "timed_out"
            handle.error = str(rust_daemon_op("wake_format_proc_error", kind="spawn_async", limit_s=limit)["message"])
        except asyncio.CancelledError:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
            handle.status, handle.error = "failed", "cancelled"
            raise
        finally:
            handle.finished_at_ms = int(_clock_ms())
            rust_daemon_op(
                "wake_spawn_update",
                spawn_id=spawn_id,
                status=handle.status,
                thread_id=handle.thread_id,
                error=handle.error,
                finished_at_ms=handle.finished_at_ms,
            )
            await mark_worker_idle(handle.actor)
            if on_complete is not None:
                try:
                    res = on_complete(handle)
                    if asyncio.iscoroutine(res):
                        await res
                except Exception:
                    pass

    handle.task = asyncio.get_running_loop().create_task(_track())
    return handle


async def spawn_many_async(specs: list[dict[str, Any]]) -> list[SpawnHandle]:
    return list(
        await asyncio.gather(
            *(
                spawn_async(
                    spec["argv"],
                    spec["words"],
                    actor=str(spec.get("actor") or f"worker-{idx + 1}"),
                    harness=spec.get("harness"),
                    timeout_s=spec.get("timeout_s"),
                    on_complete=spec.get("on_complete"),
                )
                for idx, spec in enumerate(specs)
            )
        )
    )


async def wait_spawns(
    handles: list[SpawnHandle] | None = None,
    *,
    timeout_s: float | None = None,
) -> list[SpawnHandle]:
    targets = list(handles) if handles is not None else list(_spawn_handles.values())
    tasks = [h.task for h in targets if h.task is not None and not h.task.done()]
    if tasks:
        if timeout_s is not None:
            async with asyncio.timeout(timeout_s):
                await asyncio.gather(*tasks, return_exceptions=True)
        else:
            await asyncio.gather(*tasks, return_exceptions=True)
    return targets


async def spawn(
    argv: list[str],
    words: str,
    *,
    fire_and_track: bool = False,
    actor: str = "worker",
    harness: str | None = None,
) -> tuple[str | None, str | None]:
    if fire_and_track:
        handle = await spawn_async(argv, words, actor=actor, harness=harness)
        return (handle.thread_id or handle.spawn_id if handle.error is None else None), handle.error
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        return None, type(exc).__name__
    try:
        async with asyncio.timeout(min(RUN_LIMIT_S, 60.0)):
            out, err = await proc.communicate(words.encode())
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return None, str(rust_daemon_op("wake_format_proc_error", kind="spawn_sync")["message"])
    if proc.returncode:
        return None, str(
            rust_daemon_op(
                "wake_format_proc_error", kind="exit", returncode=proc.returncode, stderr=err.decode(errors="replace")
            )["message"]
        )
    return _parse_spawn_output(out.decode(errors="replace")), None


_BRIEF_TEXT_LIMIT = 300


def _read_seeds_direct(
    text: str,
    seeds: dict,
    sub_env: dict[str, str],
    *,
    limit: int | None = None,
    text_limit: int = _BRIEF_TEXT_LIMIT,
    include_read_instruction: bool = True,
) -> str | None:
    """Direct vault + psql fallback delegated to native Rust `wake_seeds.rs`."""
    return rust_daemon_op(
        "wake_read_seeds_direct",
        text=text,
        seeds=seeds,
        sub_env=dict(sub_env),
        py_exe=sys.executable,
        limit=limit,
        text_limit=int(text_limit),
        include_read_instruction=bool(include_read_instruction),
        **_daemon_ctx(),
    ).get("block")


def seeds_enabled(profile: dict | None = None, *, include_seeds: bool | None = None) -> bool:
    return bool(
        rust_daemon_op(
            "wake_seeds_enabled",
            include_seeds=include_seeds,
            env_wake_seeds=os.environ.get("XDIVE_WAKE_SEEDS"),
            profile=profile,
            rules=RULES,
        )["enabled"]
    )


def include_metadata(profile: dict | None = None) -> bool:
    return bool(
        rust_daemon_op(
            "wake_include_metadata",
            env_include_metadata=os.environ.get("XDIVE_WAKE_INCLUDE_METADATA"),
            profile=profile,
            rules=RULES,
        )["enabled"]
    )


def _short_heard_at(heard_at: str) -> str:
    return str(rust_daemon_op("wake_short_heard_at", heard_at=heard_at)["short"])


def _compact_block(block: str, *, limit: int, text_limit: int, include_read_instruction: bool) -> str:
    return str(
        rust_daemon_op(
            "wake_compact_block",
            block=block,
            limit=int(limit),
            text_limit=int(text_limit),
            include_read_instruction=bool(include_read_instruction),
        )["block"]
    )


def seeds_block(
    text: str,
    *,
    limit: int | None = None,
    text_limit: int = _BRIEF_TEXT_LIMIT,
    include_read_instruction: bool = True,
) -> str:
    """The newest shared seeds about the person's words, executed natively in Rust `wake_seeds.rs`."""
    return str(
        rust_daemon_op(
            "wake_seeds_block",
            text=text,
            custom_reader=os.environ.get("XDIVE_SEEDS_READER"),
            py_exe=sys.executable,
            path_env=os.environ.get("PATH", ""),
            limit=limit,
            text_limit=int(text_limit),
            include_read_instruction=bool(include_read_instruction),
            **_daemon_ctx(),
        )["block"]
    )


def message(
    heard: dict,
    name: str,
    *,
    include_seeds: bool | None = None,
    profile: dict | None = None,
) -> str:
    """Format a clean, human, minimal woken chat message via Rust `xdive-daemon`."""
    common = {
        "heard": heard,
        "name": name,
        "include_seeds": include_seeds,
        "profile": profile,
        "env_wake_seeds": os.environ.get("XDIVE_WAKE_SEEDS"),
        "env_include_metadata": os.environ.get("XDIVE_WAKE_INCLUDE_METADATA"),
        "rules": RULES,
    }
    res = rust_daemon_op("wake_message", **common)
    if res.get("needs_seeds_block"):
        raw_block = seeds_block(
            str(res.get("text") or ""),
            limit=int(res["limit"]),
            text_limit=int(res["text_limit"]),
            include_read_instruction=bool(res["include_read_instruction"]),
        )
        res = rust_daemon_op("wake_message", seed_block_raw=raw_block, **common)
    return str(res["message"])


_MAILBOX_CFG = RULES.get("mailbox") if isinstance(RULES.get("mailbox"), dict) else {}
DEFAULT_PENDING_MAX_CHARS = int(_MAILBOX_CFG.get("max_pending_chars", 8000))
DEFAULT_INCLUDE_MONOTONIC_OFFSETS = bool(_MAILBOX_CFG.get("include_monotonic_offsets", True))


def _default_clock_ms() -> int:
    return time.monotonic_ns() // 1_000_000


_clock_ms: Callable[[], int] = _default_clock_ms


def mailbox_state(chat: str | None = None) -> dict[str, Any]:
    return _RUST_BRIDGE.mailbox_op("mailbox_state", chat=chat, now_ms=int(_clock_ms()))["state"]


def set_worker_busy(chat: str, busy: bool) -> dict[str, Any]:
    return _RUST_BRIDGE.mailbox_op("set_worker_busy", chat=chat, busy=bool(busy), now_ms=int(_clock_ms()))["snapshot"]


def coalesce_pending(
    chat: str,
    words: str,
    *,
    argv: list[str] | None = None,
    max_chars: int = DEFAULT_PENDING_MAX_CHARS,
) -> dict[str, Any]:
    return _RUST_BRIDGE.mailbox_op(
        "coalesce_pending",
        chat=chat,
        words=words,
        argv=list(argv) if argv is not None else None,
        now_ms=int(_clock_ms()),
        max_chars=max_chars,
        include_monotonic_offsets=DEFAULT_INCLUDE_MONOTONIC_OFFSETS,
    )


def reset_mailboxes(chat: str | None = None) -> None:
    _RUST_BRIDGE.mailbox_op("reset", chat=chat)


async def _once(argv: list[str], words: str, *, ok_exit_codes: tuple[int, ...] = (0,)) -> str | None:
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        return type(exc).__name__
    try:
        async with asyncio.timeout(RUN_LIMIT_S):
            _, err = await proc.communicate(words.encode())
    except TimeoutError:
        proc.kill()
        await proc.wait()
        return str(rust_daemon_op("wake_format_proc_error", kind="run", limit_s=RUN_LIMIT_S)["message"])
    if proc.returncode not in ok_exit_codes:
        return str(
            rust_daemon_op(
                "wake_format_proc_error", kind="exit", returncode=proc.returncode, stderr=err.decode(errors="replace")
            )["message"]
        )
    return None


async def _drain_mailbox(
    chat: str,
    initial_argv: list[str],
    initial_words: str,
    *,
    ok_exit_codes: tuple[int, ...] = (0,),
    blocks_until_turn_complete: bool = True,
) -> str | None:
    todo_argv: list[str] = list(initial_argv)
    todo_words: str | None = initial_words
    completed = False
    try:
        while todo_words is not None:
            failed = await _once(todo_argv, todo_words, ok_exit_codes=ok_exit_codes)
            step = _RUST_BRIDGE.mailbox_op(
                "finish_dispatch_and_next",
                chat=chat,
                now_ms=int(_clock_ms()),
                failed=failed,
                blocks_until_turn_complete=blocks_until_turn_complete,
                include_monotonic_offsets=DEFAULT_INCLUDE_MONOTONIC_OFFSETS,
            )
            if step["action"] == "dispatch_next":
                todo_words = step["words"]
                if step.get("argv"):
                    todo_argv = list(step["argv"])
                continue
            completed = True
            return failed
    finally:
        if not completed:
            _RUST_BRIDGE.mailbox_op("abort_in_flight", chat=chat, now_ms=int(_clock_ms()))
    return None


async def mark_worker_idle(chat: str) -> str | None:
    res = _RUST_BRIDGE.mailbox_op(
        "drain_next_for_idle",
        chat=chat,
        now_ms=int(_clock_ms()),
        include_monotonic_offsets=DEFAULT_INCLUDE_MONOTONIC_OFFSETS,
    )
    if res["action"] != "dispatch":
        return None
    return await _drain_mailbox(chat, list(res["argv"]), str(res["words"]))


async def run(
    argv: list[str],
    words: str,
    chat: str,
    *,
    steer_argv: list[str] | None = None,
    ok_exit_codes: tuple[int, ...] | list[int] | None = None,
    blocks_until_turn_complete: bool = True,
) -> str | None:
    codes = tuple(int(c) for c in ok_exit_codes) if ok_exit_codes else (0,)
    res = _RUST_BRIDGE.mailbox_op(
        "enqueue_or_dispatch",
        chat=chat,
        words=words,
        argv=list(argv),
        now_ms=int(_clock_ms()),
        has_steer=steer_argv is not None,
        max_chars=DEFAULT_PENDING_MAX_CHARS,
        include_monotonic_offsets=DEFAULT_INCLUDE_MONOTONIC_OFFSETS,
    )
    if res["action"] == "steer":
        assert steer_argv is not None
        return await _once(steer_argv, words, ok_exit_codes=codes)
    if res["action"] == "coalesced":
        return None
    return await _drain_mailbox(
        chat,
        list(res.get("argv") or argv),
        str(res.get("words") or words),
        ok_exit_codes=codes,
        blocks_until_turn_complete=blocks_until_turn_complete,
    )


_ORIGINAL_SPAWN = spawn
_ORIGINAL_RUN = run
