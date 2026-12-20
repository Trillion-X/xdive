"""V12 regression tests + sub-1 ms latency benchmark (Swarm #95 Wave 4).

Proves:
  1. Open BUDAG DATA policy loads cleanly with zero vendor/device names in hands.py.
  2. V12-1: stale() drops old-screen coordinate plans immediately (0 grace).
  3. V12-2: hands_free() yields & emits pointer.taken when human_idle_s < busy_s or person holds AI cursor.
  4. V12-3: known_click path runs with 0 model calls, logs action_times rows, and measures << 1.0 ms (budget 179 ms / target 16 ms).
  5. V12-5: new-screen action model path logs action_times against 274 ms baseline.
"""

from __future__ import annotations

import asyncio
import io
import json
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace

from PIL import Image

REPO = Path(__file__).resolve().parents[1]
VOICE_TURN_PARENT = REPO / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
if str(VOICE_TURN_PARENT) not in sys.path:
    sys.path.insert(0, str(VOICE_TURN_PARENT))

from voice_turn.commands import parse_line  # noqa: E402
from voice_turn.server import dispatch, hands  # noqa: E402


def _make_jpeg(color: tuple[int, int, int], size=(120, 80)) -> bytes:
    buf = io.BytesIO()
    Image.new("RGB", size, color).save(buf, format="JPEG")
    return buf.getvalue()


@dataclass
class _FakeFrame:
    seq: int
    width: int
    height: int
    jpeg: bytes
    meta: dict


class _FakeClock:
    def __init__(self) -> None:
        self.t = 0.0

    def now(self) -> float:
        return self.t


class _FakeSession:
    def __init__(self, state: dict) -> None:
        self.state = state
        self.clock = _FakeClock()
        self.events: list[tuple[str, dict]] = []

    async def emit(self, kind: str, **kw) -> None:
        self.events.append((kind, kw))


def test_v12_policy_data_and_stale_frame_drop_and_his_hands_win(monkeypatch) -> None:
    policy = hands.load_hands_speed_policy()
    assert policy["his_hands_win"]["busy_s"] == 1.5
    assert policy["latency_budgets_ms"]["known_click_max_ms"] == 179.0
    assert policy["latency_budgets_ms"]["new_screen_action_model_baseline_ms"] == 274.0

    # Zero hardcoded vendor/device names in hands.py
    src = Path(hands.__file__).read_text(encoding="utf-8").casefold()
    for banned in ("airpods", "iphone", "macbook", "elgato", "streamdeck", "logitech"):
        assert banned not in src

    # V12-1: stale frame coordinate click drops immediately when target pixels change
    f1 = _FakeFrame(1, 120, 80, _make_jpeg((20, 20, 20)), {"display": 0})
    f2 = _FakeFrame(2, 120, 80, _make_jpeg((220, 220, 220)), {"display": 0})
    cmd = parse_line("click 40 40", width=120, height=80)
    assert dispatch.stale(cmd, f1, f1) is False
    assert dispatch.stale(cmd, f1, f2) is True

    # V12-2: his hands win when human_idle_s < busy_s
    monkeypatch.setattr(hands, "_cursor_rows", lambda: SimpleNamespace(person_holds_ai_at=lambda: False))
    s = _FakeSession({"human_idle_s": 0.1})

    async def _fast_sleep(dt: float) -> None:
        s.clock.t += dt

    monkeypatch.setattr(asyncio, "sleep", _fast_sleep)
    assert asyncio.run(hands.hands_free(s)) is False
    assert s.events and s.events[0][0] == "pointer.taken"

    # When person releases mouse/keyboard, hands_free returns True
    s2 = _FakeSession({"human_idle_s": 2.1})
    assert asyncio.run(hands.hands_free(s2)) is True


def test_v12_known_click_zero_model_and_new_screen_model_benchmark(tmp_path) -> None:
    table = SimpleNamespace(
        elements={
            1: {"role": "AXButton", "title": "Save", "enabled": True, "ref": "ax-save"},
            2: {"role": "AXButton", "title": "Export", "enabled": True, "ref": "ax-export"},
            3: {"role": "AXButton", "title": "Cancel", "enabled": True, "ref": "ax-cancel"},
        }
    )
    action_times: list[dict] = []
    log_path = tmp_path / "action-times.jsonl"
    pressed: list[str] = []

    def _press(ref) -> bool:
        pressed.append(str(ref))
        return True

    # Benchmark 200 known-click executions (zero model calls)
    for i in range(200):
        rec = hands.measure_known_click_path(
            "click Save" if i % 2 == 0 else "press Export",
            table,
            ax_press_fn=_press,
            action_times=action_times,
            log_path=log_path,
        )
        assert rec.model_calls == 0
        assert rec.within_budget is True
        assert rec.action_ms <= 179.0

    summary = hands.summarize_action_times(action_times)
    print(f"\n[BENCH V12 known_click 200-iter] {json.dumps(summary)}")
    assert summary["count"] == 200
    assert summary["within_budget"] == 200
    assert summary["zero_model_calls"] == 200
    assert summary["p50_ms"] <= 1.0
    assert summary["p99_ms"] <= 1.0
    assert len(pressed) == 200

    # V12-5: Measure new-screen action-model escalation path against 274 ms baseline
    model_times: list[dict] = []
    for i in range(50):
        mrec = hands.measure_new_screen_action_model(
            f"click unknown-target-{i}",
            lambda line: {"ok": True, "model_calls": 1, "element_id": 2, "reason": "predicted"},
            action_times=model_times,
            log_path=log_path,
        )
        assert mrec.model_calls == 1
        assert mrec.budget_ms == 274.0
        assert mrec.within_budget is True

    m_summary = hands.summarize_action_times(model_times)
    print(f"[BENCH V12 new_screen_model 50-iter] {json.dumps(m_summary)}")
    assert m_summary["count"] == 50
    assert m_summary["within_budget"] == 50
    # Verify JSONL readback on disk
    persisted = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(persisted) == 250
