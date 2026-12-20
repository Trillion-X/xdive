"""WebSocket sessions and an owner-only local control channel.

POSIX uses a unix socket in ~/.xdive (0700). Windows has no asyncio unix
server, so there the control channel is a loopback TCP port; its port and a
random per-run token go to ~/.xdive/control-<port>.json, protected by the
user profile's ACLs, and every request must carry that token.
"""

import asyncio
import base64
import functools
import hashlib
import hmac
import itertools
import json
import logging
import os
import re
import secrets
import struct
import sys
import tempfile
from contextlib import suppress
from pathlib import Path

from websockets.asyncio.server import serve as listen
from websockets.exceptions import ConnectionClosed, InvalidMessage, InvalidUpgrade

from .dispatch import DryRunOnly, MissingKey
from . import (
    flow_dispatch,
    harness_attach,
    harnesses_and_byo,
    placed_items,
    proactive,
    profiles_and_moment_tours,
    screen_layer_bridge,
    shared_surfaces,
    space_layers,
    tours,
    wake,
)
from .hearing import Hearing, clean_name, listener_id
from .seats import from_config as seats_from_config
from .seats import greet as seats_greet
from .. import action_ladder
from .. import marks_adapter
from ..audio import voice_gate
from ..config import persist_config_bool
from ..live import LiveActorRegistry
from ..redact import redact
from .session import PLANNER_NAME as PLANNER_NAME
from .session import Session, log

NOT_RUNNING = "xdive is not open: open the xdive app, then talk with push to talk"


def socket_path(port):
    from ..migrate import migrate_home_dirs

    migrate_home_dirs()
    directory = Path.home() / ".xdive"
    if sys.platform == "win32":
        directory.mkdir(parents=True, exist_ok=True)
        return directory / f"control-{port}.json"
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.stat()
    if info.st_uid == os.getuid() and info.st_mode & 0o077 and not info.st_mode & 0o022:
        # Made earlier under the default umask: others could read it but never
        # write to it, so nothing can have been planted and tightening is safe.
        directory.chmod(0o700)
        info = directory.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("~/.xdive must be private (0700)")
    return directory / f"control-{port}.sock"


# The app that starts this brain puts a fresh random token here (public
# #958). Read once and removed from the environment, so programs the brain
# starts never inherit it; never logged, never written anywhere.
OWNER_TOKEN_ENV = "XDIVE_OWNER_TOKEN"

# The token itself never crosses the socket. The app sends a fresh nonce and
# HMAC(token, APP_ROLE + nonce); the brain answers HMAC(token, BRAIN_ROLE +
# nonce) in session.created. Each side proves it holds the token, and the
# two labels keep one side's proof from being replayed as the other's.
OWNER_APP_ROLE = b"xdive owner app\n"
OWNER_BRAIN_ROLE = b"xdive owner brain\n"


def take_owner_token() -> str | None:
    token = os.environ.pop(OWNER_TOKEN_ENV, None)
    return token if token and len(token) >= 32 else None


def owner_proof(token: str, role: bytes, nonce: str) -> str:
    return hmac.new(token.encode(), role + nonce.encode(), hashlib.sha256).hexdigest()


def _valid_nonce(nonce) -> bool:
    return isinstance(nonce, str) and 32 <= len(nonce) <= 128 and nonce.isascii() and nonce.isalnum()


# Task ids stay numeric and fit a JSON safe integer, but each brain process
# starts in its own block: a random 35-bit prefix times the block size. A
# reconnect keeps counting from the same Hub, while an id from before a brain
# restart never names a newer task (public #1159). Hubs in one process get
# successive blocks so their ids cannot collide either.
_TASK_ID_BLOCK = 100_000
_TASK_ID_PREFIX_BITS = 35  # max id ~3.4e15, below 2**53
_PROCESS_TASK_BASE = secrets.randbelow(1 << _TASK_ID_PREFIX_BITS) * _TASK_ID_BLOCK
_HUB_TASK_BLOCKS = itertools.count()


def _task_id_start() -> int:
    # +1: never 0, even when the random prefix is 0 (code reads a task id 0 as no task).
    return _PROCESS_TASK_BASE + next(_HUB_TASK_BLOCKS) * _TASK_ID_BLOCK + 1


_CONTROL_MAX_LINE_BYTES = 8 << 20  # 8 MiB: accommodates base64 WAV samples for voice enrollment


async def _read_control_line(reader: asyncio.StreamReader, max_bytes: int = _CONTROL_MAX_LINE_BYTES) -> bytes:
    """Read one newline-delimited JSON line up to `max_bytes`, even on a default 64 KiB StreamReader."""
    chunks = bytearray()
    while True:
        try:
            part = await reader.readuntil(b"\n")
            chunks.extend(part)
            if len(chunks) > max_bytes:
                raise ValueError("control request exceeds maximum size")
            return bytes(chunks)
        except asyncio.IncompleteReadError as exc:
            chunks.extend(exc.partial)
            if len(chunks) > max_bytes:
                raise ValueError("control request exceeds maximum size") from None
            return bytes(chunks)
        except asyncio.LimitOverrunError as exc:
            consumed = await reader.readexactly(exc.consumed)
            chunks.extend(consumed)
            if len(chunks) > max_bytes:
                raise ValueError("control request exceeds maximum size") from None


