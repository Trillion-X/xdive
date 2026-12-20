"""V75-C tests & 100-press fixture benchmark: agent-desktop style AX ref press under
V12 known-click path, with global coordinate clicks strictly excluded."""

from __future__ import annotations

import statistics
import sys
from types import SimpleNamespace
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
VOICE_TURN_PARENT = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
if str(VOICE_TURN_PARENT) not in sys.path:
    sys.path.insert(0, str(VOICE_TURN_PARENT))

from voice_turn.server import known_click  # noqa: E402


def _fixture_table() -> SimpleNamespace:
    return SimpleNamespace(
        elements={
            1: {"title": "Deploy", "role": "AXButton", "enabled": True, "x": 100, "y": 200, "ref": "axref:deploy"},
            2: {"title": "Save", "role": "AXButton", "enabled": True, "x": 200, "y": 200, "ref": "axref:save-1"},
            3: {"title": "Save", "role": "AXButton", "enabled": True, "x": 300, "y": 200, "ref": "axref:save-2"},
            4: {"title": "Delete", "role": "AXButton", "enabled": False, "x": 400, "y": 200, "ref": "axref:delete"},
            5: {"title": "Orphan", "role": "AXButton", "enabled": True, "x": 500, "y": 200, "ref": None},
            6: {"title": "Notes", "role": "AXTextArea", "enabled": True, "x": 600, "y": 200, "ref": "axref:notes"},
            7: {"title": "Archive", "role": "AXMenuItem", "enabled": True, "x": 700, "y": 200, "ref": "axref:archive"},
        }
    )


def test_v75c_ax_ref_press_excludes_global_coordinate_clicks() -> None:
    policy = known_click.load_known_click_policy()
    assert policy["allow_global_coordinate_click"] is False
    assert policy["method"] == "ax_ref_press"
    assert policy["v12_known_click_budget_ms"] == 16.0

    table = _fixture_table()
    pressed_refs: list[object] = []

    # 1. Unique enabled button -> pressed directly via AX ref, zero global coords
    r1 = known_click.known_ref_press("click Deploy", table, ax_press_fn=lambda ref: (pressed_refs.append(ref) or True))
    assert r1.pressed is True
    assert r1.element_id == 1
    assert r1.reason == "ok"
    assert r1.used_global_coords is False
    assert r1.within_budget is True
    assert pressed_refs == ["axref:deploy"]

    # 2. Direct ref syntax (#7 / ref:7)
    r_ref = known_click.known_ref_press("press #7", table, ax_press_fn=lambda ref: (pressed_refs.append(ref) or True))
    assert r_ref.pressed is True
    assert r_ref.element_id == 7
    assert pressed_refs[-1] == "axref:archive"

    # 3. Ambiguous label ("Save" matches #2 and #3) -> refuses to guess, escalates
    r_amb = known_click.known_ref_press("click Save", table, ax_press_fn=lambda ref: True)
    assert r_amb.pressed is False
    assert r_amb.reason == "ambiguous"
    assert r_amb.used_global_coords is False

    # 4. Disabled button -> refused
    r_dis = known_click.known_ref_press("click Delete", table, ax_press_fn=lambda ref: True)
    assert r_dis.pressed is False
    assert r_dis.reason == "disabled"
    assert r_dis.used_global_coords is False

    # 5. Element with (x, y) coords but ref=None -> fails closed (NEVER falls back to coordinate click!)
    r_no_ref = known_click.known_ref_press("click Orphan", table, ax_press_fn=lambda ref: True)
    assert r_no_ref.pressed is False
    assert r_no_ref.reason == "missing_ref"
    assert r_no_ref.used_global_coords is False

    # 6. Non-pressable role -> refused
    r_role = known_click.known_ref_press("click Notes", table, ax_press_fn=lambda ref: True)
    assert r_role.pressed is False
    assert r_role.reason == "role_not_pressable"

    # 7. Attempting to enable global coordinate fallback raises fail-closed error
    with pytest.raises(known_click.GlobalCoordinateClickExcludedError):
        known_click.known_ref_press("click Deploy", table, ax_press_fn=lambda ref: True, allow_coordinate_fallback=True)


def test_v75c_benchmark_100_fixture_ax_ref_presses_under_v12_budget() -> None:
    table = SimpleNamespace(
        elements={
            i: {"title": f"Action {i}", "role": "AXButton", "enabled": True, "x": i * 10, "y": 50, "ref": f"axref:{i}"}
            for i in range(1, 101)
        }
    )
    latencies_ms: list[float] = []
    pressed_count = 0
    for i in range(1, 101):
        res = known_click.known_ref_press(f"click Action {i}", table, ax_press_fn=lambda ref: True)
        assert res.pressed is True
        assert res.used_global_coords is False
        assert res.within_budget is True
        pressed_count += 1
        latencies_ms.append(res.elapsed_ms)

    latencies_ms.sort()
    p50 = statistics.median(latencies_ms)
    p95 = latencies_ms[int(0.95 * (len(latencies_ms) - 1))]
    p99 = latencies_ms[int(0.99 * (len(latencies_ms) - 1))]
    print(
        f"\n[V75-C BENCH 100 AX ref presses under V12 known-click] "
        f"pressed={pressed_count}/100 global_coord_clicks=0 p50={p50:.4f}ms p95={p95:.4f}ms p99={p99:.4f}ms (budget<=16.0ms)"
    )
    assert pressed_count == 100
    assert p99 < 1.0  # beats both 16 ms V12 budget and 1 ms direct-request rule!
