"""V72-2b: Consent-gated botless local dual-stream meeting recorder with provenance receipts.

Reads capture format, channel roles (``local_mic`` and ``system_loopback``), consent requirements,
and no-bot enforcement from open DATA in ``read-data/botless-meeting-recording.json``. Captures
dual-channel 16-bit PCM frames locally without joining an external meeting bot, tracks per-channel
speaker turn segments, writes stereo WAV + automatic ``<output>.made-from.json`` SHA-256 provenance,
and refuses any unconsented or bot-join capture attempt fail-closed.
"""

from __future__ import annotations

import hashlib
import json
import os
import struct
import wave
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "botless-meeting-recording.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ConsentRequiredError(PermissionError):
    """Raised fail-closed when botless recording starts without a valid consent grant."""

    def __init__(self, message: str, *, code: str = "consent_required") -> None:
        super().__init__(message)
        self.code = code


class MeetingSessionError(ValueError):
    """Raised on invalid channel role, bot-join attempt, or out-of-state session call."""

    def __init__(self, message: str, *, code: str) -> None:
        super().__init__(message)
        self.code = code


def load_botless_recording_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class MeetingTurnRow:
    turn_id: str
    session_id: str
    channel_role: str
    actor_id: str
    start_ms: float
    end_ms: float
    text: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "turn_id": self.turn_id,
            "session_id": self.session_id,
            "channel_role": self.channel_role,
            "actor_id": self.actor_id,
            "start_ms": self.start_ms,
            "end_ms": self.end_ms,
            "text": self.text,
        }


