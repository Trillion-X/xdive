"""A line the person paused in is joined with their next words; a line the turn model calls finished is not held.

The four fragments are the person's real sequence from 11:22 PM CST Dec 17 2026 (his evidence in the chat):
23:22:47 "And what I'm basically thinking here", 23:22:48 "Is", 23:22:49 "That", 23:22:57 "You could please uh okay, ...".
The fragments before the last one were not finished, so each one is held; the window is hearing.json line_join.
"""

from __future__ import annotations

import json
from importlib.resources import files

from xdive.audio.turn_tools import LineJoin
from xdive.audio.vad import EnergyVAD

WINDOW_S = (
    json.loads(files("xdive").joinpath("hearing.json").read_text(encoding="utf-8"))["line_join"]["join_window_ms"]
    / 1000
)


def _run(fragments, window_s: float = WINDOW_S):
    """What the session does with each heard piece: finished goes out, unfinished is held. Returns (time, text) sent."""
    join = LineJoin(window_s)
    sent = []
    for t, text, finished in fragments:
        # a held line whose window passed in quiet goes out before the next piece is heard
        if join.wait_s(t) == 0:
            sent.append((t, join.take()[0]))
        joined, pcm = join.join(text, b"x")
        if finished:
            sent.append((t, joined))
        else:
            join.hold(joined, pcm, t)
    if join.wait_s(1e9) is not None:
        sent.append((join.due, join.take()[0]))
    return sent


def test_default_join_window_is_2500_ms():
    assert WINDOW_S == 2.5


def test_four_fragments_become_one_line_sent_when_the_person_finishes():
    fragments = [
        (0.0, "And what I'm basically thinking here", False),
        (1.0, "Is", False),
        (2.0, "That", False),
        (4.0, "You could please check the build and run the tests.", True),
    ]
    assert _run(fragments) == [
        (4.0, "And what I'm basically thinking here Is That You could please check the build and run the tests."),
    ]


def test_longer_pause_requires_configured_window_so_default_never_freezes_10s():
    long_pause_fragments = [
        (0.0, "And what I'm basically thinking here", False),
        (1.0, "Is", False),
        (2.0, "That", False),
        (
            10.0,
            "You could please uh okay, what the fuck dude? I'm talking and it's just sending the messages way too early.",
            True,
        ),
    ]
    # Default 2.5s window releases after the 2.5s quiet gap rather than freezing for 10s.
    default_sent = _run(long_pause_fragments)
    assert len(default_sent) == 2
    assert default_sent[0][1] == "And what I'm basically thinking here Is That"
    # Users who prefer a 10s window can configure it explicitly and join across an 8s gap.
    assert _run(long_pause_fragments, window_s=10.0) == [
        (
            10.0,
            "And what I'm basically thinking here Is That You could please uh okay, what the fuck dude? "
            "I'm talking and it's just sending the messages way too early.",
        ),
    ]


