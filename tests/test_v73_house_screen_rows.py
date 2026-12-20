"""V73 3a/3b/3c: Projector, 32-inch monitor, and TV as display surface rows regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "capture-the-screen"
    / "do-work"
    / "capture_the_screen"
    / "display_surfaces.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v73_display_surfaces", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ds = _load_mod()


def test_v73_house_screen_rows_and_routing(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("apple", "lg", "samsung", "sony", "epson", "claude", "codex", "jibran", "brian", "freefall"):
        assert banned not in src

    state_file = tmp_path / "surfaces.json"
    reg = ds.DisplaySurfaceRegistry(state_path=state_file)

    # 1. Default house screen rows include projector, 32-inch monitor, and TV
    classes = {s.surface_class for s in reg.list_by_room()}
    assert {"projector", "desktop_monitor", "television"}.issubset(classes)

    mon = reg.surfaces["screen:house:monitor-32"]
    assert mon.diagonal_in == 32.0
    assert 130.0 <= mon.ppi <= 145.0
    assert mon.pixels_per_degree > 40.0

    # 2. Task-based deterministic surface selection
    coding = reg.select_best_surface_for_task("coding_and_editing")
    assert coding["selected"]["surface_id"] == "screen:house:monitor-32"
    assert coding["needs_wake"] is False

    proj = reg.select_best_surface_for_task("room_projection")
    assert proj["selected"]["surface_class"] == "projector"
    assert proj["needs_wake"] is True  # projector offline until woken

    tv = reg.select_best_surface_for_task("group_viewing", room="living_room")
    assert tv["selected"]["surface_class"] == "television"

    # 3. State transition & persistence across reload
    reg.set_online("screen:house:projector-main", True)
    reloaded = ds.DisplaySurfaceRegistry(state_path=state_file, load_defaults=False)
    assert reloaded.surfaces["screen:house:projector-main"].online is True
    assert reloaded.select_best_surface_for_task("room_projection")["needs_wake"] is False

    # 4. Invalid surface class refused
    with pytest.raises(ValueError):
        reg.upsert(
            ds.DisplaySurfaceRow(
                surface_id="screen:bad",
                surface_class="hologram_v99",
                label="Bad",
                room="lab",
                host_computer_id="computer:1",
                diagonal_in=24.0,
                width_px=1920,
                height_px=1080,
                refresh_hz=60,
                viewing_distance_m=0.6,
                transport="hdmi",
            )
        )


def test_v73_house_screen_rows_sub_1ms_benchmark() -> None:
    reg = ds.DisplaySurfaceRegistry()
    for _ in range(20):
        reg.select_best_surface_for_task("room_projection")

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        out = reg.select_best_surface_for_task("coding_and_editing")
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert out["selected"] is not None

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V73-3a/3b/3c benchmark] 1000 surface selections: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
