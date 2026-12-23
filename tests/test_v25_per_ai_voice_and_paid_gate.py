"""V25 tests & benchmark: each AI speaks in its own voice on every path, per-AI voice picker,
paid voice ONLY when explicitly picked by the person, and two-AI two-voice answer-row readback."""

from __future__ import annotations

import asyncio
import json
import sys
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
SEATS_DO_WORK = XDIVE_ROOT / "tools" / "give-each-ai-a-name-and-voice" / "do-work"
CAPTURE_DO_WORK = XDIVE_ROOT / "tools" / "capture-and-play-live-audio" / "do-work"
for p in (SEATS_DO_WORK, CAPTURE_DO_WORK):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

import seats as seats_mod  # noqa: E402
from capture_and_play_live_audio import speak as speak_mod  # noqa: E402
from xdive import actors as actors_mod  # noqa: E402

# Capture real Speaker._say before conftest's autouse stub replaces it (we mock speak_client below, zero audio emitted).
_REAL_SPEAKER_SAY = speak_mod.Speaker._say

MIXED_VOICES = [
    {"id": "record:voice:kokoro-af_alloy", "sex": "female", "provider": "kokoro"},
    {"id": "record:voice:kokoro-af_bella", "sex": "female", "provider": "kokoro"},
    {"id": "record:voice:kokoro-bm_fable", "sex": "male", "provider": "kokoro"},
    {"id": "record:voice:kokoro-am_adam", "sex": "male", "provider": "kokoro"},
    {"id": "record:voice:elevenlabs-rachel", "sex": "female", "provider": "elevenlabs", "paid": True},
    {"id": "record:voice:openai-onyx", "sex": "male", "provider": "openai", "paid": True},
    {"id": "cartesia:sonic-pro", "sex": "female", "provider": "cartesia"},
]


def test_v25_auto_assignment_never_picks_paid_voice_across_50_seats(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"
    seats = seats_mod.Seats(store, names=[], voices=MIXED_VOICES)

    paid_selected = 0
    assigned_voices: list[str] = []
    for i in range(50):
        seat = seats.assign(f"session:seat-{i:03d}", live=[f"session:seat-{j:03d}" for j in range(i)])
        v = seat["voice"]
        assigned_voices.append(v)
        if seats_mod.is_paid_voice(v):
            paid_selected += 1

    print(
        f"\n[V25 BENCH 50-seat auto-assignment] paid_selected={paid_selected}/50 distinct_local_voices={len(set(assigned_voices))}"
    )
    assert paid_selected == 0
    assert len(set(assigned_voices)) == 4


def test_v25_voice_picker_enforces_paid_only_when_user_picked(tmp_path: Path) -> None:
    store = tmp_path / "seats.json"
    seats = seats_mod.Seats(store, names=[], voices=MIXED_VOICES)
    seat = seats.assign("session:alec-1", name="Alec")
    assert not seats_mod.is_paid_voice(seat["voice"])

    # Unpicked paid voice is strictly refused
    with pytest.raises(seats_mod.PaidVoiceNotPickedError):
        seats.pick_voice("session:alec-1", "record:voice:elevenlabs-rachel", picked_by_user=False)

    # Explicitly user-picked paid voice is accepted and persisted across restart
    updated = seats.pick_voice("session:alec-1", "record:voice:elevenlabs-rachel", picked_by_user=True)
    assert updated["voice"] == "record:voice:elevenlabs-rachel"
    assert updated["voice_picked_by_user"] is True
    assert updated["voice_tier"] == "paid"

    reloaded = seats_mod.Seats(store, names=[], voices=MIXED_VOICES)
    row = reloaded.resolve("session:alec-1")
    assert row is not None
    assert row["voice"] == "record:voice:elevenlabs-rachel"
    assert row["voice_picked_by_user"] is True


def test_v25_voice_on_every_actor_row_path_and_two_ai_two_voice_speak_readback(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    store = tmp_path / "seats.json"
    seats = seats_mod.Seats(store, names=[], voices=MIXED_VOICES)
    s_alec = seats.assign("session:a1", name="Alec")
    s_lisa = seats.assign("session:a2", name="Lisa", live=["session:a1"])
    assert s_alec["voice"] != s_lisa["voice"]

    producer_rows = [
        {"id": "chat:1", "session_id": "session:a1", "provider": "codex", "working_on": "tests"},
        {"id": "chat:2", "session_id": "session:a2", "provider": "claude", "working_on": "review"},
    ]
    actor_list = actors_mod.actor_rows(producer_rows, seat_of=seats.resolve)
    shaped = actors_mod.shape_rows(actor_list)
    assert actor_list[0]["voice"] == s_alec["voice"]
    assert actor_list[1]["voice"] == s_lisa["voice"]
    assert shaped[0]["voice"] == s_alec["voice"]
    assert shaped[1]["voice"] == s_lisa["voice"]
    assert shaped[0]["voice"] != shaped[1]["voice"]

    # Fixture XDIVE_ACTORS_FILE path also preserves/guarantees `voice` key
    fixture_file = tmp_path / "actors.json"
    fixture_file.write_text(json.dumps([{"chat": "c1", "name": "Alec", "working_on": "x"}]), encoding="utf-8")
    monkeypatch.setenv("XDIVE_ACTORS_FILE", str(fixture_file))
    brain_rows = actors_mod.read_brain_rows()
    assert "voice" in brain_rows[0]
    assert actors_mod.shape_rows(brain_rows)[0]["voice"] is None

    # Speaker enforces paid-voice-only-when-picked and records two distinct AI voices
    calls: list[tuple[str, str | None]] = []

    class _FakeSpeakClient:
        async def say(self, base_url, text, voice=None, on_headers=None):
            calls.append((text, voice))
            if on_headers is not None:
                on_headers()
            return True, "ok"

    monkeypatch.setattr(speak_mod.Speaker, "_say", _REAL_SPEAKER_SAY)
    monkeypatch.setattr(speak_mod.voice_tool, "load", lambda name: _FakeSpeakClient())
    speaker = speak_mod.Speaker("http://127.0.0.1:8179", voice=s_alec["voice"])

    async def _run() -> None:
        # 1. Two distinct AIs speak in their own distinct local voices
        assert await speaker._say("Build passed.", s_alec["voice"], actor="Alec") is True
        assert await speaker._say("PR looks clean.", s_lisa["voice"], actor="Lisa") is True
        # 2. Unpicked paid voice is refused and downgraded to local voice
        assert (
            await speaker._say(
                "Paid attempt.", "record:voice:elevenlabs-rachel", voice_picked_by_user=False, actor="Alec"
            )
            is True
        )
        # 3. Explicitly user-picked paid voice is permitted
        assert (
            await speaker._say(
                "User picked paid.", "record:voice:elevenlabs-rachel", voice_picked_by_user=True, actor="Alec"
            )
            is True
        )

    asyncio.run(_run())

    assert len(speaker.spoken_answer_rows) == 4
    r0, r1, r2, r3 = speaker.spoken_answer_rows
    assert r0["actor"] == "Alec" and r0["voice"] == s_alec["voice"]
    assert r1["actor"] == "Lisa" and r1["voice"] == s_lisa["voice"]
    assert r0["voice"] != r1["voice"]
    # Unpicked paid voice downgraded to local fallback
    assert r2["requested_voice"] == "record:voice:elevenlabs-rachel"
    assert not seats_mod.is_paid_voice(r2["voice"])
    # Explicitly picked paid voice allowed through
    assert r3["voice"] == "record:voice:elevenlabs-rachel"
    assert r3["voice_picked_by_user"] is True
