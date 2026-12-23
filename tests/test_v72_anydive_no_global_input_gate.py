"""V72-9 No-Global-Input Gate & AnyDive written rejection: regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "operate-a-computer-screen" / "do-work" / "no_global_input_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_no_global_input_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ngi = _load_mod()


def test_v72_no_global_input_gate_and_anydive_rejection(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "iphone",
        "macos",
        "anydive",
        "jd-opensource",
    ):
        assert banned not in src

    store_file = tmp_path / "no-global-input.json"
    gate = ngi.NoGlobalInputGate(store_file)

    # Recorded AnyDive candidate is formally rejected for live host execution (paper comparison only)
    rec = gate.get_candidate("anydive")
    assert rec["decision"] == "rejected_paper_comparison_only"
    assert rec["host_execution_allowed"] is False
    assert rec["isolation_mode"] == "paper_comparison_only"

    with pytest.raises(ngi.GlobalInputPolicyError) as exc_cand:
        gate.check_candidate_for_host_run("anydive")
    assert exc_cand.value.code == "candidate_rejected_global_input"

    # Window-scoped AX runner passes host check
    ok_cand = gate.check_candidate_for_host_run("window-scoped-ax-runner")
    assert ok_cand["allowed"] is True

    # Live action using global HID keyboard/mouse fails closed on host
    with pytest.raises(ngi.GlobalInputPolicyError) as exc_act:
        gate.check_action(
            isolation_mode="window_scoped_ax_action",
            mechanisms=("global_hid_keyboard",),
        )
    assert exc_act.value.code == "global_input_forbidden"

    # Window-scoped action with no global mechanisms passes
    assert gate.check_action(isolation_mode="window_scoped_ax_action", mechanisms=())["allowed"] is True

    # Virtual display sandbox permits guest-contained testing without host hijack
    assert (
        gate.check_action(
            isolation_mode="virtual_display_sandbox",
            mechanisms=("global_hid_mouse",),
        )["allowed"]
        is True
    )

    # Recording a new candidate that requires global cursor warp forces paper_comparison_only
    forced = gate.record_candidate_verdict(
        candidate_id="global-warper-v1",
        repository="org/global-warper",
        spdx_licence="Apache-2.0",
        required_mechanisms=["global_cursor_warp"],
        isolation_mode="window_scoped_ax_action",
        recorded_at="2026-12-20T16:45:00Z",
        rationale="Requires global cursor warp; blocked on host.",
    )
    assert forced["host_execution_allowed"] is False
    assert forced["decision"] == "rejected_paper_comparison_only"

    reloaded = ngi.NoGlobalInputGate(store_file)
    assert reloaded.digest == gate.digest
    assert reloaded.get_candidate("global-warper-v1")["decision"] == "rejected_paper_comparison_only"


def test_v72_no_global_input_gate_sub_1ms_benchmark() -> None:
    gate = ngi.NoGlobalInputGate()
    for _ in range(100):
        gate.check_action(isolation_mode="window_scoped_ax_action", mechanisms=())
        gate.check_candidate_for_host_run("window-scoped-ax-runner")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        r1 = gate.check_action(isolation_mode="window_scoped_ax_action", mechanisms=())
        r2 = gate.check_candidate_for_host_run("window-scoped-ax-runner")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert r1["allowed"] is True and r2["allowed"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V72-9 no_global_input_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
