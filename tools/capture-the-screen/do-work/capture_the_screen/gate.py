"""Pure-Pillow + vectorized NumPy image helpers: downscale, JPEG encode, change gating,
and 32x32 SSIM adjacent-frame patch dropping (SPEC 05)."""

from __future__ import annotations

from dataclasses import dataclass
import io
import time
from typing import Any, Sequence

import numpy as np
from PIL import Image, ImageChops, ImageStat

THUMB = (96, 60)


@dataclass(frozen=True)
class PatchDiffResult:
    """Result of 32x32 tile-level SSIM delta compression between adjacent frames."""

    tile_px: int
    grid_rows: int
    grid_cols: int
    kept_tiles: int
    total_tiles: int
    drop_ratio: float
    est_token_reduction_pct: float
    fallback_full_frame: bool
    bounding_crops: list[tuple[int, int, int, int]]
    ssim_ms: float

    def to_meta(self) -> dict[str, Any]:
        return {
            "tile_px": self.tile_px,
            "grid_rows": self.grid_rows,
            "grid_cols": self.grid_cols,
            "kept_tiles": self.kept_tiles,
            "total_tiles": self.total_tiles,
            "drop_ratio": self.drop_ratio,
            "est_token_reduction_pct": self.est_token_reduction_pct,
            "fallback_full_frame": self.fallback_full_frame,
            "bounding_crops": [list(c) for c in self.bounding_crops],
            "ssim_ms": self.ssim_ms,
        }


def image_to_gray_array(img: Image.Image) -> np.ndarray:
    """Convert PIL Image to contiguous uint8 grayscale 2D ndarray (H, W)."""
    gray = img if img.mode == "L" else img.convert("L")
    return np.asarray(gray, dtype=np.uint8)


def compute_tile_ssim_diff(
    prev_gray: np.ndarray,
    curr_gray: np.ndarray,
    *,
    tile_px: int = 32,
    threshold: float = 0.95,
    c1: float = 6.5025,
    c2: float = 58.5225,
    fallback_full_frame_ratio: float = 0.65,
    always_keep_corners: Sequence[str] = ("top_left", "bottom_right"),
) -> PatchDiffResult:
    """Vectorized pure-NumPy 32x32 SSIM adjacent-frame patch dropping (< 2ms on 1280x720).

    Tiles with SSIM > `threshold` are dropped except mandatory spatial anchor corners
    (`top_left`, `bottom_right`) so downstream vision encoders preserve global frame bounds.
    When `kept_tiles / total_tiles >= fallback_full_frame_ratio`, falls back cleanly to a
    single full-frame crop (zero fragmentation overhead on scene cuts).
    """
    t0 = time.perf_counter()
    if prev_gray.ndim != 2 or curr_gray.ndim != 2:
        raise ValueError("prev_gray and curr_gray must be 2D grayscale arrays")
    if prev_gray.shape != curr_gray.shape:
        raise ValueError(f"shape mismatch: {prev_gray.shape} vs {curr_gray.shape}")
    if tile_px <= 0:
        raise ValueError(f"tile_px must be > 0, got {tile_px}")

    h, w = curr_gray.shape
    rows = h // tile_px
    cols = w // tile_px
    if rows == 0 or cols == 0:
        ms = round((time.perf_counter() - t0) * 1000.0, 3)
        return PatchDiffResult(
            tile_px=tile_px,
            grid_rows=max(1, rows),
            grid_cols=max(1, cols),
            kept_tiles=1,
            total_tiles=1,
            drop_ratio=0.0,
            est_token_reduction_pct=0.0,
            fallback_full_frame=True,
            bounding_crops=[(0, 0, w, h)],
            ssim_ms=ms,
        )

    crop_h = rows * tile_px
    crop_w = cols * tile_px
    # Fast path: identify pixel-identical tiles in uint8 (SIMD contiguous inner-axis scan),
    # then compute float32 SSIM only on tiles that actually changed pixels.
    xv = prev_gray[:crop_h, :crop_w].reshape(rows, tile_px, cols, tile_px)
    yv = curr_gray[:crop_h, :crop_w].reshape(rows, tile_px, cols, tile_px)
    diff_mask = (xv != yv).any(axis=3).any(axis=1)
    keep_mask = np.zeros((rows, cols), dtype=bool)
    if diff_mask.any():
        cr, cc = np.nonzero(diff_mask)
        x = xv[cr, :, cc, :].astype(np.float32).reshape(-1, tile_px * tile_px)
        y = yv[cr, :, cc, :].astype(np.float32).reshape(-1, tile_px * tile_px)
        mu_x = x.mean(axis=1)
        mu_y = y.mean(axis=1)
        mu_x2 = mu_x * mu_x
        mu_y2 = mu_y * mu_y
        mu_xy = mu_x * mu_y
        var_x = np.maximum(0.0, (x * x).mean(axis=1) - mu_x2)
        var_y = np.maximum(0.0, (y * y).mean(axis=1) - mu_y2)
        cov_xy = (x * y).mean(axis=1) - mu_xy
        num = (2.0 * mu_xy + c1) * (2.0 * cov_xy + c2)
        den = (mu_x2 + mu_y2 + c1) * (var_x + var_y + c2)
        ssim_vals = np.where(den > 0.0, num / den, 1.0)
        keep_mask[cr, cc] = ssim_vals <= threshold
    corners = {str(c).strip().lower() for c in always_keep_corners}
    if "top_left" in corners:
        keep_mask[0, 0] = True
    if "top_right" in corners:
        keep_mask[0, cols - 1] = True
    if "bottom_left" in corners:
        keep_mask[rows - 1, 0] = True
    if "bottom_right" in corners:
        keep_mask[rows - 1, cols - 1] = True

    total_tiles = int(rows * cols)
    kept_tiles = int(keep_mask.sum())
    kept_ratio = kept_tiles / float(total_tiles)
    fallback = kept_ratio >= float(fallback_full_frame_ratio)

    if fallback:
        crops: list[tuple[int, int, int, int]] = [(0, 0, w, h)]
        drop_ratio = 0.0
        est_reduction = 0.0
    else:
        ys, xs = np.nonzero(keep_mask)
        crops = [
            (
                int(c * tile_px),
                int(r * tile_px),
                int(min(w, (c + 1) * tile_px)),
                int(min(h, (r + 1) * tile_px)),
            )
            for r, c in zip(ys.tolist(), xs.tolist())
        ]
        drop_ratio = round(1.0 - kept_ratio, 4)
        est_reduction = round(drop_ratio * 100.0, 2)

    ms = round((time.perf_counter() - t0) * 1000.0, 3)
    return PatchDiffResult(
        tile_px=tile_px,
        grid_rows=rows,
        grid_cols=cols,
        kept_tiles=kept_tiles,
        total_tiles=total_tiles,
        drop_ratio=drop_ratio,
        est_token_reduction_pct=est_reduction,
        fallback_full_frame=fallback,
        bounding_crops=crops,
        ssim_ms=ms,
    )


