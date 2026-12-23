"""V46-tl556: AccountLifecycleGate regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "settings" / "do-work" / "account_lifecycle_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_account_lifecycle", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


alg = _load_mod()


def test_v46_tl556_account_lifecycle_reachability_and_store_gates() -> None:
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

    gate = alg.AccountLifecycleGate()
    for vp in ("desktop", "tablet", "phone"):
        receipt = gate.check_viewport(vp)
        assert receipt["ok"] is True
        assert receipt["actions"]["open_settings"]["depth"] == 1
        assert receipt["actions"]["log_out"]["depth"] == 2
        assert receipt["actions"]["delete_account"]["depth"] == 2

    # Hiding delete_account on phone viewport fails closed
    broken_phone = {
        "desktop": gate.policy["canonical_navigation_graph"]["desktop"],
        "tablet": gate.policy["canonical_navigation_graph"]["tablet"],
        "phone": {
            "workspace_home": ["open_settings", "account_screen"],
            "account_screen": ["log_out"],
        },
    }
    with pytest.raises(alg.AccountLifecycleError) as exc_unreach:
        gate.compile_navigation_manifest(
            broken_phone,
            action_capabilities={
                "open_settings": {"in_app_flow": True, "has_confirmation": False},
                "log_out": {"in_app_flow": True, "has_confirmation": False},
                "delete_account": {"in_app_flow": True, "has_confirmation": True},
            },
        )
    assert exc_unreach.value.code == "action_unreachable"
    assert exc_unreach.value.details["viewport"] == "phone"

    # Burying delete_account 3+ taps deep fails closed
    deep_phone = {
        "desktop": gate.policy["canonical_navigation_graph"]["desktop"],
        "tablet": gate.policy["canonical_navigation_graph"]["tablet"],
        "phone": {
            "workspace_home": ["open_settings"],
            "open_settings": ["advanced_menu"],
            "advanced_menu": ["danger_zone", "log_out"],
            "danger_zone": ["delete_account"],
        },
    }
    with pytest.raises(alg.AccountLifecycleError) as exc_deep:
        gate.compile_navigation_manifest(
            deep_phone,
            action_capabilities={
                "open_settings": {"in_app_flow": True, "has_confirmation": False},
                "log_out": {"in_app_flow": True, "has_confirmation": False},
                "delete_account": {"in_app_flow": True, "has_confirmation": True},
            },
        )
    assert exc_deep.value.code == "action_too_deep"

    # External-web-only account deletion fails closed
    with pytest.raises(alg.AccountLifecycleError) as exc_ext:
        gate.compile_navigation_manifest(
            gate.policy["canonical_navigation_graph"],
            action_capabilities={
                "open_settings": {"in_app_flow": True, "has_confirmation": False},
                "log_out": {"in_app_flow": True, "has_confirmation": False},
                "delete_account": {"in_app_flow": False, "has_confirmation": True},
            },
        )
    assert exc_ext.value.code == "external_web_only_forbidden"

    # Missing confirmation for delete_account fails closed
    with pytest.raises(alg.AccountLifecycleError) as exc_conf:
        gate.compile_navigation_manifest(
            gate.policy["canonical_navigation_graph"],
            action_capabilities={
                "open_settings": {"in_app_flow": True, "has_confirmation": False},
                "log_out": {"in_app_flow": True, "has_confirmation": False},
                "delete_account": {"in_app_flow": True, "has_confirmation": False},
            },
        )
    assert exc_conf.value.code == "confirmation_required"


def test_v46_tl556_account_lifecycle_sub_1ms_benchmark() -> None:
    gate = alg.AccountLifecycleGate()
    for _ in range(100):
        gate.check_viewport("phone")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        r_desk = gate.check_viewport("desktop")
        r_phone = gate.check_viewport("phone")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert r_desk["ok"] is True and r_phone["ok"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl556 account_lifecycle_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
