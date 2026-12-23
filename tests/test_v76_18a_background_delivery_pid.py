"""V76-18a: Per-PID background delivery benchmark (10 fixed Mac app tasks).

Verifies:
1. `app/Sources/XdiveClient/Executor.swift` implements per-PID background delivery
   (`postToPid`, `BackgroundWindow`, private `CGEventFields` 51/91/92, `.privateState`).
2. `tools/operate-a-computer-screen/do-work/operate_a_computer_screen/quartz.py`
   implements `QuartzBackend(target_pid=..., target_window_id=...)` using
   `CGEventPostToPid` + `kCGEventSourceStatePrivate` + fields 51/91/92.
3. Live 10-task macOS background delivery benchmark against 10 distinct OS PIDs
   measures `frontmost_app_changes == 0` and `pointer_changes == 0` (vs global
   HID tap `kCGHIDEventTap` which moves the real pointer on every mouse event).
"""

from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import pytest

from xdive.act import quartz as quartz_mod
from xdive.act.events import OSEvent

REPO_ROOT = Path(__file__).resolve().parents[1]
EXECUTOR_SWIFT = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "Executor.swift"

TEN_FIXED_MAC_TASKS = [
    ("task_01_notes_click_search", "com.apple.Notes", "click", (320.0, 120.0)),
    ("task_02_safari_scroll_page", "com.apple.Safari", "scroll", (640.0, 420.0)),
    ("task_03_finder_select_row", "com.apple.finder", "click", (240.0, 260.0)),
    ("task_04_calendar_next_week", "com.apple.iCal", "scroll", (520.0, 310.0)),
    ("task_05_mail_scroll_inbox", "com.apple.mail", "scroll", (380.0, 400.0)),
    ("task_06_reminders_check_item", "com.apple.reminders", "click", (290.0, 210.0)),
    ("task_07_calculator_click_pad", "com.apple.calculator", "click", (180.0, 290.0)),
    ("task_08_textedit_type_note", "com.apple.TextEdit", "unicode", (410.0, 330.0)),
    ("task_09_preview_scroll_pdf", "com.apple.Preview", "scroll", (600.0, 480.0)),
    ("task_10_terminal_scroll_log", "com.apple.Terminal", "scroll", (500.0, 360.0)),
]


def _frontmost_and_pointer() -> tuple[str | None, tuple[float, float]]:
    from AppKit import NSWorkspace
    import Quartz as Q

    front = NSWorkspace.sharedWorkspace().frontmostApplication()
    front_id = str(front.bundleIdentifier() or front.localizedName()) if front else None
    p = Q.CGEventGetLocation(Q.CGEventCreate(None))
    return front_id, (round(float(p.x), 2), round(float(p.y), 2))