def fit_size(width: int, height: int, max_edge: int) -> tuple[int, int]:
    """Size with the long edge capped at max_edge, aspect kept, never upscaled."""
    long_edge = max(width, height)
    if long_edge <= max_edge:
        return width, height
    s = max_edge / long_edge
    return max(1, round(width * s)), max(1, round(height * s))


def downscale(img: Image.Image, max_edge: int) -> Image.Image:
    size = fit_size(img.width, img.height, max_edge)
    if size == img.size:
        return img
    return img.resize(size, Image.Resampling.BILINEAR)


def encode_jpeg(img: Image.Image, quality: int = 70) -> bytes:
    if img.mode != "RGB":
        img = img.convert("RGB")
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=quality, optimize=False)
    return buf.getvalue()


def thumbnail(img: Image.Image) -> Image.Image:
    return img.convert("L").resize(THUMB, Image.Resampling.BILINEAR)


def diff_score(a: Image.Image | None, b: Image.Image) -> float:
    """Mean absolute difference of two gray thumbnails, 0..255. None -> 255."""
    if a is None:
        return 255.0
    return float(ImageStat.Stat(ImageChops.difference(a, b)).mean[0])


class ChangeGate:
    """Keep a frame when it differs enough from the last kept frame, or when
    `heartbeat_s` has passed so the model never works from a stale view."""

    def __init__(self, threshold: float = 1.5, heartbeat_s: float = 2.0):
        self.threshold = threshold
        self.heartbeat_s = heartbeat_s
        self.last_thumb: Image.Image | None = None
        self.last_kept_t: float | None = None

    def check(self, img: Image.Image, t: float) -> tuple[bool, bool, float]:
        """Return (keep, changed, score)."""
        th = thumbnail(img)
        score = diff_score(self.last_thumb, th)
        changed = score >= self.threshold
        heartbeat = self.last_kept_t is None or (t - self.last_kept_t) >= self.heartbeat_s
        keep = changed or heartbeat
        if keep:
            self.last_thumb = th
            self.last_kept_t = t
        return keep, changed, score