class Hub:
    def __init__(
        self,
        cfg,
        owner_token=None,
        *,
        board_path: Path | None = None,
        profiles_path: Path | None = None,
        dynamic_tours_path: Path | None = None,
        byo_models_path: Path | None = None,
        live_actor_registry: LiveActorRegistry | None = None,
        actor_inbox_dir: Path | None = None,
        voice_prints_path: Path | None = None,
        config_path: Path | None = None,
    ):
        self.cfg = cfg
        self.sessions = set()
        # A session that proves this token in session.create is the app that
        # started the brain: it may set the user's settings (Drive,
        # confirmations, the Live provider). A brain started with a token
        # serves that app only; a brain started by hand (no token) serves any
        # local client, and those can only make settings stricter.
        self._owner_token = owner_token
        # Task ids for every session of this brain: a reconnect starts a new
        # session but never reuses an id, so an MCP client polling an id from
        # before it gets "unknown task", not a newer task (public #1039). The
        # starting block is per process, so a task id from before a brain
        # restart cannot name a task of the new process either (public #1159).
        self.task_ids = functools.partial(next, itertools.count(_task_id_start()))
        self._nonces = set()  # owner nonces already used: a proof is good once
        # The MCP clients listening for what the user says (hearing.py),
        # shared by every session: a reconnecting app keeps its listeners.
        voice_base = self.cfg.base_urls.get("voice-local", "") if self.cfg is not None else ""
        self.hearing = Hearing(seats=seats_from_config(voice_base))
        if self.hearing.seats is not None:
            self.hearing.on_new_seat = lambda seat, listener: seats_greet(voice_base, seat["name"], seat["voice"])
        self.actors: list[dict] = []  # the actor rows last given to set_actors
        self.fan_rows: list[dict] = []  # the same rows with their routes, for the fan-out (V23, V32)
        self.board_path: Path | None = (
            board_path if board_path is not None else (placed_items.default_board_path() if cfg is not None else None)
        )
        self.placed_items: list[dict] = []  # canonical screen-layer placed items (put-item.mjs)
        if self.board_path is not None:
            try:
                loaded = placed_items.load_board_file(self.board_path)
                self.placed_items = placed_items.prune_ephemeral_and_tour_items(loaded)
            except Exception as exc:
                log(f"screen board restore skipped: {exc}")
        self.actor_filter: dict | None = None  # canonical filterActorSurfaces filter (dispatch-or-spawn.mjs)
        self.pending_suggestions: dict[
            str, dict
        ] = {}  # canonical PAI 1.5 proactive suggestions awaiting human approval
        self.tour_state: dict | None = None  # active canonical guided-tours state ({tour, cursor, step})
        self.profiles_path: Path | None = (
            profiles_path
            if profiles_path is not None
            else (profiles_and_moment_tours.default_profiles_path() if cfg is not None else None)
        )
        self.profiles: dict[str, dict] = {}
        self.active_profile_id: str | None = None
        self.voice_prints_path: Path | None = Path(voice_prints_path) if voice_prints_path is not None else None
        self.config_path: Path | None = Path(config_path) if config_path is not None else None
        self._voice_embed_fn = None  # optional test hook for profile_voice_enroll
        self.voice_gate_enabled: bool = bool(getattr(cfg, "voice_gate_enabled", True))
        if self.profiles_path is not None:
            try:
                self.profiles, self.active_profile_id = profiles_and_moment_tours.load_profiles_file(self.profiles_path)
                stored_gate = profiles_and_moment_tours.load_profiles_voice_gate(self.profiles_path)
                if stored_gate is not None:
                    self.voice_gate_enabled = stored_gate
            except Exception as exc:
                log(f"actor profiles restore skipped: {exc}")
        self.dynamic_tours_path: Path | None = (
            dynamic_tours_path
            if dynamic_tours_path is not None
            else (profiles_and_moment_tours.default_dynamic_tours_path() if cfg is not None else None)
        )
        self.dynamic_tours: dict[str, dict] = {}
        if self.dynamic_tours_path is not None:
            try:
                self.dynamic_tours = profiles_and_moment_tours.load_dynamic_tours_file(self.dynamic_tours_path)
            except Exception as exc:
                log(f"moment tours restore skipped: {exc}")
        self.byo_models_path: Path | None = (
            byo_models_path
            if byo_models_path is not None
            else (harnesses_and_byo.default_byo_models_path() if cfg is not None else None)
        )
        self.byo_models_store: dict = {"schema_version": 1, "models": []}
        if self.byo_models_path is not None:
            try:
                self.byo_models_store = harnesses_and_byo.load_byo_models_file(self.byo_models_path)
            except Exception as exc:
                log(f"byo models restore skipped: {exc}")
        self._space_layer_store = None  # canonical SpaceLayer (share-cursors-between-people-and-computers)
        self._session_replay_store = None  # canonical SessionReplayStore (share-cursors-between-people-and-computers)
        self.lead_mode_state: dict = {
            "enabled": False,
            "leader_actor_id": None,
            "active_focus_target": None,
        }
        self._gesture_bindings = None  # canonical GestureBindingTable (read-data/default-gestures.json)
        self._shared_surface = None  # canonical SharedSurfaceSession (share-live-screens-and-surfaces)
        self._party_store = None  # canonical PartyRoomStore (tools/share-anything)
        self._drop_store = None  # canonical DropStore (tools/share-anything)
        self._active_wakes: set[str] = set()  # listener client ids currently running a wake turn
        self._present_writers: dict[str, set] = {}  # client id -> held `present` stream writers (for actor_leave)
        # Unified Two-Way Live Actor Space (V80-18): ONE actor registry combining
        # socket-present actors, Antigravity subagents/sessions, T3 threads, and active CLI harnesses.
        # Canonical implementation lives in tools/actor-rows-from-ai-sessions/do-work/local_actors.py.
        _agy_env = os.environ.get("XDIVE_ANTIGRAVITY_ROOTS")
        _t3_env = os.environ.get("XDIVE_T3_THREADS_ROOTS")
        self.live_actors: LiveActorRegistry = (
            live_actor_registry
            if live_actor_registry is not None
            else LiveActorRegistry(
                hearing=self.hearing,
                active_wakes=self._active_wakes,
                antigravity_roots=(
                    [Path(p).expanduser() for p in _agy_env.split(os.pathsep) if p.strip()] if _agy_env else None
                ),
                t3_roots=[Path(p).expanduser() for p in _t3_env.split(os.pathsep) if p.strip()] if _t3_env else None,
                harness_loader=harnesses_and_byo.list_harnesses,
                is_busy=wake.is_busy,
                extra_ignored_executables=("xdive",),
                inbox_dir=(
                    actor_inbox_dir if actor_inbox_dir is not None else (Path.home() / ".xdive" / "actor-inbox")
                ),
                signing_key_path=Path.home() / ".xdive" / "steering.key",
            )
        )
        if self.live_actors.hearing is None:
            self.live_actors.hearing = self.hearing
        self.targeted_actor_ids: list[str] = []  # empty = ALL live/connected agents (N×N targeting)
        self._live_actors_published = False
        self.hearing.on_change = self.agents_changed
        self.hearing.on_unanswered = self.wake_chat
        self.hearing.can_wake = lambda listener: wake.command(listener.where) is not None
        self._telling: set[asyncio.Task] = set()
        self._control_tasks: set[asyncio.Task] = set()  # control requests in flight
        self._screen_layer_bridge: screen_layer_bridge.ScreenLayerBridge | None = None
        self._loop: asyncio.AbstractEventLoop | None = None
        # Register canonical wake/dispatch bridge hooks on Hub's own live_actors registry so
        # non-socket T3/AGY/CLI actors actively wake/steer/spawn instead of sitting unread in inbox JSONL.
        if live_actor_registry is None:
            self.register_default_bridge_hooks(overwrite=False)

    def register_default_bridge_hooks(self, *, overwrite: bool = False) -> list[str]:
        """Register canonical wake/dispatch bridge hooks on `self.live_actors` for ALL DATA-cataloged harnesses."""
        existing = getattr(self.live_actors, "_bridge_hooks", {})
        keys: list[str] = []
        for row in wake.load_harness_catalog():
            for cand in (row.get("id"), row.get("provider"), *(row.get("aliases") or ())):
                if isinstance(cand, str) and cand.strip():
                    norm = cand.strip().lower()
                    if norm not in keys:
                        keys.append(norm)
        if "*" not in keys:
            keys.append("*")

        registered: list[str] = []
        for key in keys:
            if not overwrite and key in existing:
                continue
            self.live_actors.register_bridge_hook(key, self._bridge_dispatch_actor)
            registered.append(key)
        return registered

    def _create_tracked_task(self, coro) -> asyncio.Task:
        task = asyncio.get_running_loop().create_task(coro)
        self._telling.add(task)
        task.add_done_callback(self._telling.discard)
        return task

    def _schedule_coro(self, coro) -> bool:
        """Schedule a coroutine onto the Hub's event loop from either the loop thread or a worker thread."""
        try:
            self._create_tracked_task(coro)
            return True
        except RuntimeError:
            pass
        loop = self._loop
        if loop is not None and not loop.is_closed() and loop.is_running():
            loop.call_soon_threadsafe(self._create_tracked_task, coro)
            return True
        coro.close()
        return False

    def _bridge_dispatch_actor(self, actor, envelope: dict) -> dict:
        """Canonical bridge hook for non-socket actors (T3/AGY/CLI): routes through wake / dispatch-or-spawn."""
        where = wake.where_for_actor(actor)
        argv = wake.command(where) if where else None
        steer_argv = wake.steer_command(where) if where else None
        route = wake.route_for(where) if where else None
        chat_key = str(getattr(actor, "client_id", None) or getattr(actor, "id", None) or getattr(actor, "name", "worker"))
        busy_now = chat_key in self._active_wakes or wake.is_busy(chat_key)
        harness = (
            (route.get("harness_id") if isinstance(route, dict) else None)
            or getattr(actor, "harness_id", None)
            or getattr(actor, "provider", None)
        )
        mode = "wake"
        if busy_now:
            mode = "steer" if steer_argv is not None else "dispatch_or_spawn"
        elif argv is None:
            mode = "spawn" if wake.spawn_command(project=getattr(actor, "cwd", None), harness=harness) else "inbox_only"

        scheduled = self._schedule_coro(
            self._dispatch_non_socket_actor(actor, envelope, where, argv, steer_argv, route, chat_key)
        )
        return {
            "dispatched": scheduled and mode != "inbox_only",
            "scheduled": scheduled,
            "mode": mode,
            "chat": chat_key,
            "harness": harness,
            "busy": busy_now,
            "has_wake_cmd": argv is not None,
            "has_steer_cmd": steer_argv is not None,
        }

    async def _dispatch_non_socket_actor(
        self,
        actor,
        envelope: dict,
        where: dict[str, str],
        argv: list[str] | None,
        steer_argv: list[str] | None,
        route: dict | None,
        chat_key: str,
    ) -> None:
        """Execute canonical wake / live-busy dispatch-or-spawn / steer for a bridged non-socket actor."""
        name = str(getattr(actor, "name", None) or chat_key)
        text = str(envelope.get("text") or "").strip()
        heard = {
            "text": text,
            "heard_at": str(envelope.get("sent_at") or self.hearing.now().isoformat(timespec="seconds")),
            "addressed": name,
            "to": name,
            "modality": str(envelope.get("modality") or "text"),
            "from_actor": str(envelope.get("from_actor") or "person"),
        }
        harness = (
            (route.get("harness_id") if isinstance(route, dict) else None)
            or getattr(actor, "harness_id", None)
            or getattr(actor, "provider", None)
        )
        is_actor_busy = chat_key in self._active_wakes or wake.is_busy(chat_key)
        if not is_actor_busy and where:
            is_actor_busy = await wake.probe_busy(where, chat=chat_key)

        if is_actor_busy:
            sessions = self.open_session_rows()
            if not any(s.get("session_id") == chat_key for s in sessions):
                sessions.append(
                    {
                        "session_id": chat_key,
                        "actor": name,
                        "state": "busy",
                        "space": "screen",
                        "supports_steer": steer_argv is not None,
                        "harness": harness,
                    }
                )
            try:
                plan = await asyncio.to_thread(
                    flow_dispatch.decide_dispatch,
                    {
                        "by": str(envelope.get("from_actor") or "person"),
                        "modality": str(envelope.get("modality") or "text"),
                        "text": text,
                        "prefer_steer": steer_argv is not None,
                    },
                    sessions,
                )
            except Exception:
                plan = None
            actions = (plan or {}).get("actions") or []
            decision = actions[0].get("decision") if actions else None
            if decision == "steer" and steer_argv is not None:
                words = await asyncio.to_thread(self._wake_message, heard, name)
                await self._run_wake_cmd(argv or steer_argv, words, chat_key, steer_argv=steer_argv, route=route)
                return
            if decision == "spawn":
                spawn_argv = wake.spawn_command(
                    project=getattr(actor, "cwd", None),
                    title=(text or "Parallel task")[:60],
                    harness=harness,
                ) or wake.spawn_command(project=getattr(actor, "cwd", None), title=(text or "Parallel task")[:60])
                if spawn_argv is not None:
                    spawn_actor = actions[0].get("actor") or f"{name}-worker"
                    words = await asyncio.to_thread(self._wake_message, heard, spawn_actor)
                    if wake.spawn is not wake._ORIGINAL_SPAWN:
                        await wake.spawn(spawn_argv, words)
                    else:
                        await wake.spawn_async(spawn_argv, words, actor=spawn_actor, harness=harness)
                    return

        if argv is not None:
            self._active_wakes.add(chat_key)
            try:
                words = await asyncio.to_thread(self._wake_message, heard, name)
                await self._run_wake_cmd(argv, words, chat_key, steer_argv=steer_argv, route=route)
            finally:
                self._active_wakes.discard(chat_key)
            return

        spawn_argv = wake.spawn_command(
            project=getattr(actor, "cwd", None),
            title=(text or "Parallel task")[:60],
            harness=harness,
        )
        if spawn_argv is not None:
            words = await asyncio.to_thread(self._wake_message, heard, name)
            if wake.spawn is not wake._ORIGINAL_SPAWN:
                await wake.spawn(spawn_argv, words)
            else:
                await wake.spawn_async(spawn_argv, words, actor=chat_key, harness=harness)

    _ANON_MCP_TRANSPORT_RE = re.compile(r"^mcp_[0-9a-f]{8,}$", re.IGNORECASE)

    @classmethod
    def _is_anonymous_mcp_transport_row(cls, row: dict) -> bool:
        name = str(row.get("name") or "").strip()
        if not cls._ANON_MCP_TRANSPORT_RE.match(name):
            return False
        # Raw `mcp_<hex>` transport handles must never leak into the UI regardless of
        # whether their provider resolved to `custom`, `t3-code`, `claude`, etc.
        return True

    @classmethod
    def _ensure_on_call(cls, rows: list[dict]) -> list[dict]:
        filtered: list[dict] = []
        for row in rows:
            if cls._is_anonymous_mcp_transport_row(row):
                continue
            if "on_call" not in row or not isinstance(row["on_call"], bool):
                row["on_call"] = bool(
                    row.get("source") == "socket"
                    or row.get("transport") == "socket"
                    or str(row.get("id") or "").startswith("present:")
                )
            filtered.append(row)
        return filtered

    async def sync_live_actors(self, *, publish: bool = True) -> list[dict]:
        """Refresh unified live actor discovery (non-blocking) and publish to app sessions."""
        await asyncio.to_thread(self.live_actors.refresh)
        seen = self._ensure_on_call(self.live_actors.to_actor_seen_rows())
        if publish and (seen or self._live_actors_published):
            self._live_actors_published = True
            self.fan_rows = self.live_actors.to_fan_rows()
            self.set_actors(seen)
        return self._ensure_on_call(self.live_actors.to_live_dicts())

    async def handle_actors_live(self, req: dict) -> dict:
        """Control socket op `actors_live`: unified real live actors with provider, ephemeral, status & transport."""
        if req.get("refresh") is not False:
            await asyncio.to_thread(self.live_actors.refresh)
        if req.get("publish", True):
            seen = self._ensure_on_call(self.live_actors.to_actor_seen_rows())
            if seen or self._live_actors_published:
                self._live_actors_published = True
                self.fan_rows = self.live_actors.to_fan_rows()
                self.set_actors(seen)
        provider = req.get("provider") if isinstance(req.get("provider"), str) else None
        ephemeral = req.get("ephemeral") if isinstance(req.get("ephemeral"), bool) else None
        include_dissolving = req.get("include_dissolving", True) is not False
        actors = self._ensure_on_call(
            self.live_actors.to_live_dicts(
                provider=provider,
                ephemeral=ephemeral,
                include_dissolving=include_dissolving,
            )
        )
        return {
            "ok": True,
            "actors": actors,
            "count": len(actors),
            "on_call_count": sum(1 for a in actors if a.get("on_call")),
            "providers": sorted({a["provider"] for a in actors if a.get("provider")}),
        }

    async def handle_attach_all_harnesses(self, req: dict) -> dict:
        """Control socket op `attach_all_harnesses`: idempotently register xdive MCP across local harnesses."""
        home_raw = req.get("home")
        home = Path(home_raw).expanduser() if isinstance(home_raw, str) and home_raw.strip() else None
        dry_run = bool(req.get("dry_run", False))
        harnesses = req.get("harnesses") if isinstance(req.get("harnesses"), list) else None
        return await asyncio.to_thread(
            harness_attach.attach_all_harnesses,
            home=home,
            dry_run=dry_run,
            harnesses=harnesses,
        )

    async def handle_invite_chat_line(self, req: dict) -> dict:
        """Control socket op `invite_chat_line`: 1-line prompt to drop into any chat to join the live call."""
        raw_port = req.get("port")
        if isinstance(raw_port, int) and not isinstance(raw_port, bool) and 1 <= raw_port <= 65535:
            port = raw_port
        else:
            port = int(os.getenv("XDIVE_PORT", "8765"))
        return harness_attach.invite_chat_payload(port=port)

    async def handle_actor_leave(self, req: dict) -> dict:
        """Control socket op `actor_leave`: cleanly remove a socket-connected actor from the live call."""
        target = str(req.get("actor_id") or req.get("client_id") or req.get("name") or "").strip()
        if not target:
            raise ValueError("actor_leave requires actor_id")

        client_ids: set[str] = set()
        actor = self.live_actors.resolve_actor(target)
        if actor is not None and actor.client_id:
            client_ids.add(actor.client_id)
            client_ids.add(actor.client_id.split("#", 1)[0])
        if target.startswith("present:"):
            cid = target.removeprefix("present:")
            client_ids.add(cid)
            client_ids.add(cid.split("#", 1)[0])
        if target in self.hearing.listeners:
            client_ids.add(target)
            client_ids.add(target.split("#", 1)[0])

        removed: list[str] = []
        for lid in list(self.hearing.listeners.keys()):
            base = lid.split("#", 1)[0]
            if lid in client_ids or base in client_ids:
                listener = self.hearing.listeners.pop(lid, None)
                if listener is not None:
                    listener.present = 0
                    listener.wake.set()
                    removed.append(lid)
        for cid in list(client_ids):
            for w in list(self._present_writers.pop(cid, ())):
                with suppress(Exception):
                    w.close()

        if removed:
            self.hearing.changed()
            await self.sync_live_actors(publish=True)
        return {"ok": True, "removed": removed, "left": bool(removed)}

    async def handle_installed_harnesses(self, req: dict) -> dict:
        """Control socket op `installed_harnesses`: ONLY harnesses actually installed on this Mac."""
        actor_dict: dict | None = None
        actor_id = req.get("actor_id")
        if isinstance(actor_id, str) and actor_id.strip():
            resolved = self.live_actors.resolve_actor(actor_id.strip())
            if resolved is not None:
                actor_dict = resolved.to_live_dict()
            else:
                actor_dict = {
                    "id": actor_id.strip(),
                    "provider": req.get("provider"),
                    "harness_id": req.get("harness_id"),
                }
        elif isinstance(req.get("actor"), dict):
            actor_dict = req["actor"]

        raw_apps_dirs = req.get("apps_dirs")
        apps_dirs = [Path(d) for d in raw_apps_dirs] if isinstance(raw_apps_dirs, list) else None
        path_env = req.get("path_env") if isinstance(req.get("path_env"), str) else None
        home_raw = req.get("home")
        home = Path(home_raw).expanduser() if isinstance(home_raw, str) and home_raw.strip() else None

        return await asyncio.to_thread(
            harness_attach.list_installed_harnesses,
            apps_dirs=apps_dirs,
            path_env=path_env,
            home=home,
            actor=actor_dict,
        )

    async def handle_actor_open_in(self, req: dict) -> dict:
        """Control socket op `actor_open_in`: open/focus an actor session in an installed harness app or terminal."""
        harness_id = str(req.get("harness_id") or "").strip()
        if not harness_id:
            raise ValueError("actor_open_in requires harness_id")
        actor_id = str(req.get("actor_id") or "").strip()
        actor_dict: dict
        if actor_id:
            resolved = self.live_actors.resolve_actor(actor_id)
            if resolved is None:
                await asyncio.to_thread(self.live_actors.refresh)
                resolved = self.live_actors.resolve_actor(actor_id)
            if resolved is not None:
                actor_dict = resolved.to_live_dict()
            else:
                actor_dict = {
                    "id": actor_id,
                    "name": str(req.get("actor_name") or actor_id),
                    "provider": req.get("provider"),
                    "session_id": req.get("session_id"),
                    "cwd": req.get("cwd"),
                }
        elif isinstance(req.get("actor"), dict):
            actor_dict = dict(req["actor"])
        else:
            raise ValueError("actor_open_in requires actor_id")

        raw_apps_dirs = req.get("apps_dirs")
        apps_dirs = [Path(d) for d in raw_apps_dirs] if isinstance(raw_apps_dirs, list) else None
        path_env = req.get("path_env") if isinstance(req.get("path_env"), str) else None
        home_raw = req.get("home")
        home = Path(home_raw).expanduser() if isinstance(home_raw, str) and home_raw.strip() else None
        dry_run = bool(req.get("dry_run", False))

        return await asyncio.to_thread(
            harness_attach.open_actor_in_harness,
            actor_dict,
            harness_id,
            apps_dirs=apps_dirs,
            path_env=path_env,
            home=home,
            dry_run=dry_run,
        )

    def set_targeted_actor_ids(self, actor_ids: list[str] | None) -> list[str]:
        """Set explicit N×N actor target subset (`[]` = ALL connected/live agents)."""
        cleaned = self.live_actors.set_targeted_actor_ids(actor_ids)
        self.targeted_actor_ids = list(cleaned)
        if self.hearing is not None:
            self.hearing.targeted_actor_ids = list(cleaned)
        for s in list(self.sessions):
            s.targeted_actor_ids = list(cleaned)
        return list(cleaned)

    def _schedule_live_actors_sync(self) -> None:
        """Schedule an immediate non-blocking `sync_live_actors(publish=True)` on the running loop."""
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        task = loop.create_task(self.sync_live_actors(publish=True))
        self._telling.add(task)
        task.add_done_callback(self._telling.discard)

    async def handle_set_targeted_actors(self, req: dict) -> dict:
        """Control socket op `set_targeted_actors`: select 1, N, or ALL (`[]`) live agents."""
        raw_ids = req.get("targeted_actor_ids")
        if raw_ids is None and "actor_ids" in req:
            raw_ids = req.get("actor_ids")
        if raw_ids is not None and not isinstance(raw_ids, list):
            raise ValueError("targeted_actor_ids must be a list of actor ids")
        targeted = self.set_targeted_actor_ids(raw_ids)
        return {
            "ok": True,
            "targeted_actor_ids": targeted,
            "mode": "subset" if targeted else "all",
            "count": len(targeted),
        }

    async def handle_get_targeted_actors(self, _req: dict) -> dict:
        """Control socket op `get_targeted_actors`: read current multi-target selection (`[]` = ALL)."""
        targeted = list(self.targeted_actor_ids)
        return {
            "ok": True,
            "targeted_actor_ids": targeted,
            "mode": "subset" if targeted else "all",
            "count": len(targeted),
        }

    async def handle_actor_steer(self, req: dict, *, default_from: str = "person") -> dict:
        """Control socket op `actor_steer`: steer 1 or N unified live actors via voice, text, or gesture."""
        self._loop = asyncio.get_running_loop()
        text = req.get("text", "")
        modality = str(req.get("modality") or "text").strip().lower()
        from_actor = str(req.get("from_actor") or default_from).strip() or "person"
        gesture = req.get("gesture") if isinstance(req.get("gesture"), dict) else None
        invoke_bridge = req.get("invoke_bridge", True) is not False

        raw_multi = req.get("targeted_actor_ids")
        if raw_multi is None:
            raw_multi = req.get("actor_ids")
        if isinstance(raw_multi, list):
            receipts = await asyncio.to_thread(
                self.live_actors.steer_actors,
                raw_multi,
                "" if text is None else str(text),
                modality=modality,
                from_actor=from_actor,
                gesture=gesture,
                invoke_bridge=invoke_bridge,
            )
            return {
                "ok": True,
                "receipts": receipts,
                "count": len(receipts),
                "actor_ids": [r["actor_id"] for r in receipts],
            }

        actor_id = req.get("actor_id") or req.get("actor_name") or req.get("target")
        if not isinstance(actor_id, str) or not actor_id.strip():
            raise ValueError("actor_steer requires actor_id")
        return await asyncio.to_thread(
            self.live_actors.steer_actor,
            actor_id.strip(),
            "" if text is None else str(text),
            modality=modality,
            from_actor=from_actor,
            gesture=gesture,
            invoke_bridge=invoke_bridge,
        )

    async def refresh_actors_forever(self) -> None:
        """Continuously publish the unified real live actor space to connected apps (`actors.updated`).
        When `XDIVE_ACTORS_FILE` is explicitly set for proof fixtures, read that fixture file instead;
        live runtime NEVER injects fake fixture actors."""
        from ..actors import load_settings, read_brain_rows, shape_rows

        settings = load_settings()
        live_interval_s = max(0.5, float(settings.get("live_refresh_seconds", 2.0)))
        while True:
            try:
                if os.environ.get("XDIVE_ACTORS_FILE"):
                    rows = await asyncio.to_thread(read_brain_rows, settings, seat_of=self.seat_of_session)
                    self.fan_rows = rows
                    self.set_actors(shape_rows(rows))
                    await asyncio.sleep(settings["refresh_seconds"])
                    continue
                await self.sync_live_actors(publish=True)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                print(f"actors: the live actor space could not be refreshed: {exc}", file=sys.stderr, flush=True)
            await asyncio.sleep(live_interval_s)

    def space_layer_store(self):
        """Lazily initialize canonical multiplayer SpaceLayer store."""
        if self._space_layer_store is None:
            self._space_layer_store = space_layers.new_store()
        return self._space_layer_store

    def _layer_algebra_and_replay(self):
        from .. import _budag

        la = _budag.load_tool_file("share-cursors-between-people-and-computers", "do-work/layer_algebra.py")
        sr = _budag.load_tool_file("share-cursors-between-people-and-computers", "do-work/session_replay.py")
        if self._session_replay_store is None:
            base = (Path(getattr(self.cfg, "data_dir", Path.home() / ".xdive")).expanduser() / "session-replays") if self.cfg is not None else None
            self._session_replay_store = sr.SessionReplayStore(base)
        return la, sr, self._session_replay_store

    def gesture_bindings(self):
        """Lazily load canonical per-profile GestureBindingTable."""
        if self._gesture_bindings is None:
            self._gesture_bindings = space_layers.load_gesture_bindings()
        return self._gesture_bindings

    def shared_surface_session(self) -> shared_surfaces.SharedSurfaceSession:
        """Lazily initialize canonical WebRTC P2P shared-surface + share-anything session manager."""
        if self._shared_surface is None:
            data_dir = Path(getattr(self.cfg, "data_dir", Path.home() / ".xdive")).expanduser() if self.cfg is not None else (Path.home() / ".xdive")
            self._shared_surface = shared_surfaces.SharedSurfaceSession(grants_store_path=data_dir / "share-grants.json")
        return self._shared_surface

    def screen_layer_bridge(self) -> screen_layer_bridge.ScreenLayerBridge:
        """Lazily initialize the Screen-Layer HTTP + WebSocket Host Bridge."""
        if self._screen_layer_bridge is None:
            if self.cfg is not None and getattr(self.cfg, "data_dir", None):
                data_dir = Path(getattr(self.cfg, "data_dir")).expanduser()
            elif self.board_path is not None:
                data_dir = self.board_path.parent
            else:
                data_dir = Path.home() / ".xdive"
            preferred_port = int(os.environ.get("XDIVE_SCREEN_LAYER_PORT") or screen_layer_bridge.DEFAULT_PORT)
            skip_url_file = os.environ.get("XDIVE_SCREEN_LAYER_SKIP_URL_FILE") == "1"
            self._screen_layer_bridge = screen_layer_bridge.ScreenLayerBridge(
                data_dir=data_dir,
                port=preferred_port,
                write_url_file=not skip_url_file,
                space_store=self.space_layer_store(),
            )
            for existing in self.placed_items:
                try:
                    self._screen_layer_bridge.sync_placed_item(existing)
                except Exception:
                    pass
        return self._screen_layer_bridge

    async def _sync_placed_to_bridge(self, placed: dict | None) -> dict | None:
        if placed is None or self._screen_layer_bridge is None:
            return None
        item = self._screen_layer_bridge.sync_placed_item(placed)
        await self._screen_layer_bridge.broadcast({"type": "item:put", "item": item})
        return item

    async def _remove_from_bridge(self, item_id: str) -> None:
        if self._screen_layer_bridge is None or not item_id:
            return
        if self._screen_layer_bridge.board_store.remove(item_id):
            self._screen_layer_bridge._recipe_trees.pop(item_id, None)
            await self._screen_layer_bridge.broadcast({"type": "item:remove", "id": item_id})

    def _party_and_drop_stores(self):
        from .. import _budag

        _budag.ensure_tool_path("share-anything", "do-work/python")
        import share_anything

        if self._party_store is None or self._drop_store is None:
            data_dir = (
                Path(getattr(self.cfg, "data_dir", Path.home() / ".xdive")).expanduser()
                if self.cfg is not None
                else None
            )
            grants = self._shared_surface.grants if self._shared_surface is not None else None
            self._party_store = share_anything.PartyRoomStore(
                store_path=(data_dir / "party-state.json") if data_dir is not None else None,
                grants_store=grants,
            )

            def _put_screen_drop(item_payload: dict) -> dict:
                if self._screen_layer_bridge is not None:
                    item = self._screen_layer_bridge._put_board_item(item_payload)
                    try:
                        task = asyncio.get_running_loop().create_task(
                            self._screen_layer_bridge.broadcast({"type": "item:put", "item": item})
                        )
                        self._telling.add(task)
                        task.add_done_callback(self._telling.discard)
                    except RuntimeError:
                        pass
                    return {"delivered": True, "bridge_item_id": item["id"], "layer_path": item.get("layer_path")}
                return {"delivered": True, "queued_for_screen_layer": True}

            self._drop_store = share_anything.DropStore(
                store_path=(data_dir / "drops-state.json") if data_dir is not None else None,
                party_store=self._party_store,
                screen_layer_put_fn=_put_screen_drop,
            )
        elif self._shared_surface is not None and self._party_store.grants_store is None:
            self._party_store.grants_store = self._shared_surface.grants
        return share_anything, self._party_store, self._drop_store

    def _handle_party_or_drop_op(self, req: dict, *, client: str | None, kind: str | None) -> dict:
        sa_mod, pstore, dstore = self._party_and_drop_stores()
        op = str(req.get("op") or "")
        op_req = {
            **req,
            **(
                {"kind": kind}
                if kind is not None and "kind" not in req and (op in ("roster_upsert", "drop_send") or client is None)
                else {}
            ),
        }
        if op != "drop_send":
            return sa_mod.dispatch_op(op, op_req, party_store=pstore, drop_store=dstore, default_actor=client)

        if not op_req.get("to_actor_id") and op_req.get("target_actor_id"):
            op_req["to_actor_id"] = op_req["target_actor_id"]
        if op_req.get("payload") is None:
            built_payload: dict[str, Any] = {}
            if op_req.get("text") is not None:
                built_payload["text"] = str(op_req["text"])
            if isinstance(op_req.get("strokes"), list):
                built_payload["strokes"] = op_req["strokes"]
                built_payload["stroke_count"] = len(op_req["strokes"])
            if built_payload:
                op_req["payload"] = built_payload
        if not op_req.get("payload_kind") and not op_req.get("kind"):
            payload_obj = op_req.get("payload")
            has_strokes = isinstance(payload_obj, dict) and bool(payload_obj.get("strokes"))
            has_text = isinstance(payload_obj, dict) and bool(str(payload_obj.get("text") or "").strip())
            op_req["payload_kind"] = (
                "annotated_note" if (has_strokes and has_text) else ("drawing" if has_strokes else "note")
            )

        sender = str(op_req.get("from_actor_id") or client or "").strip()
        target = str(op_req.get("to_actor_id") or "").strip()
        live_target = self.live_actors.resolve_actor(target) if target else None
        is_local_owner = client is None and sender in ("", "actor:local")

        if is_local_owner and live_target is not None:
            sender = "actor:local"
            op_req["from_actor_id"] = sender
            granted, _ref, _caps = pstore.has_valid_grant(sender, target)
            if not granted:
                pstore.grant_actor(target, sender, grant_scope="view_draw", made_by=sender)

        val = sa_mod.dispatch_op(op, op_req, party_store=pstore, drop_store=dstore, default_actor=client)
        drop_dict = val.get("drop") if isinstance(val, dict) else None
        if isinstance(drop_dict, dict) and drop_dict.get("drop_id"):
            val["drop_id"] = drop_dict["drop_id"]

        if live_target is not None and isinstance(drop_dict, dict):
            payload_obj = op_req.get("payload")
            note_text = ""
            strokes: list[Any] = []
            if isinstance(payload_obj, dict):
                note_text = str(payload_obj.get("text") or "").strip()
                if isinstance(payload_obj.get("strokes"), list):
                    strokes = payload_obj["strokes"]
            elif isinstance(payload_obj, str):
                note_text = payload_obj.strip()

            if note_text and strokes:
                delivery_text = f"[Surface drop + {len(strokes)} sketch stroke(s)] {note_text}"
            elif strokes:
                delivery_text = f"[Surface sketch drop: {len(strokes)} stroke(s)]"
            elif note_text:
                delivery_text = f"[Surface drop] {note_text}"
            else:
                delivery_text = f"[Surface drop: {drop_dict.get('payload_kind') or 'item'}]"

            drop_gesture: dict[str, Any] | None = None
            if strokes:
                drop_gesture = {
                    "kind": "surface_drop_sketch",
                    "drop_id": drop_dict.get("drop_id"),
                    "stroke_count": len(strokes),
                    "strokes": strokes,
                }
            try:
                steering_receipt = self.live_actors.route_to_actor(
                    live_target,
                    delivery_text,
                    modality="gesture" if strokes else "text",
                    from_actor=sender or "person",
                    gesture=drop_gesture,
                    invoke_bridge=True,
                )
                val["delivered_to_actor"] = True
                val["steering"] = steering_receipt
            except Exception as exc:
                log(f"drop_send actor delivery failed for {target!r}: {exc}")
                val["delivered_to_actor"] = False
        return val

    def _handle_profile_resolve(self, req: dict) -> dict:
        from .. import _budag

        _budag.ensure_tool_path("person-profile", "do-work/python")
        import person_profile

        target = req.get("profile") or req.get("profile_id") or req.get("actor_id") or self.active_profile_id or "base:default"
        resolved = person_profile.resolve_profile(
            target,
            overlays=req.get("overlays"),
            context=req.get("context"),
            store=self.profiles if self.profiles else None,
            now_dt=req.get("now_dt") or req.get("now"),
        )
        return {"ok": True, "profile": resolved, "resolved": resolved.get("_resolved")}

    def seat_of_session(self, session_id):
        """The seat's {name, voice} for an AI session id, or None (no seat yet for it)."""
        seats = self.hearing.seats
        return seats.seats.get("session:" + session_id) if seats is not None else None

    def set_actors(self, actors: list[dict]) -> None:
        """The actor rows as they are now (id, name, voice, working_on, speaking): kept for the apps that
        connect later and told to every app session when they differ from what was last told (actors.updated)."""
        if actors == self.actors:
            return
        self.actors = actors
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        for s in list(self.sessions):
            task = loop.create_task(self._tell_actors(s, actors))
            self._telling.add(task)
            task.add_done_callback(self._telling.discard)

    @staticmethod
    async def _tell_actors(s, actors: list[dict]) -> None:
        with suppress(ConnectionClosed):
            await s.emit("actors.updated", actors=actors)

    def visible_placed_items(self) -> list[dict]:
        """Apply canonical filterActorSurfaces (dispatch-or-spawn.mjs) when an actor filter is active."""
        if not self.actor_filter:
            return list(self.placed_items)
        surfaces = [{**it, "actor_id": it.get("made_by")} for it in self.placed_items]
        try:
            kept = flow_dispatch.filter_actor_surfaces(surfaces, self.actor_filter)
        except Exception:
            return list(self.placed_items)
        kept_ids = {s.get("item_id") for s in kept}
        return [it for it in self.placed_items if it.get("item_id") in kept_ids]

    def set_placed_items(self, items: list[dict]) -> None:
        """Persist (V78-4) and broadcast canonical screen-layer placed items (put-item.mjs) to every connected app session."""
        self.placed_items = list(items)
        if self.board_path is not None:
            try:
                placed_items.save_board_file(self.board_path, self.placed_items)
            except Exception as exc:
                log(f"screen board save failed: {exc}")
        visible = self.visible_placed_items()
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        for s in list(self.sessions):
            task = loop.create_task(self._tell_placed(s, visible))
            self._telling.add(task)
            task.add_done_callback(self._telling.discard)

    async def _broadcast_lead_mode(self) -> None:
        state = dict(self.lead_mode_state)
        for s in list(self.sessions):
            with suppress(ConnectionClosed):
                await s.emit("space.lead_updated", **state)
        if self._screen_layer_bridge is not None:
            await self._screen_layer_bridge.broadcast({"type": "space:lead_updated", **state})
            focus = state.get("active_focus_target")
            if isinstance(focus, dict) and focus.get("actor_id") and focus.get("x") is not None and focus.get("y") is not None:
                await self._screen_layer_bridge.broadcast({"type": "cursor:update", "cursor": focus})

    @staticmethod
    async def _tell_placed(s, items: list[dict]) -> None:
        with suppress(ConnectionClosed):
            await s.emit("placed.updated", items=items)

    def open_session_rows(self) -> list[dict]:
        """Current live listeners shaped for canonical harness/dispatch-or-spawn.mjs with real live busy state."""
        rows = []
        seen_ids: set[str] = set()
        for l in self.hearing.listeners.values():
            if not (l.present > 0 or l.waiting or wake.command(l.where) is not None):
                continue
            busy = l.client in self._active_wakes or wake.is_busy(l.client)
            route = wake.route_for(l.where) if l.where else None
            supports_steer = bool(l.where and wake.steer_command(l.where) is not None)
            rows.append(
                {
                    "session_id": l.client,
                    "actor": l.name or l.kind or l.client,
                    "state": "busy" if busy else "ready",
                    "space": "screen",
                    "supports_steer": supports_steer,
                    **({"harness": route.get("harness_id")} if isinstance(route, dict) and route.get("harness_id") else {}),
                }
            )
            seen_ids.add(l.client)
        # Also reflect live running fire-and-track spawned workers so dispatch-or-spawn never collides on names/busy state.
        for sp in wake.active_spawns(include_finished=False):
            sid = str(sp.get("spawn_id") or "")
            if not sid or sid in seen_ids:
                continue
            rows.append(
                {
                    "session_id": sid,
                    "actor": str(sp.get("actor") or sid),
                    "state": "busy",
                    "space": "screen",
                    "supports_steer": False,
                    **({"harness": sp["harness"]} if sp.get("harness") else {}),
                }
            )
            seen_ids.add(sid)
        return rows

    def agents_changed(self, agents: list[dict]) -> None:
        """Tell every app session which agents are there (agents.updated)."""
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return  # no app is connected outside the brain's loop
        for s in list(self.sessions):
            task = loop.create_task(self._tell_agents(s, agents))
            self._telling.add(task)  # kept until sent: a dropped task could be collected mid-send
            task.add_done_callback(self._telling.discard)

    def wake_chat(self, listener, heard: dict) -> bool:
        """The person spoke to an agent that is not inside xdive_listen: consult canonical
        harness/dispatch-or-spawn.mjs to wake an idle chat or auto-spawn a parallel thread when busy."""
        argv = wake.command(listener.where)
        if argv is None:
            return False
        name = listener.name or listener.kind or "you"
        try:
            loop = asyncio.get_running_loop()
            self._loop = loop
            task = loop.create_task(self._wake_or_spawn(listener, argv, heard, name))
        except RuntimeError:
            return False
        self._telling.add(task)
        task.add_done_callback(self._telling.discard)
        return True

    def _wake_message(self, heard: dict, name: str) -> str:
        profile = None
        if getattr(self, "active_profile_id", None) and isinstance(getattr(self, "profiles", None), dict):
            profile = self.profiles.get(self.active_profile_id)
        include_seeds = True if getattr(self.cfg, "wake_seeds", False) else None
        if include_seeds is None and profile is None:
            return wake.message(heard, name)
        return wake.message(heard, name, include_seeds=include_seeds, profile=profile)

    async def _run_wake_cmd(
        self,
        argv: list[str],
        words: str,
        chat: str,
        *,
        steer_argv: list[str] | None = None,
        route: dict | None = None,
    ) -> str | None:
        if wake.run is not wake._ORIGINAL_RUN:
            return await wake.run(argv, words, chat)
        ok_codes = route.get("ok_exit_codes") if isinstance(route, dict) else None
        blocks = bool(route.get("blocks_until_turn_complete", True)) if isinstance(route, dict) else True
        return await wake.run(
            argv,
            words,
            chat,
            steer_argv=steer_argv,
            ok_exit_codes=ok_codes,
            blocks_until_turn_complete=blocks,
        )

    async def _wake_or_spawn(self, listener, argv, heard: dict, name: str) -> None:
        spoken = str(heard.get("text") or "").strip()
        # Voice launch or control of canonical guided-tours (returnable onboarding anytime)
        lowered = " ".join(spoken.lower().split())
        if matched_tour := tours.matches_voice_phrase(spoken):
            await self.handle_tour({"action": "start", "tour_id": matched_tour, "demonstrate": True})
            return
        if self.tour_state is not None:
            if lowered in ("next step", "next", "skip step", "continue guide"):
                await self.handle_tour({"action": "advance", "demonstrate": True})
                return
            if lowered in ("stop guide", "exit guide", "close guide", "stop tour"):
                await self.handle_tour({"action": "stop"})
                return
            await self.record_tour_signal("xdive:heard")
        # Real live busy state: atomic mailbox + in-flight wake + DATA harness status probe (kills 50ms T3 blindspot).
        listener_busy = listener.client in self._active_wakes or wake.is_busy(listener.client)
        if not listener_busy and listener.where:
            listener_busy = await wake.probe_busy(listener.where, chat=listener.client, timeout_s=0.35)
        route = wake.route_for(listener.where) if listener.where else None
        steer_argv = wake.steer_command(listener.where) if listener.where else None
        if listener_busy:
            sessions = self.open_session_rows()
            for row in sessions:
                if row.get("session_id") == listener.client:
                    row["state"] = "busy"
                    if steer_argv is not None:
                        row["supports_steer"] = True
            try:
                plan = await asyncio.to_thread(
                    flow_dispatch.decide_dispatch,
                    {
                        "by": "person",
                        "modality": str(heard.get("modality") or "voice"),
                        "text": heard.get("text", ""),
                        "prefer_steer": steer_argv is not None,
                    },
                    sessions,
                )
            except Exception:
                plan = None
            actions = (plan or {}).get("actions") or []
            if actions and actions[0].get("decision") == "steer" and steer_argv is not None:
                words = await asyncio.to_thread(self._wake_message, heard, name)
                failed = await self._run_wake_cmd(argv, words, listener.client, steer_argv=steer_argv, route=route)
                if failed is None:
                    log(f"push to talk: steered busy {redact(name)} live")
                    return
                log(f"push to talk: live steer failed ({failed}); coalescing on {redact(name)}")
            if actions and actions[0].get("decision") == "spawn":
                harness = route.get("harness_id") if isinstance(route, dict) else None
                spawn_argv = wake.spawn_command(title=heard.get("text", "Voice task")[:60], harness=harness) or wake.spawn_command(
                    title=heard.get("text", "Voice task")[:60]
                )
                if spawn_argv is not None:
                    actor = actions[0].get("actor") or "worker"
                    words = await asyncio.to_thread(self._wake_message, heard, actor)
                    if wake.spawn is not wake._ORIGINAL_SPAWN:
                        tid, err = await wake.spawn(spawn_argv, words)
                    else:
                        handle = await wake.spawn_async(spawn_argv, words, actor=actor, harness=harness)
                        tid, err = (handle.thread_id or handle.spawn_id), handle.error
                    if err is None:
                        log(f"push to talk: auto-spawned parallel worker {tid or actor} while {redact(name)} was busy")
                        return
                    log(f"push to talk: parallel spawn failed ({err}); coalescing on {redact(name)}")
        await self._wake_chat(listener, argv, heard, name)

    async def _wake_chat(self, listener, argv, heard: dict, name: str) -> None:
        self._active_wakes.add(listener.client)
        try:
            route = wake.route_for(listener.where) if listener.where else None
            steer_argv = wake.steer_command(listener.where) if listener.where else None
            words = await asyncio.to_thread(self._wake_message, heard, name)
            failed = await self._run_wake_cmd(argv, words, listener.client, steer_argv=steer_argv, route=route)
            if failed is not None:
                log(f"push to talk: could not wake {redact(name)}'s chat ({failed}): kept for its next listen")
                listener.heard.append(heard)
                listener.wake.set()
                return
            log(f"push to talk: woke {redact(name)}'s chat")
        finally:
            self._active_wakes.discard(listener.client)

    async def handle_trigger(self, req: dict, default_by: str) -> dict:
        """Modality-agnostic trigger op backed by canonical harness/dispatch-or-spawn.mjs (unbounded N×N parallel spawns)."""
        self._loop = asyncio.get_running_loop()
        dry_run = bool(req.get("dry_run"))
        project = req.get("project")
        harness = req.get("harness") if isinstance(req.get("harness"), str) else None
        trigger = {
            "by": req.get("by") or "person",
            "made_by": req.get("made_by") or default_by,
            "modality": req.get("modality") or "voice",
            "text": req.get("text") or "",
            "space": req.get("space"),
            "work_key": req.get("work_key"),
            "target_actors": req.get("target_actors"),
            "force_spawn": bool(req.get("force_spawn")),
            "prefer_steer": bool(req.get("prefer_steer")),
            "intents": req.get("intents"),
            "payload": req.get("payload"),
        }
        options: dict = {}
        if isinstance(req.get("modalities"), dict):
            options["modalities"] = req["modalities"]
        if isinstance(req.get("config"), dict):
            options["config"] = req["config"]
        plan = await asyncio.to_thread(
            flow_dispatch.decide_dispatch,
            trigger,
            self.open_session_rows(),
            options or None,
        )
        if not plan.get("ok"):
            raise ValueError(plan.get("refused") or "trigger refused")
        woken: list[dict] = []
        steered: list[dict] = []
        spawned: list[dict] = []
        if not dry_run:
            now_iso = self.hearing.now().isoformat(timespec="seconds")
            spawn_jobs: list[tuple[dict, list[str], dict]] = []
            for act in plan.get("actions", []):
                intent = act.get("intent") or {}
                text = str(intent.get("text") or trigger.get("text") or "").strip()
                if not text and intent.get("payload") is not None:
                    text = json.dumps(intent["payload"])
                if not text:
                    text = f"Triggered via {act.get('modality')}"
                heard = {
                    "text": text,
                    "heard_at": now_iso,
                    "addressed": None,
                    "to": act.get("actor") or "worker",
                    "modality": act.get("modality"),
                }
                decision = act.get("decision")
                if decision == "wake" and act.get("session_id") in self.hearing.listeners:
                    target = self.hearing.listeners[act["session_id"]]
                    argv = wake.command(target.where)
                    if argv is not None:
                        task = asyncio.get_running_loop().create_task(
                            self._wake_chat(target, argv, heard, act.get("actor") or "you")
                        )
                        self._telling.add(task)
                        task.add_done_callback(self._telling.discard)
                        woken.append({"session_id": target.client, "actor": act.get("actor")})
                elif decision == "steer" and act.get("session_id") in self.hearing.listeners:
                    target = self.hearing.listeners[act["session_id"]]
                    s_argv = wake.steer_command(target.where)
                    w_argv = wake.command(target.where)
                    if s_argv is not None:
                        task = asyncio.get_running_loop().create_task(
                            self._wake_chat(target, w_argv or s_argv, heard, act.get("actor") or "you")
                        )
                        self._telling.add(task)
                        task.add_done_callback(self._telling.discard)
                        steered.append({"session_id": target.client, "actor": act.get("actor"), "reason": act.get("reason")})
                elif decision == "spawn":
                    spawn_argv = wake.spawn_command(project=project, title=text[:60], harness=harness)
                    if spawn_argv is None:
                        raise ValueError("no spawn command configured in wake.json or agent-harnesses.json")
                    spawn_jobs.append((act, spawn_argv, heard))

            if spawn_jobs:
                # Launch ALL N parallel spawns concurrently (non-blocking fire-and-track via spawn_async in production;
                # preserves exact await semantics when wake.spawn is mocked or wait_for_spawns=True).
                use_blocking_spawn = (wake.spawn is not wake._ORIGINAL_SPAWN) or bool(req.get("wait_for_spawns"))

                async def _launch_one(act_row: dict, argv: list[str], heard_row: dict) -> dict:
                    actor_name = act_row.get("actor") or "worker"
                    words = await asyncio.to_thread(self._wake_message, heard_row, actor_name)
                    if use_blocking_spawn:
                        tid, err = await wake.spawn(argv, words)
                        if err is not None:
                            raise ValueError(f"spawn failed: {err}")
                        return {"thread_id": tid, "actor": actor_name, "reason": act_row.get("reason")}
                    handle = await wake.spawn_async(argv, words, actor=actor_name, harness=harness)
                    if handle.error is not None:
                        raise ValueError(f"spawn failed: {handle.error}")
                    return {
                        "spawn_id": handle.spawn_id,
                        "thread_id": handle.thread_id or handle.spawn_id,
                        "pid": handle.pid,
                        "status": handle.status,
                        "actor": actor_name,
                        "reason": act_row.get("reason"),
                    }

                spawned = list(await asyncio.gather(*(_launch_one(a, av, h) for a, av, h in spawn_jobs)))
        out = {
            "ok": True,
            "modality": plan.get("modality"),
            "actions": plan.get("actions", []),
            "woken": woken,
            "spawned": spawned,
        }
        if steered:
            out["steered"] = steered
        return out

    async def handle_proactive_suggest(self, req: dict) -> dict:
        """PAI 1.5 proactive next-step observation -> canonical suggestion card (approval-gated, never auto-executes)."""
        obs = (
            req.get("observation")
            if isinstance(req.get("observation"), dict)
            else {
                "app": req.get("app") or "unknown",
                "window_title": req.get("window_title") or "",
                "visible_text": req.get("visible_text") or req.get("text") or "",
                "recent_actions": req.get("recent_actions") or [],
            }
        )
        options = req.get("options") if isinstance(req.get("options"), dict) else {}
        out = await asyncio.to_thread(proactive.propose_next_step, obs, options)
        suggestion = out.get("suggestion")
        placed = None
        if isinstance(suggestion, dict) and suggestion.get("suggestion_id"):
            sid = str(suggestion["suggestion_id"])
            self.pending_suggestions[sid] = suggestion
            source_refs = req.get("source_refs") or suggestion.get("source_refs") or []
            if not source_refs and obs.get("app"):
                source_refs = [
                    {
                        "label": f"{obs.get('app')}{': ' + str(obs.get('window_title')) if obs.get('window_title') else ''}",
                        "kind": "observation",
                    }
                ]
            choices = req.get("choices") or suggestion.get("choices") or screen_layer_bridge.DEFAULT_DECISION_CHOICES
            card_req = {
                "space": "screen",
                "item_kind": "card",
                "item_id": f"proactive:{sid}",
                "title": suggestion.get("title") or "Suggested Next Step",
                "text": f"{suggestion.get('summary') or suggestion.get('action_summary') or suggestion.get('action_text') or ''}\n(Approval required — never runs on its own)",
                "persistence": "persistent",
                "made_by": "proactive-next-step",
                "metadata": {
                    "suggestion_id": sid,
                    "decision_id": sid,
                    "status": suggestion.get("status", "pending_approval"),
                    "source_refs": source_refs,
                    "choices": choices,
                    "worker_id": req.get("worker_id") or suggestion.get("worker_id"),
                    "rule_pattern": req.get("rule_pattern") or suggestion.get("rule_pattern") or suggestion.get("title"),
                    "confidence": suggestion.get("confidence"),
                },
            }
            placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, card_req)
            self.set_placed_items(next_items)
            await self._sync_placed_to_bridge(
                {
                    **placed,
                    "decision_id": sid,
                    "source_refs": source_refs,
                    "choices": choices,
                    "worker_id": req.get("worker_id") or suggestion.get("worker_id"),
                    "rule_pattern": req.get("rule_pattern") or suggestion.get("rule_pattern") or suggestion.get("title"),
                    "metadata": card_req["metadata"],
                }
            )
        return {"ok": True, "suggestion": suggestion, "placed": placed, "redacted": out.get("redacted")}

    async def handle_proactive_decide(self, req: dict) -> dict:
        """Architectural human-approval gate for PAI 1.5 suggestions (approve -> optional dispatch, dismiss -> clear)."""
        sid = str(req.get("suggestion_id") or "").strip()
        decision = str(req.get("decision") or "").strip().lower()
        if not sid or sid not in self.pending_suggestions:
            raise ValueError(f"unknown pending suggestion: {sid or '(missing)'}")
        if decision not in ("approve", "dismiss", "always_auto_run", "jump_to_worker"):
            raise ValueError("decision must be 'approve', 'dismiss', 'always_auto_run', or 'jump_to_worker'")
        actor = str(req.get("actor") or "person")
        modality = str(req.get("modality") or "proactive_approved")
        bridge_res = None
        if self._screen_layer_bridge is not None and (
            sid in self._screen_layer_bridge._decisions
            or any(d.get("item_id") == f"proactive:{sid}" for d in self._screen_layer_bridge._decisions.values())
        ):
            bridge_res = self._screen_layer_bridge.decision_respond(
                sid,
                decision,
                modality=modality,
                actor=actor,
            )
            if bridge_res.get("item") is not None:
                await self._screen_layer_bridge.broadcast({"type": "item:put", "item": bridge_res["item"]})
            await self._screen_layer_bridge.broadcast(
                {
                    "type": "decision:resolved",
                    "decision_id": bridge_res["decision_id"],
                    "choice_id": bridge_res["choice_id"],
                    "status": bridge_res["status"],
                    "modality": bridge_res["modality"],
                    "actor": bridge_res["actor"],
                    "auto_rule": bridge_res["auto_rule"],
                    "worker_jump": bridge_res["worker_jump"],
                }
            )
        if decision == "jump_to_worker":
            return {"ok": True, "decision": decision, "verdict": None, "dispatched": None, "bridge": bridge_res}
        suggestion = self.pending_suggestions.pop(sid)
        canonical_verdict = "approved" if decision in ("approve", "always_auto_run") else "dismissed"
        verdict = await asyncio.to_thread(proactive.decide_suggestion, suggestion, canonical_verdict, actor)
        _, next_items = await asyncio.to_thread(
            placed_items.clear_items, self.placed_items, {"item_id": f"proactive:{sid}"}
        )
        self.set_placed_items(next_items)
        dispatched = None
        if verdict.get("execute") and bool(req.get("execute", False)):
            trig = verdict.get("trigger") or {}
            action_text = str(
                trig.get("text") or suggestion.get("proposed_text") or suggestion.get("action_text") or ""
            ).strip()
            if action_text:
                dispatched = await self.handle_trigger(
                    {
                        "modality": trig.get("modality") or modality,
                        "text": action_text,
                        "dry_run": bool(req.get("dry_run")),
                    },
                    actor,
                )
        await self.record_tour_signal("xdive:proactive_decided")
        return {"ok": True, "decision": decision, "verdict": verdict, "dispatched": dispatched, "bridge": bridge_res}

    async def handle_decision_respond(self, req: dict, *, fallback_actor: str = "actor:local") -> dict:
        """Modality-agnostic decision response handler over control socket / voice / gesture / keyboard / click."""
        decision_id = str(req.get("decision_id") or req.get("suggestion_id") or "").strip()
        choice_id = str(req.get("choice_id") or req.get("decision") or "").strip()
        modality = str(req.get("modality") or "click").strip() or "click"
        actor = str(req.get("actor") or fallback_actor or "actor:local").strip() or "actor:local"
        bridge = self.screen_layer_bridge()
        res = bridge.decision_respond(
            decision_id,
            choice_id,
            modality=modality,
            actor=actor,
            metadata=req.get("metadata") if isinstance(req.get("metadata"), dict) else None,
        )
        if res.get("item") is not None:
            await bridge.broadcast({"type": "item:put", "item": res["item"]})
        await bridge.broadcast(
            {
                "type": "decision:resolved",
                "decision_id": res["decision_id"],
                "choice_id": res["choice_id"],
                "status": res["status"],
                "modality": res["modality"],
                "actor": res["actor"],
                "auto_rule": res["auto_rule"],
                "worker_jump": res["worker_jump"],
            }
        )
        # Keep pending_suggestions in sync if this decision originated from proactive_suggest
        if decision_id in self.pending_suggestions and res["choice_kind"] in ("approve", "always_auto_run", "dismiss"):
            self.pending_suggestions.pop(decision_id, None)
            _, next_items = await asyncio.to_thread(
                placed_items.clear_items, self.placed_items, {"item_id": f"proactive:{decision_id}"}
            )
            self.set_placed_items(next_items)
        return res

    async def _render_tour_card(
        self, tour: dict, step: dict | None, cursor: dict, demo_note: str | None = None
    ) -> dict | None:
        if step is None or cursor.get("status") == "complete":
            _, next_items = await asyncio.to_thread(
                placed_items.clear_items, self.placed_items, {"item_id": "tour:active"}
            )
            self.set_placed_items(next_items)
            return None
        lines = [str(step.get("body") or "")]
        if step.get("hint"):
            lines.append(str(step["hint"]))
        if demo_note:
            lines.append(f"Live demo: {demo_note}")
        card_req = {
            "space": "screen",
            "item_kind": "card",
            "item_id": "tour:active",
            "title": str(step.get("title") or tour.get("title") or "xdive Guide"),
            "text": "\n".join(line for line in lines if line),
            "persistence": "ephemeral",
            "made_by": "xdive-guide",
            "metadata": {"tour_id": tour.get("id"), "step_id": step.get("id")},
        }
        placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, card_req)
        self.set_placed_items(next_items)
        return placed

    async def _run_tour_demo(self, step: dict) -> dict | None:
        demo = step.get("demonstrate")
        if not isinstance(demo, dict):
            return None
        kind = demo.get("kind")
        if kind == "put_demo_note":
            item_id = str(demo.get("item_id") or "tour:demo")
            placed, next_items = await asyncio.to_thread(
                placed_items.put_item,
                self.placed_items,
                {
                    "space": "screen",
                    "item_kind": "text",
                    "item_id": item_id,
                    "text": str(demo.get("text") or "xdive demo note"),
                    "persistence": "ephemeral",
                    "made_by": "xdive-guide",
                },
            )
            self.set_placed_items(next_items)
            return {"kind": kind, "placed": placed}
        if kind == "dry_run_parallel_trigger":
            plan = await self.handle_trigger(
                {"modality": "voice", "intents": demo.get("intents") or ["Task A", "Task B"], "dry_run": True},
                "xdive-guide",
            )
            return {"kind": kind, "actions": plan.get("actions", [])}
        if kind == "proactive_demo_card":
            sid = "tour-demo-suggestion"
            suggestion = {
                "suggestion_id": sid,
                "title": "Demo Proactive Suggestion",
                "summary": str(demo.get("suggestion_text") or "Approve or dismiss this demo card."),
                "action_text": "Demo approved action",
                "status": "pending_approval",
                "confidence": 0.99,
            }
            self.pending_suggestions[sid] = suggestion
            placed, next_items = await asyncio.to_thread(
                placed_items.put_item,
                self.placed_items,
                {
                    "space": "screen",
                    "item_kind": "card",
                    "item_id": f"proactive:{sid}",
                    "title": suggestion["title"],
                    "text": suggestion["summary"],
                    "persistence": "ephemeral",
                    "made_by": "proactive-next-step",
                },
            )
            self.set_placed_items(next_items)
            await self._sync_placed_to_bridge({**placed, "decision_id": sid})
            return {"kind": kind, "suggestion_id": sid, "placed": placed}
        return None

    def all_tours(self) -> list[dict]:
        """Return static DATA tours merged with AI-published returnable moment tours."""
        by_id: dict[str, dict] = {}
        for t in tours.load_tours():
            tid = str(t.get("id") or "")
            if tid:
                by_id[tid] = t
        for tid, t in self.dynamic_tours.items():
            by_id[tid] = t
        return list(by_id.values())

    def get_tour(self, tour_id: str | None = None) -> dict:
        items = self.all_tours()
        if not items:
            raise ValueError("no tours defined")
        if not tour_id:
            return items[0]
        for t in items:
            if t.get("id") == tour_id:
                return t
        raise ValueError(f"unknown tour: {tour_id}")

    def _persist_profiles(self) -> None:
        if self.profiles_path is not None:
            try:
                profiles_and_moment_tours.save_profiles_file(
                    self.profiles_path,
                    self.profiles,
                    self.active_profile_id,
                    voice_gate_enabled=self.voice_gate_enabled,
                )
            except Exception as exc:
                log(f"actor profiles persist skipped: {exc}")

    def _profile_slug(self, profile: dict) -> str:
        actor_id = str(profile.get("actor_id") or "")
        if ":" in actor_id:
            return actor_id.split(":", 1)[1].strip().lower()
        return profiles_and_moment_tours._slugify(str(profile.get("display_name") or "person"))

    async def _ensure_default_profile(self) -> dict:
        """Auto-seed a default active profile from voice-print.json (`me: true`) when none exists yet."""
        if self.active_profile_id and self.active_profile_id in self.profiles:
            return self.profiles[self.active_profile_id]
        if self.profiles:
            self.active_profile_id = next(iter(self.profiles.keys()))
            self._persist_profiles()
            return self.profiles[self.active_profile_id]

        me_rec = voice_gate.default_me_person(self.voice_prints_path)
        if me_rec is None:
            all_prints = voice_gate.read_voice_prints(self.voice_prints_path)
            me_rec = next(iter(all_prints.values()), None)

        if isinstance(me_rec, dict) and str(me_rec.get("name") or "").strip():
            display_name = str(me_rec["name"]).strip()
            slug = str(me_rec.get("person") or profiles_and_moment_tours._slugify(display_name)).strip()
            actor_id = f"human:{slug}"
            samples_count = len(me_rec.get("samples") or [])
        else:
            display_name = "Primary Profile"
            actor_id = "human:primary-profile"
            samples_count = 0

        profile = await asyncio.to_thread(
            profiles_and_moment_tours.create_profile,
            display_name,
            actor_id=actor_id,
            actor_kind="human",
        )
        if samples_count > 0:
            try:
                profile = await asyncio.to_thread(
                    profiles_and_moment_tours.update_calibration,
                    profile,
                    "voice_signature",
                    {
                        "harmonic_bands": [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
                        "summary": "Ready",
                    },
                )
            except Exception as exc:
                log(f"voice_signature auto-seed calibration skipped: {exc}")

        pid = str(profile["actor_id"])
        self.profiles[pid] = profile
        self.active_profile_id = pid
        self._persist_profiles()
        return profile

    def _summarize_profile(self, profile: dict, voice_prints: dict[str, dict], face_prints: dict[str, dict]) -> dict:
        pid = str(profile.get("actor_id") or "")
        name = str(profile.get("display_name") or pid or "Profile")
        slug = self._profile_slug(profile)
        v_rec = voice_prints.get(slug)
        if v_rec is None:
            name_slug = profiles_and_moment_tours._slugify(name)
            v_rec = voice_prints.get(name_slug)
        f_rec = face_prints.get(slug)
        if f_rec is None:
            f_rec = face_prints.get(profiles_and_moment_tours._slugify(name))

        voice_samples = len(v_rec.get("samples") or []) if isinstance(v_rec, dict) else 0
        face_samples = len(f_rec.get("samples") or []) if isinstance(f_rec, dict) else 0
        completed = (
            profile.get("completed_calibrations") if isinstance(profile.get("completed_calibrations"), dict) else {}
        )

        voice_cal = completed.get("voice_signature") if isinstance(completed.get("voice_signature"), dict) else None
        voice_done = voice_samples > 0 or bool(voice_cal and voice_cal.get("completed_at"))
        voice_summary = "Ready" if voice_done else "Not set up"

        face_cal = completed.get("face_gaze") if isinstance(completed.get("face_gaze"), dict) else None
        face_done = face_samples > 0 or bool(face_cal and face_cal.get("completed_at"))
        face_summary = "Ready" if face_done else "Not set up"

        silent_cal = completed.get("silent_speech") if isinstance(completed.get("silent_speech"), dict) else None
        silent_done = bool(silent_cal and silent_cal.get("completed_at"))
        silent_summary = "Ready" if silent_done else "Not set up"

        gestures_map = profile.get("gesture_bindings") if isinstance(profile.get("gesture_bindings"), dict) else {}
        gestures_list = [
            {
                "id": str(g.get("gesture_id") or gid),
                "label": str(g.get("label") or gid),
                "action": str(g.get("action") or "noop"),
                "trigger_modality": str(g.get("trigger_modality") or "hand_gesture"),
                "enabled": bool(g.get("enabled", True)),
                "custom": bool(g.get("custom", False)),
            }
            for gid, g in gestures_map.items()
            if isinstance(g, dict)
        ]
        enabled_gestures = sum(1 for g in gestures_list if g["enabled"])
        gest_cal = completed.get("hand_gestures") if isinstance(completed.get("hand_gestures"), dict) else None
        gest_done = enabled_gestures > 0 or bool(gest_cal and gest_cal.get("completed_at"))
        gest_summary = "Ready" if gest_done else "Not set up"

        def _samples_to_bands(samples: object, count: int = 12) -> list[float]:
            if not isinstance(samples, list) or not samples:
                return []
            valid = [row for row in samples if isinstance(row, list) and row]
            if not valid:
                return []
            dim = min(len(row) for row in valid)
            if dim <= 0:
                return []
            mean = [sum(float(row[i]) for row in valid) / len(valid) for i in range(dim)]
            buckets: list[float] = []
            for b in range(count):
                lo = (b * dim) // count
                hi = max(lo + 1, ((b + 1) * dim) // count)
                energy = sum(abs(v) for v in mean[lo:hi]) / max(1, hi - lo)
                buckets.append(energy)
            peak = max(buckets) if buckets else 0.0
            if peak <= 1e-9:
                return []
            return [round(min(1.0, max(0.0, 0.22 + 0.78 * (val / peak))), 4) for val in buckets]

        voice_sig_bands: list[float] = []
        raw_harmonics = voice_cal.get("harmonic_bands") if isinstance(voice_cal, dict) else None
        if isinstance(raw_harmonics, list) and any(
            abs(float(v)) > 1e-6 for v in raw_harmonics if isinstance(v, (int, float))
        ):
            voice_sig_bands = [
                round(min(1.0, max(0.0, (float(v) + 6.0) / 12.0)), 4)
                for v in raw_harmonics
                if isinstance(v, (int, float))
            ]
        elif isinstance(v_rec, dict):
            voice_sig_bands = _samples_to_bands(v_rec.get("samples"), count=12)

        face_sig_vector = _samples_to_bands(f_rec.get("samples"), count=12) if isinstance(f_rec, dict) else []
        silent_cues = (
            [str(w) for w in (silent_cal.get("trained_words") or []) if str(w).strip()]
            if isinstance(silent_cal, dict)
            else []
        )

        return {
            "id": pid,
            "actor_id": pid,
            "name": name,
            "display_name": name,
            "actor_kind": str(profile.get("actor_kind") or "human"),
            "active": pid == self.active_profile_id,
            "voice_samples_count": voice_samples,
            "face_samples_count": face_samples,
            "voice_gate_enabled": self.voice_gate_enabled,
            "signature": {
                "voice_bands": voice_sig_bands,
                "face_vector": face_sig_vector,
                "silent_speech_cues": silent_cues,
            },
            "setups": {
                "voice_signature": {
                    "status": "complete" if voice_done else "needs_calibration",
                    "completed": voice_done,
                    "summary": voice_summary,
                    "samples_count": voice_samples,
                },
                "face_recognition": {
                    "status": "complete" if face_done else "needs_calibration",
                    "completed": face_done,
                    "summary": face_summary,
                    "samples_count": face_samples,
                },
                "silent_speech": {
                    "status": "complete" if silent_done else "needs_calibration",
                    "completed": silent_done,
                    "summary": silent_summary,
                },
                "custom_gestures": {
                    "status": "complete" if gest_done else "needs_calibration",
                    "completed": gest_done,
                    "summary": gest_summary,
                    "count": enabled_gestures,
                },
            },
            "gestures": gestures_list,
            "profile": profile,
        }

    async def handle_profiles_list(self, req: dict) -> dict:
        active = await self._ensure_default_profile()
        voice_prints = voice_gate.read_voice_prints(self.voice_prints_path)
        face_prints = voice_gate.read_face_prints(self.voice_prints_path)
        summaries = [self._summarize_profile(p, voice_prints, face_prints) for p in self.profiles.values()]
        active_summary = next((s for s in summaries if s["active"]), None)
        active_samples = active_summary["voice_samples_count"] if active_summary else 0
        return {
            "ok": True,
            "active_profile_id": str(active["actor_id"]),
            "voice_gate_enabled": self.voice_gate_enabled,
            "voice_samples_count": active_samples,
            "samples_count": active_samples,
            "profiles": summaries,
        }

    async def handle_profile_select(self, req: dict) -> dict:
        await self._ensure_default_profile()
        target_id = str(req.get("actor_id") or req.get("id") or "").strip()
        if not target_id or target_id not in self.profiles:
            raise ValueError(f"unknown actor profile: {target_id or '(empty)'}")
        self.active_profile_id = target_id
        self._persist_profiles()
        profile = self.profiles[target_id]
        return {
            "ok": True,
            "id": target_id,
            "name": profile.get("display_name"),
            "active_profile_id": target_id,
            "profile": profile,
        }

    async def handle_profile_create(self, req: dict) -> dict:
        display_name = str(req.get("name") or req.get("display_name") or "").strip()
        if not display_name:
            raise ValueError("profile_create requires a non-empty name")
        actor_kind = str(req.get("actor_kind") or "human").strip() or "human"
        base_id = str(req.get("actor_id") or f"{actor_kind}:{profiles_and_moment_tours._slugify(display_name)}").strip()
        candidate_id = base_id
        suffix = 2
        while candidate_id in self.profiles:
            candidate_id = f"{base_id}-{suffix}"
            suffix += 1
        profile = await asyncio.to_thread(
            profiles_and_moment_tours.create_profile,
            display_name,
            actor_id=candidate_id,
            actor_kind=actor_kind,
            talk_shortcut=req.get("talk_shortcut"),
            preferred_tts_engine=req.get("preferred_tts_engine"),
            tts_tone=req.get("tts_tone"),
        )
        pid = str(profile["actor_id"])
        self.profiles[pid] = profile
        if req.get("activate", True) is not False or self.active_profile_id is None:
            self.active_profile_id = pid
        self._persist_profiles()
        return {
            "ok": True,
            "id": pid,
            "name": profile.get("display_name"),
            "active_profile_id": self.active_profile_id,
            "profile": profile,
        }

    async def handle_profile_rename(self, req: dict) -> dict:
        await self._ensure_default_profile()
        target_id = str(req.get("actor_id") or req.get("id") or self.active_profile_id or "").strip()
        new_name = str(req.get("name") or req.get("display_name") or "").strip()
        if not target_id or target_id not in self.profiles:
            raise ValueError(f"unknown actor profile: {target_id or '(empty)'}")
        if not new_name:
            raise ValueError("profile_rename requires a non-empty name")
        profile = dict(self.profiles[target_id])
        profile["display_name"] = new_name
        profile["updated_at"] = profiles_and_moment_tours._now_iso()
        self.profiles[target_id] = profile
        self._persist_profiles()
        return {
            "ok": True,
            "id": target_id,
            "name": new_name,
            "active_profile_id": self.active_profile_id,
            "profile": profile,
        }

    async def handle_profile_voice_enroll(self, req: dict) -> dict:
        profile = await self._ensure_default_profile()
        req_actor_id = req.get("actor_id") or req.get("id")
        if req_actor_id and str(req_actor_id) in self.profiles:
            profile = self.profiles[str(req_actor_id)]
        name = str(req.get("name") or req.get("display_name") or profile.get("display_name") or "").strip()
        if not name:
            raise ValueError("profile_voice_enroll requires a person name or active profile")

        encoded = req.get("wav_b64") or req.get("audio_b64") or req.get("pcm_b64")
        if not isinstance(encoded, str) or not encoded.strip():
            raise ValueError("profile_voice_enroll requires base64 audio (wav_b64, audio_b64, or pcm_b64)")
        try:
            audio_bytes = base64.b64decode(encoded)
        except Exception as exc:
            raise ValueError(f"invalid base64 audio payload: {exc}") from exc

        sample_rate = int(req.get("sample_rate") or voice_gate.BRAIN_RATE)
        consent = req.get("consent")
        is_me = bool(req.get("me", True))

        enrolled = await asyncio.to_thread(
            voice_gate.enroll_voice_sample,
            name,
            audio_bytes,
            consent=str(consent) if consent is not None else None,
            me=is_me,
            sample_rate=sample_rate,
            prints_path=self.voice_prints_path,
            embed_fn=self._voice_embed_fn,
        )

        bands = req.get("harmonic_bands")
        if not isinstance(bands, list) or not bands:
            bands = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        try:
            updated = await asyncio.to_thread(
                profiles_and_moment_tours.update_calibration,
                profile,
                "voice_signature",
                {
                    "harmonic_bands": bands,
                    "summary": "Ready",
                },
            )
            pid = str(updated["actor_id"])
            self.profiles[pid] = updated
            self._persist_profiles()
        except Exception as exc:
            log(f"profile voice_signature calibration sync skipped: {exc}")

        reloaded = 0
        for s in list(self.sessions):
            gate = getattr(s, "voice_gate", None)
            if gate is not None and hasattr(gate, "reload"):
                gate.reload(self.voice_prints_path)
                reloaded += 1

        return {
            "ok": True,
            "person": enrolled["person"],
            "name": enrolled["name"],
            "samples_count": enrolled["samples_count"],
            "prior_samples_count": enrolled["prior_samples_count"],
            "match_score": enrolled["match_score"],
            "reloaded_sessions": reloaded,
            "active_profile_id": self.active_profile_id,
        }

    async def handle_voice_gate_set(self, req: dict) -> dict:
        enabled = req.get("enabled")
        if not isinstance(enabled, bool):
            raise ValueError("voice_gate_set requires a boolean 'enabled' field")
        self.voice_gate_enabled = enabled
        if self.cfg is not None:
            self.cfg.voice_gate_enabled = enabled
        updated_sessions = 0
        for s in list(self.sessions):
            gate = getattr(s, "voice_gate", None)
            if gate is not None and hasattr(gate, "set_enabled"):
                gate.set_enabled(enabled)
                updated_sessions += 1
        self._persist_profiles()
        if self.config_path is not None or self.cfg is not None:
            try:
                persist_config_bool("voice_gate_enabled", enabled, path=self.config_path)
            except OSError as exc:
                log(f"voice_gate_enabled config persist skipped: {exc}")
        return {
            "ok": True,
            "enabled": self.voice_gate_enabled,
            "voice_gate_enabled": self.voice_gate_enabled,
            "updated_sessions": updated_sessions,
        }

    def _persist_dynamic_tours(self) -> None:
        if self.dynamic_tours_path is not None:
            try:
                profiles_and_moment_tours.save_dynamic_tours_file(self.dynamic_tours_path, self.dynamic_tours)
            except Exception as exc:
                log(f"moment tours persist skipped: {exc}")

    async def _resolve_profile(self, req: dict, *, create_if_missing: bool = False) -> dict:
        actor_id = req.get("actor_id") or self.active_profile_id
        if actor_id and str(actor_id) in self.profiles:
            return self.profiles[str(actor_id)]
        if create_if_missing or req.get("display_name"):
            display_name = str(req.get("display_name") or actor_id or "Primary Actor").strip()
            profile = await asyncio.to_thread(
                profiles_and_moment_tours.create_profile,
                display_name,
                actor_id=str(actor_id) if actor_id else None,
                actor_kind=str(req.get("actor_kind") or "human"),
                talk_shortcut=req.get("talk_shortcut"),
                preferred_tts_engine=req.get("preferred_tts_engine"),
                tts_tone=req.get("tts_tone"),
            )
            pid = str(profile["actor_id"])
            self.profiles[pid] = profile
            if req.get("activate", True) or self.active_profile_id is None:
                self.active_profile_id = pid
            self._persist_profiles()
            return profile
        raise ValueError(f"unknown actor profile: {actor_id or '(no active profile)'}")

    async def handle_profile_get(self, req: dict) -> dict:
        if req.get("list") is True:
            return {
                "ok": True,
                "active_profile_id": self.active_profile_id,
                "profiles": list(self.profiles.values()),
            }
        profile = await self._resolve_profile(req, create_if_missing=bool(req.get("create", False)))
        if req.get("activate") is True:
            self.active_profile_id = str(profile["actor_id"])
            self._persist_profiles()
        return {"ok": True, "profile": profile, "active_profile_id": self.active_profile_id}

    async def handle_profile_set_calibration(self, req: dict, *, fallback_kind: str | None = None) -> dict:
        kind = str(req.get("calibration_kind") or req.get("kind") or fallback_kind or "").strip()
        data = req.get("data")
        if not isinstance(data, dict):
            raise ValueError("profile_set_calibration requires a data object")
        profile = await self._resolve_profile(req, create_if_missing=bool(req.get("display_name")))
        updated = await asyncio.to_thread(profiles_and_moment_tours.update_calibration, profile, kind, data)
        pid = str(updated["actor_id"])
        self.profiles[pid] = updated
        if self.active_profile_id is None:
            self.active_profile_id = pid
        self._persist_profiles()
        setups = await asyncio.to_thread(profiles_and_moment_tours.list_returnable_setups, updated)
        return {"ok": True, "profile": updated, "setups": setups}

    async def handle_profile_set_gesture(self, req: dict) -> dict:
        gesture_id = str(req.get("gesture_id") or "").strip()
        action_spec = req.get("action_spec")
        if not isinstance(action_spec, dict):
            raise ValueError("profile_set_gesture requires an action_spec object")
        profile = await self._resolve_profile(req, create_if_missing=bool(req.get("display_name")))
        updated = await asyncio.to_thread(
            profiles_and_moment_tours.set_custom_gesture, profile, gesture_id, action_spec
        )
        pid = str(updated["actor_id"])
        self.profiles[pid] = updated
        self._persist_profiles()
        return {"ok": True, "profile": updated}

    async def handle_profile_returnable_setups(self, req: dict) -> dict:
        if not req.get("actor_id") and not req.get("display_name"):
            profile = await self._ensure_default_profile()
        else:
            profile = await self._resolve_profile(req, create_if_missing=bool(req.get("display_name")))
        setups = await asyncio.to_thread(profiles_and_moment_tours.list_returnable_setups, profile)
        return {"ok": True, **setups}

    async def handle_moment_tour_brief(self, req: dict) -> dict:
        profile = req.get("person_profile")
        if profile is None:
            actor_id = req.get("actor_id") or self.active_profile_id
            if actor_id and str(actor_id) in self.profiles:
                profile = self.profiles[str(actor_id)]
        brief = await asyncio.to_thread(
            profiles_and_moment_tours.moment_tour_brief,
            profile,
            req.get("current_context") if isinstance(req.get("current_context"), dict) else {},
            tools_dir=req.get("tools_dir"),
            capabilities=req.get("capabilities") if isinstance(req.get("capabilities"), list) else None,
            max_demos=req.get("max_demos"),
        )
        return {"ok": True, "brief": brief}

    async def handle_moment_tour_publish(self, req: dict) -> dict:
        spec = req.get("spec")
        if not isinstance(spec, dict):
            raise ValueError("moment_tour_publish requires a spec object")
        existing = self.dynamic_tours.get(str(spec.get("id") or ""))
        compiled = await asyncio.to_thread(
            profiles_and_moment_tours.compile_moment_tour,
            spec,
            earlier=existing,
            authored_by=req.get("authored_by"),
        )
        tour = compiled["tour"]
        tid = str(tour["id"])
        self.dynamic_tours[tid] = tour
        self._persist_dynamic_tours()
        out: dict = {
            "ok": True,
            "tour": tour,
            "tour_id": tid,
            "category": compiled["category"],
            "returnable": compiled["returnable"],
        }
        if req.get("start_now") is True:
            out["started"] = await self.handle_tour(
                {"action": "start", "tour_id": tid, "demonstrate": bool(req.get("demonstrate", False))}
            )
        return out

    def _persist_byo_models(self) -> None:
        if self.byo_models_path is not None:
            try:
                harnesses_and_byo.save_byo_models_file(self.byo_models_path, self.byo_models_store)
            except OSError as exc:
                log(f"byo models save failed: {exc}")

    async def handle_harnesses_list(self, req: dict) -> dict:
        out = await asyncio.to_thread(
            harnesses_and_byo.list_harnesses,
            path_env=req.get("path_env") if isinstance(req.get("path_env"), str) else None,
            apps_dir=req.get("apps_dir") if isinstance(req.get("apps_dir"), (str, list)) else None,
            extra_harnesses=req.get("extra_harnesses") if isinstance(req.get("extra_harnesses"), list) else None,
            env=req.get("env") if isinstance(req.get("env"), dict) else None,
        )
        return {"ok": True, **out}

    async def handle_action_ladder_resolve(self, req: dict) -> dict:
        task = str(req.get("task") or "")
        res = await asyncio.to_thread(
            action_ladder.resolve_ladder,
            task,
            domain=req.get("domain") if isinstance(req.get("domain"), str) else None,
            app=req.get("app") if isinstance(req.get("app"), str) else None,
            available_interfaces=req.get("available_interfaces"),
            failed_rungs=req.get("failed_rungs"),
            extra_rungs=req.get("extra_rungs") if isinstance(req.get("extra_rungs"), list) else None,
            config=req.get("config") if isinstance(req.get("config"), dict) else None,
        )
        return {"ok": True, **res.to_dict()}

    async def handle_action_ladder_config(self, _req: dict) -> dict:
        cfg = await asyncio.to_thread(action_ladder.load_ladder_config)
        return {"ok": True, "config": cfg}

    async def handle_byo_models_list(self, req: dict) -> dict:
        providers = await asyncio.to_thread(harnesses_and_byo.list_byo_provider_templates)
        return {
            "ok": True,
            "models": list(self.byo_models_store.get("models") or []),
            "providers": providers,
        }

    async def handle_byo_models_save(self, req: dict) -> dict:
        entry = req.get("entry")
        if entry is None:
            entry = {k: v for k, v in req.items() if k not in ("op", "token", "client", "kind")}
        if not isinstance(entry, dict):
            raise ValueError("byo_models_save requires an entry object")
        out = await asyncio.to_thread(harnesses_and_byo.upsert_custom_model, self.byo_models_store, entry)
        self.byo_models_store = out["store"]
        self._persist_byo_models()
        return {
            "ok": True,
            "entry": out["entry"],
            "created": bool(out["created"]),
            "models": list(self.byo_models_store.get("models") or []),
        }

    async def handle_byo_models_remove(self, req: dict) -> dict:
        model_id = str(req.get("id") or "").strip()
        if not model_id:
            raise ValueError("byo_models_remove requires an id")
        out = await asyncio.to_thread(harnesses_and_byo.remove_custom_model, self.byo_models_store, model_id)
        self.byo_models_store = out["store"]
        self._persist_byo_models()
        return {
            "ok": True,
            "removed": bool(out["removed"]),
            "removed_id": out["removed_id"],
            "models": list(self.byo_models_store.get("models") or []),
        }

    async def handle_tour(self, req: dict) -> dict:
        """Returnable, self-demonstrating interactive tours powered by existing canonical tools/guided-tours."""
        action = str(req.get("action") or "status").strip().lower()
        if action == "list":
            items = [
                {
                    "id": t.get("id"),
                    "title": t.get("title"),
                    "summary": t.get("summary"),
                    "category": t.get("category", "onboarding"),
                    "returnable": bool(t.get("returnable", True)),
                    "steps": len(t.get("steps") or []),
                }
                for t in self.all_tours()
            ]
            return {"ok": True, "tours": items, "active": self.tour_state is not None}
        if action == "status":
            if self.tour_state is None:
                return {"ok": True, "active": False}
            return {
                "ok": True,
                "active": True,
                "tour_id": self.tour_state["tour"].get("id"),
                "cursor": self.tour_state["cursor"],
                "step": self.tour_state["step"],
            }
        if action == "stop":
            self.tour_state = None
            for cid in ("tour:active", "tour:demo", "tour:demo-card", "proactive:tour-demo-suggestion"):
                _, next_items = await asyncio.to_thread(placed_items.clear_items, self.placed_items, {"item_id": cid})
                self.set_placed_items(next_items)
            self.pending_suggestions.pop("tour-demo-suggestion", None)
            return {"ok": True, "active": False}
        if action == "demonstrate":
            if self.tour_state is None:
                raise ValueError("no active tour to demonstrate; start a tour first")
            demo = await self._run_tour_demo(self.tour_state["step"])
            return {"ok": True, "step": self.tour_state["step"], "demo": demo}
        if action in ("start", "restart"):
            tour = self.get_tour(req.get("tour_id"))
            stepped = await asyncio.to_thread(tours.step_tour, tour, action)
        elif action in ("advance", "back", "jump"):
            if self.tour_state is None:
                raise ValueError(f"cannot {action}: no active tour")
            tour = self.tour_state["tour"]
            stepped = await asyncio.to_thread(
                tours.step_tour,
                tour,
                action,
                self.tour_state["cursor"],
                answer=req.get("answer"),
                step_id=req.get("step_id"),
            )
        else:
            raise ValueError(f"unknown tour action: {action}")
        finished = bool(stepped.get("finished"))
        if finished:
            self.tour_state = None
            await self._render_tour_card(tour, None, stepped["cursor"])
            return {
                "ok": True,
                "tour_id": tour.get("id"),
                "cursor": stepped["cursor"],
                "step": stepped.get("step"),
                "finished": True,
            }
        self.tour_state = {"tour": tour, "cursor": stepped["cursor"], "step": stepped["step"]}
        demo_out = await self._run_tour_demo(stepped["step"]) if bool(req.get("demonstrate")) else None
        demo_note = None
        if isinstance(demo_out, dict):
            if demo_out.get("kind") == "dry_run_parallel_trigger":
                actors = [a.get("actor") for a in demo_out.get("actions", [])]
                demo_note = f"Planned parallel actors: {', '.join(str(a) for a in actors)}"
            elif demo_out.get("kind") == "proactive_demo_card":
                demo_note = "Suggestion card pinned (waiting for your approval)"
        placed = await self._render_tour_card(tour, stepped["step"], stepped["cursor"], demo_note=demo_note)
        return {
            "ok": True,
            "tour_id": tour.get("id"),
            "cursor": stepped["cursor"],
            "step": stepped["step"],
            "finished": False,
            "placed": placed,
            "demo": demo_out,
        }

    async def record_tour_signal(self, ref: str) -> dict | None:
        """Feed a live xdive event into canonical tools/guided-tours may-advance; auto-advance if satisfied."""
        if self.tour_state is None:
            return None
        step = self.tour_state.get("step") or {}
        cond = step.get("advance_condition")
        if not isinstance(cond, dict):
            return None
        try:
            ok = await asyncio.to_thread(tours.may_advance, cond, {"surface_completion_refs": [ref]})
        except Exception:
            return None
        if ok:
            return await self.handle_tour({"action": "advance"})
        return None

    @staticmethod
    async def _tell_agents(s, agents: list[dict]) -> None:
        with suppress(ConnectionClosed):  # the app left; its next session gets the list on create
            await s.emit("agents.updated", agents=agents)

    async def sweep_agents(self, every_s: float = 15.0) -> None:
        """Agents that went quiet leave the app's list within every_s of their TTL."""
        while True:
            await asyncio.sleep(every_s)
            self.hearing.sweep()

    @property
    def owner_only(self) -> bool:
        return self._owner_token is not None

    def owner_proof(self, data) -> str | None:
        """The brain's answer when `data` proves the owner token, else None.
        Pops the owner fields so nothing after this sees them."""
        nonce = data.pop("owner_nonce", None)
        presented = data.pop("owner_proof", None)
        data.pop("owner_token", None)  # the old form: the raw token is no longer accepted
        token = self._owner_token
        if token is None or not _valid_nonce(nonce) or not isinstance(presented, str) or nonce in self._nonces:
            return None
        if not hmac.compare_digest(presented.encode(), owner_proof(token, OWNER_APP_ROLE, nonce).encode()):
            return None
        self._nonces.add(nonce)
        return owner_proof(token, OWNER_BRAIN_ROLE, nonce)

    def is_owner(self, data) -> bool:
        return self.owner_proof(data) is not None

    async def websocket(self, ws):
        if ws.request.path != "/v1/session":
            await ws.close(1008, "expected /v1/session")
            return
        s = Session(
            self.cfg,
            ws,
            task_ids=self.task_ids,
            hearing=self.hearing,
            screen_layer_bridge=self._screen_layer_bridge,
        )
        s.voice_gate.set_enabled(self.voice_gate_enabled)
        if self.voice_prints_path is not None:
            s.voice_gate._prints_path = self.voice_prints_path
        s.fan_rows = lambda: self.fan_rows  # the actor rows the fan-out reaches (V23, V32)
        s.live_actors = self.live_actors  # unified live actor space (V80-18)
        s.targeted_actor_ids = list(self.targeted_actor_ids)  # N×N multi-target selection ([] = ALL)
        try:
            async with asyncio.timeout(10):
                raw = await ws.recv()
            if not isinstance(raw, str):
                raise ValueError
            first = json.loads(raw)
            if not isinstance(first["data"], dict):
                raise ValueError
            if first["type"] != "session.create":
                raise ValueError
            proof = self.owner_proof(first["data"])  # pops the owner fields before anything sees the data
            if proof is None and self.owner_only:
                # The app's brain: another local process or user gets no
                # session, so no planning on the user's keys and no notes.
                await ws.close(1008, "this brain serves only the app that started it")
                return
            s.owner = proof is not None
            s.owner_proof = proof
            await s.create(first["data"])
            self.sessions.add(s)
            if not self._live_actors_published and not os.environ.get("XDIVE_ACTORS_FILE"):
                with suppress(Exception):
                    await self.sync_live_actors(publish=True)
            await s.emit("agents.updated", agents=self.hearing.agents())
            await s.emit("actors.updated", actors=self.actors)
            await s.emit("placed.updated", items=self.visible_placed_items())
            if self._screen_layer_bridge is not None and self._screen_layer_bridge.url:
                await s.emit(
                    "screen_layer.ready",
                    url=self._screen_layer_bridge.url,
                    ws_url=self._screen_layer_bridge.ws_url,
                )
            async for msg in ws:
                try:
                    await s.receive(msg)
                except DryRunOnly as exc:
                    await s.emit("error", code="dry_run_only", message=str(exc))
                except MissingKey as exc:
                    await s.emit("error", code="missing_key", message=str(exc))
                except (
                    ValueError,
                    TypeError,
                    KeyError,
                    AttributeError,
                    RecursionError,
                    OverflowError,
                    SyntaxError,
                    struct.error,
                    OSError,
                ):
                    await s.emit(
                        "error",
                        code="bad_event",
                        message="Invalid event or busy session",
                    )
        except (ValueError, TypeError, KeyError, IndexError, RecursionError, TimeoutError):
            await ws.close(1008, "invalid session.create or missing consent")
        except ConnectionClosed:
            pass
        finally:
            self.sessions.discard(s)
            await s.close()

    async def stay_present(self, reader, writer, client, req) -> None:
        """An MCP server says its chat is open for as long as it holds this connection (op `present`), so speech
        for that chat wakes it however long ago it last called. `ago_s` says how long ago it last called the brain
        (who spoke last stays who spoke last across a brain restart); `name` is the name it last listened under."""
        try:
            if not isinstance(client, str):
                raise ValueError("present needs a client")
            connection = self.hearing.listeners[client]
            ago = req.get("ago_s")
            if isinstance(ago, (int, float)) and not isinstance(ago, bool) and 0 <= ago <= 30 * 86400:
                connection.active = self.hearing.clock() - ago
            target_listener = connection
            if (name := clean_name(req.get("name"))) is not None:
                lid = listener_id(client, name)
                if lid not in self.hearing.listeners:
                    named = self.hearing.touch(lid, connection.kind, name, connection.where)
                    named.active = connection.active
                target_listener = self.hearing.listeners[lid]
            if isinstance(req.get("provider"), str) and req["provider"].strip():
                target_listener.provider = req["provider"].strip()
            if isinstance(req.get("ephemeral"), bool):
                target_listener.ephemeral = req["ephemeral"]
            if isinstance(req.get("working_on"), str) and req["working_on"].strip():
                target_listener.working_on = req["working_on"].strip()[:160]
            connection.present += 1
            self._present_writers.setdefault(client, set()).add(writer)
            self.hearing.changed()
            self._schedule_live_actors_sync()
            try:
                writer.write(json.dumps({"value": "present"}).encode() + b"\n")
                await writer.drain()
                while await reader.read(1024):
                    pass  # held until the MCP server exits (its chat closed)
            finally:
                writers = self._present_writers.get(client)
                if writers is not None:
                    writers.discard(writer)
                    if not writers:
                        self._present_writers.pop(client, None)
                connection.present = max(0, connection.present - 1)
                self.hearing.changed()
                self._schedule_live_actors_sync()
        except (ValueError, ConnectionError, OSError):
            pass
        finally:
            writer.close()

    async def listen(self, reader, client, req) -> dict | None:
        """The next utterance for `client`; None after the timeout or once
        the caller hangs up (its end of the connection closes)."""
        if not isinstance(client, str):
            raise ValueError("listen needs a client")
        if not self.sessions:
            raise ValueError(NOT_RUNNING)
        timeout_s = req.get("timeout_s", 60)
        if not isinstance(timeout_s, (int, float)) or isinstance(timeout_s, bool):
            raise ValueError("invalid timeout_s")
        gone = asyncio.ensure_future(reader.read(1))
        try:
            heard = await self.hearing.next(
                client, req.get("name"), float(timeout_s), gone, background=req.get("background") is True
            )
            if heard is not None:
                heard["id"] = listener_id(client, clean_name(req.get("name")))  # who to give it back to
            return heard
        finally:
            gone.cancel()

    async def control(self, reader, writer, *, token=None):
        # Tracked so a brain shutdown can cancel it (cancel_control).
        task = asyncio.current_task()
        self._loop = asyncio.get_running_loop()
        self._control_tasks.add(task)
        client = heard = None
        try:
            try:
                async with asyncio.timeout(5):
                    line = await _read_control_line(reader)
                req = json.loads(line)
                if token is not None:  # Windows loopback port: anyone local can connect
                    presented = req.pop("token", None) if isinstance(req, dict) else None
                    if not isinstance(presented, str) or not hmac.compare_digest(presented, token):
                        raise ValueError("unauthorized")
                # Each MCP client names itself: its calls make it the most
                # recently active listener (hearing.py).
                client = req.pop("client", None)
                kind = req.pop("kind", None)
                where = wake.clean_where(req.pop("where", None))  # which chat it is, to wake it (wake.py)
                if client is not None:
                    self.hearing.touch(client, kind, where=where)
                if req.get("op") in ("status", "hello"):
                    bridge = self._screen_layer_bridge
                    result = {
                        "value": {
                            "ok": True,
                            "sessions": len(self.sessions),
                            "actors": len(self.actors),
                            "voice_gate_enabled": self.voice_gate_enabled,
                            "screen_layer_url": bridge.url if bridge is not None else "",
                            "screen_layer_ws_url": bridge.ws_url if bridge is not None else "",
                        }
                    }
                elif req.get("op") == "present":
                    await self.stay_present(reader, writer, client, req)
                    return
                elif req.get("op") == "listen":
                    result = {"value": (heard := await self.listen(reader, client, req))}
                elif req.get("op") == "mic":  # the one row a gesture writes: {"op": "mic", "state": "paused"|"open"}
                    for s in list(self.sessions):
                        await s.set_mic(req.get("state"), how=str(req.get("how") or client or "control")[:40])
                    result = {"value": "ok"}
                elif req.get("op") == "whoami":
                    if not isinstance(client, str):
                        raise ValueError("whoami needs a client")
                    result = {"value": self.hearing.whoami(client)}
                elif req.get("op") == "put":
                    put_req = {k: v for k, v in req.items() if k != "op"}
                    if not put_req.get("made_by"):
                        agent = self.hearing.agent_of(client) if client else None
                        put_req["made_by"] = (agent.name or agent.kind) if agent else (client or "person")
                    placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, put_req)
                    self.set_placed_items(next_items)
                    await self._sync_placed_to_bridge({**put_req, **placed})
                    if not str(placed.get("item_id") or "").startswith("tour:"):
                        await self.record_tour_signal("xdive:put")
                    result = {"value": {"placed": placed, "count": len(next_items)}}
                elif req.get("op") == "clear_placed":
                    filt = {k: v for k, v in req.items() if k != "op"}
                    prev_ids = {str(it.get("item_id") or "") for it in self.placed_items}
                    removed, next_items = await asyncio.to_thread(placed_items.clear_items, self.placed_items, filt)
                    self.set_placed_items(next_items)
                    kept_ids = {str(it.get("item_id") or "") for it in next_items}
                    for removed_id in prev_ids - kept_ids:
                        await self._remove_from_bridge(removed_id)
                    result = {"value": {"removed": removed, "count": len(next_items)}}
                elif req.get("op") == "list_placed":
                    filt = {k: v for k, v in req.items() if k != "op"}
                    items = await asyncio.to_thread(placed_items.list_items, self.placed_items, filt)
                    result = {"value": {"items": items}}
                elif req.get("op") == "set_actor_filter":
                    actor_ids = req.get("actor_ids")
                    if actor_ids is None:
                        self.actor_filter = None
                    else:
                        self.actor_filter = {
                            "actor_ids": list(actor_ids),
                            "include_unassigned": bool(req.get("include_unassigned", False)),
                        }
                    self.set_placed_items(self.placed_items)
                    await self.record_tour_signal("xdive:filter")
                    result = {"value": {"filter": self.actor_filter, "visible_count": len(self.visible_placed_items())}}
                elif req.get("op") == "get_actor_filter":
                    result = {"value": {"filter": self.actor_filter, "visible_count": len(self.visible_placed_items())}}
                elif req.get("op") == "proactive_suggest":
                    result = {"value": await self.handle_proactive_suggest(req)}
                elif req.get("op") == "proactive_decide":
                    result = {"value": await self.handle_proactive_decide(req)}
                elif req.get("op") == "decision_respond":
                    result = {"value": await self.handle_decision_respond(req, fallback_actor=client or "actor:local")}
                elif req.get("op") == "tour":
                    result = {"value": await self.handle_tour(req)}
                elif req.get("op") == "moment_tour_brief":
                    result = {"value": await self.handle_moment_tour_brief(req)}
                elif req.get("op") == "moment_tour_publish":
                    result = {"value": await self.handle_moment_tour_publish(req)}
                elif req.get("op") == "profile_get":
                    result = {"value": await self.handle_profile_get(req)}
                elif req.get("op") == "profiles_list":
                    result = {"value": await self.handle_profiles_list(req)}
                elif req.get("op") == "profile_select":
                    result = {"value": await self.handle_profile_select(req)}
                elif req.get("op") == "profile_create":
                    result = {"value": await self.handle_profile_create(req)}
                elif req.get("op") == "profile_rename":
                    result = {"value": await self.handle_profile_rename(req)}
                elif req.get("op") == "profile_voice_enroll":
                    result = {"value": await self.handle_profile_voice_enroll(req)}
                elif req.get("op") == "voice_gate_set":
                    result = {"value": await self.handle_voice_gate_set(req)}
                elif req.get("op") == "profile_set_calibration":
                    result = {"value": await self.handle_profile_set_calibration(req, fallback_kind=kind)}
                elif req.get("op") == "profile_set_gesture":
                    result = {"value": await self.handle_profile_set_gesture(req)}
                elif req.get("op") == "profile_returnable_setups":
                    result = {"value": await self.handle_profile_returnable_setups(req)}
                elif req.get("op") == "harnesses_list":
                    result = {"value": await self.handle_harnesses_list(req)}
                elif req.get("op") == "action_ladder_resolve":
                    result = {"value": await self.handle_action_ladder_resolve(req)}
                elif req.get("op") == "action_ladder_config":
                    result = {"value": await self.handle_action_ladder_config(req)}
                elif req.get("op") == "installed_harnesses":
                    result = {"value": await self.handle_installed_harnesses(req)}
                elif req.get("op") == "actor_open_in":
                    result = {"value": await self.handle_actor_open_in(req)}
                elif req.get("op") == "attach_all_harnesses":
                    result = {"value": await self.handle_attach_all_harnesses(req)}
                elif req.get("op") == "invite_chat_line":
                    result = {"value": await self.handle_invite_chat_line(req)}
                elif req.get("op") == "actor_leave":
                    result = {"value": await self.handle_actor_leave(req)}
                elif req.get("op") == "actors_live":
                    result = {"value": await self.handle_actors_live(req)}
                elif req.get("op") == "actor_steer":
                    result = {"value": await self.handle_actor_steer(req, default_from=client or "person")}
                elif req.get("op") == "set_targeted_actors":
                    result = {"value": await self.handle_set_targeted_actors(req)}
                elif req.get("op") == "get_targeted_actors":
                    result = {"value": await self.handle_get_targeted_actors(req)}
                elif req.get("op") == "byo_models_list":
                    result = {"value": await self.handle_byo_models_list(req)}
                elif req.get("op") == "byo_models_save":
                    result = {"value": await self.handle_byo_models_save(req)}
                elif req.get("op") == "byo_models_remove":
                    result = {"value": await self.handle_byo_models_remove(req)}
                elif req.get("op") == "trigger":
                    out = await self.handle_trigger(req, client or "person")
                    await self.record_tour_signal("xdive:trigger")
                    result = {"value": out}
                elif req.get("op") == "worker_busy":
                    chat_id = str(req.get("chat") or req.get("session_id") or client or "").strip()
                    if not chat_id:
                        raise ValueError("worker_busy requires chat or client")
                    busy_flag = bool(req.get("busy", True))
                    snap = wake.set_worker_busy(chat_id, busy_flag)
                    result = {"value": {"ok": True, "mailbox": snap}}
                elif req.get("op") == "worker_idle":
                    chat_id = str(req.get("chat") or req.get("session_id") or client or "").strip()
                    if not chat_id:
                        raise ValueError("worker_idle requires chat or client")
                    flushed_err = await wake.mark_worker_idle(chat_id)
                    result = {"value": {"ok": flushed_err is None, "error": flushed_err, "mailbox": wake.mailbox_state(chat_id)}}
                elif req.get("op") == "wake_status":
                    chat_id = req.get("chat") if isinstance(req.get("chat"), str) and req["chat"].strip() else None
                    result = {
                        "value": {
                            "ok": True,
                            "mailbox": wake.mailbox_state(chat_id),
                            "active_spawns": wake.active_spawns(include_finished=bool(req.get("include_finished", True))),
                            "open_sessions": self.open_session_rows(),
                        }
                    }
                elif req.get("op") == "space_layer_grant":
                    result = {"value": space_layers.space_layer_grant(self.space_layer_store(), req)}
                elif req.get("op") == "space_layer_revoke":
                    result = {"value": space_layers.space_layer_revoke(self.space_layer_store(), req)}
                elif req.get("op") == "space_layer_publish":
                    pub_res = space_layers.space_layer_publish(self.space_layer_store(), req)
                    item_row = pub_res.get("item") if isinstance(pub_res, dict) else None
                    if (
                        isinstance(item_row, dict)
                        and item_row.get("kind") == "cursor"
                        and self.lead_mode_state.get("enabled")
                        and item_row.get("actor_id") == self.lead_mode_state.get("leader_actor_id")
                    ):
                        payload = item_row.get("payload") if isinstance(item_row.get("payload"), dict) else {}
                        if payload.get("x") is not None and payload.get("y") is not None:
                            self.lead_mode_state = space_layers.normalize_lead_mode(
                                {
                                    "enabled": True,
                                    "leader_actor_id": item_row["actor_id"],
                                    "space_id": item_row.get("space_id"),
                                    "x": payload["x"],
                                    "y": payload["y"],
                                    "now": item_row.get("updated_at"),
                                },
                                current=self.lead_mode_state,
                            )
                            await self._broadcast_lead_mode()
                    result = {"value": pub_res}
                elif req.get("op") == "lead_mode":
                    self.lead_mode_state = space_layers.normalize_lead_mode(req, current=self.lead_mode_state)
                    await self._broadcast_lead_mode()
                    result = {"value": {"ok": True, **self.lead_mode_state}}
                elif req.get("op") == "space_layer_sync":
                    result = {"value": space_layers.space_layer_sync(self.space_layer_store(), req)}
                elif req.get("op") == "space_layer_filter":
                    store = None if req.get("items") is not None else self.space_layer_store()
                    result = {"value": space_layers.space_layer_filter(store, req)}
                elif req.get("op") == "gesture_bindings_resolve":
                    result = {"value": space_layers.gesture_bindings_resolve(self.gesture_bindings(), req)}
                elif req.get("op") in (
                    "layer_set_opacity",
                    "layer_select",
                    "layer_merge",
                    "layer_flatten",
                    "layer_group",
                    "layer_duplicate",
                    "layer_reorder",
                    "layer_view_all",
                    "layer_set_look",
                ):
                    la, _, sr_store = self._layer_algebra_and_replay()
                    result = {"value": la.dispatch_layer_op(self.space_layer_store(), req["op"], req, replay_store=sr_store)}
                elif req.get("op") in ("session_save", "session_list", "session_replay"):
                    _, sr, sr_store = self._layer_algebra_and_replay()
                    result = {"value": sr.dispatch_session_op(sr_store, req["op"], req, space_store=self.space_layer_store())}
                elif req.get("op") == "surface_share":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().share, req)}
                elif req.get("op") == "surface_publish":
                    pub_req = {**req, "kind": req.get("surface_kind") or kind or "display"}
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().publish_surface, pub_req)}
                elif req.get("op") == "surface_join":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().join_link, req)}
                elif req.get("op") == "surface_list":
                    result = {"value": self.shared_surface_session().list_state()}
                elif req.get("op") == "surface_draw":
                    draw_req = {**req, "kind": req.get("draw_kind") or kind or ""}
                    translated = await asyncio.to_thread(self.shared_surface_session().translate_overlay, draw_req)
                    dispatched_act = False
                    if translated.get("draw_lines") and len(self.sessions) == 1:
                        await next(iter(self.sessions)).call(
                            op="act",
                            lines=translated["draw_lines"],
                            by=translated.get("actor_id"),
                        )
                        dispatched_act = True
                    result = {"value": {**translated, "dispatched_act": dispatched_act}}
                elif req.get("op") == "surface_stop":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().stop)}
                elif req.get("op") == "share_grant":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().grant_access, req)}
                elif req.get("op") == "share_revoke":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().revoke_access, req)}
                elif req.get("op") == "share_access":
                    result = {"value": await asyncio.to_thread(self.shared_surface_session().grants.access, grant=req["grant"])}
                elif req.get("op") == "share_list":
                    result = {"value": {"grants": await asyncio.to_thread(self.shared_surface_session().grants.list_grants)}}
                elif req.get("op") in (
                    "party_status",
                    "party_set_mode",
                    "party_knock",
                    "party_respond",
                    "roster_list",
                    "roster_upsert",
                    "drop_send",
                    "drop_list",
                    "drop_ack",
                ):
                    result = {"value": self._handle_party_or_drop_op(req, client=client, kind=kind)}
                elif req.get("op") == "profile_resolve":
                    result = {"value": self._handle_profile_resolve(req)}
                elif req.get("op") == "act" and isinstance(req.get("lines"), list) and req["lines"] and all(
                    isinstance(ln, str) and (ln.strip().split(None, 1)[0].lower() in marks_adapter.ALL_DRAW_VERBS or ln.strip().split(None, 1)[0].lower() in ("clear", "undo"))
                    for ln in req["lines"] if isinstance(ln, str) and ln.strip()
                ) and not self.sessions:
                    agent = self.hearing.agent_of(client) if client else None
                    made_by = str(req.get("by") or ((agent.name or agent.kind) if agent else None) or client or "actor:xdive")
                    ops = await self.screen_layer_bridge().apply_act_draw_lines_and_broadcast(
                        req["lines"],
                        made_by=made_by,
                        layer_path=req.get("layer_path"),
                    )
                    result = {"value": {"ok": True, "operations": ops}}
                elif not self.sessions:
                    result = {"offline": True}
                elif len(self.sessions) > 1:
                    raise ValueError("connect only one app for MCP control")
                else:
                    # The voice the app set for this agent's name wins over the one
                    # its MCP server was started with (XDIVE_VOICE).
                    if req.get("op") in ("act", "run_task"):
                        if voice := self.hearing.voice_for(client):
                            req["voice"] = voice
                        # Whose lines these are, for the conversation rows (conversation.py).
                        agent = self.hearing.agent_of(client) if client else None
                        req["by"] = (agent.name or agent.kind) if agent else None
                        if req.get("op") == "act" and isinstance(req.get("lines"), list) and self._screen_layer_bridge is not None:
                            draw_lines = [
                                ln for ln in req["lines"]
                                if isinstance(ln, str) and ln.strip() and (
                                    ln.strip().split(None, 1)[0].lower() in marks_adapter.ALL_DRAW_VERBS
                                    or ln.strip().split(None, 1)[0].lower() in ("clear", "undo")
                                )
                            ]
                            if draw_lines:
                                await self._screen_layer_bridge.apply_act_draw_lines_and_broadcast(
                                    draw_lines,
                                    made_by=str(req.get("by") or client or "actor:xdive"),
                                    layer_path=req.get("layer_path"),
                                )
                    result = {"value": await next(iter(self.sessions)).call(**req)}
            except (ValueError, PermissionError) as exc:
                result = {"error": str(exc)}
            except Exception as exc:
                log(f"control request {req.get('op')!r} failed: {type(exc).__name__}: {exc}")
                result = {"error": f"control request failed ({type(exc).__name__}: {exc})"}
            try:
                writer.write(json.dumps(result).encode() + b"\n")
                await writer.drain()
            except (ConnectionError, OSError):
                if heard is not None:
                    self.hearing.give_back(heard.pop("id"), heard)  # never lost to a caller that hung up
        finally:
            # Also on cancellation, which propagates: nothing is answered then.
            self._control_tasks.discard(task)
            writer.close()

    async def cancel_control(self) -> None:
        """Brain shutdown: cancel the control requests still running and wait
        for them to end. Without this, closing the control server waits for
        each one (Python 3.12 waits for open connections), so a request that
        waits on the app (observe before the first frame) held the shutdown
        for seconds before the app sessions closed (public #974)."""
        tasks = [t for t in self._control_tasks if t is not asyncio.current_task() and not t.done()]
        for t in tasks:
            t.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if self._shared_surface is not None:
            self._shared_surface.stop()


