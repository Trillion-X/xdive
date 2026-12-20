"""Non-blocking N×N micro-chimes, custom audio files, and DATA-driven sound-design playback.

Pure audio feedback primitive:
- Resolves `(actor_id, event_kind, profile_chimes, availability)` using open
  string keys (zero closed enums, zero product references, zero hardcoded models).
- Synthesizes subtle procedural PCM16 micro-chimes in pure Python + NumPy
  in `<2 ms` with zero external audio assets required.
- Supports custom local audio files (`file://` or path to WAV/MP3/M4A/AIFF),
  named sound-design recipes (`sfx:...` from `read-data/sound-design-catalog.json`),
  and pluggable sound-generation adapters (local loopback HTTP or registered
  generator callables) with deterministic recipe caching.
- Enforces optional `sound_policy` modes from DATA (such as `real_sound_only`,
  blocking procedural or neural generation when only real recordings are allowed).
- Plays asynchronously on a dedicated daemon worker queue so callers never block
  and honors `availability.allow_chimes == False` under DND / quiet schedules.
"""

from __future__ import annotations

import base64
import copy
import hashlib
import io
import json
import math
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.request
import wave
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence
from urllib.parse import unquote, urlparse

import numpy as np

_TOOL_DIR = Path(__file__).resolve().parents[2]
_DEFAULT_CHIMES_CATALOG_PATH = _TOOL_DIR / "read-data" / "chimes.json"
_DEFAULT_SOUND_DESIGN_CATALOG_PATH = _TOOL_DIR / "read-data" / "sound-design-catalog.json"

_CATALOG_CACHE: dict[Path, tuple[int, dict[str, Any]]] = {}

_ALLOWED_AUDIO_EXTENSIONS = frozenset({".wav", ".mp3", ".m4a", ".aiff", ".aif", ".ogg", ".flac", ".caf"})
_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


def _load_json_cached(path: Path) -> dict[str, Any]:
    resolved = path.resolve()
    mtime_ns = resolved.stat().st_mtime_ns
    cached = _CATALOG_CACHE.get(resolved)
    if cached is not None and cached[0] == mtime_ns:
        return copy.deepcopy(cached[1])
    data = json.loads(resolved.read_text(encoding="utf-8"))
    _CATALOG_CACHE[resolved] = (mtime_ns, data)
    return copy.deepcopy(data)


def load_chimes_catalog(path: Path | str | None = None) -> dict[str, Any]:
    """Load `read-data/chimes.json` with mtime caching."""
    target = Path(path) if path is not None else _DEFAULT_CHIMES_CATALOG_PATH
    return _load_json_cached(target)


def load_sound_design_catalog(path: Path | str | None = None) -> dict[str, Any]:
    """Load `read-data/sound-design-catalog.json` with mtime caching."""
    target = Path(path) if path is not None else _DEFAULT_SOUND_DESIGN_CATALOG_PATH
    if not target.is_file():
        return {"engines": {}, "sound_design_recipes": {}, "real_sound_policy": {}}
    return _load_json_cached(target)


def list_sound_design_engines(
    catalog: Mapping[str, Any] | None = None,
    *,
    capability: str | None = None,
    compliant_only: bool = False,
) -> list[dict[str, Any]]:
    """List DATA-registered sound-design engines, optionally filtered by capability or rule status."""
    sd_cat = catalog if catalog is not None else load_sound_design_catalog()
    engines = sd_cat.get("engines") or {}
    out: list[dict[str, Any]] = []
    for engine_id, row in engines.items():
        if not isinstance(row, Mapping):
            continue
        if capability is not None:
            caps = [str(c) for c in (row.get("capabilities") or ())]
            if capability not in caps:
                continue
        if compliant_only and str(row.get("real_sound_rule_status") or "") != "compliant":
            continue
        item = copy.deepcopy(dict(row))
        item["id"] = str(engine_id)
        out.append(item)
    return out


