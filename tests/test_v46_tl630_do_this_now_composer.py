"""V46-tl630: DoThisNowComposer regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "proactive-next-step" / "do-work" / "do_this_now_composer.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_do_this_now", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


dtn = _load_mod()


def test_v46_tl630_unified_screen_and_fail_closed_gates(tmp_path: Path) -> None:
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

    store_file = tmp_path / "do_this_now.json"
    composer = dtn.DoThisNowComposer(store_file)

    # Multi-task clutter fails closed
    with pytest.raises(dtn.DoThisNowError) as exc_multi:
        composer.validate_task_batch([{"task_id": "t1"}, {"task_id": "t2"}])
    assert exc_multi.value.code == "multiple_primary_tasks_blocked"

    # Missing script fails closed
    with pytest.raises(dtn.DoThisNowError) as exc_script:
        composer.set_next_task(
            actor_id="actor-1",
            actor_kind="human",
            task_id="task-1",
            headline="Film opener",
            todays_prompts=["Prompt one"],
            script_lines=[],
            camera_target="front-cam-1",
        )
    assert exc_script.value.code == "empty_script"

    # Missing camera target fails closed
    with pytest.raises(dtn.DoThisNowError) as exc_cam:
        composer.set_next_task(
            actor_id="actor-1",
            actor_kind="human",
            task_id="task-1",
            headline="Film opener",
            todays_prompts=["Prompt one"],
            script_lines=["Hook line 1"],
            camera_target="",
        )
    assert exc_cam.value.code == "camera_action_invalid"

    # Valid unified screen joins prompts + script + start-camera action
    screen = composer.set_next_task(
        actor_id="actor-1",
        actor_kind="human",
        task_id="task-today-01",
        headline="Record 30s hook take",
        todays_prompts=["Look directly into lens", "Keep natural pause after line 1"],
        script_lines=["Most people miss this step.", "Here is the exact check."],
        camera_target="desk-cam-1",
    )
    assert screen["slots_present"] == ("todays_prompts", "script", "start_camera_action")
    assert screen["start_camera_action"]["state"] == "ready"
    assert screen["script"]["line_count"] == 2

    # Trigger start camera directly from the screen
    receipt = composer.trigger_start_camera("actor-1")
    assert receipt["ok"] is True
    assert receipt["state"] == "recording"

    # Reload preserves compiled screen and camera state
    reloaded = dtn.DoThisNowComposer(store_file)
    restored = reloaded.get_screen("actor-1")
    assert restored["task_id"] == "task-today-01"
    assert restored["start_camera_action"]["state"] == "recording"
    assert restored["todays_prompts"] == ("Look directly into lens", "Keep natural pause after line 1")


def test_v46_tl630_do_this_now_sub_1ms_benchmark() -> None:
    composer = dtn.DoThisNowComposer()
    composer.set_next_task(
        actor_id="actor-bench",
        actor_kind="human",
        task_id="task-bench",
        headline="Film next clip",
        todays_prompts=["Prompt A", "Prompt B"],
        script_lines=["Line 1", "Line 2", "Line 3"],
        camera_target="cam-primary",
        persist=False,
    )

    for _ in range(100):
        composer.get_screen("actor-bench")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        sc = composer.get_screen("actor-bench")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert sc["screen_id"] == "do_this_now"
        assert len(sc["slots_present"]) == 3
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl630 do_this_now_composer 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
