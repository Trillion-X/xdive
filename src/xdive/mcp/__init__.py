"""xdive MCP tools. Thin L101 FastMCP shell delegating auth/framing/validation to Rust `xdive-daemon`."""

import asyncio
import json
import os
import sys
import time
import uuid
from contextlib import asynccontextmanager
from typing import Literal

from mcp.server.fastmcp import FastMCP
from mcp.server.fastmcp.server import Settings
from mcp.types import ImageContent, TextContent
from pydantic import BaseModel, Field
from starlette.responses import Response

from .._budag import rust_daemon_op
from ..config import load_config
from ..server import NOT_RUNNING, Session, socket_path
from ..server.wake import where_of

Mode = Literal["dry-run", "background", "drive", "guide"]
# The voice row this client's `say` lines are spoken in (audio/speak.py); "" = the brain's.
VOICE = os.environ.get("XDIVE_VOICE", "").strip() or None


class LocalHTTP(FastMCP):
    def streamable_http_app(self):
        expected = rust_daemon_op("mcp_validate_token", token=os.environ.get("XDIVE_MCP_TOKEN", ""))["expected"]
        app = super().streamable_http_app()

        def authenticate(next_app):
            async def handle(scope, receive, send):
                if scope["type"] == "http":
                    vals = [v.decode("latin-1") for k, v in scope["headers"] if k.lower() == b"authorization"]
                    if not rust_daemon_op("mcp_check_bearer_auth", values=vals, expected=expected)["authorized"]:
                        return await Response(status_code=401, headers={"WWW-Authenticate": "Bearer"})(scope, receive, send)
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
        """(reader, writer, token) for the brain's loopback control port, or None when no brain is running."""
        ep = rust_daemon_op("mcp_read_windows_endpoint", path=str(path)).get("endpoint")
        if not isinstance(ep, dict):
            return None
        try:
            async with asyncio.timeout(5):
                reader, writer = await asyncio.open_connection("127.0.0.1", int(ep["port"]), limit=16 << 20)
        except (OSError, ValueError, TimeoutError):
            return None
        return reader, writer, str(ep["token"])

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
        """Hold one `present` connection to the brain while this MCP server runs, with Rust-computed backoff."""
        delay = retry_s
        while True:
            conn = await self._open()
            if conn is None:
                await asyncio.sleep(delay)
                delay = float(rust_daemon_op("mcp_next_backoff", delay=delay, max_retry_s=max_retry_s)["delay"])
                continue
            delay = retry_s
            reader, writer, token = conn
            payload = rust_daemon_op(
                "mcp_build_control_request",
                req_op="present",
                client=self.client,
                kind=self.last_kind,
                where=self.where,
                extra={"name": self.last_name, "ago_s": time.monotonic() - self.last_call},
                token=token,
            )["line"].encode()
            try:
                writer.write(payload)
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
            payload = rust_daemon_op(
                "mcp_build_control_request",
                req_op=op,
                client=self.client,
                kind=self.kind(),
                where=self.where,
                extra=args,
                token=token,
            )["line"].encode()
            try:
                writer.write(payload)
                await writer.drain()
                raw_reply = (await reader.readline()).decode("utf-8", errors="replace")
            finally:
                writer.close()
            unwrapped = rust_daemon_op("mcp_unwrap_control_response", raw_line=raw_reply, has_token=(token is not None))
            if unwrapped["handled"]:
                await self.close()
                return unwrapped["value"]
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
        return rust_daemon_op("mcp_sanitize_client_kind", name=getattr(info, "name", None)).get("kind")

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
        line = rust_daemon_op("mcp_format_point", instruction=instruction)["line"]
        return await bridge.call("act", lines=[line], voice=VOICE)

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
        heard = await bridge.call("listen", timeout_s=timeout_s, name=name, **({"background": True} if background else {}))
        return dict(rust_daemon_op("mcp_format_listen_result", heard=heard, background=bool(background))["result"])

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
    parsed = rust_daemon_op("mcp_parse_http_bind", http=http)
    host, port = str(parsed["host"]), int(parsed["port"])

    async def serve_http():
        # A shared local brain must survive individual stateless HTTP requests.
        bridge = Bridge()
        present = asyncio.create_task(bridge.stay_present())
        try:
            await build(bridge, host, port, http=True).run_streamable_http_async()
        finally:
            present.cancel()
            await bridge.close()

    asyncio.run(serve_http())
