"""Regression tests for instant voice response (--answer-routes), non-dropping utterance queue,
mid-sentence voice-gate continuity, and bundled read-seeds.py resolution."""

import asyncio
from types import SimpleNamespace

from xdive.config import Config
from xdive.server import wake
from xdive.server.session import Session


def test_hands_free_queues_overlapping_chunks_instead_of_dropping(monkeypatch):
    heard = []
    release_first = asyncio.Event()

    async def fake_transcribe(pcm, rate):
        if pcm == b"\x00\x20" * 1000:
            await release_first.wait()
            return "first part of my thought"
        return "second part right after"

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=fake_transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        s = Session(Config(provider="fake", decider="fake"), ws=None)
        s.voice_gate.start = lambda pcm: None
        s.hearing = SimpleNamespace(
            addressee=lambda text, ao: None,
            deliver=lambda text, ao: heard.append(text) or {"to": "Neon"},
        )
        s.fan_line = lambda text, spoken=True: asyncio.sleep(0, result=False)
        s.fast_first_words = lambda text, clock: None

        await s.hear_utterance(b"\x00\x20" * 1000, finished=False, queue_if_busy=True)
        await asyncio.sleep(0.01)
        # Second chunk arrives while first is still transcribing: must queue, not drop!
        await s.hear_utterance(b"\x00\x30" * 1000, finished=True, queue_if_busy=True)
        assert len(s._utterance_queue) == 1
        release_first.set()
        await s.transcription
        assert heard == ["first part of my thought second part right after"]

    asyncio.run(run())


def test_active_sentence_keeps_unsure_continuation_but_still_drops_other(monkeypatch):
    verdicts = iter(["me", "unsure", "other"])
    heard = []

    async def fake_transcribe(pcm, rate):
        return {
            b"\x00\x20" * 1000: "I am talking to you",
            b"\x00\x30" * 1000: "and continuing my sentence",
            b"\x00\x40" * 1000: "someone else on TV",
        }[pcm]

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=fake_transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        s = Session(Config(provider="fake", decider="fake"), ws=None)
        s.voice_gate.start = lambda pcm: "tok"

        async def fake_judge(_tok):
            return next(verdicts)

        s.voice_gate.judge = fake_judge
        s.hearing = SimpleNamespace(
            addressee=lambda text, ao: None,
            deliver=lambda text, ao: heard.append(text) or {"to": "Neon"},
        )
        s.fan_line = lambda text, spoken=True: asyncio.sleep(0, result=False)
        s.fast_first_words = lambda text, clock: None

        await s.listen(b"\x00\x20" * 1000, finished=False)
        await s.listen(b"\x00\x30" * 1000, finished=True)
        await s.listen(b"\x00\x40" * 1000, finished=True)
        assert heard == ["I am talking to you and continuing my sentence"]

    asyncio.run(run())


def test_wake_seeds_block_resolves_bundled_tools_root(monkeypatch, tmp_path):
    fake_script = tmp_path / "read-the-newest-seeds-about-a-subject" / "do-work" / "read-seeds.py"
    fake_script.parent.mkdir(parents=True)
    fake_script.write_text('import json; print(json.dumps({"block": "SEED_OK"}))')
    monkeypatch.delenv("XDIVE_SEEDS_READER", raising=False)
    monkeypatch.setattr(wake.tools_root, "root", lambda: tmp_path)
    assert wake.seeds_block("hello neon") == "SEED_OK"
