"""What the user says reaches the agent they are talking to.

Every MCP client (a chat, a CLI agent, any other agent) is one `client` id
of the brain's control channel, made once per MCP process. A client that
calls `listen` becomes a listener, under the name the user gave it in the app
(`agent.name`), else the name it chose itself. Each final push-to-talk
transcript goes to one listener: the one whose name the user says, else the
listener that called the brain most recently. While no listener is alive the
transcript goes to the planner as before.

An utterance waits in its listener's queue until that listener asks for it,
so nothing said between two `listen` calls is lost.

The agents present (every client that called the brain within the TTL) are
this module's to say: `agents()` is what the app shows, and `on_change` fires
whenever that list changes (an agent appears, is named, starts or stops
waiting, or goes quiet).
"""

from __future__ import annotations

import asyncio
import importlib.util
import json
import re
import sys
import time
from collections import deque
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from .. import _runtime
from . import turn_router
from typing import Any, Callable


def _load_rust_bridge():
    mod = sys.modules.get("xdive_wake_hearing_rust_bridge")
    if mod is not None:
        return mod
    here = Path(__file__).resolve()
    candidates = [
        here.parents[5] / "keep-and-wake-ai-sessions-on-this-computer" / "do-work" / "_rust_bridge.py",
        here.parents[6] / "tools" / "keep-and-wake-ai-sessions-on-this-computer" / "do-work" / "_rust_bridge.py",
    ]
    for path in candidates:
        if path.is_file():
            spec = importlib.util.spec_from_file_location("xdive_wake_hearing_rust_bridge", path)
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec)
                sys.modules["xdive_wake_hearing_rust_bridge"] = mod
                spec.loader.exec_module(mod)
                return mod
    raise RuntimeError("keep-and-wake-ai-sessions-on-this-computer/do-work/_rust_bridge.py not found")


_RUST_BRIDGE = _load_rust_bridge()


def rust_bridge():
    return _RUST_BRIDGE

# How long a queued line stays new speech (hearing.json `fresh_s`, measured from real turn gaps). A line
# older than this when a listener asks is never handed out: it was kept as a seed when it was said, and answering it
# now would answer something the person said long ago (Dec 17 2026: lines from 10 PM the night before were handed
# out at 12:15 PM as if new).
FRESH_S = float(_runtime.hearing_data()["fresh_s"])
# The question said when a spoken name fits two live AIs (hearing.json `ask_which`).
ASK_WHICH = _runtime.hearing_data()["ask_which"]

# An agent that has not called the brain for this long is gone (its chat
# closed): what the user says next goes to someone else, or to the planner.
LISTENER_TTL_S = 600.0
# The agent the user last spoke to keeps what they say next without a name
# for this long; saying another agent's name moves the conversation there.
CONVERSATION_S = 180.0
# Utterances held for a listener that is not waiting right now.
QUEUE_MAX = 32
MAX_NAME_CHARS = 64
MAX_LISTEN_S = 600.0


@dataclass
class Listener:
    client: str
    kind: str | None = None  # the MCP client's own name (clientInfo.name): claude-code, codex, ...
    chosen: str | None = None  # the name the agent gave itself (listener name)
    given: str | None = None  # the name the user gave it in the app (agent.name); it wins
    active: float = 0.0  # monotonic time of its last call to the brain
    listens: bool = False  # it called `listen` at least once
    waiting: int = 0  # `listen` calls waiting right now
    where: dict = field(default_factory=dict)  # which chat it is (wake.py where_of): how to wake it
    present: int = 0  # open `present` connections from its MCP server: its chat is open while one is held
    heard: deque = field(default_factory=lambda: deque(maxlen=QUEUE_MAX))
    wake: asyncio.Event = field(default_factory=asyncio.Event)
    provider: str | None = None  # optional explicit provider key (e.g. antigravity, claude, codex)
    ephemeral: bool = False  # True for spawned subagents that dissolve when finished
    working_on: str | None = None  # optional current task/status summary

    @property
    def name(self) -> str | None:
        return self.given or self.chosen


def session_id_keys() -> tuple[str, ...]:
    """Open DATA list of session-id env keys from `turn-routing.json` + `wake.json` routes."""
    return turn_router.session_id_keys()


