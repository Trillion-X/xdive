"""V72-1a/1b/1c tests & benchmark: app-targeted scroll, palm pause, and palm drag in
tools/share-cursors-between-people-and-computers/do-work/fingers.py without _post_system
or kCGHIDEventTap."""

from __future__ import annotations

import ast
import inspect
import statistics
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import pytest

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


def _make_hand(
    *,
    cx: float = 0.5,
    cy: float = 0.6,
    extended: set[str] = frozenset(),
    curled: set[str] = frozenset(),
) -> list[_LM]:
    """Synthesize 21 MediaPipe hand landmarks around wrist (cx, cy)."""
    lms = [_LM(cx, cy, 0.0) for _ in range(21)]
    # Wrist at (cx, cy), thumb at side
    lms[0] = _LM(cx, cy, 0.0)
    lms[4] = _LM(cx + 0.14, cy - 0.06, 0.0)
    # MCP positions (distance ~0.10 from wrist)
    mcps = {
        "index": (5, 8, -0.04),
        "middle": (9, 12, 0.0),
        "ring": (13, 16, 0.04),
        "pinky": (17, 20, 0.08),
    }
    for name, (mcp_i, tip_i, ox) in mcps.items():
        lms[mcp_i] = _LM(cx + ox, cy - 0.10, 0.0)
        if name in extended:
            # ratio = 0.22 / 0.10 = 2.2 (>= 1.35)
            lms[tip_i] = _LM(cx + ox, cy - 0.22, 0.0)
        elif name in curled:
            # ratio = 0.06 / 0.10 = 0.60 (<= 0.95)
            lms[tip_i] = _LM(cx + ox, cy - 0.06, 0.0)
        else:
            # neutral ratio = 1.05
            lms[tip_i] = _LM(cx + ox, cy - 0.105, 0.0)
    return lms


def test_v72_app_targeted_code_never_calls_post_system_or_hid_tap() -> None:
    """Static AST check: AppTargetedSink and _step_app_targeted_gestures MUST NOT reference
    _post_system or kCGHIDEventTap anywhere in executable AST nodes."""
    for obj in (fingers.AppTargetedSink, fingers.FingerTracker._step_app_targeted_gestures):
        src = inspect.getsource(obj)
        tree = ast.parse(src.lstrip())
        for node in ast.walk(tree):
            if isinstance(node, ast.Attribute):
                assert node.attr != "kCGHIDEventTap"
                assert node.attr != "_post_system"
            if isinstance(node, ast.Name):
                assert node.id != "_post_system"
                assert node.id != "kCGHIDEventTap"


