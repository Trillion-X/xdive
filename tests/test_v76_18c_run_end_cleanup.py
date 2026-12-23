"""V76-18c: End-of-run cleanup with start-vs-end app snapshot check + 10-task benchmark.

Measures across 10 tasks:
1. Leftover held inputs (keys + mouse buttons) after end_of_run_cleanup() -> 0/10.
2. Leftover owned child processes after end_of_run_cleanup() -> 0/10.
3. Apps changed from start snapshot (added, removed, frontmost changed) accurately
   detected and 0/10 unexpected drift on clean runs.
"""

from __future__ import annotations

import asyncio
import subprocess
import sys
from types import SimpleNamespace
from typing import Any

from xdive.act.executor import AppSnapshot, Executor, snapshot_running_apps
from xdive.act.quartz import DryRunBackend


def _cmd(verb: str, **args: Any) -> SimpleNamespace:
    return SimpleNamespace(verb=verb, args=args, raw=verb, summary=lambda: verb, reason="bench")


def _fake_frame():
    return SimpleNamespace(
        width=1440,
        height=900,
        origin_x=0.0,
        origin_y=0.0,
        scale=1.0,
        frame_w=1440,
        frame_h=900,
        screen_w=1440,
        screen_h=900,
    )


def run_10_task_cleanup_benchmark() -> dict[str, Any]:
    total_leftover_held = 0
    total_leftover_owned = 0
    total_apps_changed = 0
    total_terminated_owned = 0
    total_released_events = 0

    for i in range(1, 11):
        backend = DryRunBackend()
        ex = Executor(backend, live=False)
        # Capture real macOS running-app snapshot (read-only, non-intrusive)
        ex.begin_run(snapshot_running_apps)

        # Simulate realistic run leaving held modifiers/mouse and an owned background worker process
        async def _do_work(i=i, ex=ex):
            await ex.execute(_cmd("hold", key="shift"), None)
            if i % 2 == 0:
                await ex.execute(_cmd("hold", key="cmd"), None)
            if i % 3 == 0:
                await ex.execute(_cmd("hold", key="mouse", x=100, y=100), None)

        asyncio.run(_do_work())
        owned = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        ex.register_owned_process(owned)

        report = ex.end_of_run_cleanup(terminate_timeout_s=1.0)
        total_leftover_held += report.leftover_held_count
        total_leftover_owned += len(report.leftover_owned_pids)
        total_apps_changed += report.apps_changed_count
        total_terminated_owned += len(report.terminated_pids)
        total_released_events += len(report.released_events)

    return {
        "tasks_total": 10,
        "released_events_total": total_released_events,
        "terminated_owned_pids_total": total_terminated_owned,
        "leftover_held_inputs": total_leftover_held,
        "leftover_owned_pids": total_leftover_owned,
        "apps_changed_from_start": total_apps_changed,
    }


def test_v76_18c_10_task_end_of_run_cleanup_zero_leftovers():
    report = run_10_task_cleanup_benchmark()
    assert report["tasks_total"] == 10
    assert report["released_events_total"] >= 15
    assert report["terminated_owned_pids_total"] == 10
    assert report["leftover_held_inputs"] == 0
    assert report["leftover_owned_pids"] == 0
    assert report["apps_changed_from_start"] == 0


def test_v76_18c_detects_added_removed_and_frontmost_app_drift():
    snaps = iter(
        [
            AppSnapshot(("com.apple.Notes", "com.apple.Safari"), "com.apple.Notes"),
            AppSnapshot(("com.apple.Notes", "com.apple.Terminal"), "com.apple.Terminal"),
        ]
    )
    ex = Executor(DryRunBackend(), live=False)
    ex.begin_run(lambda: next(snaps))
    report = ex.end_of_run_cleanup()
    assert report.clean is False
    assert report.added_apps == ["com.apple.Terminal"]
    assert report.removed_apps == ["com.apple.Safari"]
    assert report.frontmost_changed is True
    assert report.start_frontmost == "com.apple.Notes"
    assert report.end_frontmost == "com.apple.Terminal"
    assert report.apps_changed_count == 3