def _snapshot_listener(listener: Listener, *, can_wake: bool = False) -> dict[str, Any]:
    return {
        "client": listener.client,
        "kind": listener.kind,
        "chosen": listener.chosen,
        "given": listener.given,
        "active": float(listener.active),
        "listens": bool(listener.listens),
        "waiting": int(listener.waiting),
        "where": dict(listener.where) if isinstance(listener.where, dict) else {},
        "present": int(listener.present),
        "can_wake": bool(can_wake),
        "has_heard": bool(listener.heard),
        "provider": listener.provider,
        "ephemeral": bool(listener.ephemeral),
        "working_on": listener.working_on,
    }


def seat_key(listener) -> str:
    """The seat a listener sits in (computed via native Rust `hearing_roster_op_json`)."""
    snap = listener if isinstance(listener, dict) else _snapshot_listener(listener)
    return _RUST_BRIDGE.hearing_op(
        "seat_key",
        listeners=[snap],
        session_id_keys=list(session_id_keys()),
    )["seat_key"]


def dedupe_shared_thread_listeners(
    listeners: list[Any],
    *,
    session_id_keys_override: list[str] | None = None,
) -> dict[str, Any]:
    """Deduplicate listeners sharing a session/thread key via native Rust engine."""
    snaps = [x if isinstance(x, dict) else _snapshot_listener(x) for x in listeners]
    keys = list(session_id_keys_override) if session_id_keys_override is not None else list(session_id_keys())
    return _RUST_BRIDGE.hearing_op("dedupe_shared_thread_listeners", listeners=snaps, session_id_keys=keys)


def anonymous_mcp_fallback_policy(
    listeners: list[Any],
    *,
    policy: str = "fallback_only",
) -> dict[str, Any]:
    """Apply anonymous-MCP fallback policy via native Rust engine."""
    snaps = [x if isinstance(x, dict) else _snapshot_listener(x) for x in listeners]
    return _RUST_BRIDGE.hearing_op("anonymous_mcp_fallback_policy", listeners=snaps, policy=policy)


def select_targets_for_utterance(
    listeners: list[Any],
    text: str,
    *,
    now_s: float = 0.0,
    ttl_s: float = LISTENER_TTL_S,
    conversation_s: float = CONVERSATION_S,
    named_only: bool = False,
    talking_to: tuple[str, float] | None = None,
    multi_target: bool = False,
    ui_selected_ids: list[str] | None = None,
    anonymous_policy: str = "fallback_only",
    dedupe_shared_threads: bool | None = None,
    session_id_keys_override: list[str] | None = None,
) -> dict[str, Any]:
    """Select target listener(s) for an utterance via native Rust engine."""
    snaps = [x if isinstance(x, dict) else _snapshot_listener(x) for x in listeners]
    keys = list(session_id_keys_override) if session_id_keys_override is not None else list(session_id_keys())
    return _RUST_BRIDGE.hearing_op(
        "select_targets_for_utterance",
        listeners=snaps,
        text=text,
        now_s=float(now_s),
        ttl_s=float(ttl_s),
        conversation_s=float(conversation_s),
        named_only=bool(named_only),
        talking_to={"client": talking_to[0], "at": float(talking_to[1])} if talking_to else None,
        multi_target=bool(multi_target),
        ui_selected_ids=list(ui_selected_ids or ()),
        anonymous_policy=anonymous_policy,
        dedupe_shared_threads=bool(multi_target if dedupe_shared_threads is None else dedupe_shared_threads),
        session_id_keys=keys,
    )


def clean_name(name, what: str = "name") -> str | None:
    if name is None:
        return None
    if not isinstance(name, str) or len(name) > MAX_NAME_CHARS:
        raise ValueError(f"{what} must be text of at most {MAX_NAME_CHARS} characters")
    return name.strip() or None


def listener_id(client: str, name: str | None) -> str:
    """Agents that share one MCP connection (a chat and the helpers it started) are told apart by the name each
    listens under."""
    return f"{client}#{name.casefold()}" if name else client


def name_pattern(name: str) -> re.Pattern:
    """`voice-team` matches "voice team", "Voice-Team" and
    "voiceteam"; never a part of a longer word."""
    words = re.findall(r"[^\W_]+", name)
    return re.compile(r"(?<![^\W_])" + r"[\s\-_]*".join(map(re.escape, words)) + r"(?![^\W_])", re.IGNORECASE)


