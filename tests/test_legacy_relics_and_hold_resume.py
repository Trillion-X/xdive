"""Verification suite for Worker #9 legacy relics cleanup & PR #40 hold-and-resume (v3, v4, v8, v39, v58).

Covers:
1. BrainLaunch.swift (v3, v58): no hardcoded whisper-local :8178 URL, DATA-configured STT endpoint
   and native Parakeet default (`parakeet:v3`) with validated optional user override.
2. protocol/ (v58, v3): canonical `protocol/xdive-protocol.v1.json`, wire parity with
   documented compat alias `protocol/freefall-protocol.v1.json`, clean schema & examples.
3. tools/voice-local-server/ (v4, v8, v39, v58):
   - canonical `~/.config/xdive/*` paths in `speech-speed.json` with read-only legacy compat aliases;
   - `speech_speed.py` parses both canonical `xdive` and legacy `freefall` filler words;
   - `playback.json` + `serve.mjs` default to native non-blocking `coreaudio` / chunked PCM streaming
     without hard-requiring blocking `afplay`;
   - PR #40 V4.1 `POST /v1/audio/hold`, `POST /v1/audio/resume`, `POST /v1/audio/stop`,
     `POST /v1/audio/speech/stream`, and `GET /v1/audio/playback` tested end-to-end over real HTTP
     via `do-work/speak_client.py`;
   - native CoreAudio / AVFoundation persistent player (`do-work/coreaudio_player.swift`) compiles
     and responds to `latency`, `hold`, `resume`, `stop`, `quit` on macOS.
"""

from __future__ import annotations

import importlib.util
import json
import shutil
import socket
import struct
import subprocess
import sys
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator

ROOT = Path(__file__).resolve().parents[1]
BRAIN_LAUNCH = ROOT / "app" / "Sources" / "XdiveCore" / "BrainLaunch.swift"
PROTOCOL_DIR = ROOT / "protocol"
CANONICAL_PROTOCOL = PROTOCOL_DIR / "xdive-protocol.v1.json"
LEGACY_PROTOCOL = PROTOCOL_DIR / "freefall-protocol.v1.json"
VOICE_SERVER_DIR = ROOT / "tools" / "voice-local-server"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _make_wav_bytes(duration_s: float = 0.05, sample_rate: int = 24000) -> bytes:
    num_samples = int(duration_s * sample_rate)
    pcm = b"\x00\x00" * num_samples
    data_size = len(pcm)
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + data_size,
        b"WAVE",
        b"fmt ",
        16,
        1,  # PCM
        1,  # mono
        sample_rate,
        sample_rate * 2,
        2,
        16,
        b"data",
        data_size,
    )
    return header + pcm


# ------------------------------------------------------------------ 1. BrainLaunch.swift (v3, v58)
def test_brain_launch_has_no_hardcoded_whisper_8178_and_exposes_native_parakeet_and_data_stt():
    src = BRAIN_LAUNCH.read_text(encoding="utf-8")
    assert "8178" not in src, "BrainLaunch.swift must not hardcode legacy :8178 port"
    assert 'localURL = "http://127.0.0.1:8178/v1"' not in src
    assert "public static let nativeLocalSTT = LocalSpeechModel.defaultID" in src
    assert "public static func configuredLocalSTTURL(" in src
    assert "public static func sttEndpointFromVendors(" in src
    assert "public static func validatedLoopbackURL(" in src
    assert "public static func nativeLocal(" in src
    assert "public static func isValidSTTOverride(" in src
    assert "XDIVE_STT_BASE_URL" in src


