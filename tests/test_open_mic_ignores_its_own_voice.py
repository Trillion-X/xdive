"""A hands-free microphone never takes this Mac's own spoken reply for the person, and never stops hearing the person
while a reply is made, waits or plays (Dec 16 2026 9:00 and 9:12 PM CST: after a say, nothing the person said was heard)."""

import asyncio
import json
import time
from types import SimpleNamespace

from xdive.audio.speak import ECHO_TAIL_S, Speaker
from xdive.config import Config
from xdive.server.session import HEADER, Session

SPEECH = b"\x00\x20" * 2400  # 100 ms of loud PCM16 at 24 kHz
QUIET = b"\x00\x00" * 2400
LINE = "Hello, this line is spoken through Freefall."


def hands_free(monkeypatch, transcripts):
    """A session with an open microphone whose speech-to-text answers `transcripts` in turn; returns (session, feed,
    heard, planned)."""
    heard, planned = [], []

    async def transcribe(pcm, rate):
        text = transcripts.pop(0)
        heard.append(text)
        return text

    async def send(raw):
        json.loads(raw)

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    # Never this Mac's real output device: a test that wants one names it.
    monkeypatch.setattr("xdive.server.session.output_transport", lambda: None)
    session = Session(
        Config(provider="fake", decider="fake", stt="fake", speak="voice-local"), ws=SimpleNamespace(send=send)
    )

    async def start(text, user=False):
        planned.append(text)

    session.start = start
    seq = 0

    async def feed(chunks):
        nonlocal seq
        for chunk in chunks:
            seq += 1
            await session.receive(HEADER.pack(2, seq / 10, seq) + chunk)
        for _ in range(20):
            await asyncio.sleep(0)
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and (
            session._ends_pending > 0
            or session._utterance_queue
            or (session.transcription is not None and not session.transcription.done())
        ):
            if session.transcription is not None and not session.transcription.done():
                await session.transcription
            await asyncio.sleep(0.01)

    return session, feed, heard, planned


def saying(speaker, text, done):
    """Speaker.say with a voice server that answers only when `done` is set (a line that is made slowly, waits, or never
    finishes)."""

    async def slow(self, text, voice, clock=None):
        await done.wait()

    speaker._say = slow.__get__(speaker)
    speaker.say(text)


def test_the_person_is_heard_while_a_line_is_still_being_said(monkeypatch):
    async def run():
        session, feed, heard, planned = hands_free(monkeypatch, ["open my calendar", "and the weather"])
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        done = asyncio.Event()
        saying(session.speaker, LINE, done)  # never finishes during this test
        await feed([SPEECH] * 10 + [QUIET] * 5)
        await feed([SPEECH] * 10 + [QUIET] * 5)
        assert planned == ["open my calendar", "and the weather"]  # each utterance, one after another, no key
        done.set()

    asyncio.run(run())


def test_this_macs_own_line_is_dropped_and_the_next_utterance_is_heard(monkeypatch):
    async def run():
        session, feed, heard, planned = hands_free(
            monkeypatch, ["this line is spoken through Freefall", "what time is it"]
        )
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        done = asyncio.Event()
        saying(session.speaker, LINE, done)
        await feed([SPEECH] * 10 + [QUIET] * 5)  # the microphone hears the line
        done.set()
        for _ in range(5):
            await asyncio.sleep(0)
        await feed([SPEECH] * 10 + [QUIET] * 5)  # then the person
        assert heard == ["this line is spoken through Freefall", "what time is it"]
        assert planned == ["what time is it"]

    asyncio.run(run())


def test_the_person_talking_over_a_line_keeps_their_words(monkeypatch):
    async def run():
        session, feed, heard, planned = hands_free(monkeypatch, ["stop that and open the forehand video for me"])
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        done = asyncio.Event()
        saying(session.speaker, LINE, done)
        await feed([SPEECH] * 10 + [QUIET] * 5)
        assert planned == ["stop that and open the forehand video for me"]
        done.set()

    asyncio.run(run())


def test_a_line_is_forgotten_once_its_tail_has_passed(monkeypatch):
    async def run():
        speaker = Speaker("http://127.0.0.1:8179/v1")
        done = asyncio.Event()
        saying(speaker, LINE, done)
        assert await speaker.own_voice("this line is spoken through freefall")
        done.set()
        for _ in range(5):
            await asyncio.sleep(0)
        assert await speaker.own_voice("this line is spoken through freefall")  # the room still carries it
        later = time.monotonic() + ECHO_TAIL_S + 1
        monkeypatch.setattr("xdive.audio.speak.time.monotonic", lambda: later)
        assert not await speaker.own_voice(
            "this line is spoken through freefall"
        )  # the person may say the same words later
        assert not await speaker.own_voice("")

    asyncio.run(run())


