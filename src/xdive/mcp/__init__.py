"""xdive MCP tools. The app is the only live input backend."""

import asyncio
import hmac
import json
import os
import sys
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Literal

from mcp.server.fastmcp import FastMCP
from mcp.server.fastmcp.server import Settings
from mcp.types import ImageContent, TextContent
from starlette.responses import Response
from pydantic import BaseModel, Field

from ..config import load_config
from ..server import NOT_RUNNING, Session, socket_path
from ..server.wake import where_of

Mode = Literal["dry-run", "background", "drive", "guide"]
# The voice row this client's `say` lines are spoken in (audio/speak.py); "" = the brain's.
VOICE = os.environ.get("XDIVE_VOICE", "").strip() or None


class LocalHTTP(FastMCP):
    def streamable_http_app(self):
        token = os.environ.get("XDIVE_MCP_TOKEN", "")
        if len(token) < 32 or not token.isascii() or not token.isprintable() or " " in token:
            raise ValueError("Set XDIVE_MCP_TOKEN to a random token (32+ printable ASCII characters, no spaces)")
        expected = ("Bearer " + token).encode()
        app = super().streamable_http_app()

        def authenticate(next_app):
            async def handle(scope, receive, send):
                if scope["type"] == "http":
                    values = [v for k, v in scope["headers"] if k.lower() == b"authorization"]
                    if len(values) != 1 or not hmac.compare_digest(values[0], expected):
                        return await Response(status_code=401, headers={"WWW-Authenticate": "Bearer"})(
                            scope, receive, send
                        )
                await next_app(scope, receive, send)

            return handle

        app.add_middleware(authenticate)
        return app


class Decision(BaseModel):
    name: str
    kind: Literal["predicate", "choice", "score"]
    instructions: str
    options: list[str] | None = None
    levels: int | None = Field(None, ge=2, le=10)


class Bridge:
    def __init__(self):
        self.local = None
        # This MCP client (one chat or CLI agent) to the brain: what the
        # user says goes to the client they name, else the one active last.
        self.client = "mcp_" + uuid.uuid4().hex
        # What this MCP client calls itself (clientInfo.name: claude-code,
        # codex, ...), read per request by build(); None outside a request.
        self.kind = lambda: None
        # Which chat this MCP server belongs to, so speech for it can wake that chat (server/wake.py).
        self.where = where_of()
        # What `present` tells a brain that (re)starts: when this client last called, its kind, its listen name.
        self.last_call = time.monotonic()
        self.last_kind = None
        self.last_name = None

    async def close(self):
        if self.local:
            await self.local.close()
            self.local = None

    @staticmethod
    async def _open_windows(path):
        """(reader, writer, token) for the brain's loopback control port, or
        None when no brain is running (missing, stale or malformed endpoint)."""
        try:
            endpoint = json.loads(Path(path).read_text(encoding="utf-8"))
            port, token = int(endpoint["port"]), endpoint["token"]
            if not isinstance(token, str):
                return None
            async with asyncio.timeout(5):
                reader, writer = await asyncio.open_connection("127.0.0.1", port, limit=16 << 20)
        except (OSError, ValueError, KeyError, TypeError, TimeoutError):
            return None
        return reader, writer, token

    async def _open(self):
        """(reader, writer, token) for the brain's control channel, or None when no brain is running."""
        path = socket_path(int(os.getenv("XDIVE_PORT", "8765")))
        if sys.platform == "win32":
            return await self._open_windows(path)
        try:
            reader, writer = await asyncio.open_unix_connection(path, limit=16 << 20)
        except (FileNotFoundError, ConnectionRefusedError):
            return None
        return reader, writer, None

    async def stay_present(self, retry_s: float = 0.1, max_retry_s: float = 2.0):
        """Hold one `present` connection to the brain while this MCP server runs, so the brain knows this chat is
        open and wakes it when the person speaks to it; opened again whenever the brain (re)starts. The first retry
        comes `retry_s` after a connection ends (a restarted brain is found at once); while no brain answers, the
        wait doubles up to `max_retry_s`."""
        delay = retry_s
        while True:
            conn = await self._open()
            if conn is None:
                await asyncio.sleep(delay)
                delay = min(max_retry_s, delay * 2)
                continue
            delay = retry_s
            reader, writer, token = conn
            request = dict(
                op="present",
                client=self.client,
                kind=self.last_kind,
                where=self.where,
                name=self.last_name,
                ago_s=time.monotonic() - self.last_call,
            )
            if token is not None:
                request["token"] = token
            try:
                writer.write(json.dumps(request).encode() + b"\n")
                await writer.drain()
                while await reader.read(1024):
                    pass  # the brain keeps it open until it exits
            except (ConnectionError, OSError):
                pass
            finally:
                writer.close()
            await asyncio.sleep(retry_s)

    async def call(self, op, **args):
        self.last_call = time.monotonic()
        self.last_kind = self.kind() or self.last_kind
        if op == "listen" and args.get("name"):
            self.last_name = args["name"]
        conn = await self._open()
        if conn is not None:
            reader, writer, token = conn
            request = dict(op=op, client=self.client, kind=self.kind(), where=self.where, **args)
            if token is not None:
                request["token"] = token
            try:
                writer.write(json.dumps(request).encode() + b"\n")
                await writer.drain()
                response = json.loads(await reader.readline())
            finally:
                writer.close()
            if token is not None and response.get("error") == "unauthorized":
                response = {}  # endpoint file from an older run: use the local session
            if "error" in response:
                raise ValueError(response["error"])
            if "value" in response:
                await self.close()
                return response["value"]
        if op in ("listen", "whoami"):
            raise ValueError(NOT_RUNNING)  # only the app hears push to talk and names agents
        if not self.local:
            self.local = Session(load_config())
        return await self.local.call(op, **args)