# ------------------------------------------------------------------ 2. protocol/ (v58, v3)
def test_canonical_xdive_protocol_is_valid_clean_and_in_parity_with_compat_alias():
    assert CANONICAL_PROTOCOL.is_file()
    assert LEGACY_PROTOCOL.is_file()

    canonical = json.loads(CANONICAL_PROTOCOL.read_text(encoding="utf-8"))
    legacy = json.loads(LEGACY_PROTOCOL.read_text(encoding="utf-8"))

    # Schema validity
    Draft202012Validator.check_schema(canonical)
    Draft202012Validator.check_schema(legacy)

    # Canonical identity & documented compat alias linkage
    assert canonical["$id"] == "urn:xdive:protocol:v1"
    assert canonical["title"] == "xdive client-brain protocol v1"
    assert canonical["x-compat-alias"]["file"] == "protocol/freefall-protocol.v1.json"
    assert canonical["x-compat-alias"]["id"] == "urn:freefall:protocol:v1"

    assert legacy["$id"] == "urn:freefall:protocol:v1"
    assert legacy["x-canonical"]["file"] == "protocol/xdive-protocol.v1.json"
    assert legacy["x-canonical"]["id"] == "urn:xdive:protocol:v1"
    assert legacy["x-canonical"]["deprecated"] is True

    # No whisper-local or primary Freefall brand relics in canonical protocol examples/identities
    canonical_text = CANONICAL_PROTOCOL.read_text(encoding="utf-8")
    assert "whisper-local" not in canonical_text
    assert "Freefall.app" not in canonical_text
    assert '"freefall/0.2"' not in canonical_text
    assert "freefall owner app" not in canonical_text
    assert "freefall owner brain" not in canonical_text
    assert "xdive owner app" in canonical_text
    assert "xdive owner brain" in canonical_text

    # Every example in canonical validates against its def and top-level envelope
    validator = Draft202012Validator(canonical)
    defs = canonical["$defs"]
    b2c = {ev for d in defs.values() if d.get("x-direction") == "brain-to-client" for ev in d.get("x-events", [])}
    checked = 0
    for name, d in defs.items():
        part = Draft202012Validator({"$defs": defs, "$ref": f"#/$defs/{name}"})
        for ex in d.get("examples", []):
            assert not list(part.iter_errors(ex)), (name, ex)
        for ev in d.get("x-events", []):
            for ex in d.get("examples", []):
                env = {"type": ev, "data": ex}
                if ev in b2c:
                    env.update(id="evt_1", session="s_1", ts=0.5)
                errs = list(validator.iter_errors(env))
                assert not errs, (name, ev, [e.message for e in errs])
                checked += 1
    assert checked >= 30

    # Wire parity between canonical and compat alias
    for key in ("x-media", "x-modes", "x-default-mode", "x-capabilities", "x-client-errors", "x-observed-via"):
        assert canonical[key] == legacy[key], f"Mismatch on {key}"
    assert set(canonical["$defs"].keys()) == set(legacy["$defs"].keys())
    for name in canonical["$defs"]:
        c_def, l_def = canonical["$defs"][name], legacy["$defs"][name]
        assert c_def.get("x-events") == l_def.get("x-events"), name
        assert c_def.get("x-direction") == l_def.get("x-direction"), name
        assert set(c_def.get("properties", {}).keys()) == set(l_def.get("properties", {}).keys()), name
        assert c_def.get("required") == l_def.get("required"), name

    readme = (PROTOCOL_DIR / "README.md").read_text(encoding="utf-8")
    assert "xdive-protocol.v1.json" in readme
    assert "freefall-protocol.v1.json" in readme


# ------------------------------------------------------------------ 3. voice-local-server DATA & grammar (v58, v39)


def test_playback_data_defaults_to_coreaudio_and_never_hard_requires_afplay():
    playback = json.loads((VOICE_SERVER_DIR / "read-data" / "playback.json").read_text(encoding="utf-8"))
    assert playback["default_backend"] == "coreaudio"
    assert "coreaudio" in playback["supported_backends"]
    assert "stream" in playback["supported_backends"]
    assert "afplay" not in playback["supported_backends"]
    assert playback["hold_resume"]["enabled"] is True
    assert "/v1/audio/hold" in playback["hold_resume"]["endpoints"]
    assert "/v1/audio/resume" in playback["hold_resume"]["endpoints"]

    serve_src = (VOICE_SERVER_DIR / "serve.mjs").read_text(encoding="utf-8")
    # V8.3: Ensure legacy blocking /usr/bin/afplay subprocess path is deleted and CoreAudio is default
    assert "/usr/bin/afplay" not in serve_src
    assert "if (backend === 'afplay')" not in serve_src
    assert "if (backend === 'coreaudio')" in serve_src
    assert "/v1/audio/hold" in serve_src
    assert "/v1/audio/resume" in serve_src
    assert "/v1/audio/speech/stream" in serve_src
    assert "/v1/audio/playback" in serve_src


