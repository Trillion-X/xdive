"""V46-tl550: DurableSettingsGuard regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import json
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "durable_settings_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_durable_settings", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


dsg = _load_mod()


def test_v46_tl550_single_surface_and_non_wiping_persistence(tmp_path: Path) -> None:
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

    store_file = tmp_path / "settings.json"
    guard = dsg.DurableSettingsGuard(store_file)

    # Single-tab layout with registered options passes
    ok = guard.validate_surface_layout(
        tabs=["settings"],
        option_keys=["talk_mode", "voice_output_enabled", "theme"],
    )
    assert ok["ok"] is True

    # Multiple tabs fail closed
    with pytest.raises(dsg.SettingsDurabilityError) as exc_tabs:
        guard.validate_surface_layout(tabs=["general", "advanced"], option_keys=["theme"])
    assert exc_tabs.value.code == "multiple_tabs_blocked"

    # Extra unregistered options fail closed
    with pytest.raises(dsg.SettingsDurabilityError) as exc_opt:
        guard.validate_surface_layout(tabs=["settings"], option_keys=["theme", "experimental_flag_99"])
    assert exc_opt.value.code == "extra_option_blocked"

    # Save customizations atomically and reload cleanly
    guard.update({"talk_mode": "hold_to_talk", "theme": "dark"})
    guard.update({"preferred_input_device": "headset-mic-1"})
    reloaded = dsg.DurableSettingsGuard(store_file)
    assert reloaded.read_all()["talk_mode"] == "hold_to_talk"
    assert reloaded.read_all()["theme"] == "dark"
    assert reloaded.read_all()["preferred_input_device"] == "headset-mic-1"

    # Silent wipe / partial overwrite dropping saved keys fails closed
    with pytest.raises(dsg.SettingsDurabilityError) as exc_wipe:
        reloaded.replace_all({"theme": "light"})
    assert exc_wipe.value.code == "silent_wipe_blocked"

    # Corrupt primary payload recovers from last valid snapshot instead of wiping to defaults
    corrupted = json.loads(store_file.read_text(encoding="utf-8"))
    corrupted["values"]["talk_mode"] = "corrupted_value"
    store_file.write_text(json.dumps(corrupted), encoding="utf-8")

    recovered = dsg.DurableSettingsGuard(store_file)
    assert recovered.read_all()["talk_mode"] == "hold_to_talk"
    assert recovered.read_all()["theme"] == "dark"


def test_v46_tl550_durable_settings_sub_1ms_benchmark() -> None:
    guard = dsg.DurableSettingsGuard()
    guard.update({"talk_mode": "per_press", "theme": "dark"}, persist=False)

    for _ in range(100):
        guard.validate_surface_layout(tabs=["settings"], option_keys=["talk_mode", "theme"])
        guard.read_all()

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        guard.validate_surface_layout(tabs=["settings"], option_keys=["talk_mode", "theme"])
        vals = guard.read_all()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert vals["talk_mode"] == "per_press"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl550 durable_settings_guard 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
