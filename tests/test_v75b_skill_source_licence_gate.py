"""V75-B external skill source & licence gate (Stageshow MIT): regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "skill_source_licence_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75b_skill_source_licence", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


slg = _load_mod()


def test_v75b_stageshow_source_licence_gate_and_blockers(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "stageshow",
        "benji",
        "taylor",
        "github",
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

    store_file = tmp_path / "skill-licence-ledger.json"
    gate = slg.SkillSourceLicenceGate(store_file)

    # Verified MIT Stageshow skill is authorized for adoption into pull-ui-components-from-design-sources
    ok = gate.authorize_adoption("stageshow")
    assert ok["allowed"] is True
    assert ok["spdx_licence"] == "MIT"
    assert "benjitaylor/skills" in ok["source_url"]
    assert ok["target_owner_skill"] == "pull-ui-components-from-design-sources"

    # Unregistered skill fails closed
    with pytest.raises(slg.SkillLicenceGateError) as exc_unk:
        gate.authorize_adoption("unlisted-skill")
    assert exc_unk.value.code == "unknown_skill"

    # Missing source URL fails closed
    gate.register_skill(
        {
            "skill_id": "no-url-skill",
            "source_url": "",
            "spdx_licence": "MIT",
            "licence_verified": True,
            "target_owner_skill": "pull-ui-components-from-design-sources",
        }
    )
    with pytest.raises(slg.SkillLicenceGateError) as exc_url:
        gate.authorize_adoption("no-url-skill")
    assert exc_url.value.code == "missing_source_url"

    # Unverified licence fails closed
    gate.register_skill(
        {
            "skill_id": "unverified-skill",
            "source_url": "https://example.org/repo",
            "spdx_licence": "MIT",
            "licence_verified": False,
            "target_owner_skill": "pull-ui-components-from-design-sources",
        }
    )
    with pytest.raises(slg.SkillLicenceGateError) as exc_unv:
        gate.authorize_adoption("unverified-skill")
    assert exc_unv.value.code == "unverified_licence"

    # Copyleft / proprietary licence fails closed
    gate.register_skill(
        {
            "skill_id": "gpl-skill",
            "source_url": "https://example.org/gpl-repo",
            "spdx_licence": "AGPL-3.0-only",
            "licence_verified": True,
            "target_owner_skill": "pull-ui-components-from-design-sources",
        }
    )
    with pytest.raises(slg.SkillLicenceGateError) as exc_blk:
        gate.authorize_adoption("gpl-skill")
    assert exc_blk.value.code == "blocked_licence"

    # Missing target owner fails closed
    gate.register_skill(
        {
            "skill_id": "orphan-skill",
            "source_url": "https://example.org/orphan",
            "spdx_licence": "Apache-2.0",
            "licence_verified": True,
            "target_owner_skill": "",
        }
    )
    with pytest.raises(slg.SkillLicenceGateError) as exc_own:
        gate.authorize_adoption("orphan-skill")
    assert exc_own.value.code == "missing_target_owner"

    reloaded = slg.SkillSourceLicenceGate(store_file)
    assert reloaded.digest == gate.digest
    assert reloaded.authorize_adoption("stageshow")["allowed"] is True


def test_v75b_skill_source_licence_gate_sub_1ms_benchmark() -> None:
    gate = slg.SkillSourceLicenceGate()
    for _ in range(100):
        gate.authorize_adoption("stageshow")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = gate.authorize_adoption("stageshow")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["allowed"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-B skill_source_licence_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
