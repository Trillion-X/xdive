"""V73 1b/1e: Physical whiteboard and room photos as camera read sources for ``capture-the-screen``
and ``read-what-is-on-screen``.

Pure-Python zero-GPU implementation driven by open BUDAG DATA in ``read-data/camera-read-sources.json``:
- Validates perspective quad bounds (convexity & non-zero area).
- Decide-once frame change gate: skips unchanged frames via quantized mean-delta & digest check.
- Deterministic ink/salient-stroke region segmentation producing canonical screen-read element rows.
- Writes SHA-256 ``.made-from.json`` provenance beside saved read snapshots.
"""

from __future__ import annotations

import hashlib
import json
import os
from collections import deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Sequence

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "camera-read-sources.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_camera_read_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


def validate_perspective_quad(quad: Sequence[tuple[float, float]]) -> dict[str, Any]:
    """Verify 4 ordered normalized [0, 1] corners form a positive-area convex quadrilateral."""
    if len(quad) != 4:
        raise ValueError(f"Perspective quad must have exactly 4 corners; got {len(quad)}")
    pts = [(float(x), float(y)) for x, y in quad]
    for x, y in pts:
        if not (0.0 <= x <= 1.0 and 0.0 <= y <= 1.0):
            raise ValueError(f"Quad corner {(x, y)} outside normalized [0, 1] bounds")

    area2 = 0.0
    signs: list[int] = []
    for i in range(4):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % 4]
        x3, y3 = pts[(i + 2) % 4]
        area2 += x1 * y2 - x2 * y1
        cross = (x2 - x1) * (y3 - y2) - (y2 - y1) * (x3 - x2)
        if abs(cross) > 1e-9:
            signs.append(1 if cross > 0 else -1)

    area = abs(area2) * 0.5
    if area < 1e-4:
        raise ValueError("Perspective quad has near-zero area")
    if len(set(signs)) > 1:
        raise ValueError("Perspective quad is non-convex or self-intersecting")

    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    return {
        "valid": True,
        "area_norm": round(area, 6),
        "bbox_norm": [round(min(xs), 4), round(min(ys), 4), round(max(xs), 4), round(max(ys), 4)],
    }


def _extract_ink_regions(
    pixels: bytes,
    width: int,
    height: int,
    *,
    contrast_delta: int,
    min_pixels: int,
    merge_pad: int,
) -> list[dict[str, Any]]:
    """Connected-component bounding boxes of dark-on-light (e.g. whiteboard ink) strokes over 8-bit grayscale."""
    total = width * height
    if total == 0:
        return []
    # Estimate background luminance as the 75th percentile (whiteboard surface is mostly bright).
    hist = [0] * 256
    for v in pixels:
        hist[v] += 1
    acc = 0
    bg_luma = 255
    target_rank = int(total * 0.75)
    for val, cnt in enumerate(hist):
        acc += cnt
        if acc >= target_rank:
            bg_luma = val
            break
    ink_cutoff = max(0, bg_luma - contrast_delta)

    visited = bytearray(total)
    raw_boxes: list[list[int]] = []

    for idx in range(total):
        if visited[idx] or pixels[idx] > ink_cutoff:
            continue
        q: deque[int] = deque([idx])
        visited[idx] = 1
        min_x = max_x = idx % width
        min_y = max_y = idx // width
        count = 0
        while q:
            cur = q.popleft()
            count += 1
            cx = cur % width
            cy = cur // width
            if cx < min_x:
                min_x = cx
            if cx > max_x:
                max_x = cx
            if cy < min_y:
                min_y = cy
            if cy > max_y:
                max_y = cy
            if cx > 0 and not visited[cur - 1] and pixels[cur - 1] <= ink_cutoff:
                visited[cur - 1] = 1
                q.append(cur - 1)
            if cx + 1 < width and not visited[cur + 1] and pixels[cur + 1] <= ink_cutoff:
                visited[cur + 1] = 1
                q.append(cur + 1)
            if cy > 0 and not visited[cur - width] and pixels[cur - width] <= ink_cutoff:
                visited[cur - width] = 1
                q.append(cur - width)
            if cy + 1 < height and not visited[cur + width] and pixels[cur + width] <= ink_cutoff:
                visited[cur + width] = 1
                q.append(cur + width)
        if count >= min_pixels:
            raw_boxes.append([min_x, min_y, max_x + 1, max_y + 1, count])

    # Merge nearby boxes within merge_pad pixels.
    merged: list[list[int]] = []
    for box in sorted(raw_boxes, key=lambda b: (b[1], b[0])):
        joined = False
        for m in merged:
            if (
                box[0] <= m[2] + merge_pad
                and box[2] + merge_pad >= m[0]
                and box[1] <= m[3] + merge_pad
                and box[3] + merge_pad >= m[1]
            ):
                m[0] = min(m[0], box[0])
                m[1] = min(m[1], box[1])
                m[2] = max(m[2], box[2])
                m[3] = max(m[3], box[3])
                m[4] += box[4]
                joined = True
                break
        if not joined:
            merged.append(box)

    regions: list[dict[str, Any]] = []
    for i, (x0, y0, x1, y1, px_count) in enumerate(merged, start=1):
        regions.append(
            {
                "region_id": f"cam-region-{i}",
                "role": "ink_region",
                "x": x0,
                "y": y0,
                "width": x1 - x0,
                "height": y1 - y0,
                "norm_bbox": [
                    round(x0 / float(width), 4),
                    round(y0 / float(height), 4),
                    round(x1 / float(width), 4),
                    round(y1 / float(height), 4),
                ],
                "ink_pixels": px_count,
            }
        )
    return regions


