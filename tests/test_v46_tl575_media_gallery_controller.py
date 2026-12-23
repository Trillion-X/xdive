"""V46-tl575: MediaGalleryController regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "show-any-file-as-itself" / "do-work" / "media_gallery_controller.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_media_gallery", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


mgc = _load_mod()


def test_v46_tl575_zoom_real_thumbnails_and_file_type_filter(tmp_path: Path) -> None:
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
        "iphone",
        "macos",
        "photos",
    ):
        assert banned not in src

    store_file = tmp_path / "gallery.json"
    ctrl = mgc.MediaGalleryController(store_file)

    # Grey-box placeholder tile fails closed
    with pytest.raises(mgc.MediaGalleryError) as exc_grey:
        ctrl.bulk_ingest(
            [
                {
                    "media_id": "m-bad",
                    "file_type": "image",
                    "captured_at": "2026-12-20T10:00:00Z",
                    "thumbnail_state": "grey_box",
                    "thumbnail_uri": "",
                    "thumbnail_width": 0,
                    "thumbnail_height": 0,
                }
            ]
        )
    assert exc_grey.value.code == "grey_box_thumbnail_forbidden"

    # Real thumbnails across file types succeed
    ctrl.bulk_ingest(
        [
            {
                "media_id": "m-001",
                "file_type": "image",
                "captured_at": "2026-12-20T10:00:00Z",
                "thumbnail_state": "ready",
                "thumbnail_uri": "blob://thumbs/m-001.webp",
                "thumbnail_width": 320,
                "thumbnail_height": 180,
            },
            {
                "media_id": "m-002",
                "file_type": "video",
                "captured_at": "2026-12-20T11:00:00Z",
                "thumbnail_state": "ready",
                "thumbnail_uri": "blob://thumbs/m-002.webp",
                "thumbnail_width": 480,
                "thumbnail_height": 270,
            },
            {
                "media_id": "m-003",
                "file_type": "audio",
                "captured_at": "2026-12-20T12:00:00Z",
                "thumbnail_state": "ready",
                "thumbnail_uri": "blob://thumbs/m-003-wave.png",
                "thumbnail_width": 256,
                "thumbnail_height": 128,
            },
        ]
    )

    # Continuous pinch zoom maps across grid column tiers
    z_out = ctrl.set_zoom(0.6)
    assert z_out["tier_id"] == "years" and z_out["columns"] == 10
    z_in = ctrl.set_zoom(3.0)
    assert z_in["tier_id"] == "focus" and z_in["columns"] == 2

    with pytest.raises(mgc.MediaGalleryError) as exc_zoom:
        ctrl.set_zoom(9.5)
    assert exc_zoom.value.code == "invalid_zoom_scale"

    # File-type filter & counts
    vids = ctrl.query_gallery(file_type="video", zoom_scale=1.5)
    assert vids["total"] == 1
    assert vids["items"][0]["media_id"] == "m-002"
    assert vids["columns"] == 4
    assert vids["type_counts"] == {"image": 1, "video": 1, "audio": 1, "document": 0}

    # Atomic reload preserves digest, zoom, and postings
    ctrl.save()
    reloaded = mgc.MediaGalleryController(store_file)
    assert reloaded.digest == ctrl.digest
    assert reloaded.query_gallery(file_type="image")["total"] == 1


def test_v46_tl575_media_gallery_sub_1ms_benchmark() -> None:
    ctrl = mgc.MediaGalleryController()
    ftypes = ("image", "video", "audio", "document")
    batch = [
        {
            "media_id": f"m-{i:04d}",
            "file_type": ftypes[i % 4],
            "captured_at": f"2026-12-{(i % 20) + 1:02d}T{(i % 24):02d}:{(i % 60):02d}:00Z",
            "thumbnail_state": "ready",
            "thumbnail_uri": f"blob://thumbs/m-{i:04d}.webp",
            "thumbnail_width": 320,
            "thumbnail_height": 180,
        }
        for i in range(1200)
    ]
    ctrl.bulk_ingest(batch, persist=False)

    for _ in range(100):
        ctrl.query_gallery(file_type="video", zoom_scale=1.6, limit=48)

    samples_ms: list[float] = []
    for i in range(1000):
        scale = 0.6 + (i % 6) * 0.5
        t0 = time.perf_counter()
        res = ctrl.query_gallery(file_type="video", zoom_scale=scale, limit=48)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["total"] == 300
        assert len(res["items"]) == 48
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl575 media_gallery_controller 1000-iter (1200 rows): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
