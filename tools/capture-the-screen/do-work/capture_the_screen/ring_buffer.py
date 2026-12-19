"""High-frequency (30-60 Hz) local changed-frame ring buffer and keyframe picker.

Watches fast local frame deltas at 30-60 Hz using cheap grayscale thumbnail
dual-metric change detection (global mean diff + localized peak/area diff) with
zero JPEG encoding on unchanged frames, and selects only the exact changed
keyframes to feed 1-2 FPS duplex cloud models (GPT-Live-1.2 / Gemini Live).
"""

from __future__ import annotations

import math
import threading
from collections import deque
from dataclasses import dataclass, field
from typing import Any

from PIL import Image, ImageChops

from . import _rust_bridge
from .gate import downscale, encode_jpeg
from .policy import (
    ClickRetryPolicy,
    CoordinateMapper,
    NormalizedBox,
    load_capture_policy,
    select_resolution,
)
from .ring import FrameRing
from .types import DisplayGeometry, Frame

PRIORITY_UNCHANGED = -1
PRIORITY_HEARTBEAT = 0
PRIORITY_BASELINE_REVERT = 1
PRIORITY_CHANGE = 2


@dataclass(frozen=True)
class ChangeMetrics:
    """Dual-metric visual change measurement between two local thumbnails."""

    mean_diff: float
    peak_diff: float
    changed_fraction: float
    changed_pixels: int
    changed: bool
    changed_box: NormalizedBox | None = None
    dhash: int = 0
    dhash_hamming: int = 0


def _make_thumb(img: Image.Image, thumb_size: tuple[int, int]) -> Image.Image:
    gray = img if img.mode == "L" else img.convert("L")
    if gray.size == thumb_size:
        return gray
    return gray.resize(thumb_size, Image.Resampling.BILINEAR)


def _threshold_lut(peak_idx: int) -> list[int]:
    return [255 if i >= peak_idx else 0 for i in range(256)]


def measure_change(
    prev_thumb: Image.Image | None,
    curr_thumb: Image.Image,
    *,
    mean_threshold: float = 1.5,
    peak_threshold: float = 18.0,
    min_changed_fraction: float = 0.0005,
    norm_min: float = 0.0,
    norm_max: float = 1000.0,
    lut: list[int] | None = None,
) -> ChangeMetrics:
    """Measure global mean and localized peak/fraction diff between two thumbnails.

    Global mean diff alone misses small localized UI flashes (e.g., a flashing
    digit, badge, or indicator occupying < 1% of the display). Combining mean
    diff with peak + changed-pixel-fraction catches small localized changes
    while rejecting single-pixel jitter.
    """
    tw, th = curr_thumb.size
    total = max(1, tw * th)
    rust_res = _rust_bridge.measure_change_raw(
        prev_thumb.tobytes() if prev_thumb is not None else None,
        curr_thumb.tobytes(),
        tw,
        th,
        mean_threshold=mean_threshold,
        peak_threshold=peak_threshold,
        min_changed_fraction=min_changed_fraction,
        norm_min=norm_min,
        norm_max=norm_max,
    )
    if rust_res is not None:
        box = (
            NormalizedBox(
                x1=rust_res.box_x1,
                y1=rust_res.box_y1,
                x2=rust_res.box_x2,
                y2=rust_res.box_y2,
            )
            if rust_res.has_box
            else None
        )
        return ChangeMetrics(
            mean_diff=rust_res.mean_diff,
            peak_diff=rust_res.peak_diff,
            changed_fraction=rust_res.changed_fraction,
            changed_pixels=int(rust_res.changed_pixels),
            changed=bool(rust_res.changed),
            changed_box=box,
            dhash=int(rust_res.dhash_curr),
            dhash_hamming=int(rust_res.dhash_hamming),
        )
    if prev_thumb is None:
        return ChangeMetrics(
            mean_diff=255.0,
            peak_diff=255.0,
            changed_fraction=1.0,
            changed_pixels=total,
            changed=True,
            changed_box=NormalizedBox(norm_min, norm_min, norm_max, norm_max),
        )

    diff_img = ImageChops.difference(prev_thumb, curr_thumb)
    hist = diff_img.histogram()
    mean_diff = sum(v * c for v, c in enumerate(hist)) / total
    peak_diff = float(max((v for v, c in enumerate(hist) if c > 0), default=0))
    peak_idx = min(255, max(1, int(math.ceil(peak_threshold))))
    changed_pixels = sum(hist[peak_idx:])
    changed_fraction = changed_pixels / total

    changed = (mean_diff >= mean_threshold) or (
        peak_diff >= peak_threshold and changed_fraction >= min_changed_fraction
    )

    changed_box: NormalizedBox | None = None
    if changed:
        table = lut if lut is not None else _threshold_lut(peak_idx)
        bbox = diff_img.point(table).getbbox()
        if bbox is None:
            bbox = diff_img.getbbox() or (0, 0, tw, th)
        left, upper, right, lower = bbox
        span = norm_max - norm_min
        changed_box = NormalizedBox(
            x1=round(norm_min + (left / tw) * span, 2),
            y1=round(norm_min + (upper / th) * span, 2),
            x2=round(norm_min + (right / tw) * span, 2),
            y2=round(norm_min + (lower / th) * span, 2),
        )

    return ChangeMetrics(
        mean_diff=round(mean_diff, 4),
        peak_diff=round(peak_diff, 2),
        changed_fraction=round(changed_fraction, 6),
        changed_pixels=changed_pixels,
        changed=changed,
        changed_box=changed_box,
    )


