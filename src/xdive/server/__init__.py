"""WebSocket sessions and an owner-only local control channel.

POSIX uses a unix socket in ~/.xdive (0700). Windows has no asyncio unix
server, so there the control channel is a loopback TCP port; its port and a
random per-run token go to ~/.xdive/control-<port>.json, protected by the
user profile's ACLs, and every request must carry that token.
"""

import asyncio
import base64
import functools
import itertools
import json
import logging
import os
import struct
import sys
from contextlib import suppress
from pathlib import Path

from websockets.asyncio.server import serve as listen
from websockets.exceptions import ConnectionClosed, InvalidMessage, InvalidUpgrade

from .._budag import rust_daemon_op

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
    uid = os.getuid() if hasattr(os, "getuid") else None
    try:
        return Path(rust_daemon_op("hub_socket_path", home=str(Path.home()), port=int(port), is_win32=(sys.platform == "win32"), uid=uid)["path"])
    except ValueError as exc:
        raise PermissionError(str(exc)) from None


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
    return str(rust_daemon_op("hub_owner_proof", token=token, role=role.decode(), nonce=nonce)["proof"])


def _valid_nonce(nonce) -> bool:
    return bool(isinstance(nonce, str) and rust_daemon_op("hub_valid_nonce", nonce=nonce)["valid"])


# Task ids stay numeric and fit a JSON safe integer; Rust `hub_control.rs` allocates
# process-unique 100k blocks < 2**53 (public #1159). Optional test overrides preserved.
_PROCESS_TASK_BASE: int | None = None
_HUB_TASK_BLOCKS: object | None = None


