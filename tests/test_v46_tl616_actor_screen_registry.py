"""V46-tl616: ActorScreenRegistry regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "actor_screen_registry.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_actor_screen_registry", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


asr = _load_mod()


def test_v46_tl616_per_actor_per_surface_rows_without_hardcoded_lists(tmp_path: Path) -> None:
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
        "watchos",
        "macos",
    ):
        assert banned not in src

    reg = asr.ActorScreenRegistry()

    # Two different actors customize their own phone & watch screens independently
    reg.set_actor_screens(
        actor_id="actor:user-a",
        actor_kind="person",
        surface_class="phone",
        screens=[
            {"screen_id": "screen:today", "title": "Today", "route": "/thing/today", "visible": True, "order_index": 0},
            {
                "screen_id": "screen:camera",
                "title": "Camera",
                "route": "/thing/camera",
                "visible": True,
                "order_index": 1,
            },
            {
                "screen_id": "screen:archive",
                "title": "Archive",
                "route": "/thing/archive",
                "visible": False,
                "order_index": 2,
            },
        ],
    )
    reg.set_actor_screens(
        actor_id="actor:assistant-b",
        actor_kind="ai",
        surface_class="watch",
        screens=[
            {
                "screen_id": "screen:alerts",
                "title": "Alerts",
                "route": "/thing/alerts",
                "visible": True,
                "order_index": 0,
            },
        ],
    )

    phone_a = reg.get_screens_for_actor(actor_id="actor:user-a", actor_kind="person", surface_class="phone")
    assert phone_a["is_actor_custom_rows"] is True
    assert [s["screen_id"] for s in phone_a["visible_screens"]] == ["screen:today", "screen:camera"]

    # Another actor on phone gets starter rows, not user-a's rows
    phone_c = reg.get_screens_for_actor(actor_id="actor:user-c", actor_kind="person", surface_class="phone")
    assert phone_c["is_actor_custom_rows"] is False
    assert "screen:today" not in [s["screen_id"] for s in phone_c["visible_screens"]]

    # Watch surface limit (max 4 visible) fails closed
    with pytest.raises(asr.ActorScreenRegistryError) as exc_lim:
        reg.set_actor_screens(
            actor_id="actor:user-a",
            actor_kind="person",
            surface_class="watch",
            screens=[
                {
                    "screen_id": f"screen:w{i}",
                    "title": f"W{i}",
                    "route": f"/thing/w{i}",
                    "visible": True,
                    "order_index": i,
                }
                for i in range(5)
            ],
        )
    assert exc_lim.value.code == "screen_limit_exceeded"

    # Unknown surface fails closed
    with pytest.raises(asr.ActorScreenRegistryError) as exc_surf:
        reg.get_screens_for_actor(actor_id="actor:user-a", actor_kind="person", surface_class="toaster")
    assert exc_surf.value.code == "unknown_surface_class"

    # Save & reload preserves every actor's custom rows across surfaces
    out_file = tmp_path / "actor-screens.json"
    reg.save_json(out_file)
    reloaded = asr.ActorScreenRegistry.load_json(out_file)
    watch_b = reloaded.get_screens_for_actor(actor_id="actor:assistant-b", actor_kind="ai", surface_class="watch")
    assert [s["screen_id"] for s in watch_b["visible_screens"]] == ["screen:alerts"]


def test_v46_tl616_actor_screen_registry_sub_1ms_benchmark() -> None:
    reg = asr.ActorScreenRegistry()
    for i in range(50):
        reg.set_actor_screens(
            actor_id=f"actor:u-{i:03d}",
            actor_kind="person" if i % 2 == 0 else "ai",
            surface_class="desktop",
            screens=[
                {
                    "screen_id": f"screen:s{j}",
                    "title": f"S{j}",
                    "route": f"/thing/s{j}",
                    "visible": True,
                    "order_index": j,
                }
                for j in range(6)
            ],
        )

    for j in range(100):
        reg.get_screens_for_actor(actor_id=f"actor:u-{j % 50:03d}", actor_kind="person", surface_class="desktop")

    samples_ms: list[float] = []
    for j in range(1000):
        aid = f"actor:u-{j % 50:03d}"
        t0 = time.perf_counter()
        res = reg.get_screens_for_actor(actor_id=aid, actor_kind="person", surface_class="desktop")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert len(res["visible_screens"]) == 6
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl616 actor_screen_registry 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
