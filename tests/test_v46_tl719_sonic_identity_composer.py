"""V46-tl719: SonicIdentityComposer regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import hashlib
import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "sonic_identity_composer.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_sonic_identity", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


sic = _load_mod()


def _build_audio_library() -> list[dict]:
    rows: list[dict] = []
    # SFX rows across stings, transitions, risers
    for i in range(120):
        slot_type = i % 3
        if slot_type == 0:
            tags = ["sting", "signature", "brand", "crisp"]
            dur, lufs = 1.2, -13.0
        elif slot_type == 1:
            tags = ["whoosh", "transition", "clean", "kinetic"]
            dur, lufs = 0.7, -14.0
        else:
            tags = ["riser", "tension", "build", "kinetic"]
            dur, lufs = 2.4, -15.0
        rows.append(
            {
                "asset_id": f"sfx-{i:04d}",
                "kind": "sound_effect",
                "library_source": "library:kept_sfx_archive",
                "content_hash": hashlib.sha256(f"sfx-{i}".encode()).hexdigest(),
                "duration_sec": dur,
                "lufs": lufs,
                "tags": tags,
            }
        )
    # Music tracks across opener beds and outros
    for i in range(40):
        is_opener = i % 2 == 0
        rows.append(
            {
                "asset_id": f"trk-{i:03d}",
                "kind": "music_track",
                "library_source": "library:kept_music_archive",
                "content_hash": hashlib.sha256(f"trk-{i}".encode()).hexdigest(),
                "duration_sec": 90.0 if is_opener else 22.0,
                "lufs": -19.0 if is_opener else -17.5,
                "bpm": 108.0 + (i % 6) * 2.0,
                "musical_key": "DM" if i % 4 == 0 else "AM",
                "tags": ["opener", "instrumental", "driving", "kinetic"]
                if is_opener
                else ["outro", "resolve", "warm", "crisp"],
            }
        )
    return rows


def test_v46_tl719_composes_verified_sonic_identity_from_kept_libraries() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "ethos",
        "epidemic",
        "artlist",
    ):
        assert banned not in src

    composer = sic.SonicIdentityComposer(_build_audio_library())
    assert composer.library_size == 160

    palette = composer.compose_identity(
        identity_id="channel:flagship-athletics",
        mood_tags=["kinetic", "crisp"],
        target_bpm=112.0,
        preferred_key="DM",
    )
    assert palette["all_from_kept_libraries"] is True
    assert palette["slot_count"] == 5
    assert set(palette["slots"].keys()) == {
        "signature_sting",
        "opener_bed",
        "transition_whoosh",
        "tension_riser",
        "outro_resolve",
    }
    assert composer.validate_palette(palette)["ok"] is True

    # Unsourced external audio fails closed on ingest
    with pytest.raises(sic.SonicIdentityError) as exc_ext:
        composer.add_library_row(
            {
                "asset_id": "unsourced-001",
                "kind": "sound_effect",
                "duration_sec": 1.0,
                "lufs": -14.0,
                "tags": ["sting"],
            }
        )
    assert exc_ext.value.code == "external_audio_blocked"

    # Tampering palette to point at unindexed external asset fails closed
    bad_palette = {"slots": dict(palette["slots"])}
    bad_palette["slots"]["signature_sting"] = {"asset_id": "external-download-99"}
    with pytest.raises(sic.SonicIdentityError) as exc_val:
        composer.validate_palette(bad_palette)
    assert exc_val.value.code == "external_audio_blocked"


def test_v46_tl719_sonic_identity_sub_1ms_benchmark() -> None:
    composer = sic.SonicIdentityComposer(_build_audio_library())
    for _ in range(100):
        composer.compose_identity(identity_id="channel:bench", mood_tags=["kinetic", "crisp"], target_bpm=112.0)

    samples_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        palette = composer.compose_identity(
            identity_id=f"channel:bench-{i % 5}",
            mood_tags=["kinetic", "crisp"],
            target_bpm=110.0 + (i % 4),
            preferred_key="DM",
        )
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert palette["slot_count"] == 5
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl719 sonic_identity_composer 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