def test_line_join_window_is_configurable_via_env_config_profile_and_session(monkeypatch, tmp_path):
    from xdive.config import Config, load_config
    from xdive.server.session import Session

    monkeypatch.delenv("XDIVE_LINE_JOIN_MS", raising=False)
    monkeypatch.delenv("VOICE_TURN_LINE_JOIN_MS", raising=False)

    # 1. Default from hearing.json is 2500 ms.
    cfg = Config(data_dir=str(tmp_path))
    s = Session(cfg)
    assert s._resolve_line_join_ms() == 2500
    assert s.line_join.window_s == 2.5

    # 2. Active person profile (`actor-profiles.json`) overrides default.
    profile_path = tmp_path / "actor-profiles.json"
    profile_path.write_text(
        json.dumps(
            {
                "active_profile_id": "p1",
                "profiles": {"p1": {"turn_release": {"join_window_ms": 3400}}},
            }
        ),
        encoding="utf-8",
    )
    assert s._resolve_line_join_ms() == 3400

    # Top-level profile `line_join_ms` also works.
    profile_path.write_text(
        json.dumps(
            {
                "active_profile_id": "p1",
                "profiles": {"p1": {"line_join_ms": 3800}},
            }
        ),
        encoding="utf-8",
    )
    assert s._resolve_line_join_ms() == 3800

    # 3. Config `line_join_ms` overrides profile.
    cfg_explicit = Config(data_dir=str(tmp_path), line_join_ms=4200)
    s_cfg = Session(cfg_explicit)
    assert s_cfg._resolve_line_join_ms() == 4200
    assert s_cfg.line_join.window_s == 4.2

    # 4. XDIVE_LINE_JOIN_MS env var overrides config/profile and loads via load_config().
    monkeypatch.setenv("XDIVE_LINE_JOIN_MS", "1750")
    loaded = load_config(overrides={"data_dir": str(tmp_path)})
    assert loaded.line_join_ms == 1750
    assert s_cfg._resolve_line_join_ms() == 1750

    # 5. Per-session `turn_release_overrides` takes top precedence.
    s_cfg.turn_release_overrides = {"join_window_ms": 5000}
    assert s_cfg._resolve_line_join_ms() == 5000


def test_a_held_line_goes_out_once_the_person_stays_quiet_for_the_window():
    join = LineJoin(WINDOW_S)
    join.hold("Can you check the build", b"x", 0.0)
    assert join.wait_s(0.0) == WINDOW_S
    assert join.wait_s(WINDOW_S) == 0
    assert join.take() == ("Can you check the build", b"x")
    assert join.wait_s(WINDOW_S) is None


def test_a_finished_question_is_not_held():
    assert _run([(0.0, "Can you send that to Claude?", True)]) == [(0.0, "Can you send that to Claude?")]


def test_join_with_nothing_held_returns_the_words_unchanged():
    assert LineJoin(WINDOW_S).join("stop", b"y") == ("stop", b"y")


class _Verdict:
    """A turn model that says finished at each point it is asked, and records when it was asked."""

    def __init__(self, points):
        self.ask_after_ms = tuple(points)

    def finished(self, pcm, rate):
        return True


def _quiet_ms_when_line_ends(points):
    """Speech for 300 ms, then 1 ms chunks of quiet until the VAD ends the line: (quiet ms at the end, finished flag)."""
    rate = 16000
    vad = EnergyVAD(rate=rate, hangover_ms=800, turn=_Verdict(points))
    speech = (8000).to_bytes(2, "little", signed=True) * 4800  # 300 ms at 16 kHz
    vad.feed(speech)
    silence = b"\x00\x00" * 16  # 1 ms
    for quiet in range(1, 2000):
        for ev in vad.feed(silence):
            if ev.kind == "end":
                return quiet, ev.finished
    raise AssertionError("the line never ended")


def test_the_model_is_not_asked_before_the_floor_so_a_finished_line_ends_at_200_ms():
    # Before: the route row's points (0, 20, 50, 100, 200) let a verdict end the line at the first quiet millisecond.
    assert _quiet_ms_when_line_ends([0, 20, 50, 100, 200]) == (1, True)
    # After: only points from the floor (200 ms) are asked (audio/turn.py ASK_FLOOR_MS).
    assert _quiet_ms_when_line_ends([200]) == (200, True)


def test_a_line_that_is_only_ended_by_the_hangover_is_not_finished():
    class Never(_Verdict):
        def finished(self, pcm, rate):
            return False

    vad = EnergyVAD(rate=16000, hangover_ms=800, turn=Never([200]))
    vad.feed((8000).to_bytes(2, "little", signed=True) * 4800)
    silence = b"\x00\x00" * 16
    ends = []
    for _ in range(2000):
        ends += [ev for ev in vad.feed(silence) if ev.kind == "end"]
        if ends:
            break
    assert len(ends) == 1 and ends[0].finished is False
