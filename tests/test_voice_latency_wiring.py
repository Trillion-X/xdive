"""Tests for V79-2 canonical registry wiring in xdive:
1. `brain_tools.json` declares `decide-when-a-person-finished-talking` and
   `tell-our-own-voice-from-what-was-heard` as `"from": "registry"` (with no stray duplicate
   top-level keys) and resolves `smart_turn.py`, `earlybird_stream.py`, `turn-detectors.json`,
   and `echo-suppression.json` cleanly.
2. `xdive` voice turn glue delegates to canonical `SmartTurnScorer` / `Turn.from_config` and
   `EarlybirdStream` (verified with both real local HF cache smoke tests and offline fallback tests).
3. `xdive` echo check (`Speaker.check_echo` / `Speaker.own_voice`) passes `LocalVQE` / Core Audio
   Process Tap acoustic metadata straight through canonical `check-heard-echo.mjs`.
"""

from __future__ import annotations

import asyncio
import json
import math
import os
from importlib.resources import files
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

from xdive.audio import early as early_mod
from xdive.audio import speak as speak_mod
from xdive.audio import turn as turn_mod
from xdive.audio import turn_tools
from xdive.audio.early import EarlyTranscriber, create_earlybird_stream
from xdive.audio.speak import Speaker
from xdive.config import Config
from xdive.server.session import Session

RATE_16K = 16000
RATE_24K = 24000


def _sine_pcm16(seconds: float, rate: int = RATE_24K, *, amp: float = 0.25, hz: float = 220.0) -> bytes:
    n = int(round(seconds * rate))
    t = np.arange(n, dtype=np.float32) / float(rate)
    wave = np.clip(amp * np.sin(2.0 * math.pi * hz * t), -1.0, 1.0)
    return (wave * 32767.0).astype("<i2").tobytes()


def _silence_pcm16(seconds: float, rate: int = RATE_24K) -> bytes:
    return b"\x00\x00" * int(round(seconds * rate))


def _registry_root() -> Path:
    return Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry"))


def _has_canonical_turn_tools() -> bool:
    return turn_tools.SmartTurnScorer is not None and turn_tools.EarlybirdStream is not None


def _has_smart_turn_hf_cache() -> bool:
    if not _has_canonical_turn_tools():
        return False
    cfg = turn_tools.load_turn_detectors_config()["smart_turn"]
    try:
        turn_tools._cached(cfg["model"], cfg["file"], cfg["revision"])
        import onnxruntime  # noqa: F401
    except Exception:
        return False
    return True


def _has_canonical_echo_policy() -> bool:
    return speak_mod.echo_suppression_policy_path() is not None


# ---------------------------------------------------------------- 1. brain_tools.json resolution
def test_brain_tools_declares_registry_voice_and_echo_tools_without_duplicates():
    raw_text = files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8")
    data = json.loads(raw_text)

    # No stray duplicate top-level key outside "tools".
    assert set(data.keys()) == {"_what", "tools"}
    tools = data["tools"]

    turn_row = tools["decide-when-a-person-finished-talking"]
    assert turn_row["from"] == "registry"
    assert "do-work/*.py" in turn_row["files"]
    assert "read-data/turn-detectors.json" in turn_row["files"]

    echo_row = tools["tell-our-own-voice-from-what-was-heard"]
    assert echo_row["from"] == "registry"
    assert "do-work/check-heard-echo.mjs" in echo_row["files"]
    assert "read-data/heard-echo.mjs" in echo_row["files"]
    assert "read-data/echo-suppression.json" in echo_row["files"]


def test_brain_tools_patterns_resolve_smart_turn_earlybird_and_echo_policy():
    reg_tools = _registry_root() / "tools"
    if not (reg_tools / "decide-when-a-person-finished-talking" / "read-data" / "turn-detectors.json").is_file():
        pytest.skip("canonical tool-registry checkout with V79-2 tools is unavailable")

    tools = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))["tools"]

    turn_dir = reg_tools / "decide-when-a-person-finished-talking"
    matched_turn = {
        str(p.relative_to(turn_dir))
        for pat in tools["decide-when-a-person-finished-talking"]["files"]
        for p in turn_dir.glob(pat)
        if p.is_file()
    }
    assert "do-work/smart_turn.py" in matched_turn
    assert "do-work/earlybird_stream.py" in matched_turn
    assert "do-work/end_of_turn.py" in matched_turn
    assert "do-work/early_transcript.py" in matched_turn
    assert "read-data/turn-detectors.json" in matched_turn

    echo_dir = reg_tools / "tell-our-own-voice-from-what-was-heard"
    matched_echo = {
        str(p.relative_to(echo_dir))
        for pat in tools["tell-our-own-voice-from-what-was-heard"]["files"]
        for p in echo_dir.glob(pat)
        if p.is_file()
    }
    assert "do-work/check-heard-echo.mjs" in matched_echo
    assert "read-data/heard-echo.mjs" in matched_echo
    assert "read-data/echo-suppression.json" in matched_echo


