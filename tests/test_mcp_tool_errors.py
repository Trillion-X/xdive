"""Pure-Rust MCP parity tests (`xdive-daemon mcp` stdio and `POST /mcp` Streamable HTTP).

Legacy Python `src/xdive/mcp/` is retired (L030). These tests exercise the real
native `xdive-daemon` binary directly — zero mocks, zero Python MCP shim.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent


def _daemon_bin() -> Path:
    exe = "xdive-daemon.exe" if sys.platform == "win32" else "xdive-daemon"
    cands = []
    if env_p := os.environ.get("XDIVE_DAEMON_BIN"):
        cands.append(Path(env_p))
    cands.extend(
        [
            REPO_ROOT / "crates" / "xdive-daemon" / "target" / "debug" / exe,
            REPO_ROOT / "crates" / "xdive-daemon" / "target" / "release" / exe,
        ]
    )
    for p in cands:
        if p.is_file() and os.access(p, os.X_OK):
            return p
    found = shutil.which(exe)
    if found:
        return Path(found)
    pytest.skip("xdive-daemon binary not built")


def test_python_mcp_package_is_retired():
    assert not (REPO_ROOT / "src" / "xdive" / "mcp").exists()


def test_rust_mcp_stdio_lists_34_tools_and_reports_clean_errors():
    bin_path = _daemon_bin()
    requests = [
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2025-03-26", "clientInfo": {"name": "pytest"}},
        },
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {"name": "xdive_point", "arguments": {"instruction": ""}},
        },
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "xdive_nonexistent", "arguments": {}}},
    ]
    payload = "\n".join(json.dumps(r) for r in requests) + "\n{bad-json\n"
    proc = subprocess.run(
        [str(bin_path), "mcp", "--no-present", "--socket", "/tmp/xdive-nonexistent-mcp-test.sock"],
        input=payload,
        text=True,
        capture_output=True,
        timeout=15,
        check=True,
    )
    replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    by_id = {r.get("id"): r for r in replies}
    assert by_id[1]["result"]["serverInfo"]["name"] == "xdive-daemon"
    tools = by_id[2]["result"]["tools"]
    assert len(tools) == 34 and all(t.get("description") and t.get("inputSchema") for t in tools)
    # Bad argument on xdive_point comes back as structured isError with "instruction"
    pt = by_id[3]["result"]
    assert pt["isError"] is True
    pt_text = " ".join(c.get("text", "") for c in pt["content"])
    assert "instruction" in pt_text and "Traceback" not in pt_text
    # Unknown tool comes back as structured isError
    unk = by_id[4]["result"]
    assert unk["isError"] is True
    assert "unknown tool" in unk["content"][0]["text"]
    # Invalid JSON yields -32700 parse error
    assert by_id[None]["error"]["code"] == -32700


def test_rust_http_post_mcp_end_to_end():
    bin_path = _daemon_bin()
    with tempfile.TemporaryDirectory(prefix="xm-py-") as tmp:
        sock = Path(tmp) / "c.sock"
        rules = Path(tmp) / "rules.json"
        env = {**os.environ, "XDIVE_SKIP_URL_FILE": "1"}
        proc = subprocess.Popen(
            [
                str(bin_path),
                "--socket",
                str(sock),
                "--http-port",
                "0",
                "--auto-approve-rules",
                str(rules),
                "--no-native-engines",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            assert proc.stdout is not None
            ready = json.loads(proc.stdout.readline())
            base_url = ready["http_url"]

            def post_mcp(body: bytes):
                req = urllib.request.Request(
                    f"{base_url}/mcp",
                    data=body,
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                try:
                    with urllib.request.urlopen(req, timeout=5) as resp:
                        return resp.status, resp.read().decode("utf-8")
                except urllib.error.HTTPError as exc:
                    return exc.code, exc.read().decode("utf-8")

            # Invalid JSON -> 400
            code, body = post_mcp(b"{oops")
            assert code == 400 and json.loads(body)["error"]["code"] == -32700

            # Notification -> 202 empty body
            code, body = post_mcp(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}).encode())
            assert code == 202 and body == ""

            # tools/list -> 200 with 34 tools
            code, body = post_mcp(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode())
            assert code == 200
            tools = json.loads(body)["result"]["tools"]
            assert len(tools) == 34

            # tools/call -> live control socket round-trip
            code, body = post_mcp(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "tools/call",
                        "params": {"name": "xdive_actors", "arguments": {}},
                    }
                ).encode()
            )
            assert code == 200
            res = json.loads(body)["result"]
            assert res["isError"] is False
            assert json.loads(res["content"][0]["text"])["ok"] is True
        finally:
            proc.terminate()
            proc.wait(timeout=5)