class CameraReadSource:
    """Decide-once camera read source turning whiteboard frames and room photos into structured read rows."""

    def __init__(
        self,
        *,
        source_id: str,
        source_kind: str,
        camera_id: str,
        policy: dict[str, Any] | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_camera_read_policy()
        if source_kind not in self.cfg["source_kinds"]:
            raise ValueError(f"Unsupported source_kind {source_kind!r}")
        self.source_id = str(source_id)
        self.source_kind = str(source_kind)
        self.camera_id = str(camera_id)
        self._kind_cfg = self.cfg["source_kinds"][source_kind]
        self._last_signature: tuple[str, list[float]] | None = None
        self._last_result: dict[str, Any] | None = None

    def _frame_signature(self, pixels: bytes) -> tuple[str, list[float]]:
        bins = int(self.cfg.get("change_hash_bins", 16))
        n = len(pixels)
        digest = hashlib.sha256(pixels).hexdigest()[:16]
        if n == 0:
            return digest, [0.0] * bins
        step = max(1, n // bins)
        means: list[float] = []
        for b in range(bins):
            start = b * step
            end = n if b == bins - 1 else min(n, start + step)
            chunk = pixels[start:end]
            means.append((sum(chunk) / float(len(chunk) * 255.0)) if chunk else 0.0)
        return digest, means

    def read_frame(
        self,
        *,
        pixels: bytes,
        width: int,
        height: int,
        quad: Sequence[tuple[float, float]] | None = None,
        snapshot_out: str | os.PathLike[str] | None = None,
    ) -> dict[str, Any]:
        if len(pixels) != width * height:
            raise ValueError(f"Expected {width * height} 8-bit grayscale bytes, got {len(pixels)}")
        max_dim = int(self.cfg.get("max_frame_dimension_px", 4096))
        if width <= 0 or height <= 0 or width > max_dim or height > max_dim:
            raise ValueError(f"Frame dimensions {(width, height)} outside allowed [1..{max_dim}]")

        quad_info: dict[str, Any] | None = None
        if quad is not None:
            quad_info = validate_perspective_quad(quad)
        elif self._kind_cfg.get("require_quad_bounds", False):
            raise ValueError(f"source_kind={self.source_kind!r} requires a valid 4-corner perspective quad")

        digest, sig_means = self._frame_signature(pixels)
        if self._last_signature is not None and self._last_result is not None:
            prev_digest, prev_means = self._last_signature
            if prev_digest == digest:
                return {**self._last_result, "cached_unchanged": True, "frame_delta": 0.0}
            delta = sum(abs(a - b) for a, b in zip(sig_means, prev_means)) / float(len(sig_means))
            if delta < float(self._kind_cfg["change_delta_threshold"]):
                return {**self._last_result, "cached_unchanged": True, "frame_delta": round(delta, 5)}
        else:
            delta = 1.0

        regions = _extract_ink_regions(
            pixels,
            width,
            height,
            contrast_delta=int(self._kind_cfg["ink_contrast_delta"]),
            min_pixels=int(self._kind_cfg["min_region_pixels"]),
            merge_pad=int(self._kind_cfg["merge_padding_px"]),
        )
        result = {
            "source_id": self.source_id,
            "source_kind": self.source_kind,
            "camera_id": self.camera_id,
            "frame_sha256_short": digest,
            "width": width,
            "height": height,
            "quad": quad_info,
            "region_count": len(regions),
            "regions": regions,
            "cached_unchanged": False,
            "frame_delta": round(delta, 5),
        }

        if snapshot_out is not None:
            out_p = Path(snapshot_out)
            out_p.parent.mkdir(parents=True, exist_ok=True)
            payload = json.dumps(result, indent=2)
            out_p.write_text(payload, encoding="utf-8")
            prov = out_p.with_name(out_p.name + ".made-from.json")
            prov.write_text(
                json.dumps(
                    {
                        "tool": "capture-the-screen/camera_read_source",
                        "source_id": self.source_id,
                        "camera_id": self.camera_id,
                        "frame_sha256": hashlib.sha256(pixels).hexdigest(),
                        "snapshot_sha256": hashlib.sha256(payload.encode("utf-8")).hexdigest(),
                        "created_at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                    },
                    indent=2,
                ),
                encoding="utf-8",
            )
            result["provenance_path"] = str(prov)

        self._last_signature = (digest, sig_means)
        self._last_result = result
        return result
