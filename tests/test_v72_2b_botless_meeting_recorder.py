"""V72-2b: BotlessMeetingRecorder regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import json
import struct
import sys
import time
import wave
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "capture-and-play-live-audio"
    / "do-work"
    / "capture_and_play_live_audio"
    / "botless_meeting_recorder.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_botless_meeting_recorder", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


bmr = _load_mod()


def test_v72_2b_botless_meeting_recorder_consent_dual_stream_and_provenance(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "zoom",
        "google meet",
        "microsoft teams",
        "recall.ai",
        "littlebird",
        "freefall",
    ):
        assert banned not in src

    valid_consent = {
        "consent_grant_id": "record:use-grant:meeting-01",
        "granted_by_actor_id": "person:host-1",
        "scope": "meeting_recording",
    }

    # 1. Missing consent fails closed
    with pytest.raises(bmr.ConsentRequiredError) as exc1:
        bmr.BotlessMeetingRecorder(session_id="m-0", meeting_title="Sync", consent_grant=None)
    assert exc1.value.code == "consent_required"

    # 2. External meeting bot join fails closed
    with pytest.raises(bmr.MeetingSessionError) as exc2:
        bmr.BotlessMeetingRecorder(
            session_id="m-1",
            meeting_title="Sync",
            consent_grant=valid_consent,
            join_meeting_bot=True,
        )
    assert exc2.value.code == "bot_join_forbidden"

    # 3. Dual-stream local capture (local_mic + system_loopback) writes stereo WAV + .made-from.json
    rec = bmr.BotlessMeetingRecorder(
        session_id="m-42",
        meeting_title="Architecture Review",
        consent_grant=valid_consent,
    )
    mic_frame = struct.pack("<160h", *([1200] * 160))
    loop_frame = struct.pack("<160h", *([-900] * 160))
    r1 = rec.ingest_pcm16_frame(channel_role="local_mic", pcm16_bytes=mic_frame)
    r2 = rec.ingest_pcm16_frame(channel_role="system_loopback", pcm16_bytes=loop_frame)
    assert r1["ingested_samples"] == 160 and r2["ingested_samples"] == 160

    rec.record_turn(
        channel_role="local_mic",
        actor_id="person:host-1",
        start_ms=0.0,
        end_ms=10.0,
        text="Let's review the release checklist.",
    )
    rec.record_turn(
        channel_role="system_loopback",
        actor_id="person:guest-2",
        start_ms=10.0,
        end_ms=20.0,
        text="Sounds good, everything is green.",
    )

    out_wav = tmp_path / "meeting.wav"
    receipt = rec.finalize_to_wav(out_wav)
    assert receipt["bot_joined"] is False
    assert out_wav.is_file()
    assert len(receipt["output_sha256"]) == 64
    assert len(receipt["turns"]) == 2

    with wave.open(str(out_wav), "rb") as wf:
        assert wf.getnchannels() == 2
        assert wf.getframerate() == 16000
        assert wf.getnframes() == 160

    prov = json.loads(Path(receipt["provenance_path"]).read_text(encoding="utf-8"))
    assert prov["bot_joined"] is False
    assert prov["consent_grant_id"] == "record:use-grant:meeting-01"
    assert prov["output_sha256"] == receipt["output_sha256"]

    # Post-finalize ingest refuses fail-closed
    with pytest.raises(bmr.MeetingSessionError) as exc3:
        rec.ingest_pcm16_frame(channel_role="local_mic", pcm16_bytes=mic_frame)
    assert exc3.value.code == "session_not_active"


def test_v72_2b_sub_1ms_benchmark() -> None:
    consent = {
        "consent_grant_id": "record:use-grant:bench",
        "granted_by_actor_id": "person:host-1",
        "scope": "meeting_recording",
    }
    rec = bmr.BotlessMeetingRecorder(session_id="bench", meeting_title="Bench", consent_grant=consent)
    pcm = struct.pack("<160h", *([500] * 160))  # 10ms frame @ 16kHz
    for _ in range(20):
        rec.ingest_pcm16_frame(channel_role="local_mic", pcm16_bytes=pcm)

    times_ms: list[float] = []
    for i in range(1000):
        role = "local_mic" if (i & 1) == 0 else "system_loopback"
        t0 = time.perf_counter()
        rec.ingest_pcm16_frame(channel_role=role, pcm16_bytes=pcm)
        times_ms.append((time.perf_counter() - t0) * 1000.0)

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V72-2b benchmark] 1000 10ms-frame ingests: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
