"""Windows control channel: loopback TCP port + per-run token.

The token server and the endpoint reader are plain asyncio TCP, so they are
tested on every platform; the end-to-end serve test runs only on Windows.
"""

from __future__ import annotations

import asyncio
import json
import sys
from contextlib import asynccontextmanager

import pytest

from xdive import server
from xdive._budag import rust_daemon_op
from xdive.config import Config


async def ask(port, payload):
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    try:
        writer.write((json.dumps(payload) + "\n").encode())
        await writer.drain()
        return json.loads(await reader.readline())
    finally:
        writer.close()


def test_control_port_needs_the_run_token_and_removes_its_endpoint(tmp_path):
    async def run():
        path = tmp_path / "control-1.json"
        control = await server._start_windows_control(server.Hub(Config()), path)
        async with control:
            endpoint = json.loads(path.read_text(encoding="utf-8"))
            assert set(endpoint) == {"port", "token"} and len(endpoint["token"]) == 64
            port = endpoint["port"]
            assert await ask(port, {"op": "tasks"}) == {"error": "unauthorized"}
            assert await ask(port, {"op": "tasks", "token": "wrong"}) == {"error": "unauthorized"}
            assert await ask(port, {"op": "tasks", "token": endpoint["token"]}) == {"offline": True}
        assert not path.exists()

    asyncio.run(run())


def test_bridge_reads_the_endpoint_or_falls_back(tmp_path):
    good = tmp_path / "good.json"
    good.write_text(json.dumps({"port": 12345, "token": "tok-123"}), encoding="utf-8")
    ep = rust_daemon_op("mcp_read_windows_endpoint", path=str(good))["endpoint"]
    assert ep == {"port": 12345, "token": "tok-123"}
    for bad in ({"port": 12345}, {"port": "x", "token": "t"}, {"port": 12345, "token": 5}, []):
        (tmp_path / "bad.json").write_text(json.dumps(bad), encoding="utf-8")
        assert rust_daemon_op("mcp_read_windows_endpoint", path=str(tmp_path / "bad.json"))["endpoint"] is None, bad
    assert rust_daemon_op("mcp_read_windows_endpoint", path=str(tmp_path / "missing.json"))["endpoint"] is None
