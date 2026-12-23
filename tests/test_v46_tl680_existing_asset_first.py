"""V46-tl680: ExistingAssetFirstResolver regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import hashlib
import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "existing_asset_first.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_existing_asset_first", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


eaf = _load_mod()


def _build_realistic_library() -> list[dict]:
    """Build 1,873 sound effects + 74 music tracks + 60 motion templates = 2,007 existing rows."""
    assets: list[dict] = []
    sfx_tags = [
        ("whoosh", "transition", "fast"),
        ("riser", "tension", "reveal"),
        ("impact", "hit", "punch"),
        ("click", "ui", "clean"),
        ("pop", "caption", "subtle"),
    ]
    for i in range(1873):
        t = sfx_tags[i % len(sfx_tags)]
        assets.append(
            {
                "asset_id": f"sfx-{i:04d}",
                "kind": "sound_effect",
                "tags": [t[0], t[1], f"pack-{i % 40}"],
                "duration_sec": 0.4 + (i % 6) * 0.25,
                "content_sha256": hashlib.sha256(f"sfx-bytes-{i}".encode()).hexdigest(),
                "source_provenance": "library:sound_effects_archive",
            }
        )
    for i in range(74):
        mood = "upbeat" if i % 2 == 0 else "cinematic"
        assets.append(
            {
                "asset_id": f"song-{i:03d}",
                "kind": "music_track",
                "tags": [mood, "instrumental", f"bpm-{90 + (i % 5) * 10}"],
                "duration_sec": 95.0 + (i % 10) * 5.0,
                "content_sha256": hashlib.sha256(f"song-bytes-{i}".encode()).hexdigest(),
                "source_provenance": "library:music_archive",
            }
        )
    for i in range(60):
        style = "callout" if i % 2 == 0 else "lower_third"
        assets.append(
            {
                "asset_id": f"mtpl-{i:03d}",
                "kind": "motion_template",
                "tags": [style, "clean", f"archive-vid-{i:03d}"],
                "duration_sec": 2.5,
                "content_sha256": hashlib.sha256(f"mtpl-bytes-{i}".encode()).hexdigest(),
                "source_provenance": f"archive:video-{i:03d}",
            }
        )
    return assets


def test_v46_tl680_reuses_existing_library_first_and_files_new_assets(tmp_path: Path) -> None:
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
        "youtube",
        "iphone",
    ):
        assert banned not in src

    resolver = eaf.ExistingAssetFirstResolver(_build_realistic_library())
    assert resolver.total_assets == 2007
    counts = resolver.count_by_kind()
    assert counts["sound_effect"] == 1873
    assert counts["music_track"] == 74
    assert counts["motion_template"] == 60

    # 1. Existing asset request resolves directly to kept library row
    reuse = resolver.resolve_asset_request(
        kind="sound_effect",
        tags=["whoosh", "transition", "pack-0"],
        target_duration_sec=0.4,
    )
    assert reuse["decision"] == "reuse_existing"
    assert reuse["selected_asset"]["asset_id"] == "sfx-0000"

    # 2. Requesting net-new generation when an existing match qualifies fails closed
    with pytest.raises(eaf.AssetReuseViolationError) as exc_reuse:
        resolver.resolve_asset_request(
            kind="music_track",
            tags=["upbeat", "instrumental", "bpm-90"],
            target_duration_sec=95.0,
            request_new_creation=True,
        )
    assert exc_reuse.value.code == "existing_asset_must_be_reused"

    # 3. Genuine gap allows net-new creation and requires filing into library
    novel = resolver.resolve_asset_request(
        kind="motion_template",
        tags=["hologram", "radial_gauge", "arc_meter"],
        request_new_creation=True,
    )
    assert novel["decision"] == "create_new_allowed"
    assert novel["must_file_into_library"] is True

    # Unfiled / missing metadata fails closed
    with pytest.raises(eaf.AssetReuseViolationError) as exc_unfiled:
        resolver.register_new_asset({"asset_id": "mtpl-new-1", "kind": "motion_template", "tags": []})
    assert exc_unfiled.value.code == "unfiled_new_asset"

    # Properly filed new asset is indexed immediately and persists across save/load
    new_hash = hashlib.sha256(b"radial-gauge-template-v1").hexdigest()
    filed = resolver.register_new_asset(
        {
            "asset_id": "mtpl-radial-001",
            "kind": "motion_template",
            "tags": ["hologram", "radial_gauge", "arc_meter"],
            "duration_sec": 3.0,
            "content_sha256": new_hash,
            "source_provenance": "extracted:archive-episode-142",
            "made_by": {"actor_id": "actor:editor-1", "actor_kind": "agent"},
        }
    )
    assert filed["filed"] is True
    assert filed["library_total"] == 2008

    # Duplicate content hash fails closed
    with pytest.raises(eaf.AssetReuseViolationError) as exc_dup:
        resolver.register_new_asset(
            {
                "asset_id": "mtpl-radial-dup",
                "kind": "motion_template",
                "tags": ["radial_gauge"],
                "content_sha256": new_hash,
                "source_provenance": "extracted:archive-episode-142",
            }
        )
    assert exc_dup.value.code == "duplicate_content_hash"

    # Round-trip persistence finds the newly filed template immediately
    save_path = tmp_path / "asset-library.json"
    resolver.save_library(save_path)
    reloaded = eaf.ExistingAssetFirstResolver.load_saved_library(save_path)
    assert reloaded.total_assets == 2008
    found_after = reloaded.resolve_asset_request(
        kind="motion_template",
        tags=["hologram", "radial_gauge"],
    )
    assert found_after["decision"] == "reuse_existing"
    assert found_after["selected_asset"]["asset_id"] == "mtpl-radial-001"


def test_v46_tl680_sub_1ms_benchmark() -> None:
    resolver = eaf.ExistingAssetFirstResolver(_build_realistic_library())
    for _ in range(20):
        resolver.resolve_asset_request(
            kind="sound_effect",
            tags=["whoosh", "pack-12"],
            target_duration_sec=0.65,
        )

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = resolver.resolve_asset_request(
            kind="sound_effect",
            tags=["whoosh", "pack-12"],
            target_duration_sec=0.65,
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["decision"] == "reuse_existing"

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V46-tl680 benchmark] 1000 iters (2,007 assets): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
