"""V46-tl535: ProgressChecklistTabRouter regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "progress_checklist_tab.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_progress_tab", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


pct = _load_mod()


def test_v46_tl535_progress_tab_isolation_and_circle_counts(tmp_path: Path) -> None:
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
    ):
        assert banned not in src

    store_file = tmp_path / "progress.json"
    router = pct.ProgressChecklistTabRouter(store_file)

    # Mounting inside History fails closed
    with pytest.raises(pct.ProgressChecklistTabError) as exc_hist:
        router.validate_tab_placement(tab_id="history")
    assert exc_hist.value.code == "forbidden_tab_mount"

    # Workspace validation rejects circle in History
    with pytest.raises(pct.ProgressChecklistTabError) as exc_ws:
        router.validate_workspace_tabs(
            {
                "history": ["event_stream", "progress_checklist_circle"],
                "progress": [],
            }
        )
    assert exc_ws.value.code == "forbidden_tab_mount"

    # Workspace validation passes when circle is strictly in its own Progress tab
    ok_ws = router.validate_workspace_tabs(
        {
            "history": ["event_stream"],
            "progress": ["progress_checklist_circle"],
        }
    )
    assert ok_ws["ok"] is True
    assert ok_ws["dedicated_tab_id"] == "progress"

    # Populate 249 steps with 117 done -> exact "117 of 249 steps" circle summary
    for i in range(249):
        router.add_step(
            step_id=f"step-{i:03d}",
            title=f"Checklist step {i}",
            status="done" if i < 117 else "todo",
            actor_kind="human" if i % 2 == 0 else "agent",
            persist=False,
        )
    router.save()

    summary = router.get_progress_tab_view()
    assert summary["tab_id"] == "progress"
    assert summary["completed_steps"] == 117
    assert summary["total_steps"] == 249
    assert summary["circle_label"] == "117 of 249 steps"

    # Incremental O(1) update moves count to 118 of 249 steps
    router.set_step_status(step_id="step-200", status="done", actor_kind="agent")
    assert router.get_progress_tab_view()["circle_label"] == "118 of 249 steps"

    # Reload from disk preserves exact circle counts
    reloaded = pct.ProgressChecklistTabRouter(store_file)
    assert reloaded.get_progress_tab_view()["circle_label"] == "118 of 249 steps"
    assert reloaded.get_progress_tab_view()["completed_steps"] == 118


def test_v46_tl535_progress_tab_sub_1ms_benchmark() -> None:
    router = pct.ProgressChecklistTabRouter()
    for i in range(249):
        router.add_step(
            step_id=f"s-{i:03d}",
            title=f"Step {i}",
            status="done" if i < 117 else "todo",
            persist=False,
        )

    for _ in range(100):
        router.validate_tab_placement(tab_id="progress")
        router.get_progress_tab_view()

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        router.validate_tab_placement(tab_id="progress")
        view = router.get_progress_tab_view()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert view["circle_label"] == "117 of 249 steps"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl535 progress_checklist_tab 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
