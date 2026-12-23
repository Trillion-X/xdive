"""V46-tl608: EmbeddedWorkspaceScreensRouter regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "embedded_workspace_screens_router.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_embedded_screens", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


ewr = _load_mod()


def test_v46_tl608_review_teleprompter_progress_inside_workspace() -> None:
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

    router = ewr.EmbeddedWorkspaceScreensRouter()
    for sid in ("review", "teleprompter", "progress"):
        mount = router.resolve_screen(sid)
        assert mount["same_origin"] is True
        assert mount["uses_shared_session"] is True
        assert mount["internal_path"] == f"/{sid}"

    # Separate-site URL for teleprompter fails closed
    with pytest.raises(ewr.EmbeddedScreenError) as exc_ext:
        router.compile_mounts(
            [
                {"screen_id": "review", "target_url": "/review", "uses_shared_session": True},
                {
                    "screen_id": "teleprompter",
                    "target_url": "https://teleprompter.other-site.invalid/run",
                    "uses_shared_session": True,
                },
                {"screen_id": "progress", "target_url": "/progress", "uses_shared_session": True},
            ]
        )
    assert exc_ext.value.code == "external_site_forbidden"

    # Cross-origin iframe for review fails closed
    with pytest.raises(ewr.EmbeddedScreenError) as exc_iframe:
        router.compile_mounts(
            [
                {
                    "screen_id": "review",
                    "target_url": "https://review.other-site.invalid/embed",
                    "mount_mode": "iframe",
                    "uses_shared_session": True,
                },
                {"screen_id": "teleprompter", "target_url": "/teleprompter", "uses_shared_session": True},
                {"screen_id": "progress", "target_url": "/progress", "uses_shared_session": True},
            ]
        )
    assert exc_iframe.value.code == "cross_origin_iframe_forbidden"

    # Missing progress screen fails closed
    with pytest.raises(ewr.EmbeddedScreenError) as exc_miss:
        router.compile_mounts(
            [
                {"screen_id": "review", "target_url": "/review", "uses_shared_session": True},
                {"screen_id": "teleprompter", "target_url": "/teleprompter", "uses_shared_session": True},
            ]
        )
    assert exc_miss.value.code == "missing_embedded_screen"
    assert "progress" in exc_miss.value.details["missing_screens"]


def test_v46_tl608_embedded_screens_sub_1ms_benchmark() -> None:
    router = ewr.EmbeddedWorkspaceScreensRouter()
    screens = ("review", "teleprompter", "progress")

    for _ in range(100):
        router.resolve_screen("review")

    samples_ms: list[float] = []
    for i in range(1000):
        sid = screens[i % 3]
        t0 = time.perf_counter()
        mount = router.resolve_screen(sid)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert mount["same_origin"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl608 embedded_workspace_screens_router 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
