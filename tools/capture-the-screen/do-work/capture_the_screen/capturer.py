"""Continuous change-gated capture loop on a background thread."""

from __future__ import annotations

import threading
import time
from typing import Callable

from PIL import Image

from .types import Clock, DisplayGeometry, Frame
from .gate import ChangeGate, compute_tile_ssim_diff, encode_jpeg, image_to_gray_array
from .policy import ResolutionSpec, load_capture_policy, select_resolution
from .ring import FrameRing


class Capturer:
    """Grabs the chosen display at up to `fps`, keeps changed (or heartbeat)
    frames, encodes them to JPEG and pushes them into a FrameRing."""

    def __init__(
        self,
        backend,
        display: DisplayGeometry,
        clock: Clock,
        ring: FrameRing | None = None,
        *,
        fps: float = 4.0,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
        gate: ChangeGate | None = None,
        on_frame: Callable[[Frame], None] | None = None,
        on_capture_lost: Callable[[], None] | None = None,
        resolution_mode: str | None = None,
        policy: dict | None = None,
    ):
        self.backend = backend
        self.display = display
        self.clock = clock
        self.ring = ring or FrameRing()
        self.fps = fps
        self._policy = policy
        if resolution_mode is not None:
            spec = select_resolution(resolution_mode, policy=policy)
            self.resolution_tier: str | None = spec.tier
            self.max_edge = spec.max_edge_px if max_edge is None else max_edge
            self.jpeg_quality = spec.jpeg_quality if jpeg_quality is None else jpeg_quality
        else:
            self.resolution_tier = None
            self.max_edge = 1280 if max_edge is None else max_edge
            self.jpeg_quality = 70 if jpeg_quality is None else jpeg_quality
        self.gate = gate or ChangeGate()
        self.on_frame = on_frame
        self.on_capture_lost = on_capture_lost
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.stats = {"grabs": 0, "kept": 0, "errors": 0, "grab_ms": 0.0, "encode_ms": 0.0}
        self.last_error: str | None = None
        self._last_kept_gray = None
        effective_policy = policy if policy is not None else load_capture_policy()
        self._patch_cfg = dict(effective_policy.get("patch_compression") or {})

    def set_resolution_mode(
        self,
        mode: str | None = None,
        *,
        task: str | None = None,
        annotate: bool = False,
        detail: bool = False,
        retry_attempt: int = 0,
    ) -> ResolutionSpec:
        """Dynamically switch capture resolution (1024px routine / 1280px detail or annotation)."""
        spec = select_resolution(
            mode,
            task=task,
            annotate=annotate,
            detail=detail,
            retry_attempt=retry_attempt,
            policy=self._policy,
        )
        self.resolution_tier = spec.tier
        self.max_edge = spec.max_edge_px
        self.jpeg_quality = spec.jpeg_quality
        return spec

    def capture_once(self) -> Frame | None:
        t = self.clock.now()
        t0 = time.monotonic()
        img: Image.Image = self.backend.grab(self.display, self.max_edge)
        t1 = time.monotonic()
        self.stats["grabs"] += 1
        self.stats["grab_ms"] = round((t1 - t0) * 1000, 1)
        keep, changed, score = self.gate.check(img, t)
        if not keep:
            # The screen still matches the newest kept frame: record that so the
            # observation clock measures real staleness, not gate hold time.
            newest = self.ring.newest()
            if newest is not None:
                newest.meta["verified_t"] = t
            return None
        jpeg = encode_jpeg(img, self.jpeg_quality)
        self.stats["encode_ms"] = round((time.monotonic() - t1) * 1000, 1)
        self.stats["kept"] += 1
        meta = {"grab_ms": self.stats["grab_ms"], "encode_ms": self.stats["encode_ms"], "backend": self.backend.name}
        if self.resolution_tier is not None:
            meta["resolution_tier"] = self.resolution_tier
        if self._patch_cfg.get("enabled", False):
            curr_gray = image_to_gray_array(img)
            if changed and self._last_kept_gray is not None and self._last_kept_gray.shape == curr_gray.shape:
                diff_res = compute_tile_ssim_diff(
                    self._last_kept_gray,
                    curr_gray,
                    tile_px=int(self._patch_cfg.get("tile_px", 32)),
                    threshold=float(self._patch_cfg.get("ssim_drop_threshold", 0.95)),
                    c1=float(self._patch_cfg.get("c1", 6.5025)),
                    c2=float(self._patch_cfg.get("c2", 58.5225)),
                    fallback_full_frame_ratio=float(self._patch_cfg.get("fallback_full_frame_ratio", 0.65)),
                    always_keep_corners=tuple(self._patch_cfg.get("always_keep_corners", ("top_left", "bottom_right"))),
                )
                meta["patch_diff"] = diff_res.to_meta()
            self._last_kept_gray = curr_gray
        frame = Frame(
            jpeg=jpeg,
            width=img.width,
            height=img.height,
            t=t,
            display=self.display,
            changed=changed,
            diff=round(score, 2),
            meta=meta,
        )
        self.ring.push(frame)
        if self.on_frame:
            self.on_frame(frame)
        return frame

    def _run(self) -> None:
        period = 1.0 / max(self.fps, 0.1)
        while not self._stop.is_set():
            start = time.monotonic()
            try:
                self.capture_once()
            except Exception as exc:
                self.stats["errors"] += 1
                self.last_error = str(exc)
                # Before the first frame there is no stale observation to act on.
                if self.on_capture_lost is not None and not self._stop.is_set() and self.ring.newest() is not None:
                    self.on_capture_lost()
                    break
            elapsed = time.monotonic() - start
            self._stop.wait(max(0.0, period - elapsed))

    def start(self) -> "Capturer":
        if self._thread is None:
            self._thread = threading.Thread(target=self._run, name="freefall-capture", daemon=True)
            self._thread.start()
        return self

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=2.0)
            self._thread = None
