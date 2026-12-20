"""Spoken `say` lines: every line any client's `say` sends is spoken on this Mac.

The words go to a local voice server (tools/voice-local-server) on loopback,
which makes the sound with a speech model on this computer and plays it on
this Mac's speakers, in order. The voice is a row the server reads: a client
names a voice id (or per-call voice override), else `voice` in config, else the
server's default row. Speaking never changes what a line does, and it runs in
every mode: dry-run, Background, Drive and Guide. A server that is not running
is said once in the log and the lines go on unspoken.
"""

from __future__ import annotations

import asyncio
import functools
import json
import os
import shutil
import sys
import time

import httpx
from datetime import datetime, timezone
from pathlib import Path

from . import _runtime, output_device, voice_tool
from .reply_playback import ReplyPlayback
from .stt import LocalURLError, loopback_url

ClockOffset = _runtime.get("clock_offset_cls")
LineClock = _runtime.get("line_clock_cls")
keep_row = _runtime.keep_row

# A line's words stay recognisable this long after it ends: the transcript of an utterance that ended on its tail
# arrives a moment later.
ECHO_TAIL_S = 5.0
# The own-voice check is the Workshop tool tell-our-own-voice-from-what-was-heard, run with node from its registry copy.
# Its echo settings and notification rows are data (own_voice.json), not code.


@functools.cache
def _own_voice_rows() -> dict:
    """The echo tool's input rows (audio/own_voice.json), read when first used, never at import: a brain without the
    file still starts, and the check is off with one log line."""
    return _runtime.own_voice_data()


# Where the copied tool is: staged brain tools (Contents/Resources/brain/tools) or canonical tool-registry
# Located lazily in tools_root or tool registry when first used.
OWN_VOICE_TOOL = "tell-our-own-voice-from-what-was-heard"
_NODE_SEARCH_PATHS = ("/opt/homebrew/bin", "/usr/local/bin")
# Runs the tool's do-work check: the JSON input comes on stdin, its answer goes to stdout as JSON.
_OWN_VOICE_RUNNER = (
    "const [file] = process.argv.slice(1);"
    "let raw = '';"
    "process.stdin.on('data', (chunk) => { raw += chunk; });"
    "process.stdin.on('end', async () => {"
    "const { checkHeardEcho } = await import(file);"
    "process.stdout.write(JSON.stringify(await checkHeardEcho(JSON.parse(raw))));"
    "});"
)


def _node_binary() -> str | None:
    found = shutil.which("node")
    if found:
        return found
    path = os.pathsep.join([os.environ.get("PATH", ""), *_NODE_SEARCH_PATHS])
    return shutil.which("node", path=path)


def echo_tool_dir() -> Path:
    """Locate canonical tell-our-own-voice-from-what-was-heard in staged brain tools or the tool registry."""
    bundled = _runtime.tools_root() / OWN_VOICE_TOOL
    if (bundled / "read-data" / "echo-suppression.json").is_file():
        return bundled
    candidate = _runtime.registry_tools_dir() / OWN_VOICE_TOOL
    if (candidate / "read-data" / "echo-suppression.json").is_file():
        return candidate
    if (bundled / "do-work" / "check-heard-echo.mjs").is_file():
        return bundled
    return candidate


def echo_tool_path() -> Path:
    return echo_tool_dir() / "do-work" / "check-heard-echo.mjs"


def echo_suppression_policy_path() -> Path | None:
    candidate = echo_tool_dir() / "read-data" / "echo-suppression.json"
    return candidate if candidate.is_file() else None


def load_echo_suppression_policy() -> dict | None:
    """Load the DATA-driven LocalVQE / Core Audio Process Tap echo suppression policy from canonical tool-registry."""
    path = echo_suppression_policy_path()
    if path is None:
        return None
    return json.loads(path.read_text(encoding="utf-8"))


def _iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).isoformat()


