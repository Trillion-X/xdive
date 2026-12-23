"""V75-B taste-skill rule diff & gap-only merger: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "skill_rule_gap_merger.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75b_skill_rule_gap_merger", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


srm = _load_mod()


def test_v75b_taste_skill_rule_gap_merger_dedup_and_guards(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "leonxlnx",
        "jakubkrehel",
        "elayadesign",
        "atharvsinh",
        "mobbin",
        "21st",
        "construct",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "taste-gap-merge.json"
    merger = srm.SkillRuleGapMerger(store_file)

    # Non-permissive source fails closed
    with pytest.raises(srm.RuleGapMergeError) as exc_lic:
        merger.compare_source(
            {
                "source_id": "gpl-design-pack",
                "spdx_licence": "GPL-3.0-only",
                "rules": [{"signature": "layout.grid_8pt", "summary": "8pt grid"}],
            }
        )
    assert exc_lic.value.code == "non_permissive_source"

    # Contradicting a locked owner baseline rule fails closed
    with pytest.raises(srm.RuleGapMergeError) as exc_conf:
        merger.compare_source(
            {
                "source_id": "bad-override",
                "spdx_licence": "MIT",
                "rules": [
                    {
                        "signature": "onboarding.no_product_tours_inline_help_first",
                        "contradicts_baseline": True,
                        "summary": "Force 8-step blocking modal tour",
                    }
                ],
            }
        )
    assert exc_conf.value.code == "conflicting_rule_directive"

    # Merge all 4 MIT candidate sources: merges ONLY the 5 unique gaps and skips all 4 duplicates
    report = merger.merge_all_policy_sources()
    assert report["sources_evaluated"] == 4
    assert report["baseline_count"] == 6
    assert report["merged_gap_count"] == 5
    assert report["duplicates_skipped_count"] == 4
    assert merger.has_rule("typography.optical_scale_and_tabular_numerals") is True
    assert merger.has_rule("surfaces.concentric_nested_border_radius") is True
    assert merger.has_rule("motion.interruptible_spring_press_detent") is True
    assert merger.has_rule("states.four_density_matrix_empty_sparse_dense_error") is True
    assert merger.has_rule("a11y.hit_target_min_44px_and_focus_ring_contrast") is True

    # Running a second pass is idempotent (0 newly merged)
    second = merger.merge_all_policy_sources()
    assert second["newly_merged_count"] == 0
    assert second["merged_gap_count"] == 5

    reloaded = srm.SkillRuleGapMerger(store_file)
    assert reloaded.digest == merger.digest
    assert reloaded.has_rule("a11y.hit_target_min_44px_and_focus_ring_contrast") is True


def test_v75b_taste_skill_rule_gap_merger_sub_1ms_benchmark() -> None:
    merger = srm.SkillRuleGapMerger()
    merger.merge_all_policy_sources(persist=False)
    sample_source = merger.policy["candidate_sources"][0]

    for _ in range(100):
        merger.compare_source(sample_source)
        merger.has_rule("surfaces.concentric_nested_border_radius")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        diff = merger.compare_source(sample_source)
        present = merger.has_rule("surfaces.concentric_nested_border_radius")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert diff["duplicate_count"] == 3 and present is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-B skill_rule_gap_merger 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
