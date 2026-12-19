"""End of turn: the VAD asks the turn model at its quiet points, and the first "finished" ends the line."""

from __future__ import annotations

import array
import math

import pytest

from xdive.audio.vad import EnergyVAD

RATE = 24000
CHUNK = int(RATE * 0.04)


def tone(seconds: float, level: int = 8000) -> bytes:
    n = int(RATE * seconds)
    return array.array("h", (int(level * math.sin(2 * math.pi * 220 * i / RATE)) for i in range(n))).tobytes()


def quiet(seconds: float) -> bytes:
    return b"\0\0" * int(RATE * seconds)


class Asked:
    """A turn model that answers from a list and records the quiet each ask came at."""

    def __init__(self, answers, points=(0, 50, 100)):
        self.answers, self.ask_after_ms, self.asked = list(answers), points, []

    def finished(self, pcm: bytes, rate: int) -> bool:
        self.asked.append(len(pcm))
        return self.answers.pop(0) if self.answers else False


def end_ms(vad: EnergyVAD, pcm: bytes) -> float | None:
    """ms after the speech at which the VAD ended the line, or None."""
    for i in range(0, len(pcm), CHUNK * 2):
        if any(e.kind == "end" for e in vad.feed(pcm[i : i + CHUNK * 2])):
            return (i + CHUNK * 2) / 2 / RATE * 1000
    return None


def test_finished_at_the_first_quiet_point_ends_the_line_there():
    model = Asked([True])
    ended = end_ms(EnergyVAD(rate=RATE, hangover_ms=800, turn=model), quiet(0.2) + tone(1.0) + quiet(1.0))
    assert len(model.asked) == 1
    assert ended is not None and ended - 1200 <= 40  # the first quiet chunk after the speech


def test_never_finished_ends_at_the_hangover_after_one_ask_per_point():
    model = Asked([False, False, False])
    ended = end_ms(EnergyVAD(rate=RATE, hangover_ms=800, turn=model), quiet(0.2) + tone(1.0) + quiet(1.2))
    assert len(model.asked) == 3
    assert ended is not None and 800 <= ended - 1200 <= 840


def test_speech_after_a_pause_asks_the_points_again():
    model = Asked([False, False, True], points=(0, 50))
    vad = EnergyVAD(rate=RATE, hangover_ms=800, turn=model)
    ended = end_ms(vad, quiet(0.2) + tone(0.6) + quiet(0.12) + tone(0.6) + quiet(1.0))
    assert len(model.asked) == 3  # two in the pause, one after the second part
    assert ended is not None and ended - 1520 <= 40


def test_no_turn_model_is_the_hangover_alone():
    ended = end_ms(EnergyVAD(rate=RATE, hangover_ms=800), quiet(0.2) + tone(1.0) + quiet(1.2))
    assert ended is not None and 800 <= ended - 1200 <= 840


def test_a_row_without_a_turn_entry_names_no_model():
    turn = pytest.importorskip("xdive.audio.turn")  # numpy: the local-stt extra
    assert turn.from_row({"answerer": {}}) is None
    assert turn.from_row(None) is None


def test_a_model_not_in_the_cache_says_where_it_looked(tmp_path, monkeypatch):
    pytest.importorskip("onnxruntime")
    turn = pytest.importorskip("xdive.audio.turn")
    monkeypatch.setenv("HF_HUB_CACHE", str(tmp_path))
    entry = {
        "model": "org/model",
        "file": "m.onnx",
        "revision": "abc",
        "rate": 16000,
        "seconds": 8,
        "finished_above": 0.5,
        "ask_after_quiet_ms": [0],
    }
    with pytest.raises(turn.TurnModelMissing, match=str(tmp_path)):
        turn.Turn(entry)


def test_log_mel_has_whispers_shape_and_range():
    np = pytest.importorskip("numpy")
    turn = pytest.importorskip("xdive.audio.turn")
    x = np.sin(2 * np.pi * 440 * np.arange(8 * 16000) / 16000).astype(np.float32)
    feats = turn.log_mel(x, 16000, turn._mel_filters(16000))
    assert feats.shape == (80, 800)
    assert feats.dtype == np.float32
    assert feats.max() - feats.min() <= 2.0 + 1e-6  # clipped to 8 log10 units below the peak, then divided by 4


# ---- Silero behind the energy gate (V3.4) ----------------------------------------------------------------------------
class _FakeSilero:
    """onnxruntime-shaped fake: returns the next probability for each 512-sample window."""

    def __init__(self, probs):
        self.probs = list(probs)

    def run(self, names, feeds):
        import numpy as np

        p = self.probs.pop(0) if self.probs else 0.0
        return [np.array([[p]], np.float32), feeds["state"]]


def test_silero_silent_windows_never_trigger():
    from xdive.audio.vad import SileroGate

    gate = SileroGate(_FakeSilero([0.0] * 100), rate=16000)
    assert gate.update(b"\x00\x00" * 32000) is False  # 2 s of silence at 16 kHz


def test_silero_speech_then_silence_ends_after_100_ms():
    from xdive.audio.vad import SileroGate

    gate = SileroGate(_FakeSilero([0.9] * 4 + [0.0] * 10), rate=16000)
    gate.update(b"\x00\x00" * 512 * 4)
    assert gate.triggered is True
    gate.update(b"\x00\x00" * 512 * 5)
    assert gate.triggered is False


def test_energy_and_silero_must_both_hear_speech():
    from xdive.audio.vad import SileroGate

    class Deaf:
        def update(self, pcm):
            return False

    vad = EnergyVAD(rate=24000, silero=Deaf())
    events = vad.feed(tone(0.5))
    assert not [e for e in events if e.kind == "start"]


def test_no_silero_row_means_energy_only():
    from xdive.audio.vad import silero_from_row

    assert silero_from_row({}) is None
    vad = EnergyVAD(rate=24000)
    assert [e.kind for e in vad.feed(tone(0.5))].count("start") == 1


def test_turn_ask_floor_ms_prevents_premature_200ms_smart_turn_cut():
    """Profile-driven `turn_ask_floor_ms` prevents SmartTurn from cutting a 200ms mid-sentence breath."""
    model = Asked([True], points=(200,))
    vad = EnergyVAD(rate=RATE, hangover_ms=1350, turn=model, turn_ask_floor_ms=450)
    ended = end_ms(vad, quiet(0.2) + tone(1.0) + quiet(1.0))
    assert len(model.asked) == 1
    assert ended is not None and 450 <= ended - 1200 <= 500, f"expected cut near 450ms, got {ended - 1200}ms"
