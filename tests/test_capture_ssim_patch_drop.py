"""SPEC 05 tests: 32x32 SSIM>0.95 adjacent-frame patch dropping + Capturer patch_diff metadata."""

from __future__ import annotations

import numpy as np
from PIL import Image

from capture_the_screen.capturer import Capturer
from capture_the_screen.gate import compute_tile_ssim_diff, image_to_gray_array
from capture_the_screen.policy import load_capture_policy
from capture_the_screen.types import DisplayGeometry


class _StubClock:
    def __init__(self) -> None:
        self._t = 0.0

    def now(self) -> float:
        self._t += 0.5
        return self._t


class _StubBackend:
    name = "stub-ssim"

    def __init__(self, frames: list[Image.Image]) -> None:
        self._frames = list(frames)
        self._idx = 0

    def grab(self, _display: DisplayGeometry, _max_edge: int) -> Image.Image:
        img = self._frames[min(self._idx, len(self._frames) - 1)]
        self._idx += 1
        return img


def _make_desktop_frame(width: int = 1280, height: int = 720, seed: int = 7) -> np.ndarray:
    rng = np.random.default_rng(seed)
    # Realistic desktop gradient + fine UI texture
    y = np.linspace(20, 220, height, dtype=np.float32)[:, None]
    x = np.linspace(10, 60, width, dtype=np.float32)[None, :]
    base = np.clip(y * 0.7 + x * 0.4 + rng.integers(-6, 7, size=(height, width)), 0, 255).astype(np.uint8)
    return base


def test_ssim_32x32_typing_change_drops_over_85_pct_under_2ms_and_keeps_corners():
    f1 = _make_desktop_frame(1280, 720, seed=1)
    f2 = f1.copy()
    # Simulate typing/cursor edit in a localized 320x96 editor region (not touching corners)
    f2[256:352, 320:640] = 255 - f2[256:352, 320:640]

    # Warm up NumPy once
    _ = compute_tile_ssim_diff(f1, f2)

    lats = []
    res = None
    for _ in range(10):
        res = compute_tile_ssim_diff(f1, f2, tile_px=32, threshold=0.95)
        lats.append(res.ssim_ms)

    assert res is not None
    assert res.total_tiles == (1280 // 32) * (720 // 32)  # 40 * 22 = 880
    assert res.fallback_full_frame is False
    assert res.drop_ratio >= 0.85, f"expected >= 85% drop on typing edit, got {res.drop_ratio}"
    assert res.est_token_reduction_pct >= 85.0
    # Mandatory top-left (0, 0, 32, 32) and bottom-right anchor corners always preserved
    assert (0, 0, 32, 32) in res.bounding_crops
    br = ((res.grid_cols - 1) * 32, (res.grid_rows - 1) * 32, res.grid_cols * 32, res.grid_rows * 32)
    assert br in res.bounding_crops
    p50_ms = sorted(lats)[len(lats) // 2]
    assert p50_ms < 2.0, f"expected < 2.0 ms SSIM on 1280x720, got p50={p50_ms:.3f} ms"


def test_ssim_32x32_scene_cut_falls_back_to_full_frame():
    f1 = _make_desktop_frame(1280, 720, seed=11)
    rng = np.random.default_rng(99)
    f2 = rng.integers(0, 256, size=(720, 1280), dtype=np.uint8)

    res = compute_tile_ssim_diff(f1, f2, tile_px=32, threshold=0.95, fallback_full_frame_ratio=0.65)
    assert res.fallback_full_frame is True
    assert res.bounding_crops == [(0, 0, 1280, 720)]
    assert res.drop_ratio == 0.0


def test_capturer_attaches_patch_diff_meta_on_changed_frame():
    policy = load_capture_policy()
    assert policy["patch_compression"]["enabled"] is True
    assert policy["patch_compression"]["tile_px"] == 32
    assert "com.1password.1password" in policy["default_excluded_bundle_ids"]

    f1 = _make_desktop_frame(640, 384, seed=42)
    f2 = f1.copy()
    # Mutate one 128x64 region enough to pass ChangeGate MAD >= 1.5
    f2[128:192, 160:288] = 255 - f2[128:192, 160:288]

    img1 = Image.fromarray(f1, mode="L").convert("RGB")
    img2 = Image.fromarray(f2, mode="L").convert("RGB")

    display = DisplayGeometry(display_id=0, x=0, y=0, width_pt=640, height_pt=384, scale=1.0)
    cap = Capturer(
        _StubBackend([img1, img2]),
        display,
        _StubClock(),
        policy=policy,
    )
    frame1 = cap.capture_once()
    assert frame1 is not None
    assert "patch_diff" not in frame1.meta  # first frame has no predecessor

    frame2 = cap.capture_once()
    assert frame2 is not None
    assert frame2.changed is True
    pdiff = frame2.meta.get("patch_diff")
    assert isinstance(pdiff, dict)
    assert pdiff["tile_px"] == 32
    assert pdiff["fallback_full_frame"] is False
    assert pdiff["drop_ratio"] >= 0.55
    assert pdiff["est_token_reduction_pct"] >= 55.0
    assert image_to_gray_array(img2).shape == (384, 640)