@dataclass
class BufferedFrame:
    """One frame observed by the local 30-60 Hz ring buffer (lazy JPEG encode)."""

    seq: int
    t: float
    image: Image.Image
    thumb: Image.Image
    metrics: ChangeMetrics
    reason: str
    priority: int
    display: DisplayGeometry | None = None
    resolution_tier: str = "routine"
    meta: dict[str, Any] = field(default_factory=dict)

    def to_frame(
        self,
        *,
        max_edge: int | None = None,
        jpeg_quality: int = 70,
        emitted_t: float | None = None,
    ) -> Frame:
        """Lazily downscale and JPEG-encode this buffered frame into a Frame."""
        img = downscale(self.image, max_edge) if max_edge is not None else self.image
        jpeg = encode_jpeg(img, jpeg_quality)
        meta = dict(self.meta)
        meta.update(
            {
                "captured_t": self.t,
                "ring_seq": self.seq,
                "reason": self.reason,
                "priority": self.priority,
                "resolution_tier": self.resolution_tier,
                "mean_diff": self.metrics.mean_diff,
                "peak_diff": self.metrics.peak_diff,
                "changed_fraction": self.metrics.changed_fraction,
            }
        )
        if self.metrics.changed_box is not None:
            meta["changed_box"] = self.metrics.changed_box.as_tuple()
        if emitted_t is not None:
            meta["emitted_t"] = emitted_t
            meta["dispatch_latency_ms"] = round(max(0.0, (emitted_t - self.t) * 1000.0), 2)
        return Frame(
            jpeg=jpeg,
            width=img.width,
            height=img.height,
            t=self.t,
            seq=self.seq,
            display=self.display,
            changed=self.priority >= PRIORITY_BASELINE_REVERT,
            diff=round(self.metrics.mean_diff, 2),
            meta=meta,
        )


