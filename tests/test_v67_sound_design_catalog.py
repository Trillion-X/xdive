"""V67 tests: DATA-driven sound-design catalog (Diffusers.js, ACE-Step 1.5, real recordings,
procedural micro-chimes), zero hardcoded models in code, loopback HTTP generator adapter,
and real-sound policy enforcement."""

from __future__ import annotations

import base64
import http.server
import json
import sys
import threading
import time
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
AUDIO_DO_WORK = XDIVE_ROOT / "tools" / "capture-and-play-live-audio" / "do-work"
if str(AUDIO_DO_WORK) not in sys.path:
    sys.path.insert(0, str(AUDIO_DO_WORK))

from capture_and_play_live_audio import chimes  # noqa: E402


def test_zero_hardcoded_models_in_chimes_code():
    """chimes.py must contain zero hardcoded model names, checkpoints, or vendor URLs."""
    src = Path(chimes.__file__).read_text(encoding="utf-8").lower()
    forbidden = [
        "ace-step",
        "acestep",
        "diffusers-audio",
        "diffusers.js",
        "ace-music/",
        "acestep-v15",
        "huggingface.co",
        "127.0.0.1:8001",
    ]
    for token in forbidden:
        assert token not in src, f"hardcoded model/endpoint token {token!r} found in chimes.py"


def test_sound_design_catalog_data_rows_and_filtering():
    cat = chimes.load_sound_design_catalog()
    engines = cat["engines"]
    assert "diffusers-js:ace-step-1.5-xl-turbo" in engines
    assert "ace-step-1.5:turbo-local" in engines
    assert "recorded-real-sound:local-file" in engines
    assert "procedural-micro-chime:numpy-pcm16" in engines

    djs = engines["diffusers-js:ace-step-1.5-xl-turbo"]
    assert djs["library_license"] == "Apache-2.0"
    assert djs["model_license"] == "MIT"
    assert djs["checkpoint"] == "ACE-Music/acestep-v15-xl-turbo-diffusers"
    assert djs["estimated_download_gb"] == pytest.approx(19.95)
    assert djs["real_sound_rule_status"] == "conflict_pending_founder_ruling"

    ace = engines["ace-step-1.5:turbo-local"]
    assert ace["library_license"] == "MIT"
    assert ace["model_license"] == "MIT"
    assert ace["checkpoint"] == "acestep-v15-turbo"
    assert ace["estimated_download_gb"] == pytest.approx(19.95)

    compliant = chimes.list_sound_design_engines(compliant_only=True)
    assert [e["id"] for e in compliant] == ["recorded-real-sound:local-file"]

    music_engines = chimes.list_sound_design_engines(capability="music")
    music_ids = {e["id"] for e in music_engines}
    assert {
        "diffusers-js:ace-step-1.5-xl-turbo",
        "ace-step-1.5:turbo-local",
        "recorded-real-sound:local-file",
    } <= music_ids

    rec = chimes.resolve_sound_design_recipe("sfx:agent-done")
    assert rec is not None
    assert rec["engine"] == "ace-step-1.5:turbo-local"
    assert rec["engine_spec"]["checkpoint"] == "acestep-v15-turbo"