# ---------------------------------------------------------------- 2. Smart Turn v3.2 + fallback + EarlybirdStream
@pytest.mark.skipif(not _has_canonical_turn_tools(), reason="canonical smart_turn/earlybird_stream tools unavailable")
def test_turn_from_config_offline_fallback_is_deterministic_and_zero_breakage(tmp_path, monkeypatch):
    # Point HF cache to an empty directory to guarantee offline/CI behavior.
    monkeypatch.setenv("HF_HUB_CACHE", str(tmp_path))
    turn = turn_mod.Turn.from_config(allow_fallback=True)

    assert turn.backend == "prosodic_fallback"
    assert turn.rate == RATE_16K
    assert all(p >= turn_mod.ASK_FLOOR_MS for p in turn.ask_after_ms)

    # Complete utterance: body speech -> soft ending -> 300 ms trailing silence.
    complete_pcm = (
        _sine_pcm16(0.5, RATE_24K, amp=0.35) + _sine_pcm16(0.2, RATE_24K, amp=0.06) + _silence_pcm16(0.35, RATE_24K)
    )
    # Mid-speech cut: sustained loud voice with zero trailing quiet.
    mid_speech_pcm = _sine_pcm16(0.7, RATE_24K, amp=0.35)

    res_done = turn.score(complete_pcm, RATE_24K)
    res_mid = turn.score(mid_speech_pcm, RATE_24K)

    assert res_done.backend == "prosodic_fallback"
    assert res_mid.backend == "prosodic_fallback"
    assert 0.0 <= res_mid.probability < res_done.probability <= 1.0
    assert res_done.finished is True
    assert res_mid.finished is False
    assert res_done.latency_ms >= 0.0

    # Session.turn_model() with XDIVE_SMART_TURN=auto uses Turn.from_config(allow_fallback=True) with zero breakage.
    monkeypatch.setenv("XDIVE_SMART_TURN", "auto")
    session = Session(Config(provider="fake", decider="fake", stt="fake"), ws=SimpleNamespace(send=lambda _: None))
    loaded = session.turn_model()
    assert loaded is not None
    assert loaded.backend == "prosodic_fallback"


@pytest.mark.skipif(not _has_smart_turn_hf_cache(), reason="Smart Turn v3.2 local HF cache or onnxruntime unavailable")
def test_turn_from_config_real_local_hf_cache_smoke():
    turn = turn_mod.Turn.from_config(allow_fallback=True)
    assert turn.backend == "onnx"
    assert turn.model == "pipecat-ai/smart-turn-v3"

    pcm = _sine_pcm16(0.6, RATE_24K, amp=0.25) + _silence_pcm16(0.3, RATE_24K)
    res = turn.score(pcm, RATE_24K)
    assert res.backend == "onnx"
    assert 0.0 <= res.probability <= 1.0
    assert isinstance(res.finished, bool)
    assert res.latency_ms > 0.0
    assert turn.chance(pcm, RATE_24K) == pytest.approx(res.probability, abs=1e-5)

    # Session.turn_model() auto-uses Turn.from_config(allow_fallback=True) on route rows too.
    row_turn = turn_mod.from_row({"turn": turn.detector.config}, allow_fallback=True)
    assert row_turn is not None
    assert row_turn.backend == "onnx"


@pytest.mark.skipif(not _has_canonical_turn_tools(), reason="canonical earlybird_stream tool unavailable")
def test_earlybird_stream_and_early_transcriber_wiring(tmp_path, monkeypatch):
    # 1. Offline fallback mode with injected predictive transcriber commits on 80 ms chunks
    #    and short-circuits EarlyTranscriber.take() so batch STT is never called redundantly.
    commits: list[str] = []

    def fake_predictive(samples: np.ndarray, rate: int):
        if len(samples) < int(rate * 0.16):
            return {"text": "open", "words": [("open", 0.55)], "guess": [("calendar", 0.6)]}
        return {
            "text": "open my calendar",
            "words": [("open", 0.94), ("my", 0.92), ("calendar", 0.91)],
            "guess": [("now", 0.82)],
        }

    stream = create_earlybird_stream(
        allow_fallback=True,
        fallback_transcriber=fake_predictive,
        on_commit=lambda upd: commits.append(upd.committed_text),
    )
    assert stream is not None
    assert stream.chunk_ms == 80
    assert stream.rate == RATE_16K

    batch_calls: list[int] = []

    class _NoBatchSTT:
        async def transcribe(self, pcm: bytes, rate: int) -> str:
            batch_calls.append(len(pcm))
            return "batch fallback should not run"

    monkeypatch.setenv("HF_HUB_CACHE", str(tmp_path))
    turn = turn_mod.Turn.from_config(allow_fallback=True)
    seen_texts: list[str] = []

    async def _run() -> str | None:
        early = EarlyTranscriber(
            _NoBatchSTT(),
            RATE_24K,
            on_text=seen_texts.append,
            turn_detector=turn,
            stream_stt=stream,
        )
        audio = bytearray()
        full = _sine_pcm16(0.5, RATE_24K, amp=0.35) + _silence_pcm16(0.35, RATE_24K)
        step = RATE_24K * 2 // 50  # 20 ms chunks
        for i in range(0, len(full), step):
            chunk = full[i : i + step]
            audio.extend(chunk)
            early.feed(chunk, audio)
        return await early.take()

    transcript = asyncio.run(_run())
    assert transcript == "open my calendar"
    assert commits == ["open my calendar"]
    assert seen_texts == ["open my calendar"]
    assert batch_calls == []

    # 2. Default EarlybirdStream(allow_fallback=True) against local HF cache never crashes
    #    (uses real "earlybird" backend when torch/transformers + cache are installed, else "fallback").
    monkeypatch.delenv("HF_HUB_CACHE", raising=False)
    live_stream = create_earlybird_stream(allow_fallback=True)
    assert live_stream is not None
    assert live_stream.backend in ("earlybird", "fallback")
    assert early_mod.earlybird_enabled(SimpleNamespace(earlybird=True)) is True