class ChangedFrameRingBuffer:
    """30-60 Hz local changed-frame ring buffer and 1-2 FPS duplex cloud keyframe picker.

    Ingests local frames at 30-60 Hz into a fixed-capacity ring buffer, runs fast
    dual-metric change detection without JPEG-encoding unchanged frames, coalesces
    sub-threshold transition bursts, deprioritizes reverts to an already-seen
    baseline, and serves exact changed keyframes to a 1-2 FPS duplex cloud model.
    """

    def __init__(
        self,
        *,
        sample_hz: float | None = None,
        cloud_fps: float | None = None,
        capacity: int | None = None,
        policy: dict[str, Any] | None = None,
        mean_threshold: float | None = None,
        peak_threshold: float | None = None,
        min_changed_fraction: float | None = None,
        min_event_gap_ms: float | None = None,
        max_coalesce_window_ms: float | None = None,
        baseline_settle_s: float | None = None,
        heartbeat_s: float | None = None,
        max_pending_keyframes: int | None = None,
    ):
        self._policy = policy if policy is not None else load_capture_policy()
        cfg = self._policy["ring_buffer"]
        coord_cfg = self._policy["coordinates"]

        min_hz = float(cfg["min_sample_hz"])
        max_hz = float(cfg["max_sample_hz"])
        chosen_hz = float(cfg["default_sample_hz"] if sample_hz is None else sample_hz)
        if not (min_hz <= chosen_hz <= max_hz):
            raise ValueError(f"sample_hz={chosen_hz} outside supported [{min_hz}, {max_hz}] Hz range")
        self.sample_hz = chosen_hz

        min_cfps = float(cfg["cloud_min_fps"])
        max_cfps = float(cfg["cloud_max_fps"])
        chosen_cfps = float(cfg["cloud_default_fps"] if cloud_fps is None else cloud_fps)
        if not (min_cfps <= chosen_cfps <= max_cfps):
            raise ValueError(f"cloud_fps={chosen_cfps} outside supported [{min_cfps}, {max_cfps}] FPS range")
        self.cloud_fps = chosen_cfps

        self.capacity = int(cfg["capacity_frames"] if capacity is None else capacity)
        if self.capacity < 1:
            raise ValueError(f"capacity must be >= 1, got {self.capacity}")

        tw, th = cfg["thumb_size"]
        self.thumb_size = (int(tw), int(th))
        self.mean_threshold = float(cfg["change_threshold_mean"] if mean_threshold is None else mean_threshold)
        self.peak_threshold = float(cfg["change_threshold_peak"] if peak_threshold is None else peak_threshold)
        self.min_changed_fraction = float(
            cfg["changed_pixel_fraction_min"] if min_changed_fraction is None else min_changed_fraction
        )
        self.min_event_gap_ms = float(cfg["min_event_gap_ms"] if min_event_gap_ms is None else min_event_gap_ms)
        self.max_coalesce_window_ms = float(
            cfg["max_coalesce_window_ms"] if max_coalesce_window_ms is None else max_coalesce_window_ms
        )
        self.baseline_settle_s = float(cfg["baseline_settle_s"] if baseline_settle_s is None else baseline_settle_s)
        self.heartbeat_s = float(cfg["heartbeat_s"] if heartbeat_s is None else heartbeat_s)
        self.max_pending_keyframes = int(
            cfg["max_pending_keyframes"] if max_pending_keyframes is None else max_pending_keyframes
        )
        self._norm_min = float(coord_cfg["norm_min"])
        self._norm_max = float(coord_cfg["norm_max"])
        peak_idx = min(255, max(1, int(math.ceil(self.peak_threshold))))
        self._lut = _threshold_lut(peak_idx)

        self._lock = threading.Lock()
        self._ring: deque[BufferedFrame] = deque(maxlen=self.capacity)
        self._pending: list[BufferedFrame] = []
        self._seq = 0
        self._last_thumb: Image.Image | None = None
        self._baseline_thumb: Image.Image | None = None
        self._steady_since_t: float | None = None
        self._active_burst_start_t: float | None = None
        self._burst_anchor_thumb: Image.Image | None = None
        self._burst_peak_score: tuple[int, float, float] | None = None
        self._last_cloud_emit_t: float | None = None
        self.stats: dict[str, int] = {
            "ingested": 0,
            "changed_events": 0,
            "coalesced": 0,
            "baseline_reverts": 0,
            "heartbeats": 0,
            "keyframes_queued": 0,
            "keyframes_emitted": 0,
            "dropped_keyframes": 0,
        }

    @property
    def sample_period_s(self) -> float:
        return 1.0 / self.sample_hz

    @property
    def cloud_interval_s(self) -> float:
        return 1.0 / self.cloud_fps

    def reset(self) -> None:
        with self._lock:
            self._ring.clear()
            self._pending.clear()
            self._seq = 0
            self._last_thumb = None
            self._baseline_thumb = None
            self._steady_since_t = None
            self._active_burst_start_t = None
            self._burst_anchor_thumb = None
            self._burst_peak_score = None
            self._last_cloud_emit_t = None
            for key in self.stats:
                self.stats[key] = 0

    def _is_same_as_baseline(self, thumb: Image.Image) -> bool:
        if self._baseline_thumb is None:
            return False
        m = measure_change(
            self._baseline_thumb,
            thumb,
            mean_threshold=self.mean_threshold,
            peak_threshold=self.peak_threshold,
            min_changed_fraction=self.min_changed_fraction,
            norm_min=self._norm_min,
            norm_max=self._norm_max,
            lut=self._lut,
        )
        return not m.changed

    def _burst_score(self, entry: BufferedFrame) -> tuple[int, float, float]:
        if self._burst_anchor_thumb is None:
            m = entry.metrics
        else:
            m = measure_change(
                self._burst_anchor_thumb,
                entry.thumb,
                mean_threshold=self.mean_threshold,
                peak_threshold=self.peak_threshold,
                min_changed_fraction=self.min_changed_fraction,
                norm_min=self._norm_min,
                norm_max=self._norm_max,
                lut=self._lut,
            )
        return (m.changed_pixels, m.peak_diff, m.mean_diff)

    def _enqueue_locked(self, entry: BufferedFrame, pre_thumb: Image.Image | None) -> None:
        if entry.priority == PRIORITY_BASELINE_REVERT:
            # Keep only the latest pending baseline revert so idle returns do not pile up.
            for idx in range(len(self._pending) - 1, -1, -1):
                if self._pending[idx].priority == PRIORITY_BASELINE_REVERT:
                    self._pending[idx] = entry
                    self.stats["coalesced"] += 1
                    return

        if (
            self._pending
            and self._pending[-1].priority == entry.priority
            and self._pending[-1].reason != "initial"
            and entry.reason != "initial"
        ):
            prev = self._pending[-1]
            gap_ms = (entry.t - prev.t) * 1000.0
            burst_start = self._active_burst_start_t if self._active_burst_start_t is not None else prev.t
            burst_span_ms = (entry.t - burst_start) * 1000.0
            if 0.0 <= gap_ms < self.min_event_gap_ms and burst_span_ms <= self.max_coalesce_window_ms:
                # Coalesce rapid transition/fade frames into one crisp keyframe by
                # scoring each candidate against the pre-burst anchor thumbnail.
                prev_score = self._burst_peak_score or self._burst_score(prev)
                curr_score = self._burst_score(entry)
                if curr_score >= prev_score:
                    self._pending[-1] = entry
                    self._burst_peak_score = curr_score
                self.stats["coalesced"] += 1
                return

        if len(self._pending) >= self.max_pending_keyframes:
            drop_idx = next(
                (i for i, item in enumerate(self._pending) if item.priority < entry.priority),
                0,
            )
            self._pending.pop(drop_idx)
            self.stats["dropped_keyframes"] += 1

        if entry.reason != "initial":
            self._active_burst_start_t = entry.t
            self._burst_anchor_thumb = pre_thumb
            self._burst_peak_score = self._burst_score(entry)
        self._pending.append(entry)
        self.stats["keyframes_queued"] += 1

    def ingest(
        self,
        img: Image.Image,
        t: float,
        *,
        display: DisplayGeometry | None = None,
        resolution_tier: str = "routine",
        meta: dict[str, Any] | None = None,
    ) -> BufferedFrame:
        """Ingest one local frame captured at 30-60 Hz and update keyframe state."""
        thumb = _make_thumb(img, self.thumb_size)
        extra_meta = dict(meta) if meta else {}

        with self._lock:
            self._seq += 1
            self.stats["ingested"] += 1
            pre_thumb = self._last_thumb
            is_first = pre_thumb is None
            metrics = measure_change(
                pre_thumb,
                thumb,
                mean_threshold=self.mean_threshold,
                peak_threshold=self.peak_threshold,
                min_changed_fraction=self.min_changed_fraction,
                norm_min=self._norm_min,
                norm_max=self._norm_max,
                lut=self._lut,
            )

            if is_first:
                self._last_thumb = thumb
                self._baseline_thumb = thumb
                self._steady_since_t = t
                entry = BufferedFrame(
                    seq=self._seq,
                    t=t,
                    image=img,
                    thumb=thumb,
                    metrics=metrics,
                    reason="initial",
                    priority=PRIORITY_CHANGE,
                    display=display,
                    resolution_tier=resolution_tier,
                    meta=extra_meta,
                )
                self._ring.append(entry)
                self._enqueue_locked(entry, None)
                return entry

            if not metrics.changed:
                if self._steady_since_t is None:
                    self._steady_since_t = t
                elif (t - self._steady_since_t) >= self.baseline_settle_s:
                    self._baseline_thumb = thumb
                entry = BufferedFrame(
                    seq=self._seq,
                    t=t,
                    image=img,
                    thumb=thumb,
                    metrics=metrics,
                    reason="unchanged",
                    priority=PRIORITY_UNCHANGED,
                    display=display,
                    resolution_tier=resolution_tier,
                    meta=extra_meta,
                )
                self._ring.append(entry)
                return entry

            self._last_thumb = thumb
            self._steady_since_t = t
            if self._is_same_as_baseline(thumb):
                reason = "baseline_revert"
                priority = PRIORITY_BASELINE_REVERT
                self.stats["baseline_reverts"] += 1
            else:
                reason = "change"
                priority = PRIORITY_CHANGE
                self.stats["changed_events"] += 1

            entry = BufferedFrame(
                seq=self._seq,
                t=t,
                image=img,
                thumb=thumb,
                metrics=metrics,
                reason=reason,
                priority=priority,
                display=display,
                resolution_tier=resolution_tier,
                meta=extra_meta,
            )
            self._ring.append(entry)
            self._enqueue_locked(entry, pre_thumb)
            return entry

    def recent_frames(self, n: int = 10) -> list[BufferedFrame]:
        """Return up to the last `n` frames from the 30-60 Hz local ring."""
        with self._lock:
            if n <= 0:
                return []
            return list(self._ring)[-n:]

    def pending_count(self) -> int:
        with self._lock:
            return len(self._pending)

    def pending_keyframes(self) -> list[BufferedFrame]:
        """Snapshot pending keyframes ordered by dispatch priority then capture time."""
        with self._lock:
            return sorted(self._pending, key=lambda f: (-f.priority, f.t, f.seq))

    def _pop_best_locked(self) -> BufferedFrame | None:
        if not self._pending:
            return None
        # Highest priority first (novel change before baseline revert), FIFO within priority.
        best_idx = 0
        best = self._pending[0]
        for i in range(1, len(self._pending)):
            cand = self._pending[i]
            if cand.priority > best.priority:
                best_idx = i
                best = cand
        chosen = self._pending.pop(best_idx)
        # Drop any older baseline reverts superseded by a newer novel change keyframe.
        if chosen.priority >= PRIORITY_CHANGE:
            self._pending = [
                item
                for item in self._pending
                if not (item.priority < PRIORITY_CHANGE and item.t <= chosen.t)
            ]
        return chosen

    def _resolve_encode_params(
        self,
        entry: BufferedFrame,
        max_edge: int | None,
        jpeg_quality: int | None,
    ) -> tuple[int, int]:
        spec = select_resolution(entry.resolution_tier, policy=self._policy)
        return (
            spec.max_edge_px if max_edge is None else max_edge,
            spec.jpeg_quality if jpeg_quality is None else jpeg_quality,
        )

    def next_cloud_frame(
        self,
        now: float,
        *,
        encode: bool = True,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
        allow_heartbeat: bool = True,
    ) -> Frame | BufferedFrame | None:
        """Pop the next keyframe due for a 1-2 FPS duplex cloud model at timestamp `now`.

        Returns None when the cloud rate limit (`1 / cloud_fps`) has not elapsed or
        when there is no pending change and no heartbeat is due.
        """
        with self._lock:
            if self._last_cloud_emit_t is not None:
                if (now - self._last_cloud_emit_t) < self.cloud_interval_s - 1e-9:
                    return None

            chosen = self._pop_best_locked()
            if chosen is None:
                if (
                    allow_heartbeat
                    and self._ring
                    and (
                        self._last_cloud_emit_t is None
                        or (now - self._last_cloud_emit_t) >= self.heartbeat_s - 1e-9
                    )
                ):
                    newest = self._ring[-1]
                    chosen = BufferedFrame(
                        seq=newest.seq,
                        t=newest.t,
                        image=newest.image,
                        thumb=newest.thumb,
                        metrics=newest.metrics,
                        reason="heartbeat",
                        priority=PRIORITY_HEARTBEAT,
                        display=newest.display,
                        resolution_tier=newest.resolution_tier,
                        meta=dict(newest.meta),
                    )
                    self.stats["heartbeats"] += 1
                else:
                    return None

            self._last_cloud_emit_t = now
            self.stats["keyframes_emitted"] += 1

        if not encode:
            return chosen
        edge, quality = self._resolve_encode_params(chosen, max_edge, jpeg_quality)
        return chosen.to_frame(max_edge=edge, jpeg_quality=quality, emitted_t=now)

    def drain_keyframes(
        self,
        max_items: int | None = None,
        *,
        encode: bool = False,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
    ) -> list[BufferedFrame] | list[Frame]:
        """Drain queued keyframes in priority-FIFO order without cloud FPS pacing."""
        picked: list[BufferedFrame] = []
        with self._lock:
            limit = len(self._pending) if max_items is None else max(0, max_items)
            while len(picked) < limit:
                item = self._pop_best_locked()
                if item is None:
                    break
                picked.append(item)
                self.stats["keyframes_emitted"] += 1

        if not encode:
            return picked
        frames: list[Frame] = []
        for item in picked:
            edge, quality = self._resolve_encode_params(item, max_edge, jpeg_quality)
            frames.append(item.to_frame(max_edge=edge, jpeg_quality=quality))
        return frames

    def push_due_to_ring(
        self,
        ring: FrameRing,
        now: float,
        *,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
        allow_heartbeat: bool = True,
    ) -> Frame | None:
        """Emit the next due cloud keyframe and push it into an existing FrameRing."""
        frame = self.next_cloud_frame(
            now,
            encode=True,
            max_edge=max_edge,
            jpeg_quality=jpeg_quality,
            allow_heartbeat=allow_heartbeat,
        )
        if isinstance(frame, Frame):
            ring.push(frame)
            return frame
        return None


