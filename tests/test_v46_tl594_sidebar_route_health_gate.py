"""V46-tl594: SidebarRouteHealthGate regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "sidebar_route_health_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_sidebar_route_health", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


srh = _load_mod()


def _healthy_routes() -> list[dict]:
    names = (
        "do_this_now",
        "media",
        "files",
        "review",
        "teleprompter",
        "progress",
        "history",
        "settings",
        "account",
    )
    return [
        {
            "route_id": name,
            "handler_id": f"screen:{name}",
            "opens": True,
            "uses_shared_session": True,
            "starts_oauth_flow": False,
            "empty_state_label": f"Nothing in {name} yet",
        }
        for name in names
    ]


def test_v46_tl594_sidebar_route_health_and_error_elimination() -> None:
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

    gate = srh.SidebarRouteHealthGate()
    res = gate.register_route_table(_healthy_routes())
    assert res["ok"] is True
    assert res["route_count"] == 9

    # Empty collection renders clean typed empty_state instead of "could not load"
    empty = gate.open_route("media", items=[])
    assert empty["ok"] is True
    assert empty["state"] == "empty_state"
    assert "could not load" not in empty["message"].casefold()

    # Dead sidebar item fails closed
    broken = _healthy_routes()
    broken[3]["opens"] = False
    with pytest.raises(srh.SidebarRouteHealthError) as exc_dead:
        gate.register_route_table(broken)
    assert exc_dead.value.code == "dead_sidebar_item"

    # Per-tab OAuth flow fails closed
    oauth_routes = _healthy_routes()
    oauth_routes[4]["starts_oauth_flow"] = True
    with pytest.raises(srh.SidebarRouteHealthError) as exc_oauth:
        gate.register_route_table(oauth_routes)
    assert exc_oauth.value.code == "per_tab_oauth_forbidden"

    # Banned error tokens ("temporarily_unavailable" / "could not load") fail closed
    with pytest.raises(srh.SidebarRouteHealthError) as exc_tmp:
        gate.open_route("files", upstream_error="error=temporarily_unavailable")
    assert exc_tmp.value.code == "banned_error_surface"

    with pytest.raises(srh.SidebarRouteHealthError) as exc_load:
        gate.open_route("history", upstream_error="Could not load timeline")
    assert exc_load.value.code == "banned_error_surface"


def test_v46_tl594_sidebar_route_health_sub_1ms_benchmark() -> None:
    gate = srh.SidebarRouteHealthGate()
    gate.register_route_table(_healthy_routes())
    route_names = ("media", "files", "review", "teleprompter", "progress", "history", "settings", "account")

    for _ in range(100):
        gate.open_route("media", items=[])

    samples_ms: list[float] = []
    for i in range(1000):
        rid = route_names[i % len(route_names)]
        t0 = time.perf_counter()
        out = gate.open_route(rid, items=[])
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert out["ok"] is True and out["state"] == "empty_state"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl594 sidebar_route_health_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