class _WindowsControl:
    """Loopback control server plus its endpoint file, removed on exit."""

    def __init__(self, server, path):
        self.server = server
        self.path = path

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        self.path.unlink(missing_ok=True)
        self.server.close()
        await self.server.wait_closed()
        return False


async def _start_windows_control(hub, path):
    token = secrets.token_hex(32)
    server = await asyncio.start_server(
        lambda r, w: hub.control(r, w, token=token), "127.0.0.1", 0, limit=_CONTROL_MAX_LINE_BYTES
    )
    path = Path(path)
    tmp = None
    try:
        fd, name = tempfile.mkstemp(dir=str(path.parent), prefix=path.name + ".", suffix=".tmp")
        tmp = Path(name)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"port": server.sockets[0].getsockname()[1], "token": token}))
        os.replace(tmp, path)
    except BaseException:
        if tmp is not None:
            tmp.unlink(missing_ok=True)
        server.close()
        await server.wait_closed()
        raise
    return _WindowsControl(server, path)


class _ProbeFilter(logging.Filter):
    """Drop websockets' "opening handshake failed" traceback when the peer was
    only checking the port: the macOS app connects and closes to see whether a
    brain is listening, and plain HTTP clients send `Connection: close`. Any
    other handshake failure keeps its traceback."""

    def filter(self, record: logging.LogRecord) -> bool:
        if record.getMessage() != "opening handshake failed" or not record.exc_info:
            return True
        exc = record.exc_info[1]
        probe = isinstance(exc, InvalidUpgrade) or (
            isinstance(exc, InvalidMessage) and isinstance(exc.__cause__, EOFError)
        )
        return not probe


def ws_logger() -> logging.Logger:
    log = logging.getLogger("xdive.server.ws")
    if not any(isinstance(f, _ProbeFilter) for f in log.filters):
        log.addFilter(_ProbeFilter())
    return log


async def serve(host, port, cfg):
    hub = Hub(cfg, owner_token=take_owner_token())
    path = socket_path(port)
    bridge = hub.screen_layer_bridge()
    async with listen(hub.websocket, host, port, max_size=8 << 20, origins=[None], logger=ws_logger()):
        try:
            await bridge.start()
        except Exception as exc:
            log(f"screen-layer bridge start skipped: {exc}")
        if sys.platform == "win32":
            control = await _start_windows_control(hub, path)
        else:
            control = await asyncio.start_unix_server(hub.control, path, limit=_CONTROL_MAX_LINE_BYTES)
        async with control:
            refresh = asyncio.create_task(hub.refresh_actors_forever())
            try:
                await hub.sweep_agents()
            finally:
                refresh.cancel()
                await bridge.stop()
                # Before the control server closes: it would wait for them.
                await hub.cancel_control()
