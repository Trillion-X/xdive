"""V46-tl673: EntertainmentOverlayGuard regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "entertainment_overlay_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_entertainment_overlay_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


eog = _load_mod()


def test_v46_tl673_entertainment_blocks_website_and_booking_cards_and_strips_cleanly() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    guard = eog.EntertainmentOverlayGuard()

    # 1. Pure entertainment caption + chapter card passes
    clean_overlays = [
        {
            "overlay_id": "cap-1",
            "kind": "caption",
            "text": "Watch how the ball jumps off the string.",
            "removable": True,
        },
        {"overlay_id": "ch-1", "kind": "chapter_label", "text": "Match Point", "removable": True},
    ]
    ok = guard.enforce_overlays(content_format="entertainment", overlays=clean_overlays)
    assert ok["passed"] is True

    # 2. Website banner + "Book a call" card in entertainment video fails closed
    dirty_overlays = clean_overlays + [
        {
            "overlay_id": "end-sales",
            "kind": "booking_card",
            "text": "Book a call at example.com today",
            "removable": True,
        },
        {
            "overlay_id": "web-lower",
            "kind": "caption",
            "text": "Visit https://example.org for pricing",
            "removable": True,
        },
    ]
    with pytest.raises(eog.ForbiddenOverlayError) as exc1:
        guard.enforce_overlays(content_format="entertainment", overlays=dirty_overlays)
    codes = {v["code"] for v in exc1.value.violations}
    assert "forbidden_entertainment_overlay_kind" in codes
    assert "forbidden_entertainment_overlay_text" in codes

    # 3. Deterministic strip emits remove-overlay recipe ops and passes entertainment check afterwards
    stripped = guard.strip_forbidden_overlays(content_format="entertainment", overlays=dirty_overlays)
    assert stripped["removed_count"] == 2
    assert {op["overlay_id"] for op in stripped["remove_ops"]} == {"end-sales", "web-lower"}
    assert guard.enforce_overlays(content_format="entertainment", overlays=stripped["kept_overlays"])["passed"] is True

    # 4. Non-removable burned-in overlay fails closed even in direct_response
    burned_in = [{"kind": "sales_card", "text": "Book a call", "removable": False}]
    with pytest.raises(eog.ForbiddenOverlayError) as exc2:
        guard.enforce_overlays(content_format="direct_response", overlays=burned_in)
    assert exc2.value.violations[0]["code"] == "non_removable_overlay"

    # 5. Direct-response allows removable booking card
    dr_ok = guard.enforce_overlays(
        content_format="direct_response",
        overlays=[{"overlay_id": "cta-1", "kind": "booking_card", "text": "Book a call", "removable": True}],
    )
    assert dr_ok["passed"] is True


def test_v46_tl673_sub_1ms_benchmark() -> None:
    guard = eog.EntertainmentOverlayGuard()
    overlays = [
        {"overlay_id": "cap-1", "kind": "caption", "text": "Watch this clean rally sequence.", "removable": True},
        {"overlay_id": "cap-2", "kind": "caption", "text": "Slow motion replay at 120fps.", "removable": True},
    ]
    for _ in range(20):
        guard.evaluate_overlays(content_format="entertainment", overlays=overlays)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = guard.evaluate_overlays(content_format="entertainment", overlays=overlays)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl673 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
