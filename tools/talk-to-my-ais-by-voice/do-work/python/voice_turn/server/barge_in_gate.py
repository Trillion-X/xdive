"""V4: Canonical single-clock Barge-In Gate (hold within 60 ms, carry on after cough, stop on speech, epoch playback).

Replaces the legacy PR 15/16/18/20 direct onset-stop path with a single-clock state machine:
  1. PLAYING: monitors incoming microphone frames when playback is active. On loudspeakers without
     hardware/Apple echo cancellation (`aec_active=False`), refuses self-triggering on playback bleed.
  2. First voiced frame (RMS >= rms_floor for `hold_onset_frames`): transitions immediately to HELD
     within <= 60 ms on one monotonic clock, records `hold_elapsed_ms` + `route_latency_ms`, and keeps
     the playback `epoch` unchanged.
  3. During `confirm_ms`: accumulates audio and scores whether it is real human speech (via injected
     Silero/speech_share scorer or deterministic voiced-duration/energy classifier):
       - Brief cough / click / non-speech burst -> RESUMES playback on the EXACT SAME `epoch`!
       - Sustained human speech -> STOPS playback, increments `epoch` (rejecting any stale playback
         chunks from older epochs), and returns the pre-rolled PCM frames as the person's next turn.
"""

from __future__ import annotations

import json
import math
import struct
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

DEFAULT_BARGE_IN_DATA = Path(__file__).resolve().parents[4] / "read-data" / "barge-in-gate.json"
_UNSET = object()


