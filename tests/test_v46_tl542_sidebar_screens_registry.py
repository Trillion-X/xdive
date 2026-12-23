"""V46-tl542: SidebarScreensRegistry regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "sidebar_screens_registry.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_sidebar_screens", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ssr = _load_mod()


def test_v46_tl542_sidebar_screens_restored_and_account_pinned(tmp_path: Path) -> None:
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

    store_file = tmp_path / "sidebar.json"
    reg = ssr.SidebarScreensRegistry(store_file)

    simple = reg.get_sidebar("simple", actor_kind="human")
    assert "account" in simple["screen_ids"]
    assert "settings" in simple["screen_ids"]
    assert "review" in simple["screen_ids"]
    assert "teleprompter" in simple["screen_ids"]
    assert "progress" in simple["screen_ids"]
    assert "history" in simple["screen_ids"]
    assert simple["pinned_present"] == ("account", "settings")

    # Audit passes when all required screens including account are rendered
    audit_ok = reg.audit_rendered_sidebar("simple", list(simple["screen_ids"]))
    assert audit_ok["ok"] is True

    # Dropping the account item fails closed
    without_account = [s for s in simple["screen_ids"] if s != "account"]
    with pytest.raises(ssr.SidebarScreensError) as exc_acc:
        reg.audit_rendered_sidebar("simple", without_account)
    assert exc_acc.value.code == "pinned_item_missing"
    assert "account" in exc_acc.value.details["missing_pinned"]

    # Dropping a previously missing screen (teleprompter) fails closed
    without_tp = [s for s in simple["screen_ids"] if s != "teleprompter"]
    with pytest.raises(ssr.SidebarScreensError) as exc_req:
        reg.audit_rendered_sidebar("simple", without_tp)
    assert exc_req.value.code == "missing_required_screen"
    assert "teleprompter" in exc_req.value.details["missing_screens"]

    # External URL route fails closed
    with pytest.raises(ssr.SidebarScreensError) as exc_route:
        reg.register_screen(
            {
                "screen_id": "external_jump",
                "label": "External",
                "route": "https://example.invalid/jump",
                "section": "workspace",
                "tier": "standard",
                "order": 85,
            }
        )
    assert exc_route.value.code == "invalid_route"

    # Adding a valid extra screen persists atomically and reloads cleanly
    reg.register_screen(
        {
            "screen_id": "shortcuts",
            "label": "Shortcuts",
            "route": "/shortcuts",
            "section": "workspace",
            "tier": "standard",
            "order": 85,
        }
    )
    reloaded = ssr.SidebarScreensRegistry(store_file)
    assert reloaded.digest == reg.digest
    assert "shortcuts" in reloaded.get_sidebar("standard")["screen_ids"]


def test_v46_tl542_sidebar_screens_sub_1ms_benchmark() -> None:
    reg = ssr.SidebarScreensRegistry()
    expected_ids = list(reg.get_sidebar("simple")["screen_ids"])

    for _ in range(100):
        reg.get_sidebar("simple")
        reg.audit_rendered_sidebar("simple", expected_ids)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        layout = reg.get_sidebar("simple")
        res = reg.audit_rendered_sidebar("simple", expected_ids)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert layout["item_count"] >= 9
        assert res["ok"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl542 sidebar_screens_registry 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