class Hearing:
    def __init__(self, clock=time.monotonic, ttl_s: float = LISTENER_TTL_S, now=None, fresh_s: float = FRESH_S, seats=None):
        self.clock = clock
        # Seats (seats.py): a name and voice kept per chat, used when no voice was set for the agent's name.
        self.seats = seats
        # Called with (seat, listener) when a seat is made: the server greets it by name in its voice.
        self.on_new_seat = None
        self.ttl_s = ttl_s
        # The wall clock a line's heard_at is read against, and how old a queued line may be when it is handed out.
        self.now = now or (lambda: datetime.now().astimezone())
        self.fresh_s = fresh_s
        self.listeners: dict[str, Listener] = {}
        # {agent name -> voice row id} from the app's voices.set: an agent's
        # `say` lines are spoken in its voice (audio/speak.py). The planner name names
        # the planner's own lines.
        self.voices: dict[str, str] = {}
        # Called with agents() whenever that list changes (Hub sends agents.updated).
        self.on_change: Callable[[list[dict]], None] | None = None
        self._said: list[dict] = []
        # Called with (listener, utterance) when a line goes to an agent that is not inside listen; True when it
        # handed the line to the agent's chat itself (Hub.wake_chat), so it is not also queued.
        self.on_unanswered: Callable[[Listener, dict], bool] | None = None
        # (listener id, clock) of the agent the last line went to (CONVERSATION_S).
        self.talking_to: tuple[str, float] | None = None
        # True when this agent's chat can be handed a new turn (Hub: a wake.json route it has, found on this Mac).
        self.can_wake: Callable[[Listener], bool] = lambda listener: False
        # True while the mic is paused (mic.py): nothing is heard, so every waiting listen returns now and holds.
        self.mic_closed = False

    def held(self, listener: Listener) -> bool:
        """Its chat is open: the MCP server of its connection holds a `present` connection to the brain."""
        connection = self.listeners.get(listener.client.split("#", 1)[0])
        return connection is not None and connection.present > 0

    def present(self, listener: Listener) -> bool:
        """It counts as there: it called the brain within the TTL, waits in listen, or its chat is open."""
        return self.clock() - listener.active <= self.ttl_s or listener.waiting > 0 or self.held(listener)

    def mic_paused(self, paused: bool) -> None:
        """While the mic is closed nothing is heard: every waiting listen returns now. Every AI keeps its chat open
        (present, held and TTL are unchanged), so it holds."""
        self.mic_closed = paused
        if paused:
            for listener in self.listeners.values():
                listener.wake.set()

    def _snapshots(self, *, include_can_wake: bool = False) -> list[dict[str, Any]]:
        return [
            _snapshot_listener(x, can_wake=bool(self.can_wake(x)) if include_can_wake else False)
            for x in self.listeners.values()
        ]

    def agent_of(self, client: str) -> Listener | None:
        """The agent behind connection `client` (resolved via native Rust engine)."""
        if not self.listeners:
            return None
        res = _RUST_BRIDGE.hearing_op(
            "whoami",
            client=client,
            listeners=self._snapshots(include_can_wake=False),
        )
        if not res.get("ok"):
            return None
        return self.listeners.get(res["whoami"]["id"])

    def voice_for(self, client: str | None) -> str | None:
        """The voice row for `client`: the one the app set for its name (voices.set), else its seat's voice."""
        listener = self.agent_of(client) if client else None
        if listener is None:
            return None
        if listener.name and listener.name in self.voices:
            return self.voices[listener.name]
        if self.seats is None:
            return None
        key = seat_key(listener)
        new = key not in self.seats.seats
        live = {seat_key(x) for x in self.listeners.values() if self.present(x)}
        seat = self.seats.assign(key, live=live)
        if new and self.on_new_seat is not None:
            self.on_new_seat(seat, listener)
        return seat["voice"]

    def _seat_shown(self, listener):
        """The listener's seat with its key (the app names it when it edits the seat), or None."""
        if self.seats is None:
            return None
        key = seat_key(listener)
        seat = self.seats.seats.get(key)
        return {**seat, "key": key} if seat else None

    def agents(self) -> list[dict]:
        """Every agent present, in the order each first called the brain (computed via native Rust engine)."""
        if not self.listeners:
            return []
        res = _RUST_BRIDGE.hearing_op(
            "active_listeners",
            listeners=self._snapshots(include_can_wake=False),
            now_s=float(self.clock()),
            ttl_s=float(self.ttl_s),
            session_id_keys=list(session_id_keys()),
        )
        return [
            dict(
                id=row["id"],
                name=row["name"],
                kind=row["kind"],
                listening=row["listening"],
                seat=self._seat_shown(self.listeners[row["id"]]),
            )
            for row in res["agents"]
            if row["id"] in self.listeners
        ]

    def changed(self) -> None:
        """Tell on_change when agents() differs from what it was last told."""
        agents = self.agents()
        if agents != self._said:
            self._said = agents
            if self.on_change is not None:
                self.on_change(agents)

    def sweep(self) -> None:
        """Forget agents gone quiet (nothing held for them) via native Rust engine and say so."""
        if self.listeners:
            res = _RUST_BRIDGE.hearing_op(
                "sweep",
                listeners=self._snapshots(include_can_wake=False),
                now_s=float(self.clock()),
                ttl_s=float(self.ttl_s),
            )
            for client in res.get("remove_clients", ()):
                self.listeners.pop(client, None)
        self.changed()

    def touch(self, client: str, kind=None, name: str | None = None, where=None) -> Listener:
        """`client` called the brain (any operation): it is the most recently active."""
        if not isinstance(client, str) or not 1 <= len(client) <= 128:
            raise ValueError("invalid client")
        kind = clean_name(kind, "kind")
        listener = self.listeners.get(client) or self.listeners.setdefault(client, Listener(client))
        listener.active = self.clock()
        if kind is not None:
            listener.kind = kind
        if name is not None:
            listener.chosen = name
        if where:
            listener.where = where
        self.changed()
        return listener

    def give_name(self, client, name) -> None:
        """The user named this agent in the app (None: back to its own name)."""
        listener = self.listeners.get(client) if isinstance(client, str) else None
        if listener is None:
            raise ValueError("unknown agent")
        given = clean_name(name)
        if given and any(x is not listener and x.name and x.name.casefold() == given.casefold() for x in self.alive()):
            raise ValueError(f"another agent already answers to {given}")
        listener.given = given
        self.changed()

    def whoami(self, client: str) -> dict:
        """This connection's agent: the one that listens under a name here (most recent), else the connection."""
        self.touch(client)
        listener = self.agent_of(client)
        return dict(id=listener.client, name=listener.name, given=listener.given, kind=listener.kind)

    def alive(self) -> list[Listener]:
        """The agents speech can go to (computed via native Rust `active_listeners`)."""
        if not self.listeners:
            return []
        res = _RUST_BRIDGE.hearing_op(
            "active_listeners",
            listeners=self._snapshots(include_can_wake=True),
            now_s=float(self.clock()),
            ttl_s=float(self.ttl_s),
            session_id_keys=list(session_id_keys()),
        )
        return [self.listeners[cid] for cid in res["alive_clients"] if cid in self.listeners]

    def select_targets(
        self,
        text: str,
        *,
        named_only: bool = False,
        multi_target: bool = False,
        ui_selected_ids: list[str] | None = None,
        anonymous_policy: str = "fallback_only",
        dedupe_shared_threads: bool | None = None,
    ) -> dict[str, Any]:
        """Run native Rust utterance target selection over live listeners."""
        return select_targets_for_utterance(
            self._snapshots(include_can_wake=True),
            text,
            now_s=float(self.clock()),
            ttl_s=float(self.ttl_s),
            conversation_s=CONVERSATION_S,
            named_only=named_only,
            talking_to=self.talking_to,
            multi_target=multi_target,
            ui_selected_ids=ui_selected_ids,
            anonymous_policy=anonymous_policy,
            dedupe_shared_threads=dedupe_shared_threads,
        )

    def addressee(self, text: str, named_only: bool = False) -> tuple[Listener, str | None] | None:
        """The listener the user named (earliest name in text), else active conversation or waiting/recent (Rust)."""
        if not self.listeners:
            return None
        res = self.select_targets(text, named_only=named_only, multi_target=False, dedupe_shared_threads=False)
        cid = res.get("target_client") or res.get("first_client")
        if not cid or cid not in self.listeners:
            return None
        addressed = res.get("addressed") if res.get("target_client") else res.get("first_name")
        return self.listeners[cid], addressed

    def which_one(self, text: str) -> list[str] | None:
        """The live listeners the first spoken name fits when 2+ share that name (Rust)."""
        if not self.listeners:
            return None
        res = self.select_targets(text, named_only=True, multi_target=False, dedupe_shared_threads=False)
        amb = res.get("ambiguous")
        return list(amb) if isinstance(amb, list) and len(amb) >= 2 else None

    def deliver(self, text: str, named_only: bool = False) -> dict | None:
        """Queue `text` for its addressee; the utterance, or None when no agent listens (or none is named). A name
        two live listeners share is not queued: the result carries `ask` (the names) and `say` (the question)."""
        ask = self.which_one(text)
        if ask is not None:
            return dict(text=text, to=None, ask=ask, say=ASK_WHICH.format(names=" or ".join(ask)))
        target = self.addressee(text, named_only)
        if target is None:
            return None
        listener, named = target
        heard = dict(
            text=text,
            heard_at=self.now().isoformat(timespec="seconds"),
            addressed=named,
            to=listener.name or listener.kind or listener.client,
        )
        self.talking_to = (listener.client, self.clock())
        if not listener.waiting and self.on_unanswered is not None and self.on_unanswered(listener, heard):
            return heard  # in its chat now, as a new turn: not queued as well
        listener.heard.append(heard)
        listener.wake.set()
        return heard

    def hand_to(self, listener: Listener, text: str) -> dict:
        """Give `text` to this listener (the fan-out's target), by the same steps deliver takes for one listener: its
        queue and wake, or its chat when it is not listening (on_unanswered). Returns the utterance."""
        heard = dict(
            text=text,
            heard_at=self.now().isoformat(timespec="seconds"),
            addressed=listener.name,
            to=listener.name or listener.kind or listener.client,
        )
        self.talking_to = (listener.client, self.clock())
        if not listener.waiting and self.on_unanswered is not None and self.on_unanswered(listener, heard):
            return heard
        listener.heard.append(heard)
        listener.wake.set()
        return heard

    async def next(
        self, client: str, name: str | None, timeout_s: float, gone=None, kind=None, background: bool = False
    ) -> dict | None:
        """The next utterance for `client`, or None after `timeout_s` or once
        `gone` (the caller hung up) completes. `background`: register as listening and return None at once, so the
        caller's chat is never held; speech for it then goes to its chat route (wake.py), or waits in its queue."""
        if not 0 < timeout_s <= MAX_LISTEN_S:
            raise ValueError(f"timeout_s must be more than 0 and at most {MAX_LISTEN_S:.0f}")
        name = clean_name(name)
        connection = self.listeners.get(client)
        kind = kind or (connection.kind if connection else None)
        where = connection.where if connection else None
        if name is not None:
            # Agents that share one MCP connection (a chat and the helpers it started) are told apart by the
            # name each listens under; a name another agent listens under is refused, never shared.
            client = listener_id(client, name)
            taken = [x for x in self.alive() if x.client != client and x.name and x.name.casefold() == name.casefold()]
            if taken:
                raise ValueError(f"another agent already answers to {taken[0].name}: listen under another name")
        listener = self.touch(client, kind, name, where)
        listener.listens = True
        if background:
            self.changed()
            return None
        listener.waiting += 1
        self.changed()
        try:
            async with _runtime.timeout_ctx(timeout_s):
                while not self.drop_stale(listener):
                    listener.wake.clear()
                    waits = [asyncio.ensure_future(listener.wake.wait())]
                    if gone is not None:
                        waits.append(gone)
                    done, _ = await asyncio.wait(waits, return_when=asyncio.FIRST_COMPLETED)
                    if not waits[0].done():
                        waits[0].cancel()
                    if gone is not None and gone in done:
                        return None
        except TimeoutError:
            return None
        finally:
            listener.waiting -= 1
            listener.active = self.clock()
            self.changed()
        return listener.heard.popleft()

    def drop_stale(self, listener: Listener) -> bool:
        """Drop from `listener`'s queue every line heard more than `fresh_s` ago (it stays a seed, never new speech);
        whether a fresh line is left to hand out."""
        now = self.now()
        while (
            listener.heard
            and (now - datetime.fromisoformat(listener.heard[0]["heard_at"])).total_seconds() > self.fresh_s
        ):
            listener.heard.popleft()
        return bool(listener.heard)

    def give_back(self, client: str, heard: dict) -> None:
        """An utterance taken by a caller that hung up before it was sent."""
        listener = self.listeners.get(client)
        if listener is not None:
            listener.heard.appendleft(heard)
            listener.wake.set()
