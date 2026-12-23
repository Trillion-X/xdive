"""V72-4a: Hardware button as an open DATA input row, with ZERO device/vendor names in code.

Verifies:
1. AST/source audit proves ZERO device/vendor/brand names appear in `hardware_button_router.py`.
2. Every button press, double press, long press, hold_start/hold_end, and debounce transition
   routes purely from `read-data/hardware-buttons.json`.
3. Adding a brand-new hardware button input row at runtime routes immediately with zero code change.
4. 1,000-event dispatch benchmark proves sub-1ms latency (`grade_rule:speed-one-ms-or-less`).
"""

from __future__ import annotations

import re
import statistics
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
VOICE_PY = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
ROUTER_FILE = VOICE_PY / "voice_turn" / "server" / "hardware_button_router.py"
if str(VOICE_PY) not in sys.path:
    sys.path.insert(0, str(VOICE_PY))

from voice_turn.server.hardware_button_router import (  # noqa: E402
    ButtonEvent,
    HardwareButtonRouter,
    load_button_config,
)

FORBIDDEN_DEVICE_NAMES = (
    "oasis",
    "airpods",
    "apple watch",
    "applewatch",
    "iphone",
    "macbook",
    "streamdeck",
    "stream deck",
    "flic",
    "pebble",
    "ring",
    "plaud",
    "limitless",
    "ray-ban",
    "meta glasses",
    "elgato",
    "logitech",
)


def test_v72_4a_zero_device_names_in_router_code():
    src = ROUTER_FILE.read_text(encoding="utf-8").lower()
    hits = [name for name in FORBIDDEN_DEVICE_NAMES if re.search(rf"\b{re.escape(name)}\b", src)]
    assert hits == [], f"Found forbidden hardcoded device/vendor names in router code: {hits}"

    cfg = load_button_config()
    assert len(cfg["input_rows"]) >= 4
    for row in cfg["input_rows"]:
        assert row["input_kind"] == "hardware_button"
        assert row["row_id"].startswith("input:button:")


def test_v72_4a_press_double_press_long_press_hold_debounce_and_dynamic_row():
    dispatched: list[dict] = []
    router = HardwareButtonRouter(on_action=lambda act: dispatched.append(act.to_dict()))

    # 1. Single press on desk-hid-key -> talk_toggle
    a_down = router.handle_event(ButtonEvent("down", ts_ms=1000.0, signal_code="hid_trigger_1"))
    assert a_down.matched is False
    a_up = router.handle_event(ButtonEvent("up", ts_ms=1080.0, signal_code="hid_trigger_1"))
    assert a_up.matched is True
    assert a_up.gesture == "press"
    assert a_up.action == "talk_toggle"

    # 2. Bounce within debounce window (25ms) -> ignored/debounced
    bounce = router.handle_event(ButtonEvent("down", ts_ms=1090.0, signal_code="hid_trigger_1"))
    assert bounce.debounced is True
    assert bounce.matched is False

    # 3. Double press within 300ms window -> pause_resume
    router.handle_event(ButtonEvent("down", ts_ms=1150.0, signal_code="hid_trigger_1"))
    a_dbl = router.handle_event(ButtonEvent("up", ts_ms=1220.0, signal_code="hid_trigger_1"))
    assert a_dbl.matched is True
    assert a_dbl.gesture == "double_press"
    assert a_dbl.action == "pause_resume"

    # 4. Long press (>= 500ms) -> stop_all (kill_switch)
    router.handle_event(ButtonEvent("down", ts_ms=2000.0, signal_code="hid_trigger_1"))
    a_long = router.handle_event(ButtonEvent("up", ts_ms=2600.0, signal_code="hid_trigger_1"))
    assert a_long.matched is True
    assert a_long.gesture == "long_press"
    assert a_long.action == "stop_all"
    assert a_long.target == "kill_switch"

    # 5. Hold start / hold end on wearable-ptt-primary -> ptt_start / ptt_stop
    h_start = router.handle_event(ButtonEvent("down", ts_ms=3000.0, row_id="input:button:wearable-ptt-primary"))
    assert h_start.matched is True
    assert h_start.action == "ptt_start"
    h_end = router.handle_event(ButtonEvent("up", ts_ms=3200.0, row_id="input:button:wearable-ptt-primary"))
    assert h_end.matched is True
    assert h_end.action == "ptt_stop"

    # 6. Register brand-new custom hardware button row dynamically (DATA only, zero code edits)
    router.register_row(
        {
            "row_id": "input:button:custom-foot-pedal",
            "input_kind": "hardware_button",
            "transport_class": "usb_hid_pedal",
            "signal_code": "pedal_left",
            "debounce_ms": 20.0,
            "gestures": {"press": {"action": "mark_moment", "target": "timeline"}},
        }
    )
    custom = router.handle_event(ButtonEvent("press", ts_ms=4000.0, signal_code="pedal_left"))
    assert custom.matched is True
    assert custom.row_id == "input:button:custom-foot-pedal"
    assert custom.action == "mark_moment"
    assert len(dispatched) == 6


def test_v72_4a_1000_event_benchmark():
    router = HardwareButtonRouter()
    samples_ms: list[float] = []
    ts = 10_000.0
    for _i in range(1000):
        ts += 100.0
        t0 = time.perf_counter()
        res = router.handle_event(ButtonEvent("press", ts_ms=ts, signal_code="stem_click"))
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res.matched is True
        assert res.action == "pause_resume"

    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V72-4a BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