class DuplexFrameBridge:
    """Canonical bridge connecting 30-60 Hz local capture to 1-2 FPS duplex Live sessions."""

    def __init__(
        self,
        *,
        sample_hz: float | None = None,
        cloud_fps: float | None = None,
        capacity: int | None = None,
        policy: dict[str, Any] | None = None,
        ring: FrameRing | None = None,
        resolution_mode: str = "routine",
        **ring_kwargs: Any,
    ):
        self.policy = policy if policy is not None else load_capture_policy()
        self.buffer = ChangedFrameRingBuffer(
            sample_hz=sample_hz,
            cloud_fps=cloud_fps,
            capacity=capacity,
            policy=self.policy,
            **ring_kwargs,
        )
        self.ring = ring
        self.coordinates = CoordinateMapper(policy=self.policy)
        self.click_retry = ClickRetryPolicy(policy=self.policy)
        self._resolution = select_resolution(resolution_mode, policy=self.policy)

    @property
    def resolution(self) -> Any:
        return self._resolution

    @property
    def sample_hz(self) -> float:
        return self.buffer.sample_hz

    @property
    def cloud_fps(self) -> float:
        return self.buffer.cloud_fps

    @property
    def stats(self) -> dict[str, int]:
        return self.buffer.stats

    def set_resolution(
        self,
        mode: str | None = None,
        *,
        task: str | None = None,
        annotate: bool = False,
        detail: bool = False,
        retry_attempt: int = 0,
    ) -> Any:
        self._resolution = select_resolution(
            mode,
            task=task,
            annotate=annotate,
            detail=detail,
            retry_attempt=retry_attempt,
            policy=self.policy,
        )
        return self._resolution

    def decide_click_retry(
        self,
        failed_attempt: int,
        failure_reason: str = "no_screen_change",
        *,
        current_mode: str | None = None,
    ) -> Any:
        decision = self.click_retry.decide(
            failed_attempt,
            failure_reason,
            current_mode=current_mode or self._resolution.tier,
        )
        if decision.should_retry:
            self._resolution = decision.resolution
        return decision

    def ingest(
        self,
        img: Image.Image,
        t: float,
        *,
        display: DisplayGeometry | None = None,
        resolution_tier: str | None = None,
        meta: dict[str, Any] | None = None,
    ) -> BufferedFrame:
        return self.buffer.ingest(
            img,
            t,
            display=display,
            resolution_tier=resolution_tier or self._resolution.tier,
            meta=meta,
        )

    def next_duplex_frame(
        self,
        now: float,
        *,
        encode: bool = True,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
        allow_heartbeat: bool = True,
    ) -> Frame | BufferedFrame | None:
        if self.ring is not None and encode:
            return self.buffer.push_due_to_ring(
                self.ring,
                now,
                max_edge=max_edge,
                jpeg_quality=jpeg_quality,
                allow_heartbeat=allow_heartbeat,
            )
        return self.buffer.next_cloud_frame(
            now,
            encode=encode,
            max_edge=max_edge,
            jpeg_quality=jpeg_quality,
            allow_heartbeat=allow_heartbeat,
        )

    async def send_due_to_live(
        self,
        backend: Any,
        now: float,
        *,
        note: str = "",
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
        allow_heartbeat: bool = True,
    ) -> Frame | None:
        frame = self.next_duplex_frame(
            now,
            encode=True,
            max_edge=max_edge,
            jpeg_quality=jpeg_quality,
            allow_heartbeat=allow_heartbeat,
        )
        if frame is None:
            return None
        sent = await backend.send_frame(frame, note)
        return frame if sent else None

    def pending_count(self) -> int:
        return self.buffer.pending_count()

    def recent_frames(self, n: int = 10) -> list[BufferedFrame]:
        return self.buffer.recent_frames(n)

    def drain_keyframes(
        self,
        max_items: int | None = None,
        *,
        encode: bool = False,
        max_edge: int | None = None,
        jpeg_quality: int | None = None,
    ) -> list[Any]:
        return self.buffer.drain_keyframes(
            max_items=max_items,
            encode=encode,
            max_edge=max_edge,
            jpeg_quality=jpeg_quality,
        )

    def reset(self) -> None:
        self.buffer.reset()