def build(bridge=None, host="127.0.0.1", port=8766, *, http=False, present=False):
    """`present`: hold the brain's `present` connection while serving (the real MCP server for a chat)."""
    bridge = bridge or Bridge()

    @asynccontextmanager
    async def lifespan(server):
        held = asyncio.create_task(bridge.stay_present()) if present else None  # this chat is open while it runs
        try:
            yield {}
        finally:
            if held is not None:
                held.cancel()
            await bridge.close()

    # Resolve the SDK lifespan forward reference before settings validation.
    Settings.model_rebuild()
    server = LocalHTTP if http else FastMCP
    m = server(
        "xdive",
        host=host,
        port=port,
        stateless_http=http,
        lifespan=None if http else lifespan,
    )

    def kind():
        try:
            info = m.get_context().session.client_params.clientInfo
        except (AttributeError, LookupError, ValueError):
            return None
        return info.name[:64] if info and info.name else None

    bridge.kind = kind

    @m.resource("xdive://agent", mime_type="application/json")
    async def xdive_agent() -> str:
        """Who you are to the user: {id, name, given, kind}. `given` is the name the user gave you in the
        xdive app; when set, pass it as xdive_listen's name, and say it is the name you answer to."""
        return json.dumps(await bridge.call("whoami"))

    @m.tool()
    async def xdive_observe():
        """Return the latest JPEG, frame sequence, mode, label and task states."""
        data = await bridge.call("observe")
        jpeg = data.pop("jpeg")
        return [
            TextContent(type="text", text=json.dumps(data)),
            ImageContent(type="image", data=jpeg, mimeType="image/jpeg"),
        ]

    @m.tool()
    async def xdive_run_task(
        text: str,
        mode: Mode | None = None,
        provider: str | None = None,
        decider: str | None = None,
    ) -> dict:
        """Start a task in `mode`, or in the app's current mode (Background by default; dry-run
        without the app). Poll xdive_task_status with task_id. Drive needs explicit app consent."""
        return await bridge.call("run_task", text=text, mode=mode, provider=provider, decider=decider, voice=VOICE)

    @m.tool()
    async def xdive_task_status(id: int) -> dict:
        """Look up one task by the numeric task_id xdive_run_task returned, as `id`: its state,
        notes and outcome ("needs_input" when it ended on a question for the user,
        "completed", "stopped", or null while running). Treat the id as an opaque number. After a reconnect, a brain restart
        or an upgrade an earlier id may be unknown; then its outcome is unavailable, so check
        what actually happened before submitting the task again. An unknown id never answers
        for another task."""
        return await bridge.call("task_status", id=id)

    @m.tool()
    async def xdive_tasks() -> list[dict]:
        """List this session's active, queued, done and stopped tasks. Each has `outcome`:
        "needs_input" (done on a question for the user: bring it back to them), "completed",
        "stopped", or null while active or queued."""
        return await bridge.call("tasks")

    @m.tool()
    async def xdive_act(lines: list[str]) -> list[str]:
        """Run validated command lines in order through safety in the current mode. Coordinates are JPEG pixels."""
        return await bridge.call("act", lines=lines, voice=VOICE)

    @m.tool()
    async def xdive_point(instruction: str) -> list[str]:
        """Hand one short mouse step, e.g. 'Click the "Apply" button', to the pointer lane (Dexter).
        Its clicks, moves and scrolls run through safety in the current mode. Needs XDIVE_POINTER
        and a client capturing one target app."""
        instruction = instruction.strip()
        if not instruction:
            # Otherwise the empty line reaches the command parser and comes back
            # as "invalid command batch", which names neither the tool nor the argument.
            raise ValueError("point needs an instruction, e.g. 'Click the \"Apply\" button'")
        quoted = instruction.replace("\\", "\\\\").replace('"', '\\"')
        return await bridge.call("act", lines=[f'point "{quoted}"'], voice=VOICE)

    @m.tool()
    async def xdive_decide(questions: list[Decision]) -> list[dict]:
        """Ask predicate, choice (options) or score (levels) questions about the screen without acting."""
        return await bridge.call("decide", questions=[q.model_dump() for q in questions])

    @m.tool()
    async def xdive_stop() -> dict:
        """Cancel the current task and pending commands. A fresh frame is required to resume."""
        return await bridge.call("stop")

    @m.tool()
    async def xdive_listen(timeout_s: float = 60, name: str | None = None, background: bool = False) -> dict:
        """Wait up to timeout_s seconds (at most 600) for the next thing the user says to xdive
        with push to talk, and return {heard, text, heard_at, addressed, to}; {heard: false} when
        nothing was said for you. `name` is the name you go by (a name the user gave you in the app,
        read from the xdive://agent resource, wins): saying it reaches you. What the user
        says without naming anyone goes to the agent that called xdive most recently. While an
        agent listens, speech goes to agents, not to xdive's own planner; "stop" still stops.
        With background=true it returns at once: you stay listening, your chat is never held, and
        speech for you arrives as your chat's next turn (or waits for your next listen). Use it so
        the person can type in this chat while xdive listens."""
        if background:
            await bridge.call("listen", timeout_s=timeout_s, name=name, background=True)
            return {"heard": False, "background": True}
        heard = await bridge.call("listen", timeout_s=timeout_s, name=name)
        return {"heard": True, **heard} if heard else {"heard": False}

    @m.tool()
    async def xdive_set_mode(mode: Mode) -> dict:
        """Select a supported input mode while idle."""
        return await bridge.call("set_mode", mode=mode)

    @m.tool()
    async def xdive_set_target(app: str | None = None, capture_mode: str | None = None) -> dict:
        """Target a specific running app (e.g. 'OBS', 'Dia') for background window capture & input without stealing focus; pass app=None to return to full display."""
        return await bridge.call("set_target", app=app, capture_mode=capture_mode)

    @m.tool()
    async def xdive_virtual_display(
        action: str = "attach",
        actor_id: str = "default",
        app: str | None = None,
        create_new_window: bool = False,
        width: int = 1280,
        height: int = 800,
    ) -> dict:
        """Manage an off-screen macOS CGVirtualDisplay for an actor ('attach', 'detach', 'status'). Optionally place an app window (or a fresh Cmd+N window) onto the virtual display without stealing focus."""
        return await bridge.call(
            "virtual_display",
            action=action,
            actor_id=actor_id,
            app=app,
            create_new_window=create_new_window,
            width=width,
            height=height,
        )

    return m


def run(http):
    if not http:
        return build(present=True).run()
    host, port = http.rsplit(":", 1)
    if host != "127.0.0.1":
        raise ValueError("MCP HTTP requires 127.0.0.1")

    async def serve_http():
        # A shared local brain must survive individual stateless HTTP requests.
        bridge = Bridge()
        present = asyncio.create_task(bridge.stay_present())
        try:
            await build(bridge, host, int(port), http=True).run_streamable_http_async()
        finally:
            present.cancel()
            await bridge.close()

    asyncio.run(serve_http())