# ---------------------------------------------------------------- 3. LocalVQE echo policy via check-heard-echo.mjs
@pytest.mark.skipif(not _has_canonical_echo_policy(), reason="canonical echo-suppression.json unavailable")
def test_echo_policy_loads_canonical_local_vqe_data_and_evaluates_via_node():
    policy_data = speak_mod.load_echo_suppression_policy()
    assert policy_data is not None
    assert policy_data["default_backend"] == "local-vqe-coreaudio-process-tap"
    vqe_backend = policy_data["backends"]["local-vqe-coreaudio-process-tap"]
    assert vqe_backend["engine"] == "LocalVQE"
    assert vqe_backend["capture_mechanism"] == "core-audio-process-tap"
    assert vqe_backend["supports_full_duplex_barge_in"] is True

    async def _run() -> None:
        speaker = Speaker("http://127.0.0.1:8179/v1")
        speaker._lines.append({"text": "Hello, this line is spoken through xdive.", "ended": None})

        # Case A: LocalVQE + Core Audio Process Tap active & converged, human barges in with different words.
        vqe_barge_in = {
            "backend": "local-vqe-coreaudio-process-tap",
            "process_tap_active": True,
            "vqe_active": True,
            "aec_converged_ms": 240,
            "erle_db": 18.5,
            "speaker_rms": 0.14,
            "mic_rms": 0.30,
        }
        speaker.set_acoustic_metadata(vqe_barge_in)
        res_barge = await speaker.check_echo("wait stop and open my calendar")
        assert "policy" in res_barge
        pol_barge = res_barge["policy"]
        assert pol_barge["is_echo"] is False
        assert pol_barge["allow_barge_in"] is True
        assert pol_barge["action"] == "accept_as_user_speech"
        assert pol_barge["reason"] == "vqe-process-tap-active-human-barge-in"
        assert pol_barge["acoustic"]["engine"] == "LocalVQE"
        assert pol_barge["acoustic"]["capture_mechanism"] == "core-audio-process-tap"
        assert await speaker.own_voice("wait stop and open my calendar") is False
        assert speaker.last_echo_result == res_barge

        # Case B: Lexical echo slips through LocalVQE residual with low mic/speaker ratio -> suppressed.
        vqe_residual = {
            "backend": "local-vqe-coreaudio-process-tap",
            "process_tap_active": True,
            "vqe_active": True,
            "aec_converged_ms": 240,
            "erle_db": 18.5,
            "speaker_rms": 0.18,
            "mic_rms": 0.06,
        }
        res_residual = await speaker.check_echo("this line is spoken through xdive", acoustic=vqe_residual)
        assert res_residual["echo"] is not None
        assert res_residual["policy"]["is_echo"] is True
        assert res_residual["policy"]["reason"] == "lexical-echo-residual-past-vqe"
        assert res_residual["policy"]["acoustic"]["engine"] == "LocalVQE"
        assert await speaker.own_voice("this line is spoken through xdive", acoustic=vqe_residual) is True

        # Case C: No VQE, speaker-dominated bleed (ducking ratio <= 0.35) -> flagged as echo.
        no_vqe_bleed = {
            "backend": "software-ducking-only",
            "process_tap_active": False,
            "vqe_active": False,
            "speaker_rms": 0.20,
            "mic_rms": 0.04,
        }
        res_bleed = await speaker.check_echo("unintelligible residual sound", acoustic=no_vqe_bleed)
        assert res_bleed["policy"]["is_echo"] is True
        assert res_bleed["policy"]["reason"] == "acoustic-speaker-bleed-without-vqe"
        assert await speaker.own_voice("unintelligible residual sound", acoustic=no_vqe_bleed) is True

    asyncio.run(_run())
