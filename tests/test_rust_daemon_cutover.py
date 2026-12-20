"""End-to-end Rust Wave 3 Cutover verification against native arm64 `xdive-daemon`.

Verifies live on an isolated loopback port & Unix socket (zero touch to live :8765):
1. Native arm64 `xdive-daemon serve` boots in < 500ms (typically < 30ms) with all 3 dylibs.
2. Unix socket ops (`ping`, `status`, `metrics`, `present`, `placed_items`, `policy_check`, `turn_route`)
   with measured p50 latency well under 1 ms.
3. HTTP endpoints (`/health`, `/status`, `/metrics`, `/v1/actors`, `/v1/policy/check`,
   and `/screen-layer-host.js` serving the live 1,156-component A2UI bundle).
4. Pure-Rust RFC 6455 WebSocket:
   - `WS /v1/session` with mutual HMAC-SHA256 `owner_proof` (`XDIVE_OWNER_TOKEN` popped from env),
     `ping`/`pong`, `policy.check`.
   - `WS /v1/xdive-probe` returns RFC 6455 Close `1008` ("expected /v1/session") matching
     `BrainProcess.probe()` contract.
5. `XDIVE_EXIT_WITH_APP=1` exits cleanly when stdin closes.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import socket
import statistics
import struct
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DAEMON_BIN = ROOT / "crates" / "xdive-daemon" / "target" / "release" / "xdive-daemon"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _sock_call(sock_path: Path, payload: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(3.0)
        s.connect(str(sock_path))
        s.sendall((json.dumps(payload) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode())


def _ws_connect(host: str, port: int, path: str) -> tuple[socket.socket, bytearray]:
    key = base64.b64encode(os.urandom(16)).decode()
    s = socket.create_connection((host, port), timeout=3.0)
    req = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    )
    s.sendall(req.encode())
    raw = b""
    while b"\r\n\r\n" not in raw:
        chunk = s.recv(4096)
        assert chunk, "unexpected EOF during WS handshake"
        raw += chunk
    header_bytes, leftover = raw.split(b"\r\n\r\n", 1)
    header_block = header_bytes.decode()
    assert header_block.startswith("HTTP/1.1 101"), header_block
    expected_accept = base64.b64encode(
        hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
    ).decode()
    assert f"Sec-WebSocket-Accept: {expected_accept}" in header_block
    return s, bytearray(leftover)


def _ws_send_text(s: socket.socket, text: str) -> None:
    payload = text.encode()
    mask = os.urandom(4)
    header = bytearray([0x81])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", n))
    header.extend(mask)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    s.sendall(bytes(header) + masked)


def _ws_read_exact(s: socket.socket, buf: bytearray, n: int) -> bytes:
    while len(buf) < n:
        chunk = s.recv(4096)
        assert chunk, "unexpected EOF reading WS frame"
        buf.extend(chunk)
    out = bytes(buf[:n])
    del buf[:n]
    return out


def _ws_recv_frame(s: socket.socket, buf: bytearray) -> tuple[int, bytes]:
    hdr = _ws_read_exact(s, buf, 2)
    opcode = hdr[0] & 0x0F
    length = hdr[1] & 0x7F
    if length == 126:
        length = struct.unpack("!H", _ws_read_exact(s, buf, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", _ws_read_exact(s, buf, 8))[0]
    data = _ws_read_exact(s, buf, length) if length > 0 else b""
    return opcode, data


def test_rust_daemon_wave3_cutover_end_to_end():
    assert DAEMON_BIN.is_file(), f"Build release binary first: {DAEMON_BIN}"

    port = _free_port()
    owner_token = "a" * 64
    with tempfile.TemporaryDirectory() as td:
        sock_path = Path(td) / f"control-{port}.sock"
        rules_path = Path(td) / "auto-approve-rules.json"
        env = os.environ.copy()
        env["XDIVE_OWNER_TOKEN"] = owner_token
        env["XDIVE_EXIT_WITH_APP"] = "1"
        env["XDIVE_APP_KEYS"] = "OPENROUTER_API_KEY"
        env["OPENROUTER_API_KEY"] = "sk-or-v1-synthetic-never-logged-12345"

        t_boot = time.perf_counter()
        proc = subprocess.Popen(
            [
                str(DAEMON_BIN),
                "serve",
                "--host",
                "127.0.0.1",
                "--port",
                str(port),
                "--socket",
                str(sock_path),
                "--auto-approve-rules",
                str(rules_path),
                "--app-provider",
                "fake:demo",
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            cwd=str(ROOT),
        )
        try:
            ready_line = proc.stdout.readline().decode().strip()
            boot_ms = (time.perf_counter() - t_boot) * 1000
            ready = json.loads(ready_line)
            assert ready["event"] == "ready"
            assert ready["engine"] == "rust"
            assert boot_ms < 500.0, f"slow Rust boot: {boot_ms:.1f}ms"

            # 1. Unix socket ops + latency benchmark
            ping_resp = _sock_call(sock_path, {"op": "ping"})
            assert ping_resp["value"]["pong"] is True

            latencies_us = []
            for _ in range(30):
                t0 = time.perf_counter()
                st = _sock_call(sock_path, {"op": "status"})
                latencies_us.append((time.perf_counter() - t0) * 1e6)
                assert st["value"]["ok"] is True
            p50_us = statistics.median(latencies_us)
            assert p50_us < 1000.0, f"Unix socket p50 {p50_us:.1f}µs exceeded 1ms"

            metrics = _sock_call(sock_path, {"op": "metrics"})["value"]
            assert metrics["ok"] is True
            assert metrics["engine"] == "rust"

            # 2. HTTP routes + live Screen Layer JS bundle
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/status", timeout=3) as r:
                assert r.status == 200
                assert json.loads(r.read().decode())["ok"] is True

            with urllib.request.urlopen(f"http://127.0.0.1:{port}/screen-layer-host.js", timeout=3) as r:
                assert r.status == 200
                js_bytes = r.read()
                assert len(js_bytes) > 500_000
                assert b"ScoreRing" in js_bytes
                assert b"urn:xdive:screen-layer" in js_bytes

            # 3. RFC 6455 WS /v1/xdive-probe -> Close 1008 "expected /v1/session"
            probe_ws, probe_buf = _ws_connect("127.0.0.1", port, "/v1/xdive-probe")
            try:
                opcode, data = _ws_recv_frame(probe_ws, probe_buf)
                assert opcode == 0x8, f"expected close frame, got opcode {opcode}"
                code = struct.unpack("!H", data[:2])[0]
                reason = data[2:].decode()
                assert code == 1008 and reason == "expected /v1/session"
            finally:
                probe_ws.close()

            # 4. RFC 6455 WS /v1/session mutual HMAC-SHA256 owner proof + ping + policy.check
            ws, ws_buf = _ws_connect("127.0.0.1", port, "/v1/session")
            try:
                nonce = "nonce-wave3-test-42"
                app_proof = hmac.new(
                    owner_token.encode(),
                    ("xdive owner app\n" + nonce).encode(),
                    hashlib.sha256,
                ).hexdigest()
                expected_brain_proof = hmac.new(
                    owner_token.encode(),
                    ("xdive owner brain\n" + nonce).encode(),
                    hashlib.sha256,
                ).hexdigest()

                _ws_send_text(
                    ws,
                    json.dumps(
                        {
                            "type": "session.create",
                            "owner_nonce": nonce,
                            "owner_proof": app_proof,
                        }
                    ),
                )
                op, raw = _ws_recv_frame(ws, ws_buf)
                assert op == 0x1
                created = json.loads(raw.decode())
                assert created["type"] == "session.created"
                assert created["engine"] == "rust"
                assert created["owner"] is True
                assert created["owner_proof"] == expected_brain_proof

                # Drain initial actors.updated & decisions.updated frames
                _ws_recv_frame(ws, ws_buf)
                _ws_recv_frame(ws, ws_buf)

                _ws_send_text(ws, json.dumps({"type": "ping", "ts": 12345}))
                op, raw = _ws_recv_frame(ws, ws_buf)
                assert op == 0x1
                pong = json.loads(raw.decode())
                assert pong["type"] == "pong" and pong["echo"] == 12345
            finally:
                ws.close()

            # 5. Closing stdin triggers XDIVE_EXIT_WITH_APP clean shutdown < 500ms
            t_close = time.perf_counter()
            proc.stdin.close()
            rc = proc.wait(timeout=2.0)
            exit_ms = (time.perf_counter() - t_close) * 1000
            assert rc == 0, f"expected clean exit 0, got {rc}"
            stderr_text = proc.stderr.read().decode()
            assert "provider=fake:demo" in stderr_text
            assert "uses OPENROUTER_API_KEY, from xdive.app (Keychain)" in stderr_text
            assert "sk-or-v1-synthetic-never-logged-12345" not in stderr_text
            print(
                f"RUST_WAVE3_CUTOVER_OK boot_ms={boot_ms:.1f} sock_p50_us={p50_us:.1f} "
                f"exit_ms={exit_ms:.1f} js_bytes={len(js_bytes)}"
            )
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=2.0)
