"""V46-tl653: CtaFunnelPlanner regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "cta_funnel_planner.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_cta_funnel_planner", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


cfp = _load_mod()


def test_v46_tl653_audience_funnel_cta_slots_and_product_placement() -> None:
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
        "youtube",
        "iphone",
    ):
        assert banned not in src

    planner = cfp.CtaFunnelPlanner()
    audience = {
        "primary_audience": "Club tennis players stuck at 3.5 NTRP",
        "pain_or_desire": "Consistent topspin forehand without framing shots",
        "awareness_level": "solution_aware",
    }

    # 1. Bottom-of-funnel brief with start, middle, end, and woven CTAs + product placement passes
    ok = planner.enforce_brief(
        piece_id="vid-bof-01",
        duration_sec=120.0,
        audience=audience,
        funnel_stage="bottom_of_funnel",
        content_format="direct_response",
        cta_placements=[
            {"slot": "start", "at_sec": 12.0, "text": "Grab the drill checklist below", "hard_sales": False},
            {
                "slot": "woven",
                "at_sec": 35.0,
                "text": "Notice how the tracker marks contact height",
                "hard_sales": False,
            },
            {"slot": "middle", "at_sec": 62.0, "text": "Try the 7-day forehand sprint", "hard_sales": True},
            {"slot": "end", "at_sec": 108.0, "text": "Start your trial from the link", "hard_sales": True},
        ],
        product_placements=[
            {"product": "motion-sensor-clip", "style": "visual_in_hand", "at_sec": 28.0, "organic_integration": True},
            {"product": "swing-analyzer-app", "style": "screen_demo", "at_sec": 74.0, "organic_integration": True},
        ],
        made_by={"actor_id": "actor:strategist-1", "actor_kind": "agent"},
    )
    assert ok["passed"] is True
    assert len(ok["cta_markers"]) == 4
    assert len(ok["product_placements"]) == 2
    assert len(ok["receipt_sha256"]) == 64

    # 2. Missing audience or required CTA slots fails closed
    with pytest.raises(cfp.CtaFunnelViolationError) as exc_miss:
        planner.enforce_brief(
            piece_id="vid-bof-02",
            duration_sec=100.0,
            audience={"primary_audience": "", "pain_or_desire": "better serve", "awareness_level": "unknown_lvl"},
            funnel_stage="bottom_of_funnel",
            cta_placements=[{"slot": "end", "at_sec": 90.0, "text": "Subscribe"}],
        )
    codes = {v["code"] for v in exc_miss.value.violations}
    assert "missing_audience_field" in codes
    assert "unknown_awareness_level" in codes
    assert "missing_required_cta_slot" in codes

    # 3. CTA inside protected opening hook window or hard sales CTA in top-of-funnel entertainment fails closed
    with pytest.raises(cfp.CtaFunnelViolationError) as exc_bad:
        planner.enforce_brief(
            piece_id="vid-tof-01",
            duration_sec=90.0,
            audience=audience,
            funnel_stage="top_of_funnel",
            content_format="entertainment",
            cta_placements=[
                {"slot": "woven", "at_sec": 1.5, "text": "Buy now!", "hard_sales": True},
                {"slot": "end", "at_sec": 82.0, "text": "Watch part two next", "hard_sales": False},
            ],
            product_placements=[
                {"product": "racket-grip", "style": "visual_in_hand", "at_sec": 40.0, "organic_integration": False},
            ],
        )
    bad_codes = {v["code"] for v in exc_bad.value.violations}
    assert "cta_inside_hook_window" in bad_codes
    assert "hard_sales_cta_disallowed" in bad_codes
    assert "invalid_product_placement" in bad_codes


def test_v46_tl653_sub_1ms_benchmark() -> None:
    planner = cfp.CtaFunnelPlanner()
    kwargs = dict(
        piece_id="bench-vid",
        duration_sec=120.0,
        audience={
            "primary_audience": "Founders shipping daily video",
            "pain_or_desire": "Turn raw clips into tight stories fast",
            "awareness_level": "problem_aware",
        },
        funnel_stage="mid_of_funnel",
        content_format="educational",
        cta_placements=[
            {"slot": "woven", "at_sec": 24.0, "text": "We keep every cut as a recipe"},
            {"slot": "middle", "at_sec": 60.0, "text": "See the workflow breakdown"},
            {"slot": "end", "at_sec": 108.0, "text": "Try the checklist next"},
        ],
        product_placements=[
            {"product": "recipe-timeline", "style": "screen_demo", "at_sec": 45.0, "organic_integration": True},
        ],
    )
    for _ in range(20):
        planner.evaluate_brief(**kwargs)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = planner.evaluate_brief(**kwargs)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl653 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
