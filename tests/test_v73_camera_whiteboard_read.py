"""V73 1b/1e: Physical whiteboard and room photo camera read source regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import json
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "capture-the-screen"
    / "do-work"
    / "capture_the_screen"
    / "camera_read_source.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v73_camera_read_source", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


crs = _load_mod()


def _make_whiteboard_frame(w: int, h: int, boxes: list[tuple[int, int, int, int]]) -> bytes:
    buf = bytearray([235] * (w * h))
    for x0, y0, x1, y1 in boxes:
        for y in range(y0, y1):
            for x in range(x0, x1):
                buf[y * w + x] = 35
    return bytes(buf)


def test_v73_camera_whiteboard_and_room_photo_read_source(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("apple", "iphone", "logitech", "claude", "codex", "jibran", "brian", "freefall"):
        assert banned not in src

    wb = crs.CameraReadSource(
        source_id="cam-src:office-whiteboard",
        source_kind="whiteboard_frame",
        camera_id="camera:desk-wide",
    )
    quad = [(0.08, 0.10), (0.92, 0.12), (0.90, 0.88), (0.10, 0.86)]
    frame1 = _make_whiteboard_frame(64, 48, [(6, 6, 16, 12), (34, 24, 50, 32)])

    # 1. Missing perspective quad for whiteboard fails closed
    with pytest.raises(ValueError):
        wb.read_frame(pixels=frame1, width=64, height=48, quad=None)

    # 2. Non-convex bow-tie quad fails closed
    with pytest.raises(ValueError):
        wb.read_frame(
            pixels=frame1,
            width=64,
            height=48,
            quad=[(0.1, 0.1), (0.9, 0.9), (0.9, 0.1), (0.1, 0.9)],
        )

    # 3. Valid whiteboard frame extracts 2 distinct ink regions & writes .made-from.json SHA-256 provenance
    snap = tmp_path / "wb_snapshot.json"
    r1 = wb.read_frame(pixels=frame1, width=64, height=48, quad=quad, snapshot_out=snap)
    assert r1["cached_unchanged"] is False
    assert r1["region_count"] == 2
    assert r1["quad"]["valid"] is True
    assert snap.is_file()
    prov = Path(r1["provenance_path"])
    assert prov.is_file()
    assert len(json.loads(prov.read_text(encoding="utf-8"))["frame_sha256"]) == 64

    # 4. Decide-once: identical frame returns cached result without re-extracting
    r2 = wb.read_frame(pixels=frame1, width=64, height=48, quad=quad)
    assert r2["cached_unchanged"] is True
    assert r2["frame_delta"] == 0.0

    # 5. New ink added triggers fresh extraction (3 regions)
    frame2 = _make_whiteboard_frame(64, 48, [(6, 6, 16, 12), (34, 24, 50, 32), (8, 30, 22, 42)])
    r3 = wb.read_frame(pixels=frame2, width=64, height=48, quad=quad)
    assert r3["cached_unchanged"] is False
    assert r3["region_count"] == 3

    # 6. Room photo source works without requiring quad bounds
    room_cam = crs.CameraReadSource(
        source_id="cam-src:living-room",
        source_kind="room_photo",
        camera_id="camera:room-overview",
    )
    rp = room_cam.read_frame(pixels=frame1, width=64, height=48)
    assert rp["source_kind"] == "room_photo"
    assert rp["region_count"] == 2


def test_v73_camera_whiteboard_sub_1ms_benchmark() -> None:
    wb = crs.CameraReadSource(
        source_id="cam-src:bench",
        source_kind="whiteboard_frame",
        camera_id="camera:bench",
    )
    quad = [(0.05, 0.05), (0.95, 0.05), (0.95, 0.95), (0.05, 0.95)]
    frame = _make_whiteboard_frame(48, 32, [(4, 4, 14, 10), (24, 16, 40, 24)])

    # Prime once so decide-once steady-state check is benchmarked, plus measure fresh-extract separately
    fresh_ms: list[float] = []
    for i in range(100):
        wb_fresh = crs.CameraReadSource(
            source_id="cam-src:bench",
            source_kind="whiteboard_frame",
            camera_id="camera:bench",
        )
        t0 = time.perf_counter()
        out = wb_fresh.read_frame(pixels=frame, width=48, height=32, quad=quad)
        fresh_ms.append((time.perf_counter() - t0) * 1000.0)
        assert out["region_count"] == 2

    wb.read_frame(pixels=frame, width=48, height=32, quad=quad)
    cached_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        out = wb.read_frame(pixels=frame, width=48, height=32, quad=quad)
        cached_ms.append((time.perf_counter() - t0) * 1000.0)
        assert out["cached_unchanged"] is True

    fresh_ms.sort()
    cached_ms.sort()
    print(
        f"\n[V73-1b/1e benchmark] fresh(100): p50={fresh_ms[50]:.4f}ms p99={fresh_ms[99]:.4f}ms | "
        f"decide-once-cached(1000): p50={cached_ms[500]:.4f}ms p99={cached_ms[990]:.4f}ms"
    )
    assert cached_ms[500] < 1.0
    assert cached_ms[990] < 1.0
    assert fresh_ms[50] < 1.0
