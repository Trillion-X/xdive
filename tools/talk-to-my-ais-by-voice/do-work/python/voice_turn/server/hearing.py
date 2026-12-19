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
import json
import re
import time
from collections import deque
from dataclasses import dataclass, field
from datetime import datetime
from .. import _runtime
from . import turn_router
from typing import Callable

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


def seat_key(listener) -> str:
    """The seat a listener sits in: its session id (the actor row's `session`) when it has one, else its chat
    ids, else its client name."""
    for name in session_id_keys():
        if listener.where and listener.where.get(name):
            return "session:" + listener.where[name]
    if listener.where:
        return "chat:" + json.dumps(listener.where, sort_keys=True)
    return "client:" + listener.client.split("#")[0]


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

    def agent_of(self, client: str) -> Listener | None:
        """The agent behind connection `client`: the one listening under a name there (most recent), else the
        connection itself."""
        mine = [x for x in self.listeners.values() if x.client == client or x.client.startswith(client + "#")]
        return max(mine, key=lambda x: (x.listens, x.active)) if mine else None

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
        """Every agent present, in the order each first called the brain."""
        return [
            dict(id=x.client, name=x.name, kind=x.kind, listening=x.waiting > 0,
                 seat=self._seat_shown(x))
            for x in self.listeners.values()
            if self.present(x)
        ]

    def changed(self) -> None:
        """Tell on_change when agents() differs from what it was last told."""
        agents = self.agents()
        if agents != self._said:
            self._said = agents
            if self.on_change is not None:
                self.on_change(agents)

    def sweep(self) -> None:
        """Forget agents gone quiet (nothing held for them) and say so."""
        for client in [c for c, x in self.listeners.items() if not self.present(x) and not x.heard]:
            del self.listeners[client]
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
        """The agents speech can go to: each that listens, and each open chat that can be woken though it never
        listened (its words become a new turn in that chat). A connection that also listens under a name is that
        named agent, never a second one."""
        out = [
            x for x in self.listeners.values() if self.present(x) and (x.listens or (self.held(x) and self.can_wake(x)))
        ]
        named = {x.client.split("#", 1)[0] for x in out if "#" in x.client}
        return [x for x in out if x.listens or x.client not in named]

    def addressee(self, text: str, named_only: bool = False) -> tuple[Listener, str | None] | None:
        """The listener the user named (earliest name in the text), else the
        most recently active one (never with `named_only`, the talk mode's
        `addressed_only`: an agent's name is the wake word); None when
        nobody listens."""
        listeners = self.alive()
        if not listeners:
            return None
        named = [(m.start(), -len(x.name), x) for x in listeners if x.name and (m := name_pattern(x.name).search(text))]
        if named:
            x = min(named, key=lambda n: n[:2])[2]
            return x, x.name
        if named_only:
            return None
        # The conversation the user is in keeps what they say next.
        if self.talking_to and self.clock() - self.talking_to[1] <= CONVERSATION_S:
            current = next((x for x in listeners if x.client == self.talking_to[0]), None)
            if current is not None:
                return current, None
        # An agent waiting in listen right now is the one being talked to; a
        # listener that stopped waiting never takes speech from one that waits.
        waiting = [x for x in listeners if x.waiting] or listeners
        return max(waiting, key=lambda x: x.active), None

    def which_one(self, text: str) -> list[str] | None:
        """The live listeners the first spoken name fits, when two or more of them listen under that same name
        (V7.2): the person is asked which one, and nothing is picked. None when no listener's name is spoken or
        only one listener answers to it."""
        listeners = self.alive()
        named = [(m.start(), -len(x.name), x) for x in listeners if x.name and (m := name_pattern(x.name).search(text))]
        if not named:
            return None
        first = min(named, key=lambda n: n[:2])[2].name
        same = [x for x in listeners if x.name == first]
        if len(same) < 2:
            return None
        return [f"{x.name} ({x.kind or 'agent'})" for x in same]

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
