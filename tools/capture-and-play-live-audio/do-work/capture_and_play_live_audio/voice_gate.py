"""Only the enrolled person's own voice reaches an AI (canonical speaker verification & enrollment gate).

The check is the copied know-who-is-in-this tool's judge_me (tools/know-who-is-in-this, copied from the tool registry): a
finished line's voice against the voice prints, the person being the print marked me. This module loads the copied tool,
measures the line with its measure.embed and asks judge_me. Prints stay on this device: read here, never sent.

When the voice model cannot load (pyannote and torch are not in the brain's locked environment), the gate is off: the line
goes on as it did before, and the reason is logged once.
"""

from __future__ import annotations

import asyncio
import importlib.util
import io
import json
import math
import os
import tempfile
import time
import wave
from pathlib import Path

from .sources import _load_rust_dsp, resample
from . import voice_model
from . import _runtime

import ctypes

RATE = 16000  # the voice model's sample rate
BRAIN_RATE = 24000  # the rate of the line the brain holds (session.listen's pcm)
TOOL = _runtime.tools_root() / "know-who-is-in-this"  # a path only: nothing is read until the gate is used
PRINTS = Path(_runtime.env_first("people_prints_envs") or Path.home() / ".local" / "share" / "people-prints" / "voice-print.json")

# L83 mic-agnostic front-end & silent PTT owner-mic adaptation constants.
PRECOND_HIGHPASS_HZ = 80.0
PRECOND_TARGET_DBFS = -20.0
PRECOND_MIN_ACTIVE_RMS = 1e-3  # -60 dBFS silence floor: never amplify silence
PRECOND_MIN_GAIN = 0.1
PRECOND_MAX_GAIN = 10.0

ADAPT_MIN_SECONDS = 1.2
ADAPT_MIN_RMS = 0.012
ADAPT_MIN_SNR_DB = 10.0
ADAPT_MIN_SPECTRAL_SNR_DB = 6.0
ADAPT_GUARD_FLOOR = 0.50
ADAPT_OTHER_REJECT_SCORE = 0.72
ADAPT_DUPLICATE_SCORE = 0.94
ADAPT_MAX_ROLLING_VECTORS = 12


