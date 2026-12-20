"""V14: Without speaking — unified pause/resume row hub for non-verbal signals and live mouthed/lip path.

Every non-verbal signal writes the EXACT SAME canonical `pause_resume` row schema to one shared
owner-only append-only JSONL log (and optional sink callback):
  - `head_nod`: pitch oscillation from head/IMU frames
  - `stem_press`: hardware-button stem press
  - `watch_double_tap`: wearable double tap
  - `camera_fist`: closed-fist hand pose held past DATA threshold
  - `camera_palm`: open-palm hand pose held past DATA threshold
  - `mouthed_word`: silent-speech classification (reading thresholds from
    `tools/read-silently-mouthed-words-from-headphone-motion/read-data/settings.json` + DATA)
  - `lip_motion`: live camera lip-aperture stream (silent mouthing detection on the live path)
"""

from __future__ import annotations

import json
import os
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

DEFAULT_SIGNALS_DATA = Path(__file__).resolve().parent.parent / "read-data" / "silent-signals.json"
DEFAULT_SILENT_SPEECH_SETTINGS = (
    Path(__file__).resolve().parents[2]
    / "read-silently-mouthed-words-from-headphone-motion"
    / "read-data"
    / "settings.json"
)


def load_silent_signals_config(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_SIGNALS_DATA
    return json.loads(target.read_text(encoding="utf-8"))


def load_silent_speech_settings(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_SILENT_SPEECH_SETTINGS
    if not target.is_file():
        return {"defaults": {"threshold": 0.85}, "nothing_label": "none"}
    return json.loads(target.read_text(encoding="utf-8"))


CANONICAL_ROW_KEYS = (
    "row_kind",
    "state",
    "signal_kind",
    "modality",
    "source_row_id",
    "actor_id",
    "epoch",
    "at",
    "ts_monotonic_ms",
    "confidence",
    "payload",
)


@dataclass(frozen=True)
class PauseResumeRow:
    row_kind: str
    state: str  # "paused" | "resumed"
    signal_kind: str
    modality: str
    source_row_id: str | None
    actor_id: str
    epoch: int
    at: str
    ts_monotonic_ms: float
    confidence: float
    payload: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "row_kind": self.row_kind,
            "state": self.state,
            "signal_kind": self.signal_kind,
            "modality": self.modality,
            "source_row_id": self.source_row_id,
            "actor_id": self.actor_id,
            "epoch": self.epoch,
            "at": self.at,
            "ts_monotonic_ms": self.ts_monotonic_ms,
            "confidence": self.confidence,
            "payload": dict(self.payload),
        }


def write_pause_resume_row(data_dir: str | Path, row: PauseResumeRow, *, filename: str = "pause-resume-rows.jsonl") -> Path:
    folder = Path(data_dir).expanduser()
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = folder / filename
    fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(row.to_dict(), ensure_ascii=False, separators=(",", ":")) + "\n")
    return path


def read_pause_resume_rows(data_dir: str | Path, *, filename: str = "pause-resume-rows.jsonl") -> list[dict[str, Any]]:
    path = Path(data_dir).expanduser() / filename
    if not path.is_file():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


