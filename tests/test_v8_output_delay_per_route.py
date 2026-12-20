"""V8: Live CoreAudio output route latency measurement + afplay deletion / CoreAudio default verification."""

from __future__ import annotations

import asyncio
import json
import shutil
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

from xdive.audio import output_device
from xdive.audio.speak import Speaker

REPO_ROOT = Path(__file__).resolve().parents[1]
VOICE_SERVER_DIR = REPO_ROOT / "tools" / "voice-local-server"


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS CoreAudio live probe")
def test_v8_live_coreaudio_output_route_latency_per_device():
    default = output_device.output_route_info()
    assert default is not None
    assert default["is_default"] is True
    assert default["sample_rate_hz"] > 0
    assert default["output_latency_ms"] >= 0.0
    assert default["device_name"]
    assert default["route_kind"]

    routes = output_device.all_output_routes()
    assert len(routes) >= 1
    assert any(r["is_default"] for r in routes)
    for r in routes:
        assert r["sample_rate_hz"] > 0
        assert r["output_latency_ms"] >= 0.0
        assert r["total_frames"] == (
            r["device_latency_frames"]
            + r["safety_offset_frames"]
            + r["buffer_frames"]
            + r["stream_latency_frames"]
        )


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS CoreAudio Swift daemon probe")
def test_v8_coreaudio_player_swift_compiles_and_reports_live_route_latency(tmp_path):
    swiftc = shutil.which("swiftc") or "/usr/bin/swiftc"
    if not Path(swiftc).is_file():
        pytest.skip("swiftc unavailable")
    src = VOICE_SERVER_DIR / "do-work" / "coreaudio_player.swift"
    binary = tmp_path / "coreaudio-player-v8"
    comp = subprocess.run([swiftc, "-O", str(src), "-o", str(binary)], capture_output=True, text=True, timeout=60)
    assert comp.returncode == 0, comp.stderr

    # Query ready + latency + quit without emitting any sound
    proc = subprocess.run(
        [str(binary)],
        input='{"op":"latency"}\n{"op":"quit"}\n',
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert proc.returncode == 0, proc.stderr
    events = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    by_event = {e["event"]: e for e in events}
    assert "ready" in by_event and "latency" in by_event
    lat_ev = by_event["latency"]
    assert isinstance(lat_ev["output_latency_ms"], (int, float))
    assert lat_ev["output_latency_ms"] >= 0.0
    route = lat_ev["output_route"]
    assert route["device_name"]
    assert route["sample_rate_hz"] > 0
    assert route["route_kind"]


def test_v8_afplay_legacy_path_deleted_and_coreaudio_is_default():
    playback = json.loads((VOICE_SERVER_DIR / "read-data" / "playback.json").read_text(encoding="utf-8"))
    assert playback["default_backend"] == "coreaudio"
    assert "afplay" not in playback["supported_backends"]
    assert "legacy_opt_in_backends" not in playback
    assert "afplay" in playback["deleted_legacy_backends"]

    serve_src = (VOICE_SERVER_DIR / "serve.mjs").read_text(encoding="utf-8")
    assert "/usr/bin/afplay" not in serve_src
    assert "backend === 'afplay'" not in serve_src

    node = shutil.which("node")
    if node:
        serve_uri = (VOICE_SERVER_DIR / "serve.mjs").as_uri()
        script = f"""
        import assert from 'node:assert/strict';
        import {{ resolvePlaybackBackend }} from {json.dumps(serve_uri)};
        assert.equal(resolvePlaybackBackend({{ argv: ['node', 'serve.mjs'], env: {{}} }}), 'coreaudio');
        assert.throws(() => resolvePlaybackBackend({{ argv: ['node', 'serve.mjs', '--playback', 'afplay'], env: {{}} }}));
        assert.throws(() => resolvePlaybackBackend({{ argv: ['node', 'serve.mjs'], env: {{ XDIVE_VOICE_PLAYBACK: 'afplay' }} }}));
        console.log('V8_AFPLAY_DELETED_OK');
        """
        proc = subprocess.run([node, "--input-type=module", "-e", script], capture_output=True, text=True, timeout=15)
        assert proc.returncode == 0, proc.stderr or proc.stdout
        assert "V8_AFPLAY_DELETED_OK" in proc.stdout


def test_v8_speaker_attaches_live_output_route_latency_on_every_reply(monkeypatch):
    fake_route = {
        "device_id": 77,
        "device_name": "MacBook Pro Speakers",
        "transport": "bltn",
        "route_kind": "builtin",
        "sample_rate_hz": 48000.0,
        "device_latency_frames": 300,
        "safety_offset_frames": 64,
        "buffer_frames": 512,
        "stream_latency_frames": 100,
        "total_frames": 976,
        "output_latency_ms": 20.33,
        "is_default": True,
    }
    monkeypatch.setattr(output_device, "output_route_info", lambda: fake_route)

    class FakeSpeakClient:
        async def say(self, base_url, text, voice, on_headers=None):
            if on_headers is not None:
                on_headers()
            return True, "ok"

    # Load fresh speak module (bypassing conftest's Speaker._say no-op stub) with FakeSpeakClient
    from xdive.audio import speak as speak_mod
    from xdive.audio import voice_tool

    monkeypatch.setattr(voice_tool, "load", lambda name: FakeSpeakClient())
    import importlib

    reloaded = importlib.reload(speak_mod)
    monkeypatch.setattr(reloaded.output_device, "output_route_info", lambda: fake_route)
    monkeypatch.setattr(reloaded.voice_tool, "load", lambda name: FakeSpeakClient())

    class FakeClock:
        def __init__(self):
            self.marks = {}

        def mark(self, name):
            self.marks[name] = 1.0

    sp = reloaded.Speaker("http://127.0.0.1:8179/v1")
    clock = FakeClock()
    ok = asyncio.run(sp._say("hello world", "af_heart", clock=clock))
    assert ok is True
    assert sp.last_output_route == fake_route
    assert clock.output_route == fake_route
    assert clock.output_latency_ms == 20.33