def _load(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


def _resolve_prints_path(prints_path: Path | None = None) -> Path:
    if prints_path is not None:
        return Path(prints_path)
    return Path(PRINTS)


def read_voice_prints(prints_path: Path | None = None) -> dict[str, dict]:
    """Read the local voice-print.json map ({person_id: record}), or {} when absent/unreadable."""
    path = _resolve_prints_path(prints_path)
    if not path.is_file():
        return {}
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    if not isinstance(raw, dict):
        return {}
    return {str(k): v for k, v in raw.items() if isinstance(v, dict)}


def read_face_prints(prints_path: Path | None = None) -> dict[str, dict]:
    """Read sibling face-print.json in the same people-prints folder, or {} when absent."""
    voice_path = _resolve_prints_path(prints_path)
    face_path = voice_path.parent / "face-print.json"
    if not face_path.is_file():
        return {}
    try:
        raw = json.loads(face_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    if not isinstance(raw, dict):
        return {}
    return {str(k): v for k, v in raw.items() if isinstance(v, dict)}


def default_me_person(prints_path: Path | None = None) -> dict | None:
    """Return the `me: true` person entry from voice-print.json (or None if absent)."""
    prints = read_voice_prints(prints_path)
    for rec in prints.values():
        if rec.get("me") is True:
            return rec
    return None


def decode_audio_to_16k_float32(audio_bytes: bytes, *, sample_rate: int = BRAIN_RATE):
    """Decode WAV (RIFF/WAVE) or raw mono int16 PCM bytes into 16 kHz float32 samples in [-1, 1]."""
    import numpy as np

    if not audio_bytes:
        raise ValueError("audio payload is empty")
    if len(audio_bytes) >= 12 and audio_bytes[:4] == b"RIFF" and audio_bytes[8:12] == b"WAVE":
        try:
            with wave.open(io.BytesIO(audio_bytes), "rb") as wf:
                channels = wf.getnchannels()
                sampwidth = wf.getsampwidth()
                framerate = wf.getframerate()
                frames = wf.readframes(wf.getnframes())
        except wave.Error as exc:
            raise ValueError(f"invalid WAV audio: {exc}") from exc
        if sampwidth != 2:
            raise ValueError(f"WAV audio must be 16-bit PCM (got {sampwidth * 8}-bit)")
        if channels < 1:
            raise ValueError("WAV audio has no channels")
        raw_i16 = np.frombuffer(frames, dtype="<i2")
        if channels > 1:
            usable = (len(raw_i16) // channels) * channels
            mono_i16 = raw_i16[:usable].reshape(-1, channels).mean(axis=1).astype("<i2")
            pcm_mono = mono_i16.tobytes()
        else:
            pcm_mono = raw_i16.tobytes()
        src_rate = framerate
    else:
        usable = len(audio_bytes) - (len(audio_bytes) % 2)
        pcm_mono = audio_bytes[:usable]
        src_rate = int(sample_rate or BRAIN_RATE)

    if src_rate <= 0:
        raise ValueError(f"invalid sample_rate: {src_rate}")
    pcm_16k = resample(pcm_mono, src_rate, RATE) if src_rate != RATE else pcm_mono
    return np.frombuffer(pcm_16k, dtype="<i2").astype(np.float32) / 32768.0


def _dc_remove_and_highpass(samples, *, sample_rate: int = RATE, highpass_hz: float = PRECOND_HIGHPASS_HZ):
    """Remove DC offset and apply a 1st-order RC high-pass filter (~80 Hz) in float32."""
    import numpy as np

    x = np.asarray(samples, dtype=np.float32).reshape(-1)
    if x.size == 0:
        return x
    # 1. DC offset removal
    x = x - np.float32(np.mean(x, dtype=np.float64))
    if x.size == 1 or highpass_hz <= 0 or sample_rate <= 0:
        return x
    # 2. Causal 1st-order RC high-pass filter: y[n] = alpha * (y[n-1] + x[n] - x[n-1])
    rc = 1.0 / (2.0 * math.pi * float(highpass_hz))
    dt = 1.0 / float(sample_rate)
    alpha = rc / (rc + dt)
    dx = np.empty_like(x, dtype=np.float32)
    dx[0] = x[0]
    dx[1:] = x[1:] - x[:-1]
    # 45 ms impulse response at 16 kHz -> alpha^720 < 2e-10 (exact to float32 precision)
    kernel_len = min(x.size, max(64, int(round(sample_rate * 0.045))))
    kernel = (alpha * (alpha ** np.arange(kernel_len, dtype=np.float64))).astype(np.float32)
    return np.convolve(dx, kernel, mode="full")[: x.size].astype(np.float32)


def precondition_audio(
    samples,
    *,
    sample_rate: int = RATE,
    highpass_hz: float = PRECOND_HIGHPASS_HZ,
    target_dbfs: float = PRECOND_TARGET_DBFS,
    min_active_rms: float = PRECOND_MIN_ACTIVE_RMS,
    min_gain: float = PRECOND_MIN_GAIN,
    max_gain: float = PRECOND_MAX_GAIN,
):
    """Mic-agnostic acoustic front-end via native Rust `live-audio-dsp` (DC removal, 80 Hz RC HPF, clamped RMS norm)."""
    import numpy as np

    arr = np.ascontiguousarray(samples, dtype=np.float32).reshape(-1)
    if arr.size == 0:
        return arr
    lib = _load_rust_dsp()
    if lib is not None:
        out = np.empty_like(arr, dtype=np.float32)
        lib.live_audio_precondition_f32(
            arr.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            arr.size,
            int(sample_rate),
            float(highpass_hz),
            float(target_dbfs),
            float(min_active_rms),
            float(min_gain),
            float(max_gain),
            out.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        )
        return out
    y = _dc_remove_and_highpass(arr, sample_rate=sample_rate, highpass_hz=highpass_hz)
    rms = float(np.sqrt(np.mean(y.astype(np.float64) ** 2)))
    if rms < min_active_rms:
        return y
    target_rms = 10.0 ** (float(target_dbfs) / 20.0)
    gain = max(float(min_gain), min(float(max_gain), target_rms / rms))
    return np.clip(y * np.float32(gain), -1.0, 1.0).astype(np.float32)


def measure_speech_snr(samples, *, sample_rate: int = RATE) -> tuple[float, float, float]:
    """Return (rms, best_snr_db, spectral_snr_db) on DC-removed + high-passed 16 kHz audio."""
    import numpy as np

    y = _dc_remove_and_highpass(samples, sample_rate=sample_rate)
    if y.size < max(320, int(sample_rate * 0.2)):
        return 0.0, 0.0, 0.0
    rms = float(np.sqrt(np.mean(y.astype(np.float64) ** 2)))
    if rms < 1e-4:
        return rms, 0.0, 0.0

    # Frame-level temporal SNR (90th vs 10th percentile 20 ms frame RMS)
    frame_n = max(1, int(sample_rate * 0.02))
    usable = (y.size // frame_n) * frame_n
    frames = y[:usable].reshape(-1, frame_n).astype(np.float64)
    frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
    p90 = float(np.percentile(frame_rms, 90))
    p10 = float(np.percentile(frame_rms, 10))
    temporal_snr_db = 20.0 * math.log10(max(p90, 1e-7) / max(p10, 1e-5))

    # Voice-band spectral density (85-3800 Hz) vs upper broadband noise band (4400-7800 Hz)
    freqs = np.fft.rfftfreq(y.size, d=1.0 / float(sample_rate))
    power = np.abs(np.fft.rfft(y.astype(np.float64))) ** 2
    voice_mask = (freqs >= 85.0) & (freqs <= 3800.0)
    high_mask = (freqs >= 4400.0) & (freqs <= min(7800.0, sample_rate * 0.49))
    voice_psd = float(np.mean(power[voice_mask])) if np.any(voice_mask) else 0.0
    high_psd = float(np.mean(power[high_mask])) if np.any(high_mask) else 0.0
    spectral_snr_db = 10.0 * math.log10(max(voice_psd, 1e-12) / max(high_psd, 1e-12))

    return rms, max(temporal_snr_db, spectral_snr_db), spectral_snr_db


def _write_print_record(target_path: Path, record_value: dict) -> None:
    """Persist one voice print record atomically (0700 folder / 0600 file), preserving other people."""
    if target_path.name == "voice-print.json":
        print_files = _load(TOOL / "read-data" / "print_files.py", "live_audio_print_files")
        print_files.keep("voice", record_value, prints_dir=str(target_path.parent))
        return
    target_path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    current = read_voice_prints(target_path)
    current[record_value["person"]] = record_value
    fd, tmp_name = tempfile.mkstemp(dir=str(target_path.parent), prefix=".print-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(current, handle)
        os.chmod(tmp_name, 0o600)
        os.replace(tmp_name, target_path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def enroll_voice_sample(
    name: str,
    audio_bytes: bytes,
    *,
    consent: str | None = None,
    me: bool = True,
    sample_rate: int = BRAIN_RATE,
    prints_path: Path | None = None,
    embed_fn=None,
) -> dict:
    """Compute a 256-dim wespeaker embedding and append it to voice-print.json without losing prior samples.

    Reuses existing `me` consent when `consent` is omitted and the person already has recorded consent;
    otherwise requires an explicit non-empty `consent` string.
    """
    who_is_in = _load(TOOL / "read-data" / "who_is_in.py", "live_audio_who_is_in")
    target_path = _resolve_prints_path(prints_path)
    existing_map = read_voice_prints(target_path)

    clean_name = str(name or "").strip()
    if not clean_name:
        existing_me = default_me_person(target_path)
        if existing_me and existing_me.get("name"):
            clean_name = str(existing_me["name"]).strip()
    if not clean_name:
        raise ValueError("person name is required to enrol a voice sample")

    person_slug = who_is_in.slug(clean_name)
    existing = existing_map.get(person_slug)
    if existing is None and me:
        existing_me = default_me_person(target_path)
        if existing_me is not None and who_is_in.slug(existing_me.get("name", "")) == person_slug:
            existing = existing_me

    resolved_consent = str(consent or "").strip()
    if not resolved_consent:
        prior_consents = existing.get("consent") if isinstance(existing, dict) else None
        if isinstance(prior_consents, list) and prior_consents:
            last = prior_consents[-1]
            prior_said = str(last.get("said") or "").strip() if isinstance(last, dict) else ""
            if prior_said:
                resolved_consent = prior_said
        if not resolved_consent and me:
            existing_me = default_me_person(target_path)
            me_consents = existing_me.get("consent") if isinstance(existing_me, dict) else None
            if isinstance(me_consents, list) and me_consents:
                last = me_consents[-1]
                prior_said = str(last.get("said") or "").strip() if isinstance(last, dict) else ""
                if prior_said:
                    resolved_consent = prior_said
    if not resolved_consent:
        raise ValueError("Say who agreed to be known by their voice here, and how, before enrolling them.")

    samples = decode_audio_to_16k_float32(audio_bytes, sample_rate=sample_rate)
    if len(samples) < RATE:
        raise ValueError("Recording is too short to measure a voice print — speak for at least 1 second.")
    conditioned = precondition_audio(samples, sample_rate=RATE)

    if embed_fn is not None:
        raw_vec = embed_fn(conditioned)
    else:
        measure = _load(TOOL / "do-work" / "measure.py", "live_audio_voice_measure")
        if not voice_model.installed():
            raise FileNotFoundError(
                f"the voice model is not downloaded ({voice_model.file()}); run: {_runtime.get('cli_name')} voice-model install"
            )
        raw_vec = measure.embed(conditioned, str(voice_model.file()))

    if raw_vec is None:
        raise ValueError("Could not measure a voice print from that recording — speak clearly for 2 seconds.")

    vec_list = raw_vec.tolist() if hasattr(raw_vec, "tolist") else list(raw_vec)
    unit_vec = who_is_in.unit(vec_list, 256)

    prior_samples = list(existing.get("samples") or []) if isinstance(existing, dict) else []
    if prior_samples:
        match_score = round(max(who_is_in.alike(unit_vec, s) for s in prior_samples), 4)
    else:
        match_score = 1.0

    is_me = bool(me or (isinstance(existing, dict) and existing.get("me")))
    record = who_is_in.print_record(
        "voice",
        clean_name,
        [unit_vec],
        resolved_consent,
        existing=existing,
        me=is_me,
    )
    # Preserve manual enrollment boundary ahead of any rolling PTT-adapted vectors.
    if isinstance(existing, dict) and "enrolled_samples_count" in existing:
        enrolled_count = max(0, min(len(prior_samples), int(existing["enrolled_samples_count"])))
        new_rounded = record["value"]["samples"][-1]
        base = prior_samples[:enrolled_count]
        adapted = prior_samples[enrolled_count:]
        record["value"]["samples"] = base + [new_rounded] + adapted
        record["value"]["enrolled_samples_count"] = enrolled_count + 1
    _write_print_record(target_path, record["value"])
    return {
        "ok": True,
        "person": record["value"]["person"],
        "name": record["value"]["name"],
        "me": record["value"]["me"],
        "samples_count": len(record["value"]["samples"]),
        "prior_samples_count": len(prior_samples),
        "match_score": match_score,
        "embedding_dim": len(unit_vec),
    }


def scrub_voice_prints(
    prints_path: Path | None = None,
    *,
    adapt_guard_floor: float | None = None,
    dry_run: bool = False,
) -> dict:
    """Scrub poisoned rolling adapted vectors (< adapt_guard_floor vs consented enrolled centroid) via native Rust."""
    who_is_in = _load(TOOL / "read-data" / "who_is_in.py", "live_audio_who_is_in")
    target_path = _resolve_prints_path(prints_path)
    existing_map = read_voice_prints(target_path)
    if not existing_map:
        return {"ok": True, "changed": False, "scrubbed": {}}
    floor = float(
        who_is_in.VOICE_RULES.get("adapt_guard_floor", ADAPT_GUARD_FLOOR)
        if adapt_guard_floor is None
        else adapt_guard_floor
    )
    scrubbed: dict[str, dict] = {}
    any_changed = False
    for person_id, rec in existing_map.items():
        if "enrolled_samples_count" not in rec:
            continue
        samples = list(rec.get("samples") or [])
        ec = int(rec["enrolled_samples_count"])
        if len(samples) <= ec or ec <= 0:
            continue
        res = who_is_in.scrub_poisoned_adapted(samples, ec, adapt_guard_floor=floor)
        if res.get("changed"):
            any_changed = True
            scrubbed[person_id] = {
                "enrolled_samples_count": res["enrolled_samples_count"],
                "kept_count": res["kept_count"],
                "removed_indices": res["removed_indices"],
                "removed_scores": res["removed_scores"],
            }
            if not dry_run:
                updated = dict(rec)
                updated["samples"] = res["kept_samples"]
                updated["enrolled_samples_count"] = ec
                _write_print_record(target_path, updated)
    return {"ok": True, "changed": any_changed, "dry_run": dry_run, "floor": floor, "scrubbed": scrubbed}


def adapt_owner_mic(
    audio_bytes: bytes,
    *,
    sample_rate: int = BRAIN_RATE,
    prints_path: Path | None = None,
    embed_fn=None,
    provenance: str = "push_to_talk",
    adapt_guard_floor: float | None = None,
    other_reject_threshold: float = ADAPT_OTHER_REJECT_SCORE,
    duplicate_threshold: float = ADAPT_DUPLICATE_SCORE,
    max_adapted_samples: int = ADAPT_MAX_ROLLING_VECTORS,
) -> dict:
    """Provenance-guarded silent adaptation of the owner's (`me: true`) voiceprint to a new microphone.

    Guards (enforced in native Rust `speaker-attribution`):
    - Owner voice print (`me: true`) must already exist (never auto-enrolls without prior consent).
    - `provenance` must be an allowed live-mic capture source (`live_mic`, `push_to_talk`, `that_was_me`) — never synthetic/test WAVs.
    - Audio must be >= 1.2s with good RMS and SNR.
    - Candidate must meet `adapt_guard_floor` (`>= 0.50`) against consented enrolled samples/centroid.
    - Refuses adaptation if matching another enrolled person (`other_score >= 0.72` or margin `< sure_by`).
    - Skips redundant disk writes when already closely covered (`owner_score >= 0.94`).
    - Caps rolling adapted vectors to `max_adapted_samples` (default 12) while keeping all manually enrolled samples.
    """
    who_is_in = _load(TOOL / "read-data" / "who_is_in.py", "live_audio_who_is_in")
    target_path = _resolve_prints_path(prints_path)
    existing_map = read_voice_prints(target_path)
    owner_rec = next((rec for rec in existing_map.values() if rec.get("me") is True), None)
    if owner_rec is None:
        return {"adapted": False, "reason": "no_owner_print"}

    allowed_provs = [
        str(p).strip().lower()
        for p in (who_is_in.VOICE_RULES.get("allowed_adapt_provenances") or ("live_mic", "push_to_talk", "that_was_me"))
    ]
    if str(provenance or "").strip().lower() not in allowed_provs:
        return {"adapted": False, "reason": "invalid_provenance", "provenance": str(provenance or "")}

    try:
        samples = decode_audio_to_16k_float32(audio_bytes, sample_rate=sample_rate)
    except ValueError as exc:
        return {"adapted": False, "reason": f"invalid_audio: {exc}"}

    duration_s = len(samples) / float(RATE)
    if duration_s < ADAPT_MIN_SECONDS:
        return {"adapted": False, "reason": "too_short", "duration_s": round(duration_s, 3)}

    rms, snr_db, spectral_snr_db = measure_speech_snr(samples, sample_rate=RATE)
    if rms < ADAPT_MIN_RMS or spectral_snr_db < ADAPT_MIN_SPECTRAL_SNR_DB or snr_db < ADAPT_MIN_SNR_DB:
        return {
            "adapted": False,
            "reason": "low_snr",
            "rms": round(rms, 5),
            "snr_db": round(snr_db, 1),
            "spectral_snr_db": round(spectral_snr_db, 1),
        }

    conditioned = precondition_audio(samples, sample_rate=RATE)
    if embed_fn is not None:
        raw_vec = embed_fn(conditioned)
    else:
        measure = _load(TOOL / "do-work" / "measure.py", "live_audio_voice_measure")
        if not voice_model.installed():
            return {"adapted": False, "reason": "model_unavailable"}
        raw_vec = measure.embed(conditioned, str(voice_model.file()))

    if raw_vec is None:
        return {"adapted": False, "reason": "no_embedding"}

    vec_list = raw_vec.tolist() if hasattr(raw_vec, "tolist") else list(raw_vec)
    unit_vec = who_is_in.unit(vec_list, 256)

    owner_samples = list(owner_rec.get("samples") or [])
    enrolled_count = int(owner_rec.get("enrolled_samples_count", len(owner_samples)))
    enrolled_count = max(0, min(len(owner_samples), enrolled_count))
    base_samples = owner_samples[:enrolled_count]
    adapted_samples = owner_samples[enrolled_count:]
    other_samples = [
        s
        for rec in existing_map.values()
        if rec.get("me") is not True
        for s in (rec.get("samples") or [])
    ]

    guard_rules = {
        **who_is_in.VOICE_RULES,
        "adapt_guard_floor": float(
            who_is_in.VOICE_RULES.get("adapt_guard_floor", ADAPT_GUARD_FLOOR)
            if adapt_guard_floor is None
            else adapt_guard_floor
        ),
        "adapt_other_reject": float(other_reject_threshold),
        "adapt_duplicate_at_least": float(duplicate_threshold),
    }
    guard = who_is_in.check_adapt_guard(
        unit_vec,
        base_samples,
        owner_samples,
        other_samples,
        provenance=provenance,
        rules=guard_rules,
    )
    if not guard.get("allowed"):
        return {
            "adapted": False,
            "reason": str(guard.get("reason") or "guard_refused"),
            "owner_score": guard.get("owner_score"),
            "enrolled_score": guard.get("enrolled_score"),
            "other_score": guard.get("other_score"),
        }

    adapted_samples.append([round(x, 7) for x in unit_vec])
    cap = max(1, int(max_adapted_samples))
    if len(adapted_samples) > cap:
        adapted_samples = adapted_samples[-cap:]

    updated = dict(owner_rec)
    updated["samples"] = base_samples + adapted_samples
    updated["enrolled_samples_count"] = enrolled_count
    _write_print_record(target_path, updated)
    return {
        "adapted": True,
        "person": updated["person"],
        "samples_count": len(updated["samples"]),
        "enrolled_samples_count": enrolled_count,
        "adapted_count": len(adapted_samples),
        "owner_score": guard.get("owner_score"),
        "enrolled_score": guard.get("enrolled_score"),
        "other_score": guard.get("other_score"),
    }


def lets_through(kind: str, stop_or_pause: bool, source: str = "live") -> bool:
    """Admitted speakers (`me`, `enrolled`, `open`) go on in ambient/always-on listening.
    Explicit push-to-talk (source == 'push_to_talk') bypasses speaker-rejection ('other'/'unsure')
    and short-duration ('short') drops because the user intentionally held the Talk key.
    In ambient mode, a line too short to judge goes on only when it is a stop or pause phrase."""
    if source == "push_to_talk":
        return True
    return kind in ("me", "enrolled", "open") or (kind == "short" and stop_or_pause)


class VoiceGate:
    def __init__(self, log, *, enabled: bool = True, prints_path: Path | None = None, on_reject=None):
        self._log = log
        self.enabled: bool = bool(enabled)
        self._prints_path: Path | None = Path(prints_path) if prints_path is not None else None
        self._ready = None  # (who_is_in, measure, prints) once the model loaded; a str reason when it did not
        self._reason_logged = False
        self.on_reject = on_reject
        self.last_rejection: dict | None = None
        self.last_attribution: dict | None = None

    def set_enabled(self, enabled: bool) -> bool:
        """Toggle speaker-ID lock ('Only my voice') live without restarting the app."""
        new_val = bool(enabled)
        if new_val != self.enabled:
            self.enabled = new_val
            self._log(f"voice gate: {'enabled (Only my voice)' if new_val else 'disabled (all voices allowed)'}")
        return self.enabled

    def reload(self, prints_path: Path | None = None) -> bool:
        """Reload voice-print.json live so newly enrolled mic samples take effect immediately."""
        if prints_path is not None:
            self._prints_path = Path(prints_path)
        target = _resolve_prints_path(self._prints_path)
        self._reason_logged = False
        if isinstance(self._ready, tuple):
            who_is_in, measure, _old_prints = self._ready
            try:
                scrub_res = scrub_voice_prints(target)
                if scrub_res.get("changed"):
                    self._log(f"voice gate: scrubbed poisoned adapted vectors ({scrub_res['scrubbed']})")
                prints = list(json.loads(target.read_text(encoding="utf-8")).values())
                if sum(1 for p in prints if p.get("me")) != 1:
                    raise ValueError("exactly one voice print must be marked me")
                self._ready = (who_is_in, measure, prints)
                self._log(f"voice gate: reloaded {len(prints)} voice print(s) live")
                return True
            except Exception as exc:
                self._ready = f"{type(exc).__name__}: {exc}"
                return False
        self._ready = None
        return self._load_model() is not None

    def _load_model(self):
        if self._ready is None:
            try:
                who_is_in = _load(TOOL / "read-data" / "who_is_in.py", "live_audio_who_is_in")
                measure = _load(TOOL / "do-work" / "measure.py", "live_audio_voice_measure")
                target = _resolve_prints_path(self._prints_path)
                scrub_res = scrub_voice_prints(target)
                if scrub_res.get("changed"):
                    self._log(f"voice gate: boot scrubbed poisoned adapted vectors ({scrub_res['scrubbed']})")
                prints = list(json.loads(target.read_text(encoding="utf-8")).values())
                if sum(1 for p in prints if p.get("me")) != 1:
                    raise ValueError("exactly one voice print must be marked me")
                if not voice_model.installed():
                    raise FileNotFoundError(
                        f"the voice model is not downloaded ({voice_model.file()}); run: {_runtime.get('cli_name')} voice-model install"
                    )
                measure.voice_model(str(voice_model.file()))  # the onnx session, loaded once
                self._ready = (who_is_in, measure, prints)
            except Exception as exc:  # the gate is off until the model loads; the reason is logged once
                self._ready = f"{type(exc).__name__}: {exc}"
        return self._ready if isinstance(self._ready, tuple) else None

    def _measure_sync(self, measure, pcm: bytes):
        import numpy as np

        samples = np.frombuffer(resample(pcm, BRAIN_RATE, RATE), dtype="<i2").astype(np.float32) / 32768.0
        conditioned = precondition_audio(samples, sample_rate=RATE)
        vector = measure.embed(conditioned, str(voice_model.file()))
        return None if vector is None else vector.tolist()

    def adapt_owner_mic(
        self,
        pcm: bytes,
        *,
        sample_rate: int = BRAIN_RATE,
        embed_fn=None,
        provenance: str = "push_to_talk",
    ) -> dict:
        """Silently adapt the owner's voiceprint from verified live Push-to-Talk audio and hot-reload on change."""
        res = adapt_owner_mic(
            pcm,
            sample_rate=sample_rate,
            prints_path=self._prints_path,
            embed_fn=embed_fn,
            provenance=provenance,
        )
        if res.get("adapted") is True:
            self.reload(self._prints_path)
            self._log(
                f"voice gate: silently adapted owner mic ({res['samples_count']} vectors, "
                f"{res['adapted_count']} rolling)"
            )
        return res

    def start(self, pcm: bytes):
        """Starts measuring the line's voice beside its transcription. None when the gate is off (logged once)."""
        if not self.enabled:
            return None
        ready = self._load_model()
        if ready is None:
            if not self._reason_logged:
                self._log(f"voice gate off: the voice model did not load ({self._ready}); lines are not judged by voice")
                self._reason_logged = True
            return None
        _who, measure, _prints = ready
        return asyncio.create_task(self._timed(measure, pcm))

    async def _timed(self, measure, pcm: bytes):
        started = time.perf_counter()
        vector = await asyncio.to_thread(self._measure_sync, measure, pcm)
        speech_ms = (len(pcm) / float(BRAIN_RATE * 2)) * 1000.0 if pcm else 0.0
        return vector, (time.perf_counter() - started) * 1000.0, speech_ms

    @staticmethod
    def _owner_similarity(who_is_in, vector, prints) -> float | None:
        if vector is None:
            return None
        alike_fn = getattr(who_is_in, "alike", None)
        if callable(alike_fn):
            scores = [
                float(alike_fn(vector, sample))
                for entry in (prints or ())
                if isinstance(entry, dict) and entry.get("me")
                for sample in (entry.get("samples") or ())
            ]
            if scores:
                return max(scores)
        best_of_fn = getattr(who_is_in, "best_of", None)
        if callable(best_of_fn):
            _who, score, _unsure = best_of_fn(vector, prints)
            return None if score is None else float(score)
        return None

    async def judge(self, task, *, stop_or_pause: bool = False, source: str = "live") -> str:
        """Wait for a started measurement, attribute speaker via native Rust, log timing, and record structured rejections."""
        result = await task
        if isinstance(result, tuple) and len(result) >= 3:
            vector, ms, speech_ms = result[0], float(result[1]), float(result[2])
        else:
            vector, ms = result[0], float(result[1])
            speech_ms = 0.0
        who_is_in, _measure, prints = self._ready
        if hasattr(who_is_in, "attribute"):
            receipt = who_is_in.attribute(vector, prints)
            kind = str(receipt["decision"])
            threshold = float(receipt.get("threshold", 0.54))
            similarity = receipt.get("score")
            self.last_attribution = receipt
        else:
            kind = who_is_in.judge_me(vector, prints)
            rules = getattr(who_is_in, "VOICE_RULES", {}) or {}
            threshold = float(rules.get("person_at_least", 0.54))
            similarity = self._owner_similarity(who_is_in, vector, prints)
            receipt = {"decision": kind, "score": similarity, "threshold": threshold, "recoverable": kind in ("unsure", "other"), "reason": kind}
            self.last_attribution = receipt

        if not lets_through(kind, stop_or_pause, source=source):
            rejection = {
                "timestamp": round(time.monotonic(), 4),
                "similarity": None if similarity is None else round(float(similarity), 4),
                "threshold": round(threshold, 4),
                "reason": kind,
                "detail_reason": receipt.get("reason", kind),
                "recoverable": bool(receipt.get("recoverable", True)),
                "speaker_id": receipt.get("speaker_id"),
                "speaker_name": receipt.get("speaker_name"),
                "room_policy": receipt.get("room_policy", "owner_only"),
                "speech_ms": round(speech_ms, 1),
            }
            self.last_rejection = rejection
            if callable(self.on_reject):
                try:
                    self.on_reject(dict(rejection))
                except Exception as exc:
                    self._log(f"voice gate on_reject callback failed: {exc}")

        self._log(f"voice gate: {kind} in {ms:.0f} ms")
        return kind