def resolve_sound_policy(
    profile_chimes: Mapping[str, Any] | None = None,
    sound_design_catalog: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Resolve effective real-sound policy flags from DATA + optional profile overrides."""
    sd_cat = sound_design_catalog if sound_design_catalog is not None else load_sound_design_catalog()
    policy_doc = sd_cat.get("real_sound_policy") or {}
    modes = policy_doc.get("modes") or {}
    cfg = dict(profile_chimes) if isinstance(profile_chimes, Mapping) else {}
    raw_override = cfg.get("sound_policy")

    mode_name = str(policy_doc.get("default_mode") or "permissive_micro_chimes")
    override_dict: dict[str, Any] = {}
    if isinstance(raw_override, str) and raw_override.strip():
        mode_name = raw_override.strip()
    elif isinstance(raw_override, Mapping):
        override_dict = dict(raw_override)
        if override_dict.get("mode"):
            mode_name = str(override_dict["mode"]).strip()

    base = dict(modes.get(mode_name) or {})
    disallow_procedural = bool(override_dict.get("disallow_procedural", base.get("disallow_procedural", False)))
    allow_neural = bool(override_dict.get("allow_neural_generation", base.get("allow_neural_generation", True)))
    allow_recorded = bool(override_dict.get("allow_recorded_files", base.get("allow_recorded_files", True)))
    return {
        "mode": mode_name,
        "rule_id": policy_doc.get("rule_id"),
        "disallow_procedural": disallow_procedural,
        "allow_neural_generation": allow_neural,
        "allow_recorded_files": allow_recorded,
    }


def resolve_sound_design_recipe(
    recipe_id: str,
    *,
    sound_design_catalog: Mapping[str, Any] | None = None,
) -> dict[str, Any] | None:
    """Resolve a named `sfx:...` recipe row from `read-data/sound-design-catalog.json`."""
    sd_cat = sound_design_catalog if sound_design_catalog is not None else load_sound_design_catalog()
    recipes = sd_cat.get("sound_design_recipes") or {}
    raw = recipes.get(str(recipe_id).strip())
    if not isinstance(raw, Mapping):
        return None
    row = copy.deepcopy(dict(raw))
    row["id"] = str(recipe_id).strip()
    engine_id = str(row.get("engine") or "").strip()
    engines = sd_cat.get("engines") or {}
    if engine_id and isinstance(engines.get(engine_id), Mapping):
        row["engine_spec"] = copy.deepcopy(dict(engines[engine_id]))
    return row


def _decode_wav_bytes_to_pcm(wav_bytes: bytes) -> tuple[bytes, int, int]:
    with wave.open(io.BytesIO(wav_bytes), "rb") as wf:
        if wf.getsampwidth() != 2:
            raise ValueError(f"unsupported WAV sample width: {wf.getsampwidth() * 8}-bit (expected 16-bit PCM)")
        return wf.readframes(wf.getnframes()), wf.getframerate(), wf.getnchannels()


def build_loopback_http_generator(
    engine_row: Mapping[str, Any],
    *,
    timeout_s: float | None = None,
) -> Callable[[dict[str, Any]], dict[str, Any]]:
    """Build a generator callable from a DATA engine row pointing at a local loopback HTTP endpoint.

    Refuses any non-loopback host to guarantee local-only execution with zero external exfiltration.
    """
    endpoint = str(engine_row.get("endpoint") or "").strip()
    if not endpoint:
        raise ValueError("engine_row missing required 'endpoint'")
    parsed = urlparse(endpoint)
    if parsed.scheme not in ("http", "https"):
        raise ValueError(f"unsupported endpoint scheme: {parsed.scheme!r}")
    host = (parsed.hostname or "").lower()
    if host not in _LOOPBACK_HOSTS:
        raise ValueError(f"refused non-loopback sound generator endpoint host: {host!r}")

    method = str(engine_row.get("method") or "POST").upper()
    effective_timeout = float(timeout_s if timeout_s is not None else engine_row.get("timeout_s", 30.0))
    payload_map = dict(engine_row.get("payload_map") or {"prompt": "prompt", "duration_s": "duration_s"})
    default_payload = copy.deepcopy(dict(engine_row.get("default_payload") or {}))
    default_rate = int(engine_row.get("default_sample_rate_hz") or 24000)

    def _invoke(recipe: dict[str, Any]) -> dict[str, Any]:
        body = copy.deepcopy(default_payload)
        for src_key, dst_key in payload_map.items():
            if src_key in recipe and recipe[src_key] is not None:
                body[str(dst_key)] = recipe[src_key]
        if "prompt" not in body and recipe.get("prompt"):
            body["prompt"] = recipe["prompt"]
        req = urllib.request.Request(
            endpoint,
            data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json", "Accept": "audio/wav, application/json"},
            method=method,
        )
        with urllib.request.urlopen(req, timeout=effective_timeout) as resp:
            ctype = (resp.headers.get("Content-Type") or "").lower()
            raw = resp.read()
        if "audio/wav" in ctype or raw[:4] == b"RIFF":
            pcm, sr, ch = _decode_wav_bytes_to_pcm(raw)
            return {"pcm": pcm, "sample_rate": sr, "channels": ch}
        data = json.loads(raw.decode("utf-8"))
        if isinstance(data, Mapping):
            if data.get("file_path"):
                return {"file_path": str(data["file_path"])}
            if data.get("wav_base64"):
                pcm, sr, ch = _decode_wav_bytes_to_pcm(base64.b64decode(str(data["wav_base64"])))
                return {"pcm": pcm, "sample_rate": sr, "channels": ch}
            if data.get("pcm_base64"):
                return {
                    "pcm": base64.b64decode(str(data["pcm_base64"])),
                    "sample_rate": int(data.get("sample_rate") or default_rate),
                    "channels": int(data.get("channels") or 1),
                }
        raise ValueError(f"unexpected sound generator response from {endpoint}")

    return _invoke


def _clamp(value: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, float(value)))


def _normalize_sound_entry(
    raw_sound: Any,
    catalog: Mapping[str, Any],
    sound_design_catalog: Mapping[str, Any] | None = None,
) -> tuple[str, str | None, dict[str, Any] | None]:
    """Normalize a sound reference (string URI/preset ID/sfx recipe ID or dict recipe/spec)."""
    presets = catalog.get("presets") or {}
    sd_cat = sound_design_catalog if sound_design_catalog is not None else load_sound_design_catalog()
    sd_recipes = sd_cat.get("sound_design_recipes") or {}
    sd_engines = sd_cat.get("engines") or {}

    if raw_sound is None:
        return "silent", None, None

    if isinstance(raw_sound, str):
        ref = raw_sound.strip()
        if not ref or ref.lower() == "silent":
            return "silent", "silent", {"kind": "silent"}
        if ref in sd_recipes and isinstance(sd_recipes[ref], Mapping):
            rec = copy.deepcopy(dict(sd_recipes[ref]))
            real_uri = rec.get("real_sound_uri")
            if isinstance(real_uri, str) and real_uri.strip():
                return _normalize_sound_entry(real_uri.strip(), catalog, sd_cat)
            engine_id = str(rec.get("engine") or "custom").strip()
            engine_meta = sd_engines.get(engine_id) if isinstance(sd_engines.get(engine_id), Mapping) else {}
            rec["kind"] = "generate"
            rec["engine"] = engine_id
            if engine_meta and engine_meta.get("protocol"):
                rec.setdefault("protocol", str(engine_meta["protocol"]))
            rec.setdefault("fallback_sound", catalog.get("default_sound", "chime:soft-marimba"))
            return "generate", ref, rec
        if ref in presets:
            preset = copy.deepcopy(presets[ref])
            kind = str(preset.get("kind") or "procedural")
            return kind, ref, preset
        if ref.startswith("file://"):
            parsed = urlparse(ref)
            file_path = unquote(parsed.path)
            return "file", ref, {"kind": "file", "path": file_path, "uri": ref}
        if ref.startswith("generate:"):
            parts = ref.split(":", 2)
            engine = parts[1].strip() if len(parts) > 1 and parts[1].strip() else "custom"
            prompt = parts[2].strip() if len(parts) > 2 else ""
            spec_out: dict[str, Any] = {
                "kind": "generate",
                "engine": engine,
                "prompt": prompt,
                "fallback_sound": catalog.get("default_sound", "chime:soft-marimba"),
            }
            if isinstance(sd_engines.get(engine), Mapping) and sd_engines[engine].get("protocol"):
                spec_out["protocol"] = str(sd_engines[engine]["protocol"])
            return "generate", ref, spec_out
        # Direct local file path (e.g. /path/to/sound.wav or ~/sounds/ping.mp3)
        expanded = Path(ref).expanduser()
        if expanded.suffix.lower() in _ALLOWED_AUDIO_EXTENSIONS:
            return "file", str(expanded), {"kind": "file", "path": str(expanded), "uri": expanded.as_uri() if expanded.is_absolute() else str(expanded)}
        # Unknown chime preset ID -> safe fallback to catalog default procedural sound
        default_id = str(catalog.get("default_sound") or "chime:soft-marimba")
        if default_id in presets:
            preset = copy.deepcopy(presets[default_id])
            return str(preset.get("kind") or "procedural"), default_id, preset
        return "silent", None, None

    if isinstance(raw_sound, Mapping):
        data = copy.deepcopy(dict(raw_sound))
        if "generate_recipe" in data and isinstance(data["generate_recipe"], Mapping):
            recipe = copy.deepcopy(dict(data["generate_recipe"]))
            recipe.setdefault("kind", "generate")
            recipe.setdefault("engine", "custom")
            recipe.setdefault("fallback_sound", catalog.get("default_sound", "chime:soft-marimba"))
            return "generate", f"generate:{recipe['engine']}", recipe
        kind = str(data.get("kind") or "").strip().lower()
        if kind == "silent" or data.get("silent") is True:
            return "silent", "silent", {"kind": "silent"}
        if kind == "generate" or "prompt" in data or "engine" in data:
            data["kind"] = "generate"
            data.setdefault("engine", "custom")
            data.setdefault("fallback_sound", catalog.get("default_sound", "chime:soft-marimba"))
            return "generate", f"generate:{data['engine']}", data
        if kind == "file" or "path" in data or "uri" in data:
            path_val = str(data.get("path") or "")
            uri_val = str(data.get("uri") or "")
            if not path_val and uri_val.startswith("file://"):
                path_val = unquote(urlparse(uri_val).path)
            data["kind"] = "file"
            data["path"] = path_val
            return "file", uri_val or path_val, data
        if "notes" in data:
            data["kind"] = "procedural"
            return "procedural", str(data.get("id") or "procedural:inline"), data
        if "sound" in data:
            return _normalize_sound_entry(data["sound"], catalog, sd_cat)

    return "silent", None, None


def _iter_matrix_rules(matrix: Any) -> list[dict[str, Any]]:
    """Accept both list-of-rules and nested `{actor_or_group: {event_kind: spec}}` formats."""
    rules: list[dict[str, Any]] = []
    if isinstance(matrix, Sequence) and not isinstance(matrix, (str, bytes)):
        for idx, item in enumerate(matrix):
            if isinstance(item, Mapping):
                row = dict(item)
                row.setdefault("_idx", idx)
                rules.append(row)
    elif isinstance(matrix, Mapping):
        idx = 0
        for actor_key, events in matrix.items():
            if not isinstance(events, Mapping):
                continue
            for event_key, spec in events.items():
                if isinstance(spec, Mapping) and ("sound" in spec or "generate_recipe" in spec or "volume" in spec or "pan" in spec):
                    row = dict(spec)
                    row["actor"] = str(actor_key)
                    row["event"] = str(event_key)
                else:
                    row = {"actor": str(actor_key), "event": str(event_key), "sound": spec}
                row["_idx"] = idx
                idx += 1
                rules.append(row)
    return rules


def _match_specificity(
    rule: Mapping[str, Any],
    actor_id: str,
    event_kind: str,
    group_set: set[str],
) -> tuple[int, int] | None:
    """Return `(specificity_score, rule_index)` if rule matches `(actor_id, event_kind)`, else None."""
    if rule.get("enabled", True) is False:
        return None
    r_actor = str(rule.get("actor") if rule.get("actor") is not None else rule.get("actor_or_group", "*"))
    r_event = str(rule.get("event") if rule.get("event") is not None else rule.get("event_kind", "*"))

    if r_actor == actor_id:
        actor_score = 30
    elif r_actor in group_set:
        actor_score = 20
    elif r_actor == "*":
        actor_score = 10
    else:
        return None

    if r_event == event_kind:
        event_score = 3
    elif r_event == "*":
        event_score = 1
    else:
        return None

    # Exact (actor, event) > (group, event) > (*, event) > (actor, *) > (group, *) > (*, *)
    if event_score == 3:
        score = 100 + actor_score
    else:
        score = actor_score
    return (score, int(rule.get("_idx", 0)))


def resolve_chime(
    actor_id: str,
    event_kind: str,
    profile_chimes: Mapping[str, Any] | None = None,
    availability: Mapping[str, Any] | None = None,
    *,
    actor_groups: Sequence[str] = (),
    pan: float | None = None,
    catalog: Mapping[str, Any] | None = None,
    sound_design_catalog: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Resolve `(actor_id, event_kind)` against profile N×N chime matrix and availability state."""
    cat = catalog if catalog is not None else load_chimes_catalog()
    sd_cat = sound_design_catalog if sound_design_catalog is not None else load_sound_design_catalog()
    cfg = dict(profile_chimes) if isinstance(profile_chimes, Mapping) else {}
    avail = dict(availability) if isinstance(availability, Mapping) else {}
    policy = resolve_sound_policy(cfg, sd_cat)

    master_volume = _clamp(float(cfg.get("master_volume", cat.get("default_volume", 0.55))), 0.0, 1.0)
    spatial_enabled = bool(cfg.get("spatial_pan_enabled", True))
    respect_dnd = bool(cfg.get("respect_availability_dnd", True))

    base_out: dict[str, Any] = {
        "should_play": False,
        "reason": "silent",
        "actor_id": str(actor_id),
        "event_kind": str(event_kind),
        "sound_kind": "silent",
        "sound_ref": None,
        "spec": None,
        "volume": 0.0,
        "pan": 0.0,
        "matched_rule": None,
        "availability_state": str(avail.get("state") or "open"),
    }

    if cfg.get("enabled", True) is False:
        base_out["reason"] = "chimes_disabled"
        return base_out

    if respect_dnd and avail.get("allow_chimes") is False:
        base_out["reason"] = "availability_suppressed"
        return base_out

    group_set = {str(g) for g in actor_groups if str(g)}
    best_score: tuple[int, int] | None = None
    best_rule: dict[str, Any] | None = None

    for rule in _iter_matrix_rules(cfg.get("matrix")):
        match = _match_specificity(rule, str(actor_id), str(event_kind), group_set)
        if match is None:
            continue
        if best_score is None or match[0] > best_score[0] or (match[0] == best_score[0] and match[1] >= best_score[1]):
            best_score = match
            best_rule = rule

    raw_sound: Any
    rule_volume = 1.0
    rule_pan = 0.0
    if best_rule is not None:
        if "generate_recipe" in best_rule:
            raw_sound = {"generate_recipe": best_rule["generate_recipe"]}
        elif "sound" in best_rule:
            raw_sound = best_rule["sound"]
        elif "sound_ref" in best_rule:
            raw_sound = best_rule["sound_ref"]
        else:
            raw_sound = cfg.get("default_sound", cat.get("default_sound"))
        if "volume" in best_rule and best_rule["volume"] is not None:
            rule_volume = _clamp(float(best_rule["volume"]), 0.0, 1.0)
        if "pan" in best_rule and best_rule["pan"] is not None:
            rule_pan = _clamp(float(best_rule["pan"]), -1.0, 1.0)
    else:
        raw_sound = cfg.get("default_sound", cat.get("default_sound"))

    sound_kind, sound_ref, spec = _normalize_sound_entry(raw_sound, cat, sd_cat)
    effective_volume = _clamp(master_volume * rule_volume, 0.0, 1.0)
    effective_pan = _clamp(pan if pan is not None else rule_pan, -1.0, 1.0) if spatial_enabled else 0.0

    clean_rule = {k: v for k, v in best_rule.items() if k != "_idx"} if best_rule is not None else None
    base_out.update(
        {
            "sound_kind": sound_kind,
            "sound_ref": sound_ref,
            "spec": spec,
            "volume": round(effective_volume, 4),
            "pan": round(effective_pan, 4),
            "matched_rule": clean_rule,
            "sound_policy": policy,
        }
    )

    if sound_kind == "silent" or spec is None:
        base_out["reason"] = "silent"
        return base_out
    if sound_kind == "procedural" and policy.get("disallow_procedural"):
        base_out["reason"] = "real_sound_policy_blocked_procedural"
        return base_out
    if sound_kind == "generate" and not policy.get("allow_neural_generation", True):
        base_out["reason"] = "real_sound_policy_blocked_generation"
        return base_out
    if sound_kind == "file" and not policy.get("allow_recorded_files", True):
        base_out["reason"] = "real_sound_policy_blocked_file"
        return base_out
    if effective_volume <= 0.0:
        base_out["reason"] = "muted_volume"
        return base_out

    base_out["should_play"] = True
    base_out["reason"] = "ok"
    return base_out


def synthesize_chime_pcm(
    spec: Mapping[str, Any],
    *,
    sample_rate: int = 24000,
    volume: float = 0.55,
    pan: float = 0.0,
    stereo: bool = False,
) -> tuple[bytes, int, int]:
    """Synthesize subtle procedural micro-chime PCM16LE bytes using NumPy (<2 ms).

    Returns `(pcm16_bytes, sample_rate, channels)`.
    """
    if sample_rate <= 0:
        raise ValueError("sample_rate must be positive")
    notes = spec.get("notes")
    if not isinstance(notes, Sequence) or not notes:
        return b"", sample_rate, 2 if (stereo or abs(pan) > 1e-6) else 1

    total_ms = 0.0
    for n in notes:
        if not isinstance(n, Mapping):
            continue
        end_ms = float(n.get("start_ms", 0.0)) + float(n.get("duration_ms", 80.0))
        if end_ms > total_ms:
            total_ms = end_ms
    total_samples = max(1, int(math.ceil(total_ms * sample_rate / 1000.0)))
    mix = np.zeros(total_samples, dtype=np.float64)

    for n in notes:
        if not isinstance(n, Mapping):
            continue
        start_ms = max(0.0, float(n.get("start_ms", 0.0)))
        dur_ms = max(4.0, float(n.get("duration_ms", 80.0)))
        freq_start = max(20.0, float(n.get("freq_hz", 523.25)))
        freq_end = float(n.get("freq_end_hz", freq_start))
        gain = _clamp(float(n.get("gain", 0.75)), 0.0, 1.0)
        attack_ms = max(0.5, float(n.get("attack_ms", 3.0)))
        decay_ms = max(4.0, float(n.get("decay_ms", dur_ms * 0.65)))

        start_idx = int(round(start_ms * sample_rate / 1000.0))
        n_samples = max(1, int(round(dur_ms * sample_rate / 1000.0)))
        end_idx = min(total_samples, start_idx + n_samples)
        actual_len = end_idx - start_idx
        if actual_len <= 0:
            continue

        t = np.arange(actual_len, dtype=np.float64) / float(sample_rate)
        if abs(freq_end - freq_start) < 1e-6:
            phase = 2.0 * math.pi * freq_start * t
        else:
            dur_s = max(actual_len / float(sample_rate), 1e-6)
            slope = (freq_end - freq_start) / dur_s
            phase = 2.0 * math.pi * (freq_start * t + 0.5 * slope * t * t)

        sig = np.sin(phase)
        harmonics = n.get("harmonics") or ()
        for h in harmonics:
            if not isinstance(h, Mapping):
                continue
            ratio = float(h.get("ratio", 2.0))
            h_gain = float(h.get("gain", 0.15))
            if ratio > 0.0 and h_gain != 0.0:
                sig += h_gain * np.sin(phase * ratio)

        # Smooth anti-click raised-cosine attack + exponential decay + gentle tail fade
        env = np.exp(-t / (decay_ms / 1000.0))
        attack_n = min(actual_len, max(1, int(round(attack_ms * sample_rate / 1000.0))))
        if attack_n > 1:
            attack_ramp = 0.5 * (1.0 - np.cos(math.pi * np.arange(attack_n, dtype=np.float64) / float(attack_n)))
            env[:attack_n] *= attack_ramp
        release_n = min(actual_len, max(1, int(round(0.005 * sample_rate))))
        if release_n > 1:
            release_ramp = 0.5 * (1.0 + np.cos(math.pi * np.arange(release_n, dtype=np.float64) / float(release_n)))
            env[-release_n:] *= release_ramp

        mix[start_idx:end_idx] += gain * sig * env

    peak = float(np.max(np.abs(mix))) if mix.size else 0.0
    if peak > 1.0:
        mix /= peak
    # Soft limiting and subtle amplitude scaling so chimes never startle
    scaled = np.tanh(mix * _clamp(volume, 0.0, 1.0) * 0.9)

    use_stereo = stereo or abs(pan) > 1e-6
    if use_stereo:
        p = _clamp(pan, -1.0, 1.0)
        angle = (p + 1.0) * (math.pi / 4.0)
        left = np.clip(scaled * math.cos(angle) * 32767.0, -32768.0, 32767.0).astype("<i2")
        right = np.clip(scaled * math.sin(angle) * 32767.0, -32768.0, 32767.0).astype("<i2")
        interleaved = np.empty(left.size * 2, dtype="<i2")
        interleaved[0::2] = left
        interleaved[1::2] = right
        return interleaved.tobytes(), sample_rate, 2

    mono = np.clip(scaled * 32767.0, -32768.0, 32767.0).astype("<i2")
    return mono.tobytes(), sample_rate, 1


def encode_wav_bytes(pcm: bytes, sample_rate: int, channels: int = 1) -> bytes:
    """Encode PCM16LE bytes into an in-memory WAV byte buffer."""
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(int(channels))
        wf.setsampwidth(2)
        wf.setframerate(int(sample_rate))
        wf.writeframes(pcm)
    return buf.getvalue()


def _recipe_cache_key(recipe: Mapping[str, Any]) -> str:
    canonical = json.dumps(recipe, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()[:24]


def _default_system_playback(item: Mapping[str, Any]) -> dict[str, Any]:
    """Play WAV/MP3/PCM natively without blocking caller (invoked from worker thread)."""
    volume = _clamp(float(item.get("volume", 0.55)), 0.0, 1.0)
    file_path = item.get("file_path")
    pcm = item.get("pcm")
    sample_rate = int(item.get("sample_rate", 24000))
    channels = int(item.get("channels", 1))

    # Optional sounddevice in-memory playback for raw PCM
    if pcm and not file_path:
        try:
            import sounddevice as sd  # type: ignore

            arr = np.frombuffer(pcm, dtype="<i2")
            if channels > 1:
                arr = arr.reshape(-1, channels)
            sd.play(arr, samplerate=sample_rate, blocking=True)
            return {"played": True, "backend": "sounddevice"}
        except Exception:
            pass

    tmp_file: Path | None = None
    try:
        play_path: Path
        if file_path:
            play_path = Path(str(file_path))
            if not play_path.is_file():
                return {"played": False, "backend": "missing_file", "error": f"file not found: {play_path}"}
        elif pcm:
            fd, raw_tmp = tempfile.mkstemp(prefix="live-audio-chime-", suffix=".wav")
            os.close(fd)
            tmp_file = Path(raw_tmp)
            tmp_file.write_bytes(encode_wav_bytes(pcm, sample_rate, channels))
            play_path = tmp_file
        else:
            return {"played": False, "backend": "noop"}

        if sys.platform == "darwin":
            afplay = shutil.which("afplay") or "/usr/bin/afplay"
            if Path(afplay).is_file():
                # For procedural PCM, volume is already baked into samples; for external files apply -v.
                cmd = [afplay, str(play_path)] if pcm and not file_path else [afplay, "-v", f"{volume:.3f}", str(play_path)]
                subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5.0)
                return {"played": True, "backend": "afplay"}

        for player_bin in ("paplay", "aplay"):
            found = shutil.which(player_bin)
            if found:
                subprocess.run([found, str(play_path)], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5.0)
                return {"played": True, "backend": player_bin}

        return {"played": False, "backend": "unavailable"}
    finally:
        if tmp_file is not None:
            try:
                tmp_file.unlink(missing_ok=True)
            except OSError:
                pass


class ChimePlayer:
    """Asynchronous, non-blocking N×N chime queue with generator hooks and DND awareness."""

    def __init__(
        self,
        *,
        catalog: Mapping[str, Any] | None = None,
        sound_design_catalog: Mapping[str, Any] | None = None,
        playback_backend: Callable[[dict[str, Any]], Any] | None = None,
        generator_hooks: Mapping[str, Callable[[dict[str, Any]], Any]] | None = None,
        max_queue: int = 32,
        sample_rate: int | None = None,
    ) -> None:
        self._catalog = dict(catalog) if catalog is not None else load_chimes_catalog()
        self._sound_design_catalog = (
            dict(sound_design_catalog) if sound_design_catalog is not None else load_sound_design_catalog()
        )
        self._backend = playback_backend or _default_system_playback
        self._generators: dict[str, Callable[[dict[str, Any]], Any]] = dict(generator_hooks or {})
        self._sample_rate = int(sample_rate or self._catalog.get("default_sample_rate_hz", 24000))
        self._generated_cache: dict[str, dict[str, Any]] = {}
        self._queue: queue.Queue[dict[str, Any] | None] = queue.Queue(maxsize=max(1, int(max_queue)))
        self._closed = False
        self._worker = threading.Thread(target=self._run_loop, name="live-audio-chimes", daemon=True)
        self._worker.start()

    def register_generator(self, engine_name: str, hook: Callable[[dict[str, Any]], Any]) -> None:
        """Register a generator callable for `generate_recipe` (any catalog engine ID, protocol key, or '*')."""
        self._generators[str(engine_name)] = hook

    def _run_loop(self) -> None:
        while True:
            item = self._queue.get()
            try:
                if item is None:
                    return
                try:
                    self._backend(item)
                except Exception:
                    # Audio playback errors never crash the background worker or caller.
                    pass
            finally:
                self._queue.task_done()

    def _materialize_audio(self, resolution: Mapping[str, Any]) -> dict[str, Any]:
        kind = str(resolution.get("sound_kind") or "silent")
        spec = resolution.get("spec") or {}
        volume = float(resolution.get("volume", 0.55))
        pan = float(resolution.get("pan", 0.0))

        if kind == "procedural":
            pcm, rate, channels = synthesize_chime_pcm(
                spec,
                sample_rate=self._sample_rate,
                volume=volume,
                pan=pan,
            )
            return {
                "sound_kind": "procedural",
                "sound_ref": resolution.get("sound_ref"),
                "pcm": pcm,
                "sample_rate": rate,
                "channels": channels,
                "volume": volume,
                "pan": pan,
                "actor_id": resolution.get("actor_id"),
                "event_kind": resolution.get("event_kind"),
            }

        if kind == "file":
            raw_path = str(spec.get("path") or "").strip()
            p = Path(raw_path).expanduser()
            if not raw_path or not p.is_file():
                raise FileNotFoundError(f"custom chime file not found: {raw_path!r}")
            if p.suffix.lower() not in _ALLOWED_AUDIO_EXTENSIONS:
                raise ValueError(f"unsupported audio file extension: {p.suffix!r}")
            return {
                "sound_kind": "file",
                "sound_ref": resolution.get("sound_ref"),
                "file_path": str(p.resolve()),
                "volume": volume,
                "pan": pan,
                "actor_id": resolution.get("actor_id"),
                "event_kind": resolution.get("event_kind"),
            }

        if kind == "generate":
            recipe = copy.deepcopy(dict(spec))
            cache_key = _recipe_cache_key(recipe)
            cached = self._generated_cache.get(cache_key)
            if cached is not None:
                return {
                    **cached,
                    "volume": volume,
                    "pan": pan,
                    "actor_id": resolution.get("actor_id"),
                    "event_kind": resolution.get("event_kind"),
                    "cache_hit": True,
                }

            engine = str(recipe.get("engine") or "custom")
            protocol = str(recipe.get("protocol") or "").strip()
            hook = (
                self._generators.get(engine)
                or (self._generators.get(protocol) if protocol else None)
                or self._generators.get("*")
            )
            if hook is not None:
                generated = hook(recipe)
                materialized = self._coerce_generator_output(generated, engine, resolution)
                self._generated_cache[cache_key] = materialized
                return {
                    **materialized,
                    "volume": volume,
                    "pan": pan,
                    "actor_id": resolution.get("actor_id"),
                    "event_kind": resolution.get("event_kind"),
                    "cache_hit": False,
                }

            # Respect real-sound policy before falling back to procedural synthesis
            policy = resolution.get("sound_policy") or {}
            fallback_id = str(recipe.get("fallback_sound") or self._catalog.get("default_sound") or "chime:soft-marimba")
            fb_kind, fb_ref, fb_spec = _normalize_sound_entry(fallback_id, self._catalog, self._sound_design_catalog)
            if fb_kind == "procedural" and policy.get("disallow_procedural"):
                return {
                    "sound_kind": "silent",
                    "fallback_from": resolution.get("sound_ref"),
                    "reason": "real_sound_policy_blocked_procedural",
                    "actor_id": resolution.get("actor_id"),
                    "event_kind": resolution.get("event_kind"),
                }
            if fb_kind == "procedural" and fb_spec is not None:
                pcm, rate, channels = synthesize_chime_pcm(
                    fb_spec,
                    sample_rate=self._sample_rate,
                    volume=volume,
                    pan=pan,
                )
                return {
                    "sound_kind": "procedural",
                    "sound_ref": fb_ref,
                    "fallback_from": resolution.get("sound_ref"),
                    "pcm": pcm,
                    "sample_rate": rate,
                    "channels": channels,
                    "volume": volume,
                    "pan": pan,
                    "actor_id": resolution.get("actor_id"),
                    "event_kind": resolution.get("event_kind"),
                }

        return {"sound_kind": "silent", "actor_id": resolution.get("actor_id"), "event_kind": resolution.get("event_kind")}

    def _coerce_generator_output(
        self,
        generated: Any,
        engine: str,
        resolution: Mapping[str, Any],
    ) -> dict[str, Any]:
        if isinstance(generated, (Path, str)):
            p = Path(str(generated)).expanduser()
            return {
                "sound_kind": "generate",
                "engine": engine,
                "sound_ref": resolution.get("sound_ref"),
                "file_path": str(p.resolve()),
            }
        if isinstance(generated, bytes):
            return {
                "sound_kind": "generate",
                "engine": engine,
                "sound_ref": resolution.get("sound_ref"),
                "pcm": generated,
                "sample_rate": self._sample_rate,
                "channels": 1,
            }
        if isinstance(generated, tuple) and len(generated) >= 2:
            pcm_bytes = generated[0]
            rate = int(generated[1])
            ch = int(generated[2]) if len(generated) >= 3 else 1
            return {
                "sound_kind": "generate",
                "engine": engine,
                "sound_ref": resolution.get("sound_ref"),
                "pcm": bytes(pcm_bytes),
                "sample_rate": rate,
                "channels": ch,
            }
        if isinstance(generated, Mapping):
            out = dict(generated)
            out.setdefault("sound_kind", "generate")
            out.setdefault("engine", engine)
            out.setdefault("sound_ref", resolution.get("sound_ref"))
            out.setdefault("sample_rate", self._sample_rate)
            out.setdefault("channels", 1)
            return out
        raise TypeError(f"unsupported generator hook return type: {type(generated).__name__}")

    def play_for_event(
        self,
        actor_id: str,
        event_kind: str,
        profile_chimes: Mapping[str, Any] | None = None,
        availability: Mapping[str, Any] | None = None,
        *,
        actor_groups: Sequence[str] = (),
        pan: float | None = None,
        wait: bool = False,
    ) -> dict[str, Any]:
        """Resolve, synthesize/load, and enqueue non-blocking playback for `(actor_id, event_kind)`."""
        if self._closed:
            raise RuntimeError("ChimePlayer is closed")
        resolution = resolve_chime(
            actor_id,
            event_kind,
            profile_chimes=profile_chimes,
            availability=availability,
            actor_groups=actor_groups,
            pan=pan,
            catalog=self._catalog,
            sound_design_catalog=self._sound_design_catalog,
        )
        if not resolution["should_play"]:
            return {**resolution, "queued": False}

        payload = self._materialize_audio(resolution)
        if payload.get("sound_kind") == "silent":
            return {**resolution, "should_play": False, "queued": False, "reason": "silent"}

        try:
            self._queue.put_nowait(payload)
            queued = True
        except queue.Full:
            queued = False

        if wait and queued:
            self._queue.join()

        return {
            **resolution,
            "queued": queued,
            "materialized_kind": payload.get("sound_kind"),
            "pcm_bytes": len(payload["pcm"]) if isinstance(payload.get("pcm"), (bytes, bytearray)) else 0,
            "file_path": payload.get("file_path"),
            "cache_hit": payload.get("cache_hit", False),
            "fallback_from": payload.get("fallback_from"),
        }

    def wait_idle(self, timeout: float = 2.0) -> bool:
        """Wait until all queued chimes finish playing (primarily for deterministic tests)."""
        done = threading.Event()

        def _join() -> None:
            self._queue.join()
            done.set()

        t = threading.Thread(target=_join, daemon=True)
        t.start()
        return done.wait(timeout=timeout)

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            self._queue.put_nowait(None)
        except queue.Full:
            pass
        self._worker.join(timeout=1.0)


def play_chime(
    actor_id: str,
    event_kind: str,
    profile_chimes: Mapping[str, Any] | None = None,
    availability: Mapping[str, Any] | None = None,
    *,
    actor_groups: Sequence[str] = (),
    pan: float | None = None,
    player: ChimePlayer | None = None,
    backend: Callable[[dict[str, Any]], Any] | None = None,
    generator_hooks: Mapping[str, Callable[[dict[str, Any]], Any]] | None = None,
    wait: bool = False,
) -> dict[str, Any]:
    """Convenience entrypoint for resolving and playing one N×N micro-chime asynchronously."""
    if player is not None:
        return player.play_for_event(
            actor_id,
            event_kind,
            profile_chimes=profile_chimes,
            availability=availability,
            actor_groups=actor_groups,
            pan=pan,
            wait=wait,
        )
    ephemeral = ChimePlayer(playback_backend=backend, generator_hooks=generator_hooks)
    try:
        res = ephemeral.play_for_event(
            actor_id,
            event_kind,
            profile_chimes=profile_chimes,
            availability=availability,
            actor_groups=actor_groups,
            pan=pan,
            wait=wait,
        )
        if not wait and res.get("queued"):
            ephemeral.wait_idle(timeout=2.0)
        return res
    finally:
        ephemeral.close()