class SilentSignalHub:
    """Unified non-verbal signal processor writing one canonical pause/resume row for every modality."""

    def __init__(
        self,
        data_dir: str | Path | None = None,
        *,
        config: dict[str, Any] | None = None,
        silent_speech_settings: dict[str, Any] | None = None,
        on_row: Callable[[PauseResumeRow], Any] | None = None,
        on_live_mouthed: Callable[[dict[str, Any]], Any] | None = None,
    ):
        self.data_dir = Path(data_dir) if data_dir is not None else None
        self.config = config if config is not None else load_silent_signals_config()
        self.speech_settings = (
            silent_speech_settings if silent_speech_settings is not None else load_silent_speech_settings()
        )
        self._on_row = on_row
        self._on_live_mouthed = on_live_mouthed
        self._row_kind = str(self.config.get("row_kind") or "pause_resume")
        self._log_filename = str(self.config.get("log_filename") or "pause-resume-rows.jsonl")
        self.paused: bool = False
        self.epoch: int = 0
        self.rows: list[PauseResumeRow] = []

        # Streaming state for head_nod, camera hand hold, and live lip aperture
        self._nod_samples: list[tuple[float, float]] = []
        self._hand_hold_start: dict[str, float] = {}
        self._lip_active_frames: int = 0
        self._lip_last_ts_ms: float | None = None
        self._lip_baseline: float | None = None

    def _emit_row(
        self,
        *,
        signal_kind: str,
        target_state: str,
        actor_id: str,
        ts_ms: float,
        confidence: float,
        source_row_id: str | None = None,
        payload: dict[str, Any] | None = None,
    ) -> PauseResumeRow:
        sig_cfg = (self.config.get("signals") or {}).get(signal_kind) or {}
        self.paused = target_state == "paused"
        self.epoch += 1
        row = PauseResumeRow(
            row_kind=self._row_kind,
            state=target_state,
            signal_kind=signal_kind,
            modality=str(sig_cfg.get("modality") or "unknown"),
            source_row_id=source_row_id or sig_cfg.get("source_row_id"),
            actor_id=str(actor_id or "actor:person"),
            epoch=self.epoch,
            at=datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            ts_monotonic_ms=float(ts_ms),
            confidence=round(float(confidence), 4),
            payload=dict(payload or {}),
        )
        self.rows.append(row)
        if self.data_dir is not None:
            write_pause_resume_row(self.data_dir, row, filename=self._log_filename)
        if self._on_row is not None:
            self._on_row(row)
        return row

    def _next_toggle_state(self) -> str:
        return "resumed" if self.paused else "paused"

    # 1. Head nod (pitch oscillation down-and-up)
    def on_head_pitch(
        self,
        pitch_deg: float,
        ts_ms: float,
        *,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
    ) -> PauseResumeRow | None:
        cfg = (self.config.get("signals") or {}).get("head_nod") or {}
        min_delta = float(cfg.get("min_pitch_delta_deg", 12.0))
        max_win = float(cfg.get("max_window_ms", 900.0))
        self._nod_samples.append((float(ts_ms), float(pitch_deg)))
        cutoff = float(ts_ms) - max_win
        self._nod_samples = [(t, p) for t, p in self._nod_samples if t >= cutoff]
        if len(self._nod_samples) < 3:
            return None
        pitches = [p for _, p in self._nod_samples]
        peak_down = min(pitches)
        start_p = pitches[0]
        end_p = pitches[-1]
        # Detect nod: drop by >= min_delta then return toward baseline by >= 50% of drop
        drop = start_p - peak_down
        recovery = end_p - peak_down
        if drop >= min_delta and recovery >= min_delta * 0.5:
            self._nod_samples.clear()
            return self._emit_row(
                signal_kind="head_nod",
                target_state=self._next_toggle_state(),
                actor_id=actor_id,
                ts_ms=ts_ms,
                confidence=min(1.0, drop / (min_delta * 1.5)),
                source_row_id=source_row_id,
                payload={"pitch_drop_deg": round(drop, 2), "recovery_deg": round(recovery, 2)},
            )
        return None

    # 2. Stem press (hardware button / wearable stem)
    def on_stem_press(
        self,
        ts_ms: float,
        *,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
        state_override: str | None = None,
    ) -> PauseResumeRow:
        target = state_override if state_override in ("paused", "resumed") else self._next_toggle_state()
        return self._emit_row(
            signal_kind="stem_press",
            target_state=target,
            actor_id=actor_id,
            ts_ms=ts_ms,
            confidence=1.0,
            source_row_id=source_row_id,
            payload={"trigger": "stem_press"},
        )

    # 3. Watch double tap
    def on_watch_double_tap(
        self,
        ts_ms: float,
        *,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
        state_override: str | None = None,
    ) -> PauseResumeRow:
        target = state_override if state_override in ("paused", "resumed") else self._next_toggle_state()
        return self._emit_row(
            signal_kind="watch_double_tap",
            target_state=target,
            actor_id=actor_id,
            ts_ms=ts_ms,
            confidence=1.0,
            source_row_id=source_row_id,
            payload={"trigger": "watch_double_tap"},
        )

    # 4 & 5. Camera fist and camera palm
    def on_camera_hand_pose(
        self,
        pose: str,  # "fist" | "palm" | "none"
        confidence: float,
        ts_ms: float,
        *,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
    ) -> PauseResumeRow | None:
        clean_pose = str(pose or "").strip().lower()
        if clean_pose not in ("fist", "palm"):
            self._hand_hold_start.clear()
            return None
        signal_kind = "camera_fist" if clean_pose == "fist" else "camera_palm"
        cfg = (self.config.get("signals") or {}).get(signal_kind) or {}
        min_conf = float(cfg.get("min_confidence", 0.70))
        min_hold_ms = float(cfg.get("min_hold_ms", 180.0))
        if float(confidence) < min_conf:
            self._hand_hold_start.pop(signal_kind, None)
            return None
        start = self._hand_hold_start.get(signal_kind)
        if start is None:
            self._hand_hold_start[signal_kind] = float(ts_ms)
            return None
        held_ms = float(ts_ms) - start
        if held_ms < min_hold_ms:
            return None
        self._hand_hold_start.pop(signal_kind, None)
        action = str(cfg.get("action") or "toggle_pause")
        target = "paused" if action == "pause" else self._next_toggle_state()
        return self._emit_row(
            signal_kind=signal_kind,
            target_state=target,
            actor_id=actor_id,
            ts_ms=ts_ms,
            confidence=confidence,
            source_row_id=source_row_id,
            payload={"pose": clean_pose, "held_ms": round(held_ms, 2)},
        )

    # 6. Mouthed words on the live path (headphone motion / silent-speech recognizer output)
    def on_mouthed_word(
        self,
        word: str,
        confidence: float,
        ts_ms: float,
        *,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
        lip_active: bool = True,
    ) -> dict[str, Any]:
        """Process a silently mouthed word on the live path; emits pause/resume row for control words."""
        cfg = (self.config.get("signals") or {}).get("mouthed_word") or {}
        nothing_label = str(self.speech_settings.get("nothing_label") or "none").lower()
        default_bar = float((self.speech_settings.get("defaults") or {}).get("threshold", 0.85))
        min_conf = float(cfg.get("min_confidence", default_bar))
        clean_word = str(word or "").strip().lower()

        if not clean_word or clean_word == nothing_label or float(confidence) < min_conf:
            return {"accepted": False, "word": clean_word, "row": None, "reason": "below_threshold_or_none"}

        pause_words = {str(w).lower() for w in (cfg.get("pause_words") or ("pause", "stop", "hold"))}
        resume_words = {str(w).lower() for w in (cfg.get("resume_words") or ("resume", "go", "continue"))}

        row: PauseResumeRow | None = None
        if clean_word in pause_words:
            row = self._emit_row(
                signal_kind="mouthed_word",
                target_state="paused",
                actor_id=actor_id,
                ts_ms=ts_ms,
                confidence=confidence,
                source_row_id=source_row_id,
                payload={"word": clean_word, "lip_active": bool(lip_active)},
            )
        elif clean_word in resume_words:
            row = self._emit_row(
                signal_kind="mouthed_word",
                target_state="resumed",
                actor_id=actor_id,
                ts_ms=ts_ms,
                confidence=confidence,
                source_row_id=source_row_id,
                payload={"word": clean_word, "lip_active": bool(lip_active)},
            )

        live_event = {
            "accepted": True,
            "kind": "mouthed_word",
            "word": clean_word,
            "confidence": round(float(confidence), 4),
            "lip_active": bool(lip_active),
            "ts_monotonic_ms": float(ts_ms),
            "actor_id": actor_id,
            "row": row.to_dict() if row is not None else None,
        }
        if self._on_live_mouthed is not None:
            self._on_live_mouthed(live_event)
        return live_event

    # 7. Live lip-aperture frames on the live path (confirms silent mouthing without audio)
    def on_lip_frame(
        self,
        aperture: float,
        ts_ms: float,
        *,
        word_hint: str | None = None,
        confidence: float = 0.9,
        actor_id: str = "actor:person",
        source_row_id: str | None = None,
    ) -> dict[str, Any]:
        """Track live lip aperture frames on the live path; gates silent mouthing & emits cue."""
        cfg = (self.config.get("signals") or {}).get("lip_motion") or {}
        min_delta = float(cfg.get("min_aperture_delta", 0.06))
        min_frames = int(cfg.get("min_active_frames", 3))
        max_gap = float(cfg.get("max_frame_gap_ms", 250.0))

        if self._lip_last_ts_ms is not None and (float(ts_ms) - self._lip_last_ts_ms) > max_gap:
            self._lip_active_frames = 0
        self._lip_last_ts_ms = float(ts_ms)

        if self._lip_baseline is None:
            self._lip_baseline = float(aperture)
            return {"lip_active": False, "active_frames": 0, "row": None}

        delta = abs(float(aperture) - self._lip_baseline)
        if delta >= min_delta:
            self._lip_active_frames += 1
        else:
            self._lip_baseline = self._lip_baseline * 0.9 + float(aperture) * 0.1
            self._lip_active_frames = 0

        is_active = self._lip_active_frames >= min_frames
        row: PauseResumeRow | None = None
        if is_active and word_hint:
            res = self.on_mouthed_word(
                word_hint,
                confidence=confidence,
                ts_ms=ts_ms,
                actor_id=actor_id,
                source_row_id=source_row_id,
                lip_active=True,
            )
            if res.get("row") is not None:
                self._lip_active_frames = 0
                return {"lip_active": True, "active_frames": min_frames, "word": word_hint, "row": res["row"]}
        elif is_active:
            row = self._emit_row(
                signal_kind="lip_motion",
                target_state="paused" if not self.paused else "resumed",
                actor_id=actor_id,
                ts_ms=ts_ms,
                confidence=min(1.0, delta / (min_delta * 2.0)),
                source_row_id=source_row_id,
                payload={"aperture_delta": round(delta, 4), "active_frames": self._lip_active_frames},
            )
            self._lip_active_frames = 0
            return {"lip_active": True, "active_frames": min_frames, "row": row.to_dict()}

        return {"lip_active": is_active, "active_frames": self._lip_active_frames, "row": None}