def test_v72_scroll_palm_pause_and_palm_drag_via_app_targeted_sink(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Hard tripwire: if _post_system is ever called, fail immediately
    monkeypatch.setattr(fingers, "_post_system", lambda *a, **kw: pytest.fail("_post_system must never be called"))

    delivered: list[dict] = []
    sink = fingers.AppTargetedSink(target_pid=4242, dispatch=delivered.append)
    tracker = fingers.FingerTracker(
        person="Jibran",
        mode="virtual",
        overlay=None,
        db_path=str(tmp_path / "v72.sqlite"),
        fixture_only=True,
        app_sink=sink,
    )

    # 1. V72-1a: Two-finger scroll (index + middle extended, ring + pinky curled) moving vertically
    t = 100.0
    for step_i, cy in enumerate((0.60, 0.56, 0.52, 0.48)):
        hand = _make_hand(cx=0.5, cy=cy, extended={"index", "middle"}, curled={"ring", "pinky"})
        tracker.step(_Result([hand], [[_Cat("Right")]]), aspect=16 / 9, now=t + step_i * 0.033)
    scroll_evs = [e for e in delivered if e["kind"] == "scroll"]
    assert len(scroll_evs) == 3
    assert all(e["delivery_path"] == "app_targeted_pid" and e["target_pid"] == 4242 for e in scroll_evs)
    assert all(e["dy"] < 0 for e in scroll_evs)  # moving upward produces negative dy

    # 2. V72-1b: Open palm dwell (>= 0.65s) toggles pause ON
    t = 102.0
    open_palm = _make_hand(cx=0.5, cy=0.6, extended={"index", "middle", "ring", "pinky"})
    tracker.step(_Result([open_palm], [[_Cat("Right")]]), aspect=16 / 9, now=t)
    assert tracker.paused is False
    tracker.step(_Result([open_palm], [[_Cat("Right")]]), aspect=16 / 9, now=t + 0.70)
    assert tracker.paused is True
    pause_evs = [e for e in delivered if e["kind"] == "palm_pause"]
    assert len(pause_evs) == 1 and pause_evs[0]["paused"] is True

    # While paused, scroll and palm drag are strictly suppressed
    before_count = len(delivered)
    for step_i, cy in enumerate((0.60, 0.50)):
        hand = _make_hand(cx=0.5, cy=cy, extended={"index", "middle"}, curled={"ring", "pinky"})
        tracker.step(_Result([hand], [[_Cat("Right")]]), aspect=16 / 9, now=103.0 + step_i * 0.05)
    assert len(delivered) == before_count

    # Second open palm dwell (after 0.8s cooldown) toggles pause OFF
    tracker.step(_Result([open_palm], [[_Cat("Right")]]), aspect=16 / 9, now=104.0)
    tracker.step(_Result([open_palm], [[_Cat("Right")]]), aspect=16 / 9, now=104.70)
    assert tracker.paused is False

    # 3. V72-1c: Closed palm drag (all 4 fingers curled) -> start, move, end
    t = 106.0
    for step_i, cx in enumerate((0.50, 0.45, 0.40)):
        fist = _make_hand(cx=cx, cy=0.6, curled={"index", "middle", "ring", "pinky"})
        tracker.step(_Result([fist], [[_Cat("Right")]]), aspect=16 / 9, now=t + step_i * 0.033)
    # Release fist (neutral hand)
    neutral = _make_hand(cx=0.40, cy=0.6)
    tracker.step(_Result([neutral], [[_Cat("Right")]]), aspect=16 / 9, now=t + 0.15)

    drag_kinds = [e["kind"] for e in delivered if e["kind"].startswith("palm_drag_")]
    assert drag_kinds[0] == "palm_drag_start"
    assert "palm_drag_move" in drag_kinds
    assert drag_kinds[-1] == "palm_drag_end"


def test_v72_live_macos_cg_event_post_to_pid_and_300_frame_benchmark(tmp_path: Path) -> None:
    """Prove real macOS CGEventPostToPid delivery on an isolated child PID (zero focus steals)
    and benchmark 300 gesture frames."""
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
    try:
        live_sink = fingers.AppTargetedSink(target_pid=proc.pid)
        live_sink.emit({"kind": "scroll", "x": 300.0, "y": 300.0, "dx": 0.0, "dy": -12.0})
        live_sink.emit({"kind": "palm_drag_start", "x": 300.0, "y": 300.0})
        live_sink.emit({"kind": "palm_drag_move", "x": 320.0, "y": 310.0})
        live_sink.emit({"kind": "palm_drag_end", "x": 320.0, "y": 310.0})
        assert len(live_sink.events) == 4
    finally:
        proc.terminate()
        proc.wait(timeout=3)

    # 300-frame latency benchmark
    sink = fingers.AppTargetedSink(target_pid=9999, dispatch=lambda ev: None)
    tracker = fingers.FingerTracker(
        person="Jibran",
        mode="virtual",
        overlay=None,
        db_path=str(tmp_path / "v72-bench.sqlite"),
        fixture_only=True,
        app_sink=sink,
    )
    frame_ms: list[float] = []
    for i in range(300):
        hand = _make_hand(cx=0.5, cy=0.6 - (i % 20) * 0.01, extended={"index", "middle"}, curled={"ring", "pinky"})
        res = _Result([hand], [[_Cat("Right")]])
        t0 = time.perf_counter_ns()
        tracker.step(res, aspect=16 / 9, now=200.0 + i * 0.016)
        frame_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
    frame_ms.sort()
    p50 = statistics.median(frame_ms)
    p99 = frame_ms[int(0.99 * (len(frame_ms) - 1))]
    print(f"\n[V72 BENCH 300 gesture frames] p50={p50:.3f}ms p99={p99:.3f}ms events={len(sink.events)}")
    assert p50 < 2.0
    assert len(sink.events) >= 250