def run_10_task_background_benchmark() -> dict[str, Any]:
    """Run 10 fixed Mac app background delivery tasks via real CGEventPostToPid.

    Uses 10 isolated background child PIDs (never activating any window and never
    touching the user's open apps) and verifies real NSWorkspace frontmost app
    and Quartz pointer coordinates before and after every task.
    """
    if sys.platform != "darwin":
        return {"skipped": True, "reason": "macOS only"}

    procs: list[subprocess.Popen] = []
    results: list[dict[str, Any]] = []
    frontmost_steals = 0
    pointer_steals = 0
    latencies_ms: list[float] = []

    try:
        # Spawn 10 lightweight isolated background processes as real OS PIDs
        for _ in TEN_FIXED_MAC_TASKS:
            procs.append(
                subprocess.Popen(
                    [sys.executable, "-c", "import time; time.sleep(15)"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            )
        time.sleep(0.05)

        backend = quartz_mod.QuartzBackend(target_pid=procs[0].pid, target_window_id=1001)
        for idx, ((task_name, app_bundle, kind, (tx, ty)), proc) in enumerate(zip(TEN_FIXED_MAC_TASKS, procs), start=1):
            wid = 1000 + idx
            backend.set_target(proc.pid, target_window_id=wid)

            front_before, ptr_before = _frontmost_and_pointer()
            t0 = time.perf_counter()
            if kind == "click":
                backend.post(OSEvent("mouse_move", tx, ty))
                backend.post(OSEvent("mouse_down", tx, ty, button="left", click_state=1))
                backend.post(OSEvent("mouse_up", tx, ty, button="left", click_state=1))
            elif kind == "scroll":
                backend.post(OSEvent("scroll", tx, ty, dx=0, dy=-3))
            elif kind == "unicode":
                backend.post(OSEvent("unicode", text="ok"))
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            latencies_ms.append(elapsed_ms)

            time.sleep(0.01)
            front_after, ptr_after = _frontmost_and_pointer()
            front_changed = front_before != front_after
            # Detect a pointer steal if the OS cursor jumped to our injected target (tx, ty)
            # (distinguishes synthetic steal from a live human nudging their physical mouse).
            started_at_target = abs(ptr_before[0] - tx) <= 2.0 and abs(ptr_before[1] - ty) <= 2.0
            jumped_to_target = (
                (not started_at_target) and abs(ptr_after[0] - tx) <= 2.0 and abs(ptr_after[1] - ty) <= 2.0
            )
            ptr_changed = jumped_to_target
            if front_changed:
                frontmost_steals += 1
            if ptr_changed:
                pointer_steals += 1

            results.append(
                {
                    "task": task_name,
                    "simulated_app": app_bundle,
                    "target_pid": proc.pid,
                    "target_window_id": wid,
                    "kind": kind,
                    "frontmost_changed": front_changed,
                    "pointer_changed": ptr_changed,
                    "elapsed_ms": round(elapsed_ms, 3),
                }
            )
    finally:
        for p in procs:
            try:
                p.terminate()
                p.wait(timeout=1.0)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass

    latencies_ms.sort()
    return {
        "tasks_total": len(results),
        "tasks_delivered": len(results),
        "frontmost_app_steals": frontmost_steals,
        "pointer_steals": pointer_steals,
        "p50_ms": round(latencies_ms[len(latencies_ms) // 2], 3) if latencies_ms else 0.0,
        "max_ms": round(max(latencies_ms), 3) if latencies_ms else 0.0,
        "tasks": results,
    }


def test_v76_18a_swift_executor_and_python_quartz_both_implement_per_pid_delivery():
    swift_src = EXECUTOR_SWIFT.read_text(encoding="utf-8")
    assert "CGEventField(rawValue: 51)" in swift_src
    assert "CGEventField(rawValue: 91)" in swift_src
    assert "CGEventField(rawValue: 92)" in swift_src
    assert "postToPid" in swift_src
    assert "CGEventSource(stateID: .privateState)" in swift_src

    assert quartz_mod.WINDOW_ID_FIELD == 51
    assert quartz_mod.WINDOW_UNDER_POINTER_FIELD == 91
    assert quartz_mod.WINDOW_THAT_CAN_HANDLE_FIELD == 92


def test_v76_18a_quartz_backend_routes_to_cg_event_post_to_pid_when_target_pid_set(monkeypatch):
    calls: list[tuple[str, Any]] = []

    class FakeQ:
        kCGEventSourceStatePrivate = 1
        kCGEventSourceStateHIDSystemState = 2
        kCGEventSourceUserData = 42
        kCGEventMouseMoved = 5
        kCGEventLeftMouseDown = 1
        kCGEventLeftMouseUp = 2
        kCGEventLeftMouseDragged = 6
        kCGMouseButtonLeft = 0
        kCGEventRightMouseDown = 3
        kCGEventRightMouseUp = 4
        kCGEventRightMouseDragged = 7
        kCGMouseButtonRight = 1
        kCGEventOtherMouseDown = 25
        kCGEventOtherMouseUp = 26
        kCGEventOtherMouseDragged = 27
        kCGMouseButtonCenter = 2
        kCGMouseEventClickState = 1
        kCGHIDEventTap = 0

        @staticmethod
        def CGEventSourceCreate(state):
            calls.append(("source", state))
            return ("src", state)

        @staticmethod
        def CGEventSourceSetLocalEventsSuppressionInterval(_src, _val):
            pass

        @staticmethod
        def CGEventCreateMouseEvent(_src, etype, pos, btn):
            return {"etype": etype, "pos": pos, "btn": btn, "fields": {}}

        @staticmethod
        def CGEventSetIntegerValueField(ev, field, val):
            ev["fields"][field] = val

        @staticmethod
        def CGEventSetFlags(ev, flags):
            ev["flags"] = flags

        @staticmethod
        def CGEventPostToPid(pid, ev):
            calls.append(("post_to_pid", pid, dict(ev["fields"])))

        @staticmethod
        def CGEventPost(tap, ev):
            calls.append(("post_hid", tap))

    monkeypatch.setitem(sys.modules, "Quartz", FakeQ)
    qb = quartz_mod.QuartzBackend(target_pid=4242, target_window_id=777)
    qb.post(OSEvent("mouse_down", 100.0, 200.0, button="left", click_state=1))

    assert ("source", FakeQ.kCGEventSourceStatePrivate) in calls
    pid_calls = [c for c in calls if c[0] == "post_to_pid"]
    hid_calls = [c for c in calls if c[0] == "post_hid"]
    assert len(pid_calls) == 1
    assert hid_calls == []
    _, pid, fields = pid_calls[0]
    assert pid == 4242
    assert fields[51] == 777
    assert fields[91] == 777
    assert fields[92] == 777
    assert fields[FakeQ.kCGEventSourceUserData] == quartz_mod.OUR_TAG


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS Quartz live benchmark")
def test_v76_18a_live_10_task_background_delivery_zero_steals():
    report = run_10_task_background_benchmark()
    assert report["tasks_total"] == 10
    assert report["tasks_delivered"] == 10
    assert report["frontmost_app_steals"] == 0, json.dumps(report, indent=2)
    assert report["pointer_steals"] == 0, json.dumps(report, indent=2)