class Speaker:
    """The open microphone is never closed while a line is said (making the sound can take seconds, and a line can
    wait behind others or for the server): every utterance is transcribed, and one made of the words being said is
    this Mac's own voice (own_voice), never the person's. The person talking over a line keeps their own words."""

    def __init__(
        self,
        base_url: str,
        voice: str = "",
        timing_dir: str | None = None,
        offset: ClockOffset | None = None,
        playback: ReplyPlayback | None = None,
        acoustic_metadata: dict | None = None,
    ):
        self.base_url = base_url
        self.voice = voice
        self.timing_dir = timing_dir  # data_dir: each spoken reply's clock row is kept under data_dir/timing (V11.1)
        self.offset = offset
        self.playback = playback  # keyed parts and attention rows (V22): a keyed part plays here only while this Mac holds attention
        self.acoustic_metadata: dict | None = dict(acoustic_metadata) if acoustic_metadata else None
        self.last_echo_result: dict | None = None
        self.last_output_route: dict | None = None
        self.last_voice_policy_event: dict | None = None
        self.spoken_answer_rows: list[dict] = []
        self._replies: set[str] = set()  # replies with keyed parts this Mac has been given
        self._chains: set[str] = set()  # replies whose keyed parts are playing here now
        self._chain_tasks: set[asyncio.Task] = set()
        self._lock = asyncio.Lock()  # FIFO: lines are sent in the order they were said
        self._tasks: set[asyncio.Task] = set()
        self._warned = False
        self._own_voice_warned = False
        self._lines: list[dict] = []  # {"text": str, "ended": monotonic time or None while waiting or playing}
        self._queue: list[dict] = []  # {"text", "voice", "task"} of each line not yet finished, in the order said
        self.held = False  # paused (hold): lines said now are kept, not spoken
        self._server_held = False  # True when the live voice server accepted POST /v1/audio/hold
        self._kept: list[tuple[str, str, LineClock | None]] = []  # (text, voice, clock) kept while held, said again on release()

    def set_acoustic_metadata(self, meta: dict | None) -> None:
        """Update live acoustic/LocalVQE echo-cancellation telemetry attached to check-heard-echo.mjs calls."""
        self.acoustic_metadata = dict(meta) if meta else None

    async def check_echo(
        self,
        text: str,
        *,
        acoustic: dict | None = None,
        echo_suppression_policy: dict | None = None,
    ) -> dict:
        """Run canonical check-heard-echo.mjs with spoken notices and optional LocalVQE acoustic policy metadata."""
        now = time.monotonic()
        self._lines = [line for line in self._lines if line["ended"] is None or now - line["ended"] < ECHO_TAIL_S]
        effective_acoustic = acoustic if acoustic is not None else self.acoustic_metadata
        if not text.strip() and not effective_acoustic:
            return {"echo": None}
        if not self._lines and not effective_acoustic and echo_suppression_policy is None:
            return {"echo": None}
        wall = datetime.now(timezone.utc).timestamp()
        notices = [
            {
                "kind": "update",
                "seq": seq,
                "at": _iso(wall - (now - (line["ended"] if line["ended"] is not None else now))),
                "title": "",
                "body": line["text"],
                "results": {"voice": {"sent": True}},
            }
            for seq, line in enumerate(self._lines, start=1)
        ]
        payload = {**_own_voice_rows()["input"], "notices": notices, "text": text, "at": _iso(wall)}
        if effective_acoustic is not None:
            payload["acoustic"] = effective_acoustic
        if echo_suppression_policy is not None:
            payload["echo_suppression_policy"] = echo_suppression_policy
        node = _node_binary()
        tool = echo_tool_path()
        if node is None or not tool.is_file():
            # Said once: without node or the copied tool the person's words are kept, and every line still plays.
            if not self._own_voice_warned:
                self._own_voice_warned = True
                print(
                    f"{_runtime.get('log_prefix')} own voice not checked: {_own_voice_rows()['owner']} or node is missing",
                    file=sys.stderr,
                    flush=True,
                )
            return {"echo": None}
        proc = await asyncio.create_subprocess_exec(
            node,
            "-e",
            _OWN_VOICE_RUNNER,
            tool.as_uri(),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            out, err = await asyncio.wait_for(
                proc.communicate(json.dumps(payload).encode()), _own_voice_rows()["timeout_s"]
            )
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()
            print(
                f"{_runtime.get('log_prefix')} own voice not checked: {_own_voice_rows()['owner']} took over {_own_voice_rows()['timeout_s']} s",
                file=sys.stderr,
                flush=True,
            )
            return {"echo": None}
        if proc.returncode != 0:
            print(f"{_runtime.get('log_prefix')} own voice not checked: {err.decode(errors='replace')[:200]}", file=sys.stderr, flush=True)
            return {"echo": None}
        result = json.loads(out)
        self.last_echo_result = result
        return result

    async def own_voice(
        self,
        text: str,
        *,
        acoustic: dict | None = None,
        echo_suppression_policy: dict | None = None,
    ) -> bool:
        """True when the tool says `text`, heard by the microphone, echoes a line this Mac is saying or ended under
        ECHO_TAIL_S ago (or is suppressed by canonical LocalVQE acoustic echo policy). A check that cannot run
        answers False and is logged, so the words stay the person's."""
        result = await self.check_echo(text, acoustic=acoustic, echo_suppression_policy=echo_suppression_policy)
        policy = result.get("policy")
        if isinstance(policy, dict):
            return bool(policy.get("is_echo", False))
        return result.get("echo") is not None

    @property
    def busy(self) -> bool:
        """True while a line is being made, waits its turn or plays."""
        return bool(self._tasks)

    @classmethod
    def from_config(cls, cfg, offset: ClockOffset | None = None) -> Speaker | None:
        """The speaker `cfg.speak` names, or None when spoken replies are off."""
        spec = (getattr(cfg, "speak", "") or "").strip()
        if not spec:
            return None
        try:
            url = loopback_url(cfg.base_url_unchecked(spec))
        except LocalURLError as exc:
            print(f"{_runtime.get('log_prefix')} say lines stay unspoken: {exc}", file=sys.stderr, flush=True)
            return None
        data_dir = getattr(cfg, "data_dir", None)
        return cls(
            url,
            getattr(cfg, "voice", "") or "",
            timing_dir=data_dir,
            offset=offset,
            playback=ReplyPlayback.in_data_dir(data_dir),
        )

    def touch(self, device: str) -> None:
        """A device was touched, so it holds attention (V22). Replies waiting on this Mac start where they stopped."""
        if self.playback is None:
            return
        self.playback.touch(device)
        if device == "mac":
            for reply in self._replies:
                self._start_chain(reply)

    def _load_voice_tiers_data(self) -> dict:
        """Load canonical V25 voice-tiers.json from sibling tool `give-each-ai-a-name-and-voice`."""
        candidates = (
            _runtime.tools_root() / "give-each-ai-a-name-and-voice" / "read-data" / "voice-tiers.json",
            Path(__file__).resolve().parents[3] / "give-each-ai-a-name-and-voice" / "read-data" / "voice-tiers.json",
        )
        for path in candidates:
            if path.is_file():
                return json.loads(path.read_text(encoding="utf-8"))
        return {
            "paid_prefixes": ["record:voice:elevenlabs-", "elevenlabs:", "openai:", "cartesia:", "deepgram:", "playht:", "paid:"],
            "default_local_fallback": "record:voice:kokoro-af_alloy",
            "refusal_message": "Paid voice '{voice}' is only allowed when explicitly picked by the person; falling back to local voice '{fallback}'.",
        }

    def _is_paid_voice_id(self, voice_id: str, tiers: dict) -> bool:
        vid = str(voice_id or "").strip().lower()
        if not vid:
            return False
        return any(
            str(prefix).strip().lower() and vid.startswith(str(prefix).strip().lower())
            for prefix in tiers.get("paid_prefixes", ())
        )

    def _enforce_voice_policy(self, voice: str, *, picked_by_user: bool = False) -> str:
        """V25: Enforce paid-voice-only-when-picked using canonical read-data/voice-tiers.json."""
        req = str(voice or "").strip()
        if not req:
            return ""
        tiers = self._load_voice_tiers_data()
        is_paid = self._is_paid_voice_id(req, tiers)
        if not is_paid or picked_by_user:
            self.last_voice_policy_event = {
                "requested_voice": req,
                "effective_voice": req,
                "allowed": True,
                "picked_by_user": bool(picked_by_user),
                "voice_tier": "paid" if is_paid else "free",
                "reason": None,
            }
            return req
        fallback = (
            self.voice
            if self.voice and not self._is_paid_voice_id(self.voice, tiers)
            else str(tiers.get("default_local_fallback") or "record:voice:kokoro-af_alloy")
        )
        tmpl = str(
            tiers.get("refusal_message")
            or "Paid voice '{voice}' is only allowed when explicitly picked by the person; falling back to local voice '{fallback}'."
        )
        reason = tmpl.format(voice=req, fallback=fallback)
        self.last_voice_policy_event = {
            "requested_voice": req,
            "effective_voice": fallback,
            "allowed": False,
            "picked_by_user": False,
            "voice_tier": "free",
            "reason": reason,
        }
        return fallback

    def say(
        self,
        text: str,
        voice: str | None = None,
        clock: LineClock | None = None,
        reply: str | None = None,
        *,
        voice_picked_by_user: bool = False,
        actor: str | None = None,
    ) -> None:
        """Speak `text` after every line said before it; returns at once. Held: the line is kept for release().
        `clock` is the spoken line's LineClock (V11.1). `reply` keys the line as the next part of that reply (V22): the
        part is kept in the playback row and plays on whichever device holds attention, from the next unplayed key."""
        chosen_voice = self._enforce_voice_policy(voice or self.voice, picked_by_user=voice_picked_by_user)
        if reply is not None and self.playback is not None:
            self.playback.add_part(reply, text, chosen_voice)
            self._replies.add(reply)
            self._start_chain(reply)
            return
        if self.held:
            self._kept.append((text, chosen_voice, clock))
            return
        line = {"text": text, "ended": None}
        self._lines.append(line)
        if voice_picked_by_user or actor is not None:
            coro = self._say(text, chosen_voice, clock, voice_picked_by_user=voice_picked_by_user, actor=actor)
        else:
            coro = self._say(text, chosen_voice, clock)
        task = asyncio.get_running_loop().create_task(coro)
        self._tasks.add(task)
        self._queue.append({"text": text, "voice": chosen_voice, "task": task, "clock": clock})

        def done(task: asyncio.Task) -> None:
            self._tasks.discard(task)
            self._queue = [entry for entry in self._queue if entry["task"] is not task]
            line["ended"] = time.monotonic()

        task.add_done_callback(done)

    async def hold(self) -> None:
        """Pause: hold active playback on the voice server (PR #40 V4.1) and keep every line not yet finished, in order, for release().
        Nothing is cancelled for good: the kept lines are said again (lead decision D6). Falls back to stop() if the server lacks /hold."""
        self.held = True
        for task in list(self._chain_tasks):
            task.cancel()  # a keyed part not acknowledged is said again on release()
        unfinished, self._queue = self._queue, []
        self._kept = [(entry["text"], entry["voice"], entry["clock"]) for entry in unfinished] + self._kept
        for entry in unfinished:
            entry["task"].cancel()
        client = voice_tool.load("speak_client")
        try:
            if hasattr(client, "hold"):
                try:
                    await client.hold(self.base_url)
                    self._server_held = True
                    return
                except httpx.HTTPStatusError:
                    self._server_held = False
                    await client.stop(self.base_url)
                    return
            await client.stop(self.base_url)
        except httpx.TransportError:
            self._server_held = False

    async def _resume_server(self) -> None:
        """Clear server-side playback hold (PR #40 V4.1) under the FIFO lock before resumed lines post."""
        client = voice_tool.load("speak_client")
        if not hasattr(client, "resume"):
            return
        async with self._lock:
            try:
                await client.resume(self.base_url)
            except (httpx.TransportError, httpx.HTTPStatusError):
                pass

    def release(self) -> None:
        """Resume: release server-side hold if active, then say the lines kept during the pause in order."""
        self.held = False
        if self._server_held:
            self._server_held = False
            try:
                task = asyncio.get_running_loop().create_task(self._resume_server())
                self._tasks.add(task)
                task.add_done_callback(self._tasks.discard)
            except RuntimeError:
                pass
        kept, self._kept = self._kept, []
        for text, voice, clock in kept:
            self.say(text, voice, clock)
        for reply in self._replies:
            self._start_chain(reply)

    def _start_chain(self, reply: str) -> None:
        """Plays the keyed parts of `reply` in order, from the next unplayed key, while this Mac holds attention."""
        if reply in self._chains or self.held or self.playback is None or self.playback.holder() != "mac":
            return
        self._chains.add(reply)
        task = asyncio.get_running_loop().create_task(self._chain(reply))
        self._tasks.add(task)
        self._chain_tasks.add(task)

        def done(task: asyncio.Task) -> None:
            self._tasks.discard(task)
            self._chain_tasks.discard(task)
            self._chains.discard(reply)

        task.add_done_callback(done)

    async def _chain(self, reply: str) -> None:
        while not self.held and self.playback.holder() == "mac":
            part = self.playback.next_part(reply)
            if part is None or not await self._say_keyed(reply, part):
                return

    async def _say_keyed(self, reply: str, part: dict) -> bool:
        line = {"text": part["text"], "ended": None}
        self._lines.append(line)
        try:
            return bool(await self._say(part["text"], part["voice"] or self.voice, None, keyed=(reply, part["key"])))
        finally:
            line["ended"] = time.monotonic()

    def _my_turn(self, reply: str, key: int) -> bool:
        """True only while this Mac holds attention and `key` is the next part the reply has to play."""
        part = self.playback.next_part(reply)
        return not self.held and self.playback.holder() == "mac" and part is not None and part["key"] == key

    async def _say(
        self,
        text: str,
        voice: str,
        clock: LineClock | None = None,
        keyed: tuple[str, int] | None = None,
        *,
        voice_picked_by_user: bool = False,
        actor: str | None = None,
    ) -> bool:
        effective_voice = self._enforce_voice_policy(voice, picked_by_user=voice_picked_by_user)
        async with self._lock:
            if keyed is not None and not self._my_turn(*keyed):
                return False

            def headers() -> None:
                # V8.1: Capture live CoreAudio output route + hardware latency on every spoken reply.
                route = output_device.output_route_info()
                self.last_output_route = route
                # The voice server has the sound; its device time is not seen here (G-V11-1). One row per spoken reply:
                # the reply's later sentences share this clock and do not write again.
                if clock is not None and "say_headers" not in clock.marks:
                    clock.mark("say_headers")
                    if route is not None:
                        try:
                            clock.output_route = route  # type: ignore[attr-defined]
                            clock.output_latency_ms = route.get("output_latency_ms")  # type: ignore[attr-defined]
                        except Exception:
                            pass
                    if self.timing_dir is not None:
                        keep_row(self.timing_dir, clock, self.offset)

            try:
                if clock is not None:
                    clock.mark("say_sent")
                spoken, detail = await voice_tool.load("speak_client").say(
                    self.base_url, text, effective_voice or None, on_headers=headers
                )
                self.spoken_answer_rows.append(
                    {
                        "actor": actor,
                        "requested_voice": voice or None,
                        "voice": effective_voice or None,
                        "voice_picked_by_user": bool(voice_picked_by_user),
                        "spoken": bool(spoken),
                        "text_len": len(text),
                    }
                )
                if not spoken:
                    print(f"{_runtime.get('log_prefix')} say not spoken: {detail}", file=sys.stderr, flush=True)
                    return False
                if keyed is not None:
                    self.playback.ack(keyed[0], keyed[1], "mac")
                return True
            except httpx.TransportError:
                if not self._warned:
                    self._warned = True
                    print(f"{_runtime.get('log_prefix')} say not spoken: no voice server at {self.base_url}", file=sys.stderr, flush=True)
                return False

    async def voices(self, timeout_s: float = 1.0) -> list[dict] | None:
        """The voice server's voices now ([{id, label, default}], label from its `name`), or None when it does not answer: a client that
        speaks lines itself stays silent only when this Mac really speaks them, and picks each agent's voice from these."""
        rows = await voice_tool.load("speak_client").voices(self.base_url, timeout_s)
        if rows is None:
            return None
        return [{"id": v["id"], "label": str(v.get("name") or v["id"]), "default": v.get("default") is True} for v in rows]

    async def stop(self) -> None:
        """Silence the line playing and drop every line waiting, kept ones included."""
        self.held = False
        self._server_held = False
        self._kept = []
        self._queue = []
        for task in list(self._tasks):
            task.cancel()
        try:
            await voice_tool.load("speak_client").stop(self.base_url)
        except httpx.TransportError:
            pass