def _task_id_start() -> int:
    if _PROCESS_TASK_BASE is not None and _HUB_TASK_BLOCKS is not None:
        return _PROCESS_TASK_BASE + next(_HUB_TASK_BLOCKS) * 100_000 + 1
    return int(rust_daemon_op("hub_next_task_id_block")["start"])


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
        _home = str(Path.home())
        _agy_roots = rust_daemon_op("hub_split_env_paths", raw=os.environ.get("XDIVE_ANTIGRAVITY_ROOTS"), pathsep=os.pathsep, home=_home)["paths"]
        _t3_roots = rust_daemon_op("hub_split_env_paths", raw=os.environ.get("XDIVE_T3_THREADS_ROOTS"), pathsep=os.pathsep, home=_home)["paths"]
        self.live_actors: LiveActorRegistry = (
            live_actor_registry
            if live_actor_registry is not None
            else LiveActorRegistry(
                hearing=self.hearing,
                active_wakes=self._active_wakes,
                antigravity_roots=[Path(p) for p in _agy_roots] if _agy_roots is not None else None,
                t3_roots=[Path(p) for p in _t3_roots] if _t3_roots is not None else None,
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
        keys = list(rust_daemon_op("hub_bridge_hook_keys", catalog=wake.load_harness_catalog())["keys"])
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
        actor_meta = {k: getattr(actor, k, None) for k in ("client_id", "id", "name", "harness_id", "provider")}
        pre = rust_daemon_op(
            "hub_bridge_dispatch_receipt",
            actor=actor_meta,
            route=route if isinstance(route, dict) else None,
            busy_now=False,
            has_wake_cmd=argv is not None,
            has_steer_cmd=steer_argv is not None,
            has_spawn_cmd=False,
        )
        chat_key, harness = str(pre["chat"]), pre.get("harness")
        busy_now = chat_key in self._active_wakes or wake.is_busy(chat_key)
        has_spawn = not busy_now and argv is None and bool(wake.spawn_command(project=getattr(actor, "cwd", None), harness=harness))
        scheduled = self._schedule_coro(self._dispatch_non_socket_actor(actor, envelope, where, argv, steer_argv, route, chat_key))
        out = rust_daemon_op(
            "hub_bridge_dispatch_receipt",
            actor=actor_meta,
            route=route if isinstance(route, dict) else None,
            busy_now=busy_now,
            has_wake_cmd=argv is not None,
            has_steer_cmd=steer_argv is not None,
            has_spawn_cmd=has_spawn,
            scheduled=scheduled,
        )
        out.pop("ok", None)
        return dict(out)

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
        prep = rust_daemon_op(
            "hub_prepare_non_socket_dispatch",
            actor={"name": getattr(actor, "name", None), "harness_id": getattr(actor, "harness_id", None), "provider": getattr(actor, "provider", None)},
            envelope=envelope,
            route=route if isinstance(route, dict) else None,
            chat_key=chat_key,
            now_iso=self.hearing.now().isoformat(timespec="seconds"),
        )["spec"]
        name, text, title, harness, heard = prep["name"], prep["text"], prep["title"], prep["harness"], prep["heard"]
        is_actor_busy = chat_key in self._active_wakes or wake.is_busy(chat_key)
        if not is_actor_busy and where:
            is_actor_busy = await wake.probe_busy(where, chat=chat_key)

        if is_actor_busy:
            sessions = list(
                rust_daemon_op(
                    "hub_busy_session_patch",
                    sessions=self.open_session_rows(),
                    session_id=chat_key,
                    actor_name=name,
                    supports_steer=steer_argv is not None,
                    harness=harness,
                    append_if_missing=True,
                )["sessions"]
            )
            try:
                plan = await asyncio.to_thread(
                    flow_dispatch.decide_dispatch,
                    {"by": prep["from_actor"], "modality": prep["modality"], "text": text, "prefer_steer": steer_argv is not None},
                    sessions,
                )
            except Exception:
                plan = None
            busy_plan = rust_daemon_op("hub_plan_busy_dispatch", plan=plan, name=name, text=text, has_steer_cmd=steer_argv is not None, worker_suffix=True, route=route if isinstance(route, dict) else None)
            if busy_plan["decision"] == "steer" and steer_argv is not None:
                words = await asyncio.to_thread(self._wake_message, heard, name)
                await self._run_wake_cmd(argv or steer_argv, words, chat_key, steer_argv=steer_argv, route=route)
                return
            if busy_plan["decision"] == "spawn":
                spawn_argv = wake.spawn_command(project=getattr(actor, "cwd", None), title=title, harness=harness) or wake.spawn_command(project=getattr(actor, "cwd", None), title=title)
                if spawn_argv is not None:
                    spawn_actor = str(busy_plan["spawn_actor"])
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

        spawn_argv = wake.spawn_command(project=getattr(actor, "cwd", None), title=title, harness=harness)
        if spawn_argv is not None:
            words = await asyncio.to_thread(self._wake_message, heard, name)
            if wake.spawn is not wake._ORIGINAL_SPAWN:
                await wake.spawn(spawn_argv, words)
            else:
                await wake.spawn_async(spawn_argv, words, actor=chat_key, harness=harness)

    @classmethod
    def _is_anonymous_mcp_transport_row(cls, row: dict) -> bool:
        return bool(rust_daemon_op("hub_is_anon_mcp_row", row=row)["anonymous"])

    @classmethod
    def _ensure_on_call(cls, rows: list[dict]) -> list[dict]:
        return list(rust_daemon_op("hub_ensure_on_call", rows=rows)["rows"])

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
        args = rust_daemon_op("hub_normalize_handler_args", handler="actors_live", req=req)["args"]
        if args["refresh"]:
            await asyncio.to_thread(self.live_actors.refresh)
        if args["publish"]:
            seen = self._ensure_on_call(self.live_actors.to_actor_seen_rows())
            if seen or self._live_actors_published:
                self._live_actors_published = True
                self.fan_rows = self.live_actors.to_fan_rows()
                self.set_actors(seen)
        raw_actors = self.live_actors.to_live_dicts(
            provider=args["provider"],
            ephemeral=args["ephemeral"],
            include_dissolving=args["include_dissolving"],
        )
        return dict(rust_daemon_op("hub_actors_live_summary", rows=raw_actors))

    async def handle_attach_all_harnesses(self, req: dict) -> dict:
        """Control socket op `attach_all_harnesses`: idempotently register xdive MCP across local harnesses."""
        args = rust_daemon_op("hub_normalize_handler_args", handler="attach_all_harnesses", req=req)["args"]
        return await asyncio.to_thread(
            harness_attach.attach_all_harnesses,
            home=Path(args["home"]).expanduser() if args["home"] else None,
            dry_run=args["dry_run"],
            harnesses=args["harnesses"],
        )

    async def handle_invite_chat_line(self, req: dict) -> dict:
        """Control socket op `invite_chat_line`: 1-line prompt to drop into any chat to join the live call."""
        port = int(rust_daemon_op("hub_resolve_invite_port", port=req.get("port"), env_port=os.getenv("XDIVE_PORT", "8765"))["port"])
        return harness_attach.invite_chat_payload(port=port)

    async def handle_actor_leave(self, req: dict) -> dict:
        """Control socket op `actor_leave`: cleanly remove a socket-connected actor from the live call."""
        target = str(req.get("actor_id") or req.get("client_id") or req.get("name") or "").strip()
        actor = self.live_actors.resolve_actor(target) if target else None
        ids = rust_daemon_op(
            "hub_actor_leave_ids",
            target=target,
            resolved_client_id=actor.client_id if actor is not None else None,
            listener_keys=list(self.hearing.listeners.keys()),
        )
        removed: list[str] = []
        for lid in ids["matching_listener_ids"]:
            listener = self.hearing.listeners.pop(lid, None)
            if listener is not None:
                listener.present = 0
                listener.wake.set()
                removed.append(lid)
        for cid in ids["client_ids"]:
            for w in list(self._present_writers.pop(cid, ())):
                with suppress(Exception):
                    w.close()
        if removed:
            self.hearing.changed()
            await self.sync_live_actors(publish=True)
        return {"ok": True, "removed": removed, "left": bool(removed)}

    async def _resolve_harness_actor_spec(self, req: dict, *, require_open_in: bool) -> dict:
        actor_id = str(req.get("actor_id") or "").strip() if isinstance(req.get("actor_id"), str) else ""
        resolved_dict = None
        if actor_id:
            resolved = self.live_actors.resolve_actor(actor_id)
            if resolved is None and require_open_in:
                await asyncio.to_thread(self.live_actors.refresh)
                resolved = self.live_actors.resolve_actor(actor_id)
            if resolved is not None:
                resolved_dict = resolved.to_live_dict()
        return dict(
            rust_daemon_op(
                "hub_normalize_harness_actor_req",
                req=req,
                resolved_actor=resolved_dict,
                require_open_in=require_open_in,
            )["spec"]
        )

    async def handle_installed_harnesses(self, req: dict) -> dict:
        """Control socket op `installed_harnesses`: ONLY harnesses actually installed on this Mac."""
        spec = await self._resolve_harness_actor_spec(req, require_open_in=False)
        return await asyncio.to_thread(
            harness_attach.list_installed_harnesses,
            apps_dirs=[Path(d) for d in spec["apps_dirs"]] if spec["apps_dirs"] is not None else None,
            path_env=spec["path_env"],
            home=Path(spec["home"]).expanduser() if spec["home"] else None,
            actor=spec["actor"],
        )

    async def handle_actor_open_in(self, req: dict) -> dict:
        """Control socket op `actor_open_in`: open/focus an actor session in an installed harness app or terminal."""
        spec = await self._resolve_harness_actor_spec(req, require_open_in=True)
        return await asyncio.to_thread(
            harness_attach.open_actor_in_harness,
            spec["actor"],
            spec["harness_id"],
            apps_dirs=[Path(d) for d in spec["apps_dirs"]] if spec["apps_dirs"] is not None else None,
            path_env=spec["path_env"],
            home=Path(spec["home"]).expanduser() if spec["home"] else None,
            dry_run=bool(spec["dry_run"]),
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
        raw_ids = req.get("targeted_actor_ids") if "targeted_actor_ids" in req else req.get("actor_ids")
        rust_daemon_op("hub_targeted_actors_payload", targeted_actor_ids=raw_ids)
        targeted = self.set_targeted_actor_ids(raw_ids)
        return dict(rust_daemon_op("hub_targeted_actors_payload", targeted_actor_ids=targeted))

    async def handle_get_targeted_actors(self, _req: dict) -> dict:
        """Control socket op `get_targeted_actors`: read current multi-target selection (`[]` = ALL)."""
        return dict(rust_daemon_op("hub_targeted_actors_payload", targeted_actor_ids=list(self.targeted_actor_ids)))

    async def handle_actor_steer(self, req: dict, *, default_from: str = "person") -> dict:
        """Control socket op `actor_steer`: steer 1 or N unified live actors via voice, text, or gesture."""
        self._loop = asyncio.get_running_loop()
        spec = rust_daemon_op("hub_normalize_actor_steer", req=req, default_from=default_from)["spec"]
        if spec["multi"]:
            receipts = await asyncio.to_thread(
                self.live_actors.steer_actors,
                spec["actor_ids"],
                spec["text"],
                modality=spec["modality"],
                from_actor=spec["from_actor"],
                gesture=spec["gesture"],
                invoke_bridge=spec["invoke_bridge"],
            )
            return {"ok": True, "receipts": receipts, "count": len(receipts), "actor_ids": [r["actor_id"] for r in receipts]}
        return await asyncio.to_thread(
            self.live_actors.steer_actor,
            spec["actor_id"],
            spec["text"],
            modality=spec["modality"],
            from_actor=spec["from_actor"],
            gesture=spec["gesture"],
            invoke_bridge=spec["invoke_bridge"],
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
        prep = rust_daemon_op("hub_drop_send_prepare", req=req, client=client, kind=kind)
        op_req = prep["op_req"]
        if not prep["is_drop_send"]:
            return sa_mod.dispatch_op(op, op_req, party_store=pstore, drop_store=dstore, default_actor=client)

        sender = str(prep["sender"])
        target = str(prep["target"])
        live_target = self.live_actors.resolve_actor(target) if target else None
        if prep["is_local_owner"] and live_target is not None:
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
            deliv = rust_daemon_op(
                "hub_drop_send_delivery",
                payload=op_req.get("payload"),
                drop_id=drop_dict.get("drop_id"),
                payload_kind=drop_dict.get("payload_kind"),
            )
            try:
                steering_receipt = self.live_actors.route_to_actor(
                    live_target,
                    str(deliv["delivery_text"]),
                    modality=str(deliv["modality"]),
                    from_actor=sender or "person",
                    gesture=deliv.get("drop_gesture"),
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

        args = rust_daemon_op("hub_normalize_handler_args", handler="profile_resolve", req=req, extra={"active_profile_id": self.active_profile_id})["args"]
        resolved = person_profile.resolve_profile(
            args["target"],
            overlays=args["overlays"],
            context=args["context"],
            store=self.profiles if self.profiles else None,
            now_dt=args["now_dt"],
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
        """Apply canonical actor surface filter via Rust `flow_dispatch.rs`."""
        return list(rust_daemon_op("hub_visible_placed_items", items=self.placed_items, actor_filter=self.actor_filter)["items"])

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
        """Current live listeners + active spawns shaped via Rust `flow_dispatch.rs`."""
        listeners = [
            {
                "client": l.client,
                "name": l.name,
                "kind": l.kind,
                "eligible": bool(l.present > 0 or l.waiting or wake.command(l.where) is not None),
                "busy": bool(l.client in self._active_wakes or wake.is_busy(l.client)),
                "supports_steer": bool(l.where and wake.steer_command(l.where) is not None),
                "harness": (route.get("harness_id") if isinstance((route := wake.route_for(l.where) if l.where else None), dict) else None),
            }
            for l in self.hearing.listeners.values()
        ]
        return list(rust_daemon_op("hub_open_session_rows", listeners=listeners, active_spawns=wake.active_spawns(include_finished=False))["rows"])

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
        vc = rust_daemon_op("tours_voice_control", spoken=spoken, has_active_tour=self.tour_state is not None, tours=tours.load_tours())["control"]
        if vc["action"] == "start":
            await self.handle_tour({"action": "start", "tour_id": vc["tour_id"], "demonstrate": True})
            return
        if vc["action"] == "advance":
            await self.handle_tour({"action": "advance", "demonstrate": True})
            return
        if vc["action"] == "stop":
            await self.handle_tour({"action": "stop"})
            return
        if vc["action"] == "signal":
            await self.record_tour_signal(vc["ref"])
        # Real live busy state: atomic mailbox + in-flight wake + DATA harness status probe (kills 50ms T3 blindspot).
        listener_busy = listener.client in self._active_wakes or wake.is_busy(listener.client)
        if not listener_busy and listener.where:
            listener_busy = await wake.probe_busy(listener.where, chat=listener.client, timeout_s=0.35)
        route = wake.route_for(listener.where) if listener.where else None
        steer_argv = wake.steer_command(listener.where) if listener.where else None
        if listener_busy:
            sessions = list(
                rust_daemon_op(
                    "hub_busy_session_patch",
                    sessions=self.open_session_rows(),
                    session_id=listener.client,
                    actor_name=name,
                    supports_steer=steer_argv is not None,
                    append_if_missing=False,
                )["sessions"]
            )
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
            busy_plan = rust_daemon_op("hub_plan_busy_dispatch", plan=plan, name=name, text=str(heard.get("text") or ""), has_steer_cmd=steer_argv is not None, worker_suffix=False, route=route if isinstance(route, dict) else None)
            if busy_plan["decision"] == "steer" and steer_argv is not None:
                words = await asyncio.to_thread(self._wake_message, heard, name)
                failed = await self._run_wake_cmd(argv, words, listener.client, steer_argv=steer_argv, route=route)
                if failed is None:
                    log(f"push to talk: steered busy {redact(name)} live")
                    return
                log(f"push to talk: live steer failed ({failed}); coalescing on {redact(name)}")
            if busy_plan["decision"] == "spawn":
                harness, stitle, actor = busy_plan.get("harness"), str(busy_plan["spawn_title"]), str(busy_plan["spawn_actor"])
                spawn_argv = wake.spawn_command(title=stitle, harness=harness) or wake.spawn_command(title=stitle)
                if spawn_argv is not None:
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
        built = rust_daemon_op("hub_build_trigger_request", req=req, default_by=default_by)
        trigger, options = built["trigger"], built["options"]
        plan = await asyncio.to_thread(flow_dispatch.decide_dispatch, trigger, self.open_session_rows(), options or None)
        if not plan.get("ok"):
            raise ValueError(plan.get("refused") or "trigger refused")
        woken: list[dict] = []
        steered: list[dict] = []
        spawned: list[dict] = []
        if not dry_run:
            now_iso = self.hearing.now().isoformat(timespec="seconds")
            spawn_jobs: list[tuple[dict, list[str], dict]] = []
            for item in rust_daemon_op("hub_prepare_trigger_batch", actions=plan.get("actions", []), trigger=trigger, now_iso=now_iso)["items"]:
                heard, title, decision = item["heard"], item["title"], item.get("decision")
                if decision == "wake" and item.get("session_id") in self.hearing.listeners:
                    target = self.hearing.listeners[item["session_id"]]
                    if (argv := wake.command(target.where)) is not None:
                        self._create_tracked_task(self._wake_chat(target, argv, heard, item.get("actor") or "you"))
                        woken.append({"session_id": target.client, "actor": item.get("actor")})
                elif decision == "steer" and item.get("session_id") in self.hearing.listeners:
                    target = self.hearing.listeners[item["session_id"]]
                    if (s_argv := wake.steer_command(target.where)) is not None:
                        self._create_tracked_task(self._wake_chat(target, wake.command(target.where) or s_argv, heard, item.get("actor") or "you"))
                        steered.append({"session_id": target.client, "actor": item.get("actor"), "reason": item.get("reason")})
                elif decision == "spawn":
                    spawn_argv = wake.spawn_command(project=project, title=title, harness=harness)
                    if spawn_argv is None:
                        raise ValueError("no spawn command configured in wake.json or agent-harnesses.json")
                    spawn_jobs.append((item, spawn_argv, heard))

            if spawn_jobs:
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
                    return {"spawn_id": handle.spawn_id, "thread_id": handle.thread_id or handle.spawn_id, "pid": handle.pid, "status": handle.status, "actor": actor_name, "reason": act_row.get("reason")}

                spawned = list(await asyncio.gather(*(_launch_one(a, av, h) for a, av, h in spawn_jobs)))
        return dict(rust_daemon_op("hub_build_trigger_response", modality=plan.get("modality"), actions=plan.get("actions", []), woken=woken, spawned=spawned, steered=steered)["response"])

    async def handle_proactive_suggest(self, req: dict) -> dict:
        """PAI 1.5 proactive next-step observation -> canonical suggestion card (approval-gated, never auto-executes)."""
        norm = rust_daemon_op("hub_normalize_proactive_observation", req=req)["result"]
        obs, options = norm["observation"], norm["options"]
        out = await asyncio.to_thread(proactive.propose_next_step, obs, options)
        suggestion = out.get("suggestion")
        placed = None
        if isinstance(suggestion, dict) and suggestion.get("suggestion_id"):
            sid = str(suggestion["suggestion_id"])
            self.pending_suggestions[sid] = suggestion
            built = rust_daemon_op("hub_proactive_build_card", req=req, observation=obs, suggestion=suggestion)
            placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, built["card_req"])
            self.set_placed_items(next_items)
            await self._sync_placed_to_bridge({**placed, **built["bridge_extra"]})
        return {"ok": True, "suggestion": suggestion, "placed": placed, "redacted": out.get("redacted")}

    async def handle_proactive_decide(self, req: dict) -> dict:
        """Architectural human-approval gate for PAI 1.5 suggestions (approve -> optional dispatch, dismiss -> clear)."""
        raw_sid = str(req.get("suggestion_id") or "").strip()
        prep = rust_daemon_op("hub_proactive_decide_validate", req=req, has_pending=bool(raw_sid in self.pending_suggestions))
        sid, decision, actor, modality = prep["sid"], prep["decision"], prep["actor"], prep["modality"]
        bridge_res = None
        if self._screen_layer_bridge is not None and (
            sid in self._screen_layer_bridge._decisions
            or any(d.get("item_id") == f"proactive:{sid}" for d in self._screen_layer_bridge._decisions.values())
        ):
            bridge_res = self._screen_layer_bridge.decision_respond(sid, decision, modality=modality, actor=actor)
            if bridge_res.get("item") is not None:
                await self._screen_layer_bridge.broadcast({"type": "item:put", "item": bridge_res["item"]})
            await self._screen_layer_bridge.broadcast(rust_daemon_op("hub_normalize_handler_args", handler="decision_resolved_event", req=bridge_res)["event"])
        if decision == "jump_to_worker":
            return {"ok": True, "decision": decision, "verdict": None, "dispatched": None, "bridge": bridge_res}
        suggestion = self.pending_suggestions.pop(sid)
        verdict = await asyncio.to_thread(proactive.decide_suggestion, suggestion, prep["canonical_verdict"], actor)
        _, next_items = await asyncio.to_thread(
            placed_items.clear_items, self.placed_items, {"item_id": f"proactive:{sid}"}
        )
        self.set_placed_items(next_items)
        dispatched = None
        if verdict.get("execute") and bool(req.get("execute", False)):
            act_info = rust_daemon_op("hub_extract_proactive_action", verdict=verdict, suggestion=suggestion, modality=modality)["result"]
            if act_info["action_text"]:
                dispatched = await self.handle_trigger(
                    {"modality": act_info["modality"], "text": act_info["action_text"], "dry_run": bool(req.get("dry_run"))},
                    actor,
                )
        await self.record_tour_signal("xdive:proactive_decided")
        return {"ok": True, "decision": decision, "verdict": verdict, "dispatched": dispatched, "bridge": bridge_res}

    async def handle_decision_respond(self, req: dict, *, fallback_actor: str = "actor:local") -> dict:
        """Modality-agnostic decision response handler over control socket / voice / gesture / keyboard / click."""
        spec = rust_daemon_op("hub_normalize_decision_respond", req=req, fallback_actor=fallback_actor)["spec"]
        decision_id = spec["decision_id"]
        bridge = self.screen_layer_bridge()
        res = bridge.decision_respond(
            decision_id,
            spec["choice_id"],
            modality=spec["modality"],
            actor=spec["actor"],
            metadata=spec["metadata"],
        )
        if res.get("item") is not None:
            await bridge.broadcast({"type": "item:put", "item": res["item"]})
        await bridge.broadcast(rust_daemon_op("hub_normalize_handler_args", handler="decision_resolved_event", req=res)["event"])
        if decision_id in self.pending_suggestions and res["choice_kind"] in ("approve", "always_auto_run", "dismiss"):
            self.pending_suggestions.pop(decision_id, None)
            _, next_items = await asyncio.to_thread(placed_items.clear_items, self.placed_items, {"item_id": f"proactive:{decision_id}"})
            self.set_placed_items(next_items)
        return res

    async def _render_tour_card(
        self, tour: dict, step: dict | None, cursor: dict, demo_note: str | None = None
    ) -> dict | None:
        built = rust_daemon_op("tours_render_card_req", tour=tour, step=step, cursor=cursor, demo_note=demo_note)
        if built["clear"]:
            _, next_items = await asyncio.to_thread(
                placed_items.clear_items, self.placed_items, {"item_id": "tour:active"}
            )
            self.set_placed_items(next_items)
            return None
        placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, built["card_req"])
        self.set_placed_items(next_items)
        return placed

    async def _run_tour_demo(self, step: dict) -> dict | None:
        plan = rust_daemon_op("tours_demo_plan", step=step)["plan"]
        action = plan["action"]
        if action == "put_demo_note":
            placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, plan["put_req"])
            self.set_placed_items(next_items)
            return {"kind": plan["kind"], "placed": placed}
        if action == "dry_run_parallel_trigger":
            res = await self.handle_trigger(plan["trigger_req"], plan["default_by"])
            return {"kind": plan["kind"], "actions": res.get("actions", [])}
        if action == "proactive_demo_card":
            sid = plan["suggestion_id"]
            self.pending_suggestions[sid] = plan["suggestion"]
            placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, plan["put_req"])
            self.set_placed_items(next_items)
            await self._sync_placed_to_bridge({**placed, "decision_id": sid})
            return {"kind": plan["kind"], "suggestion_id": sid, "placed": placed}
        return None

    def all_tours(self) -> list[dict]:
        """Return static DATA tours merged with AI-published returnable moment tours."""
        return list(rust_daemon_op("tours_merge", static_tours=tours.load_tours(), dynamic_tours=self.dynamic_tours)["tours"])

    def get_tour(self, tour_id: str | None = None) -> dict:
        return dict(rust_daemon_op("tours_get", tours=self.all_tours(), tour_id=tour_id)["tour"])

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
        return str(rust_daemon_op("hub_profile_slug", profile=profile)["slug"])

    def _run_profile_state_op(self, action: str, req: dict, *, fallback_kind: str | None = None) -> dict:
        out = rust_daemon_op(
            "hub_profile_state_op",
            action=action,
            profiles=self.profiles,
            active_profile_id=self.active_profile_id,
            req=req,
            fallback_kind=fallback_kind,
            read_data_dir=profiles_and_moment_tours._read_data_dir(profiles_and_moment_tours._PERSON_PROFILE_REL),
        )
        if out.get("changed"):
            self.profiles = dict(out["profiles"])
            self.active_profile_id = out["active_profile_id"]
            self._persist_profiles()
        return dict(out["response"])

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
            me_rec = next(iter(voice_gate.read_voice_prints(self.voice_prints_path).values()), None)
        seed = rust_daemon_op("hub_profile_default_seed_spec", me_rec=me_rec)
        display_name, actor_id, samples_count = str(seed["display_name"]), str(seed["actor_id"]), int(seed["samples_count"])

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
        return rust_daemon_op(
            "profile_summarize",
            profile=profile,
            voice_prints=voice_prints,
            face_prints=face_prints,
            active_profile_id=self.active_profile_id,
            voice_gate_enabled=self.voice_gate_enabled,
        )["summary"]

    async def handle_profiles_list(self, req: dict) -> dict:
        active = await self._ensure_default_profile()
        return dict(
            rust_daemon_op(
                "hub_profiles_list_summary",
                profiles=list(self.profiles.values()),
                active_profile_id=str(active["actor_id"]),
                voice_gate_enabled=self.voice_gate_enabled,
                voice_prints=voice_gate.read_voice_prints(self.voice_prints_path),
                face_prints=voice_gate.read_face_prints(self.voice_prints_path),
            )
        )

    async def handle_profile_select(self, req: dict) -> dict:
        await self._ensure_default_profile()
        return await asyncio.to_thread(self._run_profile_state_op, "select", req)

    async def handle_profile_create(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_profile_state_op, "create", req)

    async def handle_profile_rename(self, req: dict) -> dict:
        await self._ensure_default_profile()
        return await asyncio.to_thread(self._run_profile_state_op, "rename", req)

    async def handle_profile_voice_enroll(self, req: dict) -> dict:
        profile = await self._ensure_default_profile()
        req_actor_id = req.get("actor_id") or req.get("id")
        if req_actor_id and str(req_actor_id) in self.profiles:
            profile = self.profiles[str(req_actor_id)]
        spec = rust_daemon_op(
            "hub_normalize_profile_voice_enroll",
            req=req,
            profile_display_name=str(profile.get("display_name") or ""),
            brain_rate=int(voice_gate.BRAIN_RATE),
        )["spec"]
        try:
            audio_bytes = base64.b64decode(spec["encoded"])
        except Exception as exc:
            raise ValueError(f"invalid base64 audio payload: {exc}") from exc

        enrolled = await asyncio.to_thread(
            voice_gate.enroll_voice_sample,
            spec["name"],
            audio_bytes,
            consent=spec["consent"],
            me=spec["me"],
            sample_rate=spec["sample_rate"],
            prints_path=self.voice_prints_path,
            embed_fn=self._voice_embed_fn,
        )
        try:
            updated = await asyncio.to_thread(
                profiles_and_moment_tours.update_calibration,
                profile,
                "voice_signature",
                {"harmonic_bands": spec["harmonic_bands"], "summary": "Ready"},
            )
            self.profiles[str(updated["actor_id"])] = updated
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
            **{k: enrolled[k] for k in ("person", "name", "samples_count", "prior_samples_count", "match_score")},
            "reloaded_sessions": reloaded,
            "active_profile_id": self.active_profile_id,
        }

    async def handle_voice_gate_set(self, req: dict) -> dict:
        enabled = bool(rust_daemon_op("hub_voice_gate_validate", req=req)["enabled"])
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
        return {"ok": True, "enabled": enabled, "voice_gate_enabled": enabled, "updated_sessions": updated_sessions}

    def _persist_dynamic_tours(self) -> None:
        if self.dynamic_tours_path is not None:
            try:
                profiles_and_moment_tours.save_dynamic_tours_file(self.dynamic_tours_path, self.dynamic_tours)
            except Exception as exc:
                log(f"moment tours persist skipped: {exc}")

    async def handle_profile_get(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_profile_state_op, "get", req)

    async def handle_profile_set_calibration(self, req: dict, *, fallback_kind: str | None = None) -> dict:
        return await asyncio.to_thread(self._run_profile_state_op, "set_calibration", req, fallback_kind=fallback_kind)

    async def handle_profile_set_gesture(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_profile_state_op, "set_gesture", req)

    async def handle_profile_returnable_setups(self, req: dict) -> dict:
        if not req.get("actor_id") and not req.get("display_name"):
            await self._ensure_default_profile()
        return await asyncio.to_thread(self._run_profile_state_op, "returnable_setups", req)

    async def handle_moment_tour_brief(self, req: dict) -> dict:
        args = rust_daemon_op("hub_normalize_handler_args", handler="moment_tour_brief", req=req, extra={"active_profile_id": self.active_profile_id})["args"]
        profile = req.get("person_profile") if args["has_inline_profile"] else (self.profiles.get(str(args["actor_id"])) if args["actor_id"] else None)
        brief = await asyncio.to_thread(profiles_and_moment_tours.moment_tour_brief, profile, args["current_context"], tools_dir=args["tools_dir"], capabilities=args["capabilities"], max_demos=args["max_demos"])
        return {"ok": True, "brief": brief}

    async def handle_moment_tour_publish(self, req: dict) -> dict:
        res = await asyncio.to_thread(
            rust_daemon_op,
            "hub_moment_tour_publish_op",
            req=req,
            dynamic_tours=self.dynamic_tours,
            read_data_dir=profiles_and_moment_tours._read_data_dir(profiles_and_moment_tours._MOMENT_TOUR_REL),
        )
        self.dynamic_tours = dict(res["dynamic_tours"])
        self._persist_dynamic_tours()
        out = dict(res["response"])
        if res.get("start_now"):
            out["started"] = await self.handle_tour({"action": "start", "tour_id": res["tour_id"], "demonstrate": bool(res.get("demonstrate"))})
        return out

    def _persist_byo_models(self) -> None:
        if self.byo_models_path is not None:
            try:
                harnesses_and_byo.save_byo_models_file(self.byo_models_path, self.byo_models_store)
            except OSError as exc:
                log(f"byo models save failed: {exc}")

    def _run_byo_state_op(self, action: str, req: dict) -> dict:
        out = rust_daemon_op(
            "hub_byo_state_op",
            action=action,
            store=self.byo_models_store,
            req=req,
            read_data_dir=harnesses_and_byo._read_data_dir(),
        )
        if out.get("changed"):
            self.byo_models_store = dict(out["store"])
            self._persist_byo_models()
        return dict(out["response"])

    async def handle_harnesses_list(self, req: dict) -> dict:
        args = rust_daemon_op("hub_normalize_handler_args", handler="harnesses_list", req=req)["args"]
        return {"ok": True, **await asyncio.to_thread(harnesses_and_byo.list_harnesses, **args)}

    async def handle_action_ladder_resolve(self, req: dict) -> dict:
        args = rust_daemon_op("hub_normalize_handler_args", handler="action_ladder_resolve", req=req)["args"]
        task = args.pop("task")
        res = await asyncio.to_thread(action_ladder.resolve_ladder, task, **args)
        return {"ok": True, **res.to_dict()}

    async def handle_action_ladder_config(self, _req: dict) -> dict:
        cfg = await asyncio.to_thread(action_ladder.load_ladder_config)
        return {"ok": True, "config": cfg}

    async def handle_byo_models_list(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_byo_state_op, "list", req)

    async def handle_byo_models_save(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_byo_state_op, "save", req)

    async def handle_byo_models_remove(self, req: dict) -> dict:
        return await asyncio.to_thread(self._run_byo_state_op, "remove", req)

    async def handle_tour(self, req: dict) -> dict:
        """Returnable, self-demonstrating interactive tours powered by native Rust `hub_lifecycle.rs` + `tours_engine.rs`."""
        res = await asyncio.to_thread(
            rust_daemon_op,
            "hub_tour_state_op",
            req=req,
            tour_state=self.tour_state,
            static_tours=tours.load_tours(),
            dynamic_tours=self.dynamic_tours,
        )
        kind = res["kind"]
        if kind == "immediate":
            return dict(res["response"])
        if kind == "stop":
            self.tour_state = None
            for cid in res["clear_ids"]:
                _, next_items = await asyncio.to_thread(placed_items.clear_items, self.placed_items, {"item_id": cid})
                self.set_placed_items(next_items)
            self.pending_suggestions.pop(res["pop_suggestion"], None)
            return dict(res["response"])
        if kind == "demonstrate":
            demo = await self._run_tour_demo(res["step"])
            return {"ok": True, "step": res["step"], "demo": demo}
        if kind == "finished":
            self.tour_state = None
            await self._render_tour_card(res["tour"], None, res["cursor"])
            return dict(res["response"])
        self.tour_state = res["tour_state"]
        demo_out = await self._run_tour_demo(res["step"]) if res.get("demonstrate") else None
        demo_note = rust_daemon_op("tours_demo_note", demo_out=demo_out).get("note")
        placed = await self._render_tour_card(res["tour"], res["step"], res["cursor"], demo_note=demo_note)
        return {"ok": True, "tour_id": res["tour_id"], "cursor": res["cursor"], "step": res["step"], "finished": False, "placed": placed, "demo": demo_out}

    async def record_tour_signal(self, ref: str) -> dict | None:
        """Feed a live xdive event into native Rust `hub_tour_check_signal`; auto-advance if satisfied."""
        if self.tour_state is None:
            return None
        if rust_daemon_op("hub_tour_check_signal", tour_state=self.tour_state, ref=ref)["advance"]:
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
        proof = rust_daemon_op(
            "hub_verify_owner_proof",
            token=self._owner_token,
            nonce=nonce if isinstance(nonce, str) else None,
            presented=presented if isinstance(presented, str) else None,
            used_nonces=list(self._nonces),
        ).get("proof")
        if proof is None:
            return None
        self._nonces.add(nonce)
        return str(proof)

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
            first_data = rust_daemon_op("hub_ws_validate_session_create", raw=raw)["data"]
            proof = self.owner_proof(first_data)  # pops the owner fields before anything sees the data
            if proof is None and self.owner_only:
                # The app's brain: another local process or user gets no
                # session, so no planning on the user's keys and no notes.
                await ws.close(1008, "this brain serves only the app that started it")
                return
            s.owner = proof is not None
            s.owner_proof = proof
            await s.create(first_data)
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
            sp = rust_daemon_op("hub_normalize_stay_present", req=req)["spec"]
            if sp["ago_s"] is not None:
                connection.active = self.hearing.clock() - float(sp["ago_s"])
            target_listener = connection
            if (name := clean_name(req.get("name"))) is not None:
                lid = listener_id(client, name)
                if lid not in self.hearing.listeners:
                    named = self.hearing.touch(lid, connection.kind, name, connection.where)
                    named.active = connection.active
                target_listener = self.hearing.listeners[lid]
            if sp["provider"] is not None:
                target_listener.provider = sp["provider"]
            if sp["ephemeral"] is not None:
                target_listener.ephemeral = sp["ephemeral"]
            if sp["working_on"] is not None:
                target_listener.working_on = sp["working_on"]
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
        """The next utterance for `client`; None after the timeout or once the caller hangs up."""
        timeout_s = float(
            rust_daemon_op(
                "hub_listen_validate",
                client=client,
                has_sessions=bool(self.sessions),
                timeout_s=req.get("timeout_s", 60),
                not_running=NOT_RUNNING,
            )["timeout_s"]
        )
        gone = asyncio.ensure_future(reader.read(1))
        try:
            heard = await self.hearing.next(
                client, req.get("name"), timeout_s, gone, background=req.get("background") is True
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
        req: dict = {}
        try:
            try:
                async with asyncio.timeout(5):
                    line = await _read_control_line(reader)
                cls = rust_daemon_op(
                    "hub_classify_control_op",
                    raw_line=line.decode("utf-8", errors="replace"),
                    token=token,
                    has_sessions=bool(self.sessions),
                    session_count=len(self.sessions),
                    draw_verbs=list(marks_adapter.ALL_DRAW_VERBS),
                    has_bridge=self._screen_layer_bridge is not None,
                )
                route, op, client, kind, where, req = str(cls["route"]), str(cls["op"]), cls["client"], cls["kind"], cls["where"], dict(cls["req"])
                if client is not None:
                    self.hearing.touch(client, kind, where=where)
                if route == "error":
                    raise ValueError(str(cls["error_message"]))
                elif route == "status":
                    bridge = self._screen_layer_bridge
                    result = {"value": rust_daemon_op("hub_status_payload", sessions=len(self.sessions), actors=len(self.actors), voice_gate_enabled=self.voice_gate_enabled, bridge_url=bridge.url if bridge is not None else "", bridge_ws_url=bridge.ws_url if bridge is not None else "")["value"]}
                elif route == "present":
                    await self.stay_present(reader, writer, client, req)
                    return
                elif route == "listen":
                    result = {"value": (heard := await self.listen(reader, client, req))}
                elif route == "mic":
                    for s in list(self.sessions):
                        await s.set_mic(cls["mic_state"], how=str(cls["mic_how"]))
                    result = {"value": "ok"}
                elif route == "whoami":
                    result = {"value": self.hearing.whoami(client)}
                elif route == "put":
                    agent = self.hearing.agent_of(client) if client else None
                    put_req = rust_daemon_op("hub_put_prepare", req=req, agent_name=agent.name if agent else None, agent_kind=agent.kind if agent else None, client=client)["put_req"]
                    placed, next_items = await asyncio.to_thread(placed_items.put_item, self.placed_items, put_req)
                    self.set_placed_items(next_items)
                    await self._sync_placed_to_bridge({**put_req, **placed})
                    if not str(placed.get("item_id") or "").startswith("tour:"):
                        await self.record_tour_signal("xdive:put")
                    result = {"value": {"placed": placed, "count": len(next_items)}}
                elif route == "clear_placed":
                    prev_items = list(self.placed_items)
                    removed, next_items = await asyncio.to_thread(placed_items.clear_items, self.placed_items, cls["filter"])
                    self.set_placed_items(next_items)
                    for removed_id in rust_daemon_op("hub_clear_placed_diff", prev_items=prev_items, next_items=next_items)["removed_ids"]:
                        await self._remove_from_bridge(removed_id)
                    result = {"value": {"removed": removed, "count": len(next_items)}}
                elif route == "list_placed":
                    result = {"value": {"items": await asyncio.to_thread(placed_items.list_items, self.placed_items, cls["filter"])}}
                elif route == "set_actor_filter":
                    self.actor_filter = rust_daemon_op("hub_normalize_actor_filter", actor_ids=req.get("actor_ids"), include_unassigned=req.get("include_unassigned", False))["filter"]
                    self.set_placed_items(self.placed_items)
                    await self.record_tour_signal("xdive:filter")
                    result = {"value": {"filter": self.actor_filter, "visible_count": len(self.visible_placed_items())}}
                elif route == "get_actor_filter":
                    result = {"value": {"filter": self.actor_filter, "visible_count": len(self.visible_placed_items())}}
                elif route == "decision_respond":
                    result = {"value": await self.handle_decision_respond(req, fallback_actor=client or "actor:local")}
                elif route == "profile_set_calibration":
                    result = {"value": await self.handle_profile_set_calibration(req, fallback_kind=kind)}
                elif route == "actor_steer":
                    result = {"value": await self.handle_actor_steer(req, default_from=client or "person")}
                elif route == "async_handler":
                    result = {"value": await getattr(self, str(cls["handler"]))(req)}
                elif route == "trigger":
                    out = await self.handle_trigger(req, client or "person")
                    await self.record_tour_signal("xdive:trigger")
                    result = {"value": out}
                elif route == "worker_busy":
                    result = {"value": {"ok": True, "mailbox": wake.set_worker_busy(str(cls["chat_id"]), bool(cls["busy"]))}}
                elif route == "worker_idle":
                    flushed_err = await wake.mark_worker_idle(str(cls["chat_id"]))
                    result = {"value": {"ok": flushed_err is None, "error": flushed_err, "mailbox": wake.mailbox_state(str(cls["chat_id"]))}}
                elif route == "wake_status":
                    result = {"value": {"ok": True, "mailbox": wake.mailbox_state(cls.get("chat_id")), "active_spawns": wake.active_spawns(include_finished=bool(cls["include_finished"])), "open_sessions": self.open_session_rows()}}
                elif route == "space_layer":
                    if op == "space_layer_publish":
                        pub_res = space_layers.space_layer_publish(self.space_layer_store(), req)
                        lead_req = rust_daemon_op("hub_lead_mode_cursor_req", item=pub_res.get("item") if isinstance(pub_res, dict) else None, lead_mode_state=self.lead_mode_state).get("req")
                        if isinstance(lead_req, dict):
                            self.lead_mode_state = space_layers.normalize_lead_mode(lead_req, current=self.lead_mode_state)
                            await self._broadcast_lead_mode()
                        result = {"value": pub_res}
                    elif op == "gesture_bindings_resolve":
                        result = {"value": space_layers.gesture_bindings_resolve(self.gesture_bindings(), req)}
                    elif op == "space_layer_filter":
                        result = {"value": space_layers.space_layer_filter(None if req.get("items") is not None else self.space_layer_store(), req)}
                    else:
                        result = {"value": getattr(space_layers, op)(self.space_layer_store(), req)}
                elif route == "lead_mode":
                    self.lead_mode_state = space_layers.normalize_lead_mode(req, current=self.lead_mode_state)
                    await self._broadcast_lead_mode()
                    result = {"value": {"ok": True, **self.lead_mode_state}}
                elif route == "layer_algebra":
                    la, _, sr_store = self._layer_algebra_and_replay()
                    result = {"value": la.dispatch_layer_op(self.space_layer_store(), op, req, replay_store=sr_store)}
                elif route == "session_replay":
                    _, sr, sr_store = self._layer_algebra_and_replay()
                    result = {"value": sr.dispatch_session_op(sr_store, op, req, space_store=self.space_layer_store())}
                elif route == "shared_surface":
                    result = {"value": await self._handle_shared_surface_op(op, cls.get("prepared_req") or req)}
                elif route == "party_drop":
                    result = {"value": self._handle_party_or_drop_op(req, client=client, kind=kind)}
                elif route == "profile_resolve":
                    result = {"value": self._handle_profile_resolve(req)}
                elif route == "act_offline_draw":
                    agent = self.hearing.agent_of(client) if client else None
                    made_by = str(req.get("by") or ((agent.name or agent.kind) if agent else None) or client or "actor:xdive")
                    ops = await self.screen_layer_bridge().apply_act_draw_lines_and_broadcast(req["lines"], made_by=made_by, layer_path=req.get("layer_path"))
                    result = {"value": {"ok": True, "operations": ops}}
                elif route == "offline":
                    result = {"offline": True}
                else:
                    if cls.get("enrich_actor"):
                        if voice := self.hearing.voice_for(client):
                            req["voice"] = voice
                        agent = self.hearing.agent_of(client) if client else None
                        req["by"] = (agent.name or agent.kind) if agent else None
                        if cls.get("draw_lines") and self._screen_layer_bridge is not None:
                            await self._screen_layer_bridge.apply_act_draw_lines_and_broadcast(cls["draw_lines"], made_by=str(req.get("by") or client or "actor:xdive"), layer_path=req.get("layer_path"))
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

    async def _handle_shared_surface_op(self, op: str, req: dict) -> dict:
        sess = self.shared_surface_session()
        if op == "surface_list":
            return sess.list_state()
        if op == "surface_stop":
            return await asyncio.to_thread(sess.stop)
        if op == "share_access":
            return await asyncio.to_thread(sess.grants.access, grant=req["grant"])
        if op == "share_list":
            return {"grants": await asyncio.to_thread(sess.grants.list_grants)}
        if op == "surface_draw":
            translated = await asyncio.to_thread(sess.translate_overlay, req)
            dispatched_act = False
            if translated.get("draw_lines") and len(self.sessions) == 1:
                await next(iter(self.sessions)).call(op="act", lines=translated["draw_lines"], by=translated.get("actor_id"))
                dispatched_act = True
            return {**translated, "dispatched_act": dispatched_act}
        method = {"surface_share": sess.share, "surface_publish": sess.publish_surface, "surface_join": sess.join_link, "share_grant": sess.grant_access, "share_revoke": sess.revoke_access}[op]
        return await asyncio.to_thread(method, req)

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
    token_box: list[str] = []
    server = await asyncio.start_server(
        lambda r, w: hub.control(r, w, token=token_box[0]), "127.0.0.1", 0, limit=_CONTROL_MAX_LINE_BYTES
    )
    path = Path(path)
    try:
        ep = rust_daemon_op("hub_write_windows_control_endpoint", path=str(path), port=int(server.sockets[0].getsockname()[1]))
        token_box.append(str(ep["token"]))
    except BaseException:
        server.close()
        await server.wait_closed()
        raise
    return _WindowsControl(server, path)


class _ProbeFilter(logging.Filter):
    """Drop websockets' opening handshake traceback for port probes via Rust `hub_control.rs`."""

    def filter(self, record: logging.LogRecord) -> bool:
        exc = record.exc_info[1] if record.exc_info else None
        return not bool(
            rust_daemon_op(
                "hub_should_drop_probe_log",
                message=record.getMessage(),
                has_exc=exc is not None,
                is_invalid_upgrade=isinstance(exc, InvalidUpgrade),
                is_invalid_message=isinstance(exc, InvalidMessage),
                cause_is_eof=isinstance(getattr(exc, "__cause__", None), EOFError),
            )["drop"]
        )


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