class BotlessMeetingRecorder:
    """Local dual-stream meeting capture session controller (zero external bots)."""

    def __init__(
        self,
        *,
        session_id: str,
        meeting_title: str,
        consent_grant: dict[str, Any] | None,
        join_meeting_bot: bool = False,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_botless_recording_policy(policy_path)
        if join_meeting_bot and not bool(self.policy.get("allow_meeting_bot_join", False)):
            raise MeetingSessionError(
                self.policy["reason_codes"]["bot_join_forbidden"],
                code="bot_join_forbidden",
            )
        self._validate_consent(consent_grant)
        self.session_id = session_id
        self.meeting_title = meeting_title
        self.consent_grant = dict(consent_grant or {})
        self.sample_rate_hz = int(self.policy["sample_rate_hz"])
        self.sample_width_bytes = int(self.policy["sample_width_bytes"])
        self._channel_roles: dict[str, dict[str, Any]] = self.policy["channel_roles"]
        self._active = True
        self._buffers: dict[str, bytearray] = {role: bytearray() for role in self._channel_roles}
        self._turns: list[MeetingTurnRow] = []
        self._frame_counts: dict[str, int] = {role: 0 for role in self._channel_roles}
        self._started_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    def _validate_consent(self, consent_grant: dict[str, Any] | None) -> None:
        if not bool(self.policy.get("require_explicit_consent", True)):
            return
        if not isinstance(consent_grant, dict):
            raise ConsentRequiredError(
                self.policy["reason_codes"]["consent_required"],
                code="consent_required",
            )
        allowed_scopes = frozenset(self.policy.get("allowed_consent_scopes", ()))
        for req in self.policy.get("required_consent_fields", ()):
            if not str(consent_grant.get(req) or "").strip():
                raise ConsentRequiredError(
                    f"{self.policy['reason_codes']['consent_required']} (missing {req})",
                    code="consent_required",
                )
        if str(consent_grant.get("scope", "")).strip() not in allowed_scopes:
            raise ConsentRequiredError(
                self.policy["reason_codes"]["consent_required"],
                code="consent_required",
            )

    def ingest_pcm16_frame(
        self,
        *,
        channel_role: str,
        pcm16_bytes: bytes,
    ) -> dict[str, Any]:
        """Append one 16-bit mono PCM frame for ``local_mic`` or ``system_loopback``."""
        if not self._active:
            raise MeetingSessionError(
                self.policy["reason_codes"]["session_not_active"],
                code="session_not_active",
            )
        if channel_role not in self._channel_roles:
            raise MeetingSessionError(
                f"{self.policy['reason_codes']['invalid_channel_role']}: {channel_role!r}",
                code="invalid_channel_role",
            )
        if len(pcm16_bytes) % self.sample_width_bytes != 0:
            raise MeetingSessionError("PCM16 byte length must be even.", code="invalid_pcm_alignment")
        self._buffers[channel_role].extend(pcm16_bytes)
        sample_count = len(pcm16_bytes) // self.sample_width_bytes
        self._frame_counts[channel_role] += sample_count
        return {
            "session_id": self.session_id,
            "channel_role": channel_role,
            "ingested_samples": sample_count,
            "total_channel_samples": self._frame_counts[channel_role],
        }

    def record_turn(
        self,
        *,
        channel_role: str,
        actor_id: str,
        start_ms: float,
        end_ms: float,
        text: str,
    ) -> MeetingTurnRow:
        if channel_role not in self._channel_roles:
            raise MeetingSessionError(
                f"{self.policy['reason_codes']['invalid_channel_role']}: {channel_role!r}",
                code="invalid_channel_role",
            )
        row = MeetingTurnRow(
            turn_id=f"turn:{self.session_id}:{len(self._turns) + 1}",
            session_id=self.session_id,
            channel_role=channel_role,
            actor_id=actor_id,
            start_ms=float(start_ms),
            end_ms=float(end_ms),
            text=text.strip(),
        )
        self._turns.append(row)
        return row

    def finalize_to_wav(self, output_wav: str | os.PathLike[str]) -> dict[str, Any]:
        """Interleave dual streams into a stereo WAV and write ``<wav>.made-from.json`` provenance."""
        self._active = False
        out_path = Path(output_wav)
        out_path.parent.mkdir(parents=True, exist_ok=True)

        mic_bytes = bytes(self._buffers["local_mic"])
        loop_bytes = bytes(self._buffers["system_loopback"])
        mic_n = len(mic_bytes) // 2
        loop_n = len(loop_bytes) // 2
        total_n = max(mic_n, loop_n)

        mic_samples = struct.unpack(f"<{mic_n}h", mic_bytes) if mic_n else ()
        loop_samples = struct.unpack(f"<{loop_n}h", loop_bytes) if loop_n else ()

        interleaved = bytearray(total_n * 4)
        pack_into = struct.pack_into
        for i in range(total_n):
            l_val = mic_samples[i] if i < mic_n else 0
            r_val = loop_samples[i] if i < loop_n else 0
            pack_into("<hh", interleaved, i * 4, l_val, r_val)

        with wave.open(str(out_path), "wb") as wf:
            wf.setnchannels(2)
            wf.setsampwidth(self.sample_width_bytes)
            wf.setframerate(self.sample_rate_hz)
            wf.writeframes(bytes(interleaved))

        output_sha256 = hashlib.sha256(out_path.read_bytes()).hexdigest()
        prov_path = Path(f"{out_path}.made-from.json")
        provenance = {
            "tool": "capture-and-play-live-audio/botless_meeting_recorder",
            "capture_mode": self.policy["capture_mode"],
            "bot_joined": False,
            "session_id": self.session_id,
            "meeting_title": self.meeting_title,
            "started_at": self._started_at,
            "finished_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "consent_grant_id": self.consent_grant.get("consent_grant_id"),
            "sample_rate_hz": self.sample_rate_hz,
            "total_frames_per_channel": total_n,
            "duration_ms": round((total_n / float(self.sample_rate_hz)) * 1000.0, 2),
            "channel_samples": dict(self._frame_counts),
            "turn_count": len(self._turns),
            "output_path": str(out_path),
            "output_sha256": output_sha256,
        }
        prov_path.write_text(json.dumps(provenance, indent=2, sort_keys=True), encoding="utf-8")

        return {
            "output_path": str(out_path),
            "provenance_path": str(prov_path),
            "output_sha256": output_sha256,
            "bot_joined": False,
            "duration_ms": provenance["duration_ms"],
            "turns": [t.to_dict() for t in self._turns],
        }
