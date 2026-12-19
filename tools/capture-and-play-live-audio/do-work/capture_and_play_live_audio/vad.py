"""Energy VAD with adaptive noise floor and hangover. Pure Python.

The utterance ends after `hangover_ms` of silence. A steady sound below the
speech level (a fan or a hum close to the mic) is not silence to an energy
gate, so on its own it would keep the utterance open until it stops or
`max_utterance_s`. Noise escape: once the sound after the speech has stayed
at least `noise_escape_db` under its loudest part and within
`noise_steady_db` of one level for `noise_escape_ms`, the utterance ends
anyway. Speech rises and falls by more than that from syllable to syllable,
so it is never taken for that noise.
End of turn: with `turn` (audio/turn.py, the model the answer route row names),
the model is asked at each of its quiet points after speech, and the first
"finished" ends the utterance there; the hangover stays the end when it never says so.
A shorter hangover was measured and dropped: below 500 ms it cut off words
said after a short pause (docs/benchmarks.md, end-of-speech replay).
"""

from __future__ import annotations

import array
import math
from dataclasses import dataclass, field
from typing import Any


def rms_dbfs(pcm: bytes) -> float:
    s = array.array("h")
    s.frombytes(pcm[: len(pcm) // 2 * 2])
    if not s:
        return -120.0
    acc = sum(x * x for x in s) / len(s)
    if acc <= 0:
        return -120.0
    return 20 * math.log10(math.sqrt(acc) / 32768.0)


@dataclass
class VADEvent:
    kind: str  # start | speech | end
    pcm: bytes = b""  # whole utterance so far (speech) or final (end)
    t: float = 0.0  # seconds since stream start
    finished: bool = False  # an end: the turn model said the line is finished (not the hangover or a cap)


@dataclass
class EnergyVAD:
    rate: int = 16000
    margin_db: float = 12.0  # above the noise floor
    min_db: float = -45.0  # absolute floor for speech
    start_ms: int = 90  # speech needed to open
    hangover_ms: int = 500  # silence needed to close
    noise_escape_ms: int = 750  # steady noise this long after speech closes too (0: off)
    noise_escape_db: float = 10.0  # at least this far below the loudest speech
    noise_steady_db: float = 6.0  # and within this range of levels the whole time
    max_utterance_s: float = 20.0
    noise_db: float = -60.0
    turn: Any = None  # audio/turn.Turn: asked at its ask_after_ms quiet points whether the line is finished
    turn_ask_floor_ms: int = 0  # optional profile-driven minimum quiet ms before asking `turn` (0: use turn.ask_after_ms as-is)
    silero: Any = None  # SileroGate (silero_from_row): a chunk is speech only when this one also hears speech
    _asked: int = 0  # how many of the turn model's quiet points this pause has passed
    _voiced_samples: int = 0
    _silent_samples: int = 0
    _steady_samples: int = 0  # how long the sound has been steady and quiet
    _steady_lo: float = 0.0  # the range of levels in that run
    _steady_hi: float = 0.0
    _peak_db: float = -120.0  # loudest chunk of this utterance
    _active: bool = False
    _buf: bytearray = field(default_factory=bytearray)
    _pre: list[bytes] = field(default_factory=list)
    _total_samples: int = 0

    @property
    def _t(self) -> float:
        return self._total_samples / self.rate

    def feed(self, pcm: bytes, *, emit_speech: bool = True) -> list[VADEvent]:
        """Process every sample. Callers can skip the growing speech snapshot between partials."""
        # Count PCM16 samples so fractional milliseconds survive across chunks.
        if not pcm:
            return []
        samples = len(pcm) // 2
        self._total_samples += samples
        db = rms_dbfs(pcm)
        voiced = db > max(self.min_db, self.noise_db + self.margin_db)
        if self.silero is not None:
            # Silero is fed every chunk (its state follows the sound); a chunk is speech only when the energy gate
            # and Silero both hear it. The energy gate stays in front (its noise floor is unchanged).
            voiced = self.silero.update(pcm) and voiced
        if not voiced and not self._active:
            self.noise_db = 0.95 * self.noise_db + 0.05 * db
        out: list[VADEvent] = []
        if not self._active:
            self._pre = (self._pre + [pcm])[-10:]
            self._voiced_samples = self._voiced_samples + samples if voiced else 0
            self._peak_db = max(self._peak_db, db) if voiced else -120.0
            if self._voiced_samples * 1000 >= self.start_ms * self.rate:
                self._active = True
                self._silent_samples = 0
                self._steady_samples = 0
                self._buf = bytearray(b"".join(self._pre))
                out.append(VADEvent("start", t=self._t))
            return out
        self._buf.extend(pcm)
        if voiced:
            self._peak_db = max(self._peak_db, db)
        self._silent_samples = 0 if voiced else self._silent_samples + samples
        self._steady(db, voiced, samples)
        finished = self._finished(voiced)
        if emit_speech:
            out.append(VADEvent("speech", bytes(self._buf), self._t))
        escaped = self.noise_escape_ms > 0 and self._steady_samples * 1000 >= self.noise_escape_ms * self.rate
        if escaped:
            # That steady sound is the room now: the next request has to rise
            # above it, and the noise alone opens nothing.
            self.noise_db = max(self.noise_db, self._steady_hi)
        if (
            finished
            or self._silent_samples * 1000 >= self.hangover_ms * self.rate
            or escaped
            or len(self._buf) / 2 / self.rate >= self.max_utterance_s
        ):
            out.append(VADEvent("end", bytes(self._buf), self._t, finished=finished))
            self._active = False
            self._voiced_samples = 0
            self._peak_db = -120.0
            self._asked = 0
            self._buf = bytearray()
            self._pre = []
        return out

    def _finished(self, voiced: bool) -> bool:
        """Ask the turn model once per quiet point this pause has newly passed; speech starts the points again."""
        if self.turn is None or voiced:
            self._asked = 0
            return False
        quiet_ms = self._silent_samples * 1000 / self.rate
        if self.turn_ask_floor_ms > 0 and quiet_ms < self.turn_ask_floor_ms:
            return False
        points = self.turn.ask_after_ms
        if self.turn_ask_floor_ms > 0:
            points = tuple(p for p in points if p >= self.turn_ask_floor_ms) or (self.turn_ask_floor_ms,)
        passed = self._asked
        while passed < len(points) and quiet_ms >= points[passed]:
            passed += 1
        if passed == self._asked:
            return False
        self._asked = passed
        return self.turn.finished(bytes(self._buf), self.rate)

    def utterance(self) -> bytes:
        """The open utterance so far (pre-roll included), or b"" between utterances."""
        return bytes(self._buf) if self._active else b""

    def _steady(self, db: float, voiced: bool, samples: int) -> None:
        """Track the run of quiet, steady sound (see the module doc). Silence
        neither extends nor breaks it: the hangover handles silence."""
        if not voiced:
            return
        if db > self._peak_db - self.noise_escape_db:
            self._steady_samples = 0  # speech-loud: not noise
            return
        lo, hi = min(self._steady_lo, db), max(self._steady_hi, db)
        if self._steady_samples and hi - lo <= self.noise_steady_db:
            self._steady_lo, self._steady_hi = lo, hi
            self._steady_samples += samples
        else:  # the first quiet chunk, or the level moved: a new run starts here
            self._steady_lo = self._steady_hi = db
            self._steady_samples = samples

    def flush(self) -> list[VADEvent]:
        if self._active and self._buf:
            self._active = False
            pcm, self._buf = bytes(self._buf), bytearray()
            return [VADEvent("end", pcm, self._t)]
        return []


# ---- Silero VAD behind the energy gate ------------------------------------------------------------------------------
# The state machine is snakers4/silero-vad's VADIterator (src/silero_vad/utils_vad.py lines 594-695, MIT, Copyright (c)
# 2020-present Silero Team; licence snakers4__silero-vad/LICENSE). Its numbers are kept: threshold 0.5 (line 597),
# neg_threshold threshold-0.15 (lines 630-631), min silence 100 ms (line 600), 512-sample windows at 16 kHz (line 381).
# Changed: the model runs on onnxruntime (speech_check.py lines 56-57 already run it so) because torch is not in the
# local-stt extra; timestamps are not kept, only the speaking state.

SILERO_RATE = 16_000
SILERO_WINDOW = 512
SILERO_CONTEXT = 64
_SILERO_SESSION = None


class SileroGate:
    def __init__(self, session, rate: int = 24_000, threshold: float = 0.5):
        self.session = session
        self.rate = rate
        self.threshold = threshold
        self.neg_threshold = max(threshold - 0.15, 0.01)
        self.min_silence = SILERO_RATE * 100 // 1000  # samples at 16 kHz
        self.reset()

    def reset(self) -> None:
        import numpy as np

        self.np = np
        self.state = np.zeros((2, 1, 128), np.float32)
        self.context = np.zeros((1, SILERO_CONTEXT), np.float32)
        self.pending = np.zeros(0, np.float32)
        self.triggered = False
        self.temp_end = 0
        self.current = 0

    def update(self, pcm: bytes) -> bool:
        """Feed one PCM16 chunk at `self.rate`; returns whether the model is in speech now (VADIterator's `triggered`)."""
        np = self.np
        x = np.frombuffer(pcm[: len(pcm) - len(pcm) % 2], dtype="<i2").astype(np.float32) / 32768.0
        if self.rate != SILERO_RATE and len(x):
            n = int(len(x) * SILERO_RATE / self.rate)
            x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x).astype(np.float32)
        self.pending = np.concatenate([self.pending, x])
        while len(self.pending) >= SILERO_WINDOW:
            frame, self.pending = self.pending[:SILERO_WINDOW], self.pending[SILERO_WINDOW:]
            self._window(frame)
        return self.triggered

    def _window(self, frame) -> None:
        np = self.np
        out, self.state = self.session.run(
            ["output", "stateN"],
            {"input": np.concatenate([self.context, frame[None]], 1), "state": self.state, "sr": np.array(SILERO_RATE, dtype=np.int64)},
        )
        self.context = frame[None, -SILERO_CONTEXT:]
        self.current += SILERO_WINDOW
        p = float(out[0][0])
        if p >= self.threshold and self.temp_end:
            self.temp_end = 0  # VADIterator line 674-675
        if p >= self.threshold and not self.triggered:
            self.triggered = True  # line 677-681
        if p < self.neg_threshold and self.triggered:  # lines 683-693
            if not self.temp_end:
                self.temp_end = self.current
            if self.current - self.temp_end >= self.min_silence:
                self.temp_end = 0
                self.triggered = False


def silero_from_row(row: dict | None, rate: int = 24_000) -> SileroGate | None:
    """The gate for the row's `vad` entry, or None when the row names none. The model is read from the local cache."""
    global _SILERO_SESSION
    entry = (row or {}).get("vad")
    if not isinstance(entry, dict):
        return None
    if _SILERO_SESSION is None:
        import onnxruntime as ort

        from .turn_tools import _cached

        path = _cached(entry["model"], entry["file"], entry["revision"])
        _SILERO_SESSION = ort.InferenceSession(str(path), providers=["CPUExecutionProvider"])
    return SileroGate(_SILERO_SESSION, rate=rate, threshold=float(entry.get("threshold", 0.5)))
