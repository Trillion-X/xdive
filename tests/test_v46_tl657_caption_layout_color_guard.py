"""V46-tl657: CaptionLayoutColorGuard regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "caption_layout_color_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_caption_layout_color_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


clg = _load_mod()


def test_v46_tl657_centered_captions_black_bars_and_neutral_color_guard() -> None:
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

    guard = clg.CaptionLayoutColorGuard()
    neutral_tags = {"primaries": "bt709", "transfer": "bt709", "matrix": "bt709", "range": "tv"}

    # 1. Letterboxed 1080x1920 vertical video with top/bottom black bars (active footage y=420..1500)
    content_rect = {"x": 0.0, "y": 420.0, "w": 1080.0, "h": 1080.0}
    racket_box = {"x": 300.0, "y": 1100.0, "w": 420.0, "h": 280.0}
    computed = guard.compute_caption_box(
        frame_width=1080,
        frame_height=1920,
        box_width=860.0,
        box_height=120.0,
        content_rect=content_rect,
        protected_rects=[racket_box],
    )
    assert computed["placement_zone"] == "bottom_bar"
    assert abs(computed["center_x"] - 540.0) <= 0.01
    assert computed["y"] >= 1500.0

    ok = guard.enforce_frame_render(
        frame_width=1080,
        frame_height=1920,
        content_rect=content_rect,
        caption_boxes=[computed],
        color_tags=neutral_tags,
        neutral_patch_rgb=(220.0, 219.0, 218.0),
        protected_rects=[racket_box],
    )
    assert ok["passed"] is True

    # 2. Left-shifted caption placed over active footage (overlapping racket) + orange cast fails closed
    shifted_bad_box = {"x": 20.0, "y": 1200.0, "w": 860.0, "h": 120.0}
    with pytest.raises(clg.CaptionLayoutError) as exc_bad:
        guard.enforce_frame_render(
            frame_width=1080,
            frame_height=1920,
            content_rect=content_rect,
            caption_boxes=[shifted_bad_box],
            color_tags={"primaries": "bt709", "transfer": "iec61966-2-1", "matrix": "bt709", "range": "pc"},
            neutral_patch_rgb=(242.0, 210.0, 178.0),
            protected_rects=[racket_box],
        )
    codes = {v["code"] for v in exc_bad.value.violations}
    assert "caption_horizontal_drift" in codes
    assert "caption_missed_black_bar" in codes
    assert "caption_occludes_subject" in codes
    assert "color_tag_mismatch" in codes
    assert "orange_warm_cast_detected" in codes

    # 3. Color correction gains neutralize the orange cast back into passing tolerance
    color_diag = guard.evaluate_color_pipeline(
        color_tags=neutral_tags,
        neutral_patch_rgb=(242.0, 210.0, 178.0),
    )
    assert color_diag["passed"] is False
    gr, gg, gb = color_diag["suggested_rgb_gains"]
    fixed_rgb = (242.0 * gr, 210.0 * gg, 178.0 * gb)
    fixed_diag = guard.evaluate_color_pipeline(color_tags=neutral_tags, neutral_patch_rgb=fixed_rgb)
    assert fixed_diag["passed"] is True

    # 4. Full-bleed video (no bars) avoids foreground protected subject automatically
    full_bleed = {"x": 0.0, "y": 0.0, "w": 1080.0, "h": 1920.0}
    bottom_subject = {"x": 100.0, "y": 1600.0, "w": 880.0, "h": 260.0}
    full_box = guard.compute_caption_box(
        frame_width=1080,
        frame_height=1920,
        box_width=840.0,
        box_height=110.0,
        content_rect=full_bleed,
        protected_rects=[bottom_subject],
    )
    assert full_box["placement_zone"] == "top_safe"
    assert abs(full_box["center_x"] - 540.0) <= 0.01


def test_v46_tl657_sub_1ms_benchmark() -> None:
    guard = clg.CaptionLayoutColorGuard()
    content_rect = {"x": 0.0, "y": 420.0, "w": 1080.0, "h": 1080.0}
    neutral_tags = {"primaries": "bt709", "transfer": "bt709", "matrix": "bt709", "range": "tv"}
    box = guard.compute_caption_box(
        frame_width=1080,
        frame_height=1920,
        box_width=860.0,
        box_height=120.0,
        content_rect=content_rect,
    )
    for _ in range(20):
        guard.evaluate_frame_render(
            frame_width=1080,
            frame_height=1920,
            content_rect=content_rect,
            caption_boxes=[box],
            color_tags=neutral_tags,
            neutral_patch_rgb=(220.0, 219.0, 218.0),
        )

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = guard.evaluate_frame_render(
            frame_width=1080,
            frame_height=1920,
            content_rect=content_rect,
            caption_boxes=[box],
            color_tags=neutral_tags,
            neutral_patch_rgb=(220.0, 219.0, 218.0),
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl657 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