def test_the_person_talking_over_a_line_stops_its_voice_and_this_macs_own_line_does_not(monkeypatch):
    """Dec 17 2026 2:30 PM CST: "you kept talking when I started talking". The person's words stop the line; the
    microphone hearing this Mac's own line (its speaker, no headphones) never does."""

    async def run():
        session, feed, heard, planned = hands_free(
            monkeypatch, ["this line is spoken through Freefall", "wait hold on a second"]
        )
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        stops = []

        async def stop():
            stops.append(time.monotonic())

        session.speaker.stop = stop
        done = asyncio.Event()
        saying(session.speaker, LINE, done)
        await feed([SPEECH] * 10 + [QUIET] * 5)  # the microphone hears the line itself
        assert stops == []
        await feed([SPEECH] * 10 + [QUIET] * 5)  # the person talks over it
        assert len(stops) == 1
        assert planned == ["wait hold on a second"]
        done.set()

    asyncio.run(run())


def test_on_headphones_the_persons_first_sound_stops_a_line_and_on_a_loudspeaker_it_does_not(monkeypatch):
    """Dec 17 2026 3:06 PM CST, on Bluetooth headphones: the song went on after he started talking."""

    async def run():
        for transport, stopped in (("blue", True), ("bltn", False), (None, False)):
            session, feed, heard, planned = hands_free(monkeypatch, ["hold on", "hold on"])
            monkeypatch.setattr("xdive.server.session.output_transport", lambda t=transport: t)
            await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
            stops = []

            async def stop(s=stops):
                s.append(1)

            session.speaker.stop = stop
            monkeypatch.setattr("xdive.server.session.speech_share", lambda pcm, rate, t: 1.0)
            done = asyncio.Event()
            saying(session.speaker, LINE, done)
            await feed([SPEECH] * 4)  # the first 0.4 s, no pause yet
            for _ in range(10):
                await asyncio.sleep(0)
            assert bool(stops) is stopped, transport
            done.set()

    asyncio.run(run())


def test_on_headphones_a_sound_that_is_not_speech_never_stops_a_line(monkeypatch):
    """Dec 17 2026 3:13 PM CST: "you just end up stopping, and I haven't even said anything yet"."""

    async def run():
        session, feed, heard, planned = hands_free(monkeypatch, ["", ""])
        monkeypatch.setattr("xdive.server.session.output_transport", lambda: "blue")
        monkeypatch.setattr("xdive.server.session.speech_share", lambda pcm, rate, t: 0.1)
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        stops = []

        async def stop():
            stops.append(1)

        session.speaker.stop = stop
        done = asyncio.Event()
        saying(session.speaker, LINE, done)
        await feed([SPEECH] * 4)
        for _ in range(10):
            await asyncio.sleep(0)
        assert stops == []
        done.set()

    asyncio.run(run())


def test_on_headphones_speech_that_follows_a_clatter_still_stops_a_line(monkeypatch):
    """Dec 17 2026 3:38 PM CST, in the kitchen: the onset's first window scored 0.12 and the line went on while he
    talked ("you just kept talking and talking and talking"). Every window of the sound is scored until it ends."""

    async def run():
        session, feed, heard, planned = hands_free(monkeypatch, ["hold on", "hold on"])
        monkeypatch.setattr("xdive.server.session.output_transport", lambda: "blue")
        scores = iter([0.12, 1.0, 1.0, 1.0])
        monkeypatch.setattr("xdive.server.session.speech_share", lambda pcm, rate, t: next(scores))
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        stops = []

        async def stop():
            stops.append(1)

        session.speaker.stop = stop
        done = asyncio.Event()
        saying(session.speaker, LINE, done)
        await feed([SPEECH] * 7)  # a clatter's 0.25 s, then his words, no pause
        for _ in range(20):
            await asyncio.sleep(0)
        assert stops, "speech after the first window must stop the line"
        done.set()

    asyncio.run(run())


def test_on_headphones_a_line_that_starts_while_the_person_talks_stops(monkeypatch):
    """Dec 17 2026 4:08 PM CST: "You're still talking while I'm talking right now." A reply began mid-sentence, after
    the onset had passed, so nothing scored it."""

    async def run():
        session, feed, heard, planned = hands_free(monkeypatch, ["hold on", "hold on"])
        monkeypatch.setattr("xdive.server.session.output_transport", lambda: "blue")
        monkeypatch.setattr("xdive.server.session.speech_share", lambda pcm, rate, t: 1.0)
        await session.create({"modes": ["dry-run"], "end_on_silence_ms": 300})
        stops = []

        async def stop():
            stops.append(1)

        session.speaker.stop = stop
        await feed([SPEECH] * 3)  # the person is already talking, nothing playing
        done = asyncio.Event()
        saying(session.speaker, LINE, done)  # a reply starts mid-sentence
        await feed([SPEECH] * 4)
        for _ in range(20):
            await asyncio.sleep(0)
        assert stops, "a reply that starts over the person must stop"
        done.set()

    asyncio.run(run())
