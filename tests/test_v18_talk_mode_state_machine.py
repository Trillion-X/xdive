"""V18: TalkModeStateMachine regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "talk_mode_state_machine.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v18_talk_mode_sm", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


tm = _load_mod()


def test_v18_three_talk_modes_menu_bar_picker_and_quoted_default(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "macos",
        "freefall",
        "trillion",
        "iphone",
        "airpods",
    ):
        assert banned not in src

    state_file = tmp_path / "talk-mode-state.json"
    sm = tm.TalkModeStateMachine(state_file)

    # Menu bar shows the exact three choices
    choices = sm.menu_bar_choices()
    assert [c["mode_id"] for c in choices] == ["press_once", "hold_to_talk", "per_press"]

    # 1. press_once: toggles open on first press, stays open on release & EOS, closes on second press
    assert sm.handle_event("button_down")["action"] == "open_mic"
    assert sm.handle_event("button_up")["mic_open"] is True
    assert sm.handle_event("end_of_speech")["mic_open"] is True
    r_close = sm.handle_event("button_down")
    assert r_close["action"] == "close_and_commit"
    assert r_close["mic_open"] is False

    # 2. Switch picker to hold_to_talk: next press opens on down and closes on release
    sm.select_mode("hold_to_talk")
    assert sm.handle_event("button_down")["mic_open"] is True
    r_up = sm.handle_event("button_up")
    assert r_up["action"] == "close_and_commit"
    assert r_up["mic_open"] is False

    # 3. Switch picker to per_press: opens on press, stays open on button_up, auto-closes on end_of_speech
    sm.select_mode("per_press")
    assert sm.handle_event("button_down")["mic_open"] is True
    assert sm.handle_event("button_up")["mic_open"] is True
    r_eos = sm.handle_event("end_of_speech")
    assert r_eos["action"] == "close_and_commit"
    assert r_eos["mic_open"] is False

    # Recording a default without quoted words fails closed
    with pytest.raises(tm.TalkModeError) as exc_q:
        sm.record_default_with_quote(mode_id="per_press", quoted_words="", source_ref="row:1")
    assert exc_q.value.code == "missing_quoted_words"

    # Recording default with quoted words persists and reloads cleanly
    row = sm.record_default_with_quote(
        mode_id="per_press",
        quoted_words="default to one turn per press",
        source_ref="row:actor-pref-001",
    )
    assert row["confirmed"] is True
    reloaded = tm.TalkModeStateMachine(state_file)
    assert reloaded.active_mode == "per_press"
    assert reloaded.read_default_row()["quoted_words"] == "default to one turn per press"

    # Unknown mode fails closed
    with pytest.raises(tm.TalkModeError) as exc_mode:
        sm.select_mode("always_hot_mic")
    assert exc_mode.value.code == "unknown_talk_mode"


def test_v18_talk_mode_state_machine_sub_1ms_benchmark() -> None:
    sm = tm.TalkModeStateMachine()
    for _ in range(100):
        sm.select_mode("hold_to_talk", persist=False)
        sm.handle_event("button_down")
        sm.handle_event("button_up")

    modes = ["press_once", "hold_to_talk", "per_press"]
    samples_ms: list[float] = []
    for i in range(1000):
        mode = modes[i % 3]
        t0 = time.perf_counter()
        sm.select_mode(mode, persist=False)
        sm.handle_event("button_down")
        if mode == "hold_to_talk":
            sm.handle_event("button_up")
        elif mode == "per_press":
            sm.handle_event("end_of_speech")
        else:
            sm.handle_event("button_down")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert sm.mic_open is False
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V18 talk_mode_state_machine 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