def test_real_sound_policy_blocks_procedural_and_neural_unless_opted_in(tmp_path: Path):
    # Create a real local WAV file
    pcm, sr, ch = chimes.synthesize_chime_pcm(chimes.load_chimes_catalog()["presets"]["chime:subtle-tick"])
    real_wav = tmp_path / "real-foley-click.wav"
    real_wav.write_bytes(chimes.encode_wav_bytes(pcm, sr, ch))

    profile_strict = {
        "sound_policy": "real_sound_only",
        "matrix": [
            {"actor": "ai:a", "event": "done", "sound": "chime:soft-marimba"},
            {"actor": "ai:b", "event": "done", "sound": "sfx:agent-done"},
            {"actor": "ai:c", "event": "done", "sound": real_wav.as_uri()},
        ],
    }

    r_proc = chimes.resolve_chime("ai:a", "done", profile_chimes=profile_strict)
    assert r_proc["should_play"] is False
    assert r_proc["reason"] == "real_sound_policy_blocked_procedural"

    r_gen = chimes.resolve_chime("ai:b", "done", profile_chimes=profile_strict)
    assert r_gen["should_play"] is False
    assert r_gen["reason"] == "real_sound_policy_blocked_generation"

    r_file = chimes.resolve_chime("ai:c", "done", profile_chimes=profile_strict)
    assert r_file["should_play"] is True
    assert r_file["sound_kind"] == "file"

    # Under real_sound_and_neural: unregistered neural engine MUST NOT silently fall back to procedural synthesis
    played: list[dict] = []
    profile_neural = {
        "sound_policy": "real_sound_and_neural",
        "matrix": [{"actor": "ai:b", "event": "done", "sound": "sfx:agent-done"}],
    }
    player = chimes.ChimePlayer(playback_backend=lambda item: played.append(item))
    try:
        res = player.play_for_event("ai:b", "done", profile_chimes=profile_neural, wait=True)
        assert res["should_play"] is False
        assert res["queued"] is False
        assert played == []
    finally:
        player.close()


def test_loopback_http_generator_adapter_and_non_loopback_refusal():
    # Non-loopback endpoints are strictly refused
    with pytest.raises(ValueError, match="non-loopback"):
        chimes.build_loopback_http_generator({"endpoint": "https://example.com/release_task"})

    pcm, sr, ch = chimes.synthesize_chime_pcm(chimes.load_chimes_catalog()["presets"]["chime:soft-marimba"])
    wav_bytes = chimes.encode_wav_bytes(pcm, sr, ch)
    received_bodies: list[dict] = []

    class _Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:  # noqa: N802
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            received_bodies.append(body)
            if self.path == "/wav":
                self.send_response(200)
                self.send_header("Content-Type", "audio/wav")
                self.end_headers()
                self.wfile.write(wav_bytes)
            else:
                out = json.dumps({"wav_base64": base64.b64encode(wav_bytes).decode("ascii")}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(out)

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        ace_row = dict(chimes.load_sound_design_catalog()["engines"]["ace-step-1.5:turbo-local"])
        ace_row["endpoint"] = f"http://127.0.0.1:{port}/wav"
        hook_wav = chimes.build_loopback_http_generator(ace_row)

        played: list[dict] = []
        player = chimes.ChimePlayer(
            playback_backend=lambda item: played.append(item),
            generator_hooks={"ace-step-1.5:turbo-local": hook_wav},
        )
        try:
            profile = {
                "sound_policy": "real_sound_and_neural",
                "matrix": [{"actor": "ai:builder", "event": "done", "sound": "sfx:agent-done"}],
            }
            t0 = time.perf_counter()
            r1 = player.play_for_event("ai:builder", "done", profile_chimes=profile, wait=True)
            t1 = (time.perf_counter() - t0) * 1000.0
            r2 = player.play_for_event("ai:builder", "done", profile_chimes=profile, wait=True)
            assert r1["queued"] is True
            assert r1["materialized_kind"] == "generate"
            assert r1["cache_hit"] is False
            assert r1["pcm_bytes"] == len(pcm)
            assert r2["cache_hit"] is True
            assert len(received_bodies) == 1
            assert received_bodies[0]["audio_duration"] == pytest.approx(0.6)
            assert received_bodies[0]["inference_steps"] == 8
            assert len(played) == 2
            assert t1 < 2000.0
        finally:
            player.close()

        # Also verify JSON wav_base64 response path
        ace_row_json = dict(ace_row, endpoint=f"http://127.0.0.1:{port}/json")
        hook_json = chimes.build_loopback_http_generator(ace_row_json)
        out = hook_json({"prompt": "test cue", "duration_s": 0.4})
        assert out["pcm"] == pcm
        assert out["sample_rate"] == sr
        assert out["channels"] == ch
    finally:
        server.shutdown()
        server.server_close()