def load_barge_in_config(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_BARGE_IN_DATA
    return json.loads(target.read_text(encoding="utf-8"))


def pcm16_rms(pcm: bytes) -> float:
    """Root-mean-square level of 16-bit little-endian mono PCM in [0.0, 1.0]."""
    n = len(pcm) // 2
    if n <= 0:
        return 0.0
    samples = struct.unpack(f"<{n}h", pcm[: n * 2])
    acc = 0.0
    for s in samples:
        v = s / 32768.0
        acc += v * v
    return math.sqrt(acc / n)


@dataclass(frozen=True)
class GateAction:
    kind: str  # "none" | "hold" | "resume" | "stop"
    epoch: int
    first_voiced_ms: float | None = None
    decided_ms: float | None = None
    hold_latency_ms: float | None = None
    route_latency_ms: float = 0.0
    total_hold_plus_route_ms: float | None = None
    speech_share: float | None = None
    reason: str = ""
    heard_pcm: bytes = b""
    within_budget: bool | None = None


class BargeInGate:
    """Single-clock barge-in hold/resume/stop gate with epoch-guarded playback."""

    def __init__(
        self,
        config: dict[str, Any] | None = None,
        *,
        data_path: str | Path | None = None,
        speech_scorer: Callable[[bytes, int, float], float | None] | None = None,
        clock_ms: Callable[[], float] | None = None,
        route_latency_ms: float = 0.0,
        output_transport: str | None = "head",
        aec_active: bool = False,
    ):
        self.config = config if config is not None else load_barge_in_config(data_path)
        self._scorer = speech_scorer
        self._clock_ms = clock_ms or (lambda: time.monotonic() * 1000.0)
        self.route_latency_ms = float(route_latency_ms)
        self.output_transport = output_transport
        self.aec_active = bool(aec_active)

        self.epoch: int = 1
        self.state: str = "idle"  # "idle" | "playing" | "held" | "stopped"
        self._loud_streak: int = 0
        self._first_voiced_ms: float | None = None
        self._hold_issued_ms: float | None = None
        self._confirm_buf = bytearray()
        self._voiced_frames_in_confirm: int = 0
        self._total_frames_in_confirm: int = 0
        self._preroll: list[bytes] = []
        self._last_hold_latency_ms: float | None = None

    def begin_playback(
        self,
        *,
        route_latency_ms: float | None = None,
        output_transport: Any = _UNSET,
        aec_active: bool | None = None,
    ) -> int:
        if route_latency_ms is not None:
            self.route_latency_ms = float(route_latency_ms)
        if output_transport is not _UNSET:
            self.output_transport = output_transport
        if aec_active is not None:
            self.aec_active = bool(aec_active)
        self.state = "playing"
        self._reset_window()
        return self.epoch

    def end_playback(self) -> None:
        self.state = "idle"
        self._reset_window()

    def accept_playback_chunk(self, chunk_epoch: int) -> bool:
        """Epoch playback guard: accept audio chunks ONLY for the active epoch while not held/stopped."""
        return self.state == "playing" and int(chunk_epoch) == self.epoch

    def _reset_window(self) -> None:
        self._loud_streak = 0
        self._first_voiced_ms = None
        self._hold_issued_ms = None
        self._confirm_buf.clear()
        self._voiced_frames_in_confirm = 0
        self._total_frames_in_confirm = 0
        self._preroll.clear()

    def _can_trigger_on_route(self) -> bool:
        loudspeakers = set(self.config.get("loudspeaker_transports") or ("bltn",))
        if self.output_transport in loudspeakers:
            return bool(self.config.get("aec_allows_loudspeaker", True)) and self.aec_active
        return self.output_transport is not None

    def _default_speech_share(self, pcm: bytes, rate: int, threshold: float) -> float:
        """Deterministic CPU fallback scorer when neural Silero is not injected: fraction of voiced frames."""
        if self._total_frames_in_confirm <= 0:
            return 0.0
        frame_ms = float(self.config.get("frame_ms", 20.0))
        voiced_ms = self._voiced_frames_in_confirm * frame_ms
        cough_max = float(self.config.get("cough_max_voiced_ms", 140.0))
        if voiced_ms <= cough_max:
            return min(0.35, self._voiced_frames_in_confirm / max(1, self._total_frames_in_confirm))
        return self._voiced_frames_in_confirm / max(1, self._total_frames_in_confirm)

    def feed_frame(self, pcm: bytes, *, ts_ms: float | None = None) -> GateAction:
        """Feed one microphone PCM16 mono frame; returns hold / resume / stop / none on one clock."""
        now_ms = self._clock_ms() if ts_ms is None else float(ts_ms)
        if self.state not in ("playing", "held"):
            return GateAction(kind="none", epoch=self.epoch, route_latency_ms=self.route_latency_ms)

        rms_floor = float(self.config.get("rms_floor", 0.015))
        sample_rate = int(self.config.get("sample_rate", 24000))
        confirm_ms = float(self.config.get("confirm_ms", 200.0))
        hold_budget_ms = float(self.config.get("hold_budget_ms", 60.0))
        hold_onset_frames = int(self.config.get("hold_onset_frames", 1))
        preroll_max = int(self.config.get("preroll_frames", 2))
        speech_threshold = float(self.config.get("speech_threshold", 0.70))
        min_speech_share = float(self.config.get("min_speech_share", 0.60))

        level = pcm16_rms(pcm)
        is_voiced = level >= rms_floor

        if self.state == "playing":
            if not self._can_trigger_on_route():
                return GateAction(
                    kind="none",
                    epoch=self.epoch,
                    route_latency_ms=self.route_latency_ms,
                    reason="loudspeaker_without_aec",
                )
            if is_voiced:
                if self._loud_streak == 0:
                    self._first_voiced_ms = now_ms
                self._loud_streak += 1
                self._confirm_buf.extend(pcm)
                self._voiced_frames_in_confirm += 1
                self._total_frames_in_confirm += 1
                if self._loud_streak >= hold_onset_frames:
                    self.state = "held"
                    decided_ms = self._clock_ms() if ts_ms is None else float(ts_ms)
                    self._hold_issued_ms = decided_ms
                    hold_elapsed = max(0.0, decided_ms - (self._first_voiced_ms or decided_ms))
                    self._last_hold_latency_ms = hold_elapsed
                    return GateAction(
                        kind="hold",
                        epoch=self.epoch,
                        first_voiced_ms=self._first_voiced_ms,
                        decided_ms=decided_ms,
                        hold_latency_ms=hold_elapsed,
                        route_latency_ms=self.route_latency_ms,
                        total_hold_plus_route_ms=hold_elapsed + self.route_latency_ms,
                        reason="first_voiced_frame_hold",
                        within_budget=(hold_elapsed <= hold_budget_ms),
                    )
            else:
                self._loud_streak = 0
                self._first_voiced_ms = None
                self._confirm_buf.clear()
                self._voiced_frames_in_confirm = 0
                self._total_frames_in_confirm = 0
                self._preroll.append(pcm)
                if len(self._preroll) > preroll_max:
                    self._preroll.pop(0)
            return GateAction(kind="none", epoch=self.epoch, route_latency_ms=self.route_latency_ms)

        # state == "held": accumulate until confirm_ms, then decide resume (cough) vs stop (speech)
        self._confirm_buf.extend(pcm)
        self._total_frames_in_confirm += 1
        if is_voiced:
            self._voiced_frames_in_confirm += 1

        confirm_bytes_target = int(confirm_ms * sample_rate * 2 / 1000.0)
        elapsed_since_first = now_ms - (self._first_voiced_ms or now_ms)
        if len(self._confirm_buf) < confirm_bytes_target and elapsed_since_first < confirm_ms:
            return GateAction(kind="none", epoch=self.epoch, route_latency_ms=self.route_latency_ms)

        pcm_window = bytes(self._confirm_buf)
        share: float | None = None
        if self._scorer is not None:
            share = self._scorer(pcm_window, sample_rate, speech_threshold)
        if share is None:
            share = self._default_speech_share(pcm_window, sample_rate, speech_threshold)

        decided_ms = self._clock_ms() if ts_ms is None else float(ts_ms)
        if share >= min_speech_share:
            heard = b"".join(self._preroll) + pcm_window
            self.epoch += 1
            self.state = "stopped"
            first_v = self._first_voiced_ms
            hold_lat = self._last_hold_latency_ms
            self._reset_window()
            return GateAction(
                kind="stop",
                epoch=self.epoch,
                first_voiced_ms=first_v,
                decided_ms=decided_ms,
                hold_latency_ms=hold_lat,
                route_latency_ms=self.route_latency_ms,
                total_hold_plus_route_ms=(hold_lat + self.route_latency_ms) if hold_lat is not None else None,
                speech_share=round(float(share), 4),
                reason="confirmed_speech_stop",
                heard_pcm=heard,
                within_budget=(hold_lat <= hold_budget_ms) if hold_lat is not None else None,
            )

        # Transient / cough / non-speech -> RESUME on the EXACT SAME epoch!
        self.state = "playing"
        first_v = self._first_voiced_ms
        hold_lat = self._last_hold_latency_ms
        self._reset_window()
        return GateAction(
            kind="resume",
            epoch=self.epoch,
            first_voiced_ms=first_v,
            decided_ms=decided_ms,
            hold_latency_ms=hold_lat,
            route_latency_ms=self.route_latency_ms,
            total_hold_plus_route_ms=(hold_lat + self.route_latency_ms) if hold_lat is not None else None,
            speech_share=round(float(share), 4),
            reason="transient_or_cough_resume",
            within_budget=(hold_lat <= hold_budget_ms) if hold_lat is not None else None,
        )
