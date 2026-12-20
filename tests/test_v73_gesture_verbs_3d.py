"""V73 2g tests & 200-frame benchmark: 3D hand cursor verbs (point, target, path, volume)
declared as open BUDAG DATA rows in read-data/settings.json and evaluated in fingers.py."""

from __future__ import annotations

import math
import statistics
import sys
import time
from dataclasses import dataclass
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
CURSOR_DO_WORK = XDIVE_ROOT / "tools" / "share-cursors-between-people-and-computers" / "do-work"
if str(CURSOR_DO_WORK) not in sys.path:
    sys.path.insert(0, str(CURSOR_DO_WORK))

import fingers  # noqa: E402


@dataclass
class _LM:
    x: float
    y: float
    z: float = 0.0


@dataclass
class _Cat:
    category_name: str


@dataclass
class _Result:
    hand_landmarks: list
    handedness: list


def _point_hand(cx: float = 0.5, cy: float = 0.6, cz: float = -0.1, tip_dz: float = -0.15) -> list[_LM]:
    lms = [_LM(cx, cy, cz) for _ in range(21)]
    lms[0] = _LM(cx, cy, cz)
    lms[4] = _LM(cx + 0.14, cy - 0.06, cz)
    # Index extended, middle/ring/pinky curled
    lms[5] = _LM(cx - 0.03, cy - 0.10, cz)
    lms[8] = _LM(cx - 0.03, cy - 0.24, cz + tip_dz)  # ratio 2.4
    for mcp_i, tip_i, ox in ((9, 12, 0.0), (13, 16, 0.04), (17, 20, 0.08)):
        lms[mcp_i] = _LM(cx + ox, cy - 0.10, cz)
        lms[tip_i] = _LM(cx + ox, cy - 0.07, cz)  # curled (0.7)
    return lms


def test_v73_verbs_3d_exist_as_data_rows_in_settings() -> None:
    rows_3d = fingers.load_3d_verb_rows()
    verbs = {r["verb"] for r in rows_3d}
    assert verbs == {"point", "target", "path", "volume"}
    for r in rows_3d:
        assert r["id"].startswith("verb:3d:")
        assert r["description"]


def test_v73_200_frame_3d_verb_accuracy_and_latency_benchmark(tmp_path: Path) -> None:
    tracker = fingers.FingerTracker(
        person="Jibran",
        mode="virtual",
        overlay=None,
        db_path=str(tmp_path / "v73.sqlite"),
        fixture_only=True,
    )

    frame_ms: list[float] = []
    point_hits = 0
    target_hits = 0
    path_hits = 0
    volume_hits = 0

    # 50 frames: point (3D ray with unit direction vector)
    t = 10.0
    for i in range(50):
        hand = _point_hand(cx=0.3 + i * 0.008, cy=0.6, cz=-0.1, tip_dz=-0.12)
        t0 = time.perf_counter_ns()
        tracker.step(_Result([hand], [[_Cat("Right")]]), aspect=16 / 9, now=t + i * 0.02)
        frame_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        pts = [e for e in tracker.last_3d_verbs if e["verb"] == "point"]
        if pts:
            d = pts[0]["direction"]
            norm = math.sqrt(d[0] ** 2 + d[1] ** 2 + d[2] ** 2)
            assert abs(norm - 1.0) < 1e-4
            point_hits += 1

    # 50 frames: target (dwell steady at one 3D point for >= 0.35s -> locked_by='dwell')
    t = 20.0
    steady = _point_hand(cx=0.5, cy=0.55, cz=-0.2, tip_dz=-0.10)
    for i in range(50):
        t0 = time.perf_counter_ns()
        tracker.step(_Result([steady], [[_Cat("Right")]]), aspect=16 / 9, now=t + i * 0.02)
        frame_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        tgts = [e for e in tracker.last_3d_verbs if e["verb"] == "target"]
        if tgts:
            target_hits += 1

    # 50 frames: path (continuous 3D polyline sweep across x, y, z)
    t = 30.0
    max_path_len = 0.0
    max_path_pts = 0
    for i in range(50):
        sweep = _point_hand(cx=0.2 + i * 0.012, cy=0.7 - i * 0.005, cz=-0.05 - i * 0.004)
        t0 = time.perf_counter_ns()
        tracker.step(_Result([sweep], [[_Cat("Right")]]), aspect=16 / 9, now=t + i * 0.02)
        frame_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        paths = [e for e in tracker.last_3d_verbs if e["verb"] == "path"]
        if paths:
            path_hits += 1
            max_path_len = max(max_path_len, paths[0]["length_3d"])
            max_path_pts = max(max_path_pts, paths[0]["point_count"])

    # 50 frames: volume (two hands spanning a 3D bounding box)
    t = 40.0
    for i in range(50):
        left = _point_hand(cx=0.75, cy=0.70, cz=-0.05, tip_dz=-0.05)
        right = _point_hand(cx=0.25, cy=0.40, cz=-0.25, tip_dz=-0.10)
        t0 = time.perf_counter_ns()
        tracker.step(_Result([left, right], [[_Cat("Left")], [_Cat("Right")]]), aspect=16 / 9, now=t + i * 0.02)
        frame_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        vols = [e for e in tracker.last_3d_verbs if e["verb"] == "volume"]
        if vols:
            assert vols[0]["volume_units"] > 0.0
            assert len(vols[0]["extent"]) == 3
            volume_hits += 1

    frame_ms.sort()
    p50 = statistics.median(frame_ms)
    p99 = frame_ms[int(0.99 * (len(frame_ms) - 1))]
    print(
        f"\n[V73 BENCH 200 3D-verb frames] point={point_hits}/50 target={target_hits}/50 "
        f"path={path_hits}/50 (pts={max_path_pts}, len3d={max_path_len:.3f}) "
        f"volume={volume_hits}/50 p50={p50:.3f}ms p99={p99:.3f}ms"
    )
    assert point_hits == 50
    assert target_hits >= 30  # dwell locks after 0.35s (frame 18..49)
    assert path_hits >= 48
    assert max_path_len > 0.3
    assert volume_hits == 50
    assert p50 < 2.0