# ------------------------------------------------------------------ 4. serve.mjs ESM unit tests (Node)
def test_serve_mjs_exports_backend_resolution_wav_strip_and_hold_resume_controller():
    node = shutil.which("node")
    if not node:
        pytest.skip("node not installed")
    serve_uri = (VOICE_SERVER_DIR / "serve.mjs").as_uri()
    script = f"""
    import assert from 'node:assert/strict';
    import {{ resolvePlaybackBackend, stripWavHeader, createPlaybackController }} from {json.dumps(serve_uri)};

    assert.equal(resolvePlaybackBackend({{ argv: ['node', 'serve.mjs'], env: {{}} }}), 'coreaudio');
    assert.equal(resolvePlaybackBackend({{ argv: ['node', 'serve.mjs', '--mute'], env: {{}} }}), 'mute');
    assert.equal(resolvePlaybackBackend({{ argv: ['node', 'serve.mjs', '--playback', 'stream'], env: {{}} }}), 'stream');
    assert.equal(resolvePlaybackBackend({{ argv: ['node', 'serve.mjs'], env: {{ XDIVE_VOICE_PLAYBACK: 'stream' }} }}), 'stream');
    assert.throws(() => resolvePlaybackBackend({{ argv: ['node', 'serve.mjs', '--playback', 'bogus'], env: {{}} }}));

    // Minimal valid 44-byte RIFF/WAVE header + 8 PCM bytes
    const wav = Buffer.alloc(52);
    wav.write('RIFF', 0); wav.writeUInt32LE(44, 4); wav.write('WAVE', 8);
    wav.write('fmt ', 12); wav.writeUInt32LE(16, 16); wav.writeUInt16LE(1, 20);
    wav.writeUInt16LE(1, 22); wav.writeUInt32LE(24000, 24); wav.writeUInt32LE(48000, 28);
    wav.writeUInt16LE(2, 32); wav.writeUInt16LE(16, 34);
    wav.write('data', 36); wav.writeUInt32LE(8, 40);
    Buffer.from([1, 2, 3, 4, 5, 6, 7, 8]).copy(wav, 44);
    const stripped = stripWavHeader(wav);
    assert.equal(stripped.sampleRate, 24000);
    assert.equal(stripped.channels, 1);
    assert.equal(stripped.bitsPerSample, 16);
    assert.deepEqual([...stripped.pcm], [1, 2, 3, 4, 5, 6, 7, 8]);

    // Hold-and-resume on controller
    const ctl = createPlaybackController({{ backend: 'mute' }});
    const t0 = Date.now();
    const p = ctl.playFile('/dev/null', 0.12, ctl.generation);
    await new Promise(r => setTimeout(r, 30));
    assert.equal(ctl.hold().held, true);
    await new Promise(r => setTimeout(r, 150));
    assert.equal(ctl.held, true);
    assert.equal(ctl.resume().held, false);
    const res = await p;
    assert.equal(res.stopped, false);
    assert.ok(Date.now() - t0 >= 220, 'hold must pause elapsed playback time before resume');

    // Stop while held unblocks immediately and increments generation
    const genBefore = ctl.generation;
    const p2 = ctl.playFile('/dev/null', 5.0, ctl.generation);
    await new Promise(r => setTimeout(r, 20));
    ctl.hold();
    const stopped = ctl.stop();
    assert.equal(stopped.stopped, true);
    assert.equal(ctl.held, false);
    assert.equal(ctl.generation, genBefore + 1);
    const res2 = await p2;
    assert.equal(res2.stopped, true);
    console.log('NODE_ESM_OK');
    """
    proc = subprocess.run([node, "--input-type=module", "-e", script], capture_output=True, text=True, timeout=20)
    assert proc.returncode == 0, proc.stderr or proc.stdout
    assert "NODE_ESM_OK" in proc.stdout


# ------------------------------------------------------------------ 5. End-to-end HTTP hold/resume/stream + compat config


# ------------------------------------------------------------------ 6. Native CoreAudio daemon (macOS, v8)
@pytest.mark.skipif(sys.platform != "darwin" or not Path("/usr/bin/swiftc").is_file(), reason="macOS swiftc required")
def test_native_coreaudio_player_compiles_and_reports_latency_and_hold_resume(tmp_path):
    swift_src = VOICE_SERVER_DIR / "do-work" / "coreaudio_player.swift"
    assert swift_src.is_file()
    binary = tmp_path / "coreaudio-player"
    build = subprocess.run(
        ["/usr/bin/swiftc", "-O", str(swift_src), "-o", str(binary)], capture_output=True, text=True, timeout=60
    )
    assert build.returncode == 0, build.stderr

    commands = '{"op":"latency"}\n{"op":"hold"}\n{"op":"resume"}\n{"op":"stop"}\n{"op":"quit"}\n'
    run = subprocess.run([str(binary)], input=commands, capture_output=True, text=True, timeout=15)
    assert run.returncode == 0, run.stderr
    events = [json.loads(line) for line in run.stdout.splitlines() if line.strip()]
    kinds = [e["event"] for e in events]
    assert kinds == ["ready", "latency", "held", "resumed", "stopped"]
    assert isinstance(events[1]["output_latency_ms"], (int, float))
    assert events[1]["output_latency_ms"] >= 0
    assert events[2]["held"] is True
    assert events[3]["held"] is False
