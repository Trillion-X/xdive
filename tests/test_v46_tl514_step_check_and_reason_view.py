"""V46-tl514: Step + active check + reason recorded and projected for in-your-face cards and branded Screen Look rows,
with sub-1 ms projection benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "step_check_view.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_step_check_view", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


scv = _load_mod()


def test_v46_tl514_step_check_reason_and_branded_projection(tmp_path) -> None:
    policy = scv.load_step_check_policy()
    assert "passed" in policy["check_statuses"]
    assert policy["screen_look_tokens"]["badge_by_status"]["passed"] == "status.positive"

    log = scv.StepCheckLog(tmp_path)
    # Invalid check status refused
    with pytest.raises(ValueError):
        log.record(agent="ai:alec", step="click Save", check_name="safety_gate", reason="ok", check_status="bogus")

    r1 = log.record(
        agent="ai:alec",
        step="click Save",
        check_name="pre_action_safety_check",
        check_status="running",
        reason="Saving edits requested by the user",
        point=(640, 360),
    )
    r2 = log.record(
        agent="ai:alec",
        step="click Save",
        check_name="pre_action_safety_check",
        check_status="passed",
        reason="Target element #4 verified enabled in allowed app",
        point=(640, 360),
    )
    assert r1["check_name"] == "pre_action_safety_check"
    assert r2["check_status"] == "passed"

    rows = log.project_branded_screen_rows(agent="ai:alec")
    assert len(rows) == 2
    assert rows[0]["tokens"]["badge"] == "status.info"
    assert rows[1]["tokens"]["badge"] == "status.positive"
    assert "Step: click Save" in rows[1]["summary"]
    assert "Check: pre_action_safety_check (passed)" in rows[1]["summary"]
    assert "Why: Target element #4 verified enabled in allowed app" in rows[1]["summary"]
    assert rows[1]["tokens"]["surface"] == "surface.elevated"


def test_v46_tl514_sub_ms_projection_benchmark(tmp_path) -> None:
    log = scv.StepCheckLog(tmp_path)
    row = log.record(
        agent="ai:alec",
        step="press Export",
        check_name="known_click_ref_check",
        check_status="passed",
        reason="Unique enabled AXButton matched with zero model calls",
        point=(920, 480),
    )
    latencies_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter_ns()
        card = log.project_in_your_face_card(row)
        latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        assert card["tokens"]["badge"] == "status.positive"

    latencies_ms.sort()
    p50 = latencies_ms[500]
    p99 = latencies_ms[990]
    mx = latencies_ms[-1]
    print(f"\n[BENCH V46-tl514 project_in_your_face_card 1000-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 <= 1.0
    assert p99 <= 1.0
