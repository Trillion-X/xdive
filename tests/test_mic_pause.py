"""The microphone pause (R146, lead decisions D5 and D6): paused closes the mic, the voices stop and are kept, the
words are judged whole, and resume says the kept lines again."""

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from xdive.audio.speak import Speaker
from xdive.config import Config
from xdive.server.mic import Mic, phrase, PAUSE_PHRASES
from xdive.server.session import HEADER, Session

# tests/conftest.py replaces Speaker.stop with a recorder; the stop that drops held lines is this real one.
REAL_STOP = Speaker.stop


def test_pause_phrases_are_data_and_judged_on_the_whole_utterance():
    assert "pause" in PAUSE_PHRASES
    assert phrase("Pause.") == "pause"
    assert Mic().heard_pause("Pause.") is True
    assert Mic().heard_pause("pause the video") is False


def test_the_state_is_open_or_paused_and_nothing_else():
    m = Mic()
    m.set("paused", "voice")
    assert not m.open and m.how == "voice"
    m.set("open", "app")
    assert m.open
    with pytest.raises(ValueError):
        m.set("muted", "x")


def test_a_pause_holds_the_lines_and_resume_says_them_again_in_order():
    async def run():
        speaker = Speaker("http://127.0.0.1:9")  # no voice server: the stop post is refused and ignored
        said = []

        async def fake_say(text, voice, clock=None):
            async with speaker._lock:  # as the real _say: FIFO, one line at a time
                said.append(text)
                await asyncio.sleep(0.05)

        speaker._say = fake_say
        speaker.say("first line")
        speaker.say("second line")
        await asyncio.sleep(0)  # the first line starts
        await speaker.hold()
        assert speaker.held and not speaker.busy
        speaker.say("said while paused")
        await asyncio.sleep(0.1)
        assert said == ["first line"]  # nothing spoken while held
        speaker.release()
        await asyncio.sleep(0.3)
        assert said == ["first line", "first line", "second line", "said while paused"]
        assert speaker.busy is False

    asyncio.run(run())


def test_stop_cancels_the_held_lines_for_good():
    async def run():
        speaker = Speaker("http://127.0.0.1:9")

        async def fake_say(text, voice, clock=None):
            await asyncio.sleep(0.05)

        speaker._say = fake_say
        speaker.say("a")
        await asyncio.sleep(0)
        await speaker.hold()
        await REAL_STOP(speaker)
        await asyncio.sleep(0)  # the cancelled line's done callback runs on the next loop turn
        speaker.release()
        assert speaker.busy is False and speaker._kept == []

    asyncio.run(run())


def test_a_paused_mic_takes_no_frame_and_holds_the_voices():
    async def run():
        s = Session(Config())
        calls = []
        s.speaker = SimpleNamespace(
            hold=lambda: calls.append("hold") or asyncio.sleep(0),
            release=lambda: calls.append("release"),
            busy=False,
        )
        s.hearing = SimpleNamespace(mic_paused=lambda paused: calls.append(("heard", paused)))
        await s.receive(json.dumps({"type": "mic.set", "data": {"state": "paused", "how": "app"}}))
        assert not s.mic.open
        assert sorted(map(str, calls)) == sorted(["hold", str(("heard", True))])
        s.media(HEADER.pack(2, 1.0, 1) + b"\x00\x20" * 480)
        assert s.mic.frames_dropped == 1
        await s.receive(json.dumps({"type": "mic.set", "data": {"state": "open", "how": "app"}}))
        assert s.mic.open and "release" in calls

    asyncio.run(run())


def test_the_voice_pause_phrase_pauses_before_the_talk_over_stop_can_cancel(monkeypatch):
    async def run():
        s = Session(Config())
        held = []

        async def hold():
            held.append("hold")

        s.speaker = SimpleNamespace(
            own_voice=AsyncMock(return_value=False),
            busy=True,
            hold=hold,
            release=Mock(),
            touch=Mock(),
            stop=AsyncMock(side_effect=AssertionError("a pause must not cancel the lines")),
        )
        s.hearing = None
        fake_stt = SimpleNamespace(transcribe=AsyncMock(return_value="Pause."))
        monkeypatch.setattr("xdive.server.session.make_stt", lambda *a, **k: fake_stt)
        monkeypatch.setattr("xdive.server.session.heard_speech", lambda pcm, rate: True)
        await s.listen(b"\x10\x00" * 24000)
        assert not s.mic.open and s.mic.how == "voice"
        assert held == ["hold"]

    asyncio.run(run())


def test_speaker_hold_and_release_wire_speak_client_hold_and_resume(monkeypatch):
    """PR #40 V4.1: Speaker.hold() calls speak_client.hold() and release() calls speak_client.resume() before queued lines."""
    import httpx
    from capture_and_play_live_audio import voice_tool

    calls: list[str] = []

    class FakeClient:
        async def hold(self, base_url: str):
            calls.append(f"hold:{base_url}")
            return {"held": True}

        async def resume(self, base_url: str):
            calls.append(f"resume:{base_url}")
            return {"held": False}

        async def stop(self, base_url: str):
            calls.append(f"stop:{base_url}")

    monkeypatch.setattr(
        voice_tool, "load", lambda name: FakeClient() if name == "speak_client" else voice_tool.load(name)
    )

    async def run():
        speaker = Speaker("http://127.0.0.1:8179")

        async def fake_say(text, voice, clock=None):
            async with speaker._lock:
                calls.append(f"say:{text}")

        speaker._say = fake_say
        await speaker.hold()
        assert speaker.held is True
        assert speaker._server_held is True
        speaker.say("after hold")
        speaker.release()
        await asyncio.sleep(0.05)
        assert calls == [
            "hold:http://127.0.0.1:8179",
            "resume:http://127.0.0.1:8179",
            "say:after hold",
        ]

        # Legacy server without /v1/audio/hold falls back cleanly to stop().
        calls.clear()

        class LegacyClient(FakeClient):
            async def hold(self, base_url: str):
                req = httpx.Request("POST", f"{base_url}/audio/hold")
                resp = httpx.Response(404, request=req)
                raise httpx.HTTPStatusError("not found", request=req, response=resp)

        monkeypatch.setattr(
            voice_tool, "load", lambda name: LegacyClient() if name == "speak_client" else voice_tool.load(name)
        )
        await speaker.hold()
        assert speaker._server_held is False
        assert calls == ["stop:http://127.0.0.1:8179"]

    asyncio.run(run())
