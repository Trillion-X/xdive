"""Plan 2 Task T2 tests: Oasis-style 3-state tool policy (`auto | ask | off`),
monotonic spend metering, and DND/availability gating in Rust `action-gate`.
"""

from __future__ import annotations

import asyncio
import ctypes
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
TOOL_DIR = XDIVE_ROOT / "tools" / "check-an-action-before-an-ai-takes-it"
DO_WORK_DIR = TOOL_DIR / "do-work"
RUST_RELEASE_DIR = DO_WORK_DIR / "rust" / "target" / "release"
TOOL_POLICIES_JSON = TOOL_DIR / "read-data" / "tool-policies.json"

if str(DO_WORK_DIR) not in sys.path:
    sys.path.insert(0, str(DO_WORK_DIR))

from check_an_action import (  # noqa: E402
    SafetyGate,
    SpendLedger,
    ToolPolicyDecision,
    ToolPolicyGate,
    evaluate_tool_policy,
)
from check_an_action.gate import _rust_call_json  # noqa: E402
from check_an_action.tool_policy import _evaluate_tool_policy_py  # noqa: E402


def _lib_path() -> Path:
    ext = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
    prefix = "" if sys.platform == "win32" else "lib"
    return RUST_RELEASE_DIR / f"{prefix}action_gate.{ext}"


def _bin_path() -> Path:
    return RUST_RELEASE_DIR / ("action-gate.exe" if sys.platform == "win32" else "action-gate")


def _sample_policy() -> dict:
    return {
        "default_policy": "ask",
        "dnd_states": ["dnd", "lock"],
        "on_dnd": "off",
        "rules": [
            {
                "id": "any-read-auto",
                "actor_pattern": "*",
                "tool_pattern": "*",
                "verb_pattern": "read*",
                "mode": "auto",
                "max_cost_usd_per_call": 0.10,
                "require_not_dnd": False,
                "priority": 100,
            },
            {
                "id": "notify-requires-open",
                "actor_pattern": "*",
                "tool_pattern": "notify_*",
                "verb_pattern": "ping*",
                "mode": "auto",
                "max_cost_usd_per_call": 0.05,
                "require_not_dnd": True,
                "priority": 200,
            },
            {
                "id": "notify-ask-on-dnd",
                "actor_pattern": "vip:*",
                "tool_pattern": "notify_*",
                "verb_pattern": "ping*",
                "mode": "auto",
                "max_cost_usd_per_call": 0.05,
                "require_not_dnd": True,
                "on_dnd": "ask",
                "priority": 250,
            },
            {
                "id": "guest-write-off",
                "actor_pattern": "guest:*",
                "tool_pattern": "*",
                "verb_pattern": "write*",
                "mode": "off",
                "max_cost_usd_per_call": None,
                "require_not_dnd": False,
                "priority": 300,
            },
            {
                "id": "exact-owner-override",
                "actor_pattern": "owner:root",
                "tool_pattern": "vault",
                "verb_pattern": "write_secret",
                "mode": "auto",
                "max_cost_usd_per_call": 0.50,
                "require_not_dnd": False,
                "priority": 400,
            },
        ],
        "budgets": [
            {
                "id": "global-budget",
                "actor_pattern": "*",
                "daily_usd": 10.0,
                "weekly_usd": 40.0,
                "monthly_usd": 100.0,
                "on_exceed": "ask",
                "scope": "global",
            },
            {
                "id": "guest-budget",
                "actor_pattern": "guest:*",
                "daily_usd": 1.0,
                "weekly_usd": 3.0,
                "monthly_usd": 5.0,
                "window_limits": {"hourly": 0.25, "sprint_42": 0.50},
                "on_exceed": "off",
                "scope": "actor",
            },
        ],
    }


def test_zero_tool_taint_and_open_data_schema():
    raw_json = TOOL_POLICIES_JSON.read_text(encoding="utf-8")
    rust_src = (DO_WORK_DIR / "rust" / "src" / "tool_policy.rs").read_text(encoding="utf-8")
    py_src = (DO_WORK_DIR / "check_an_action" / "tool_policy.py").read_text(encoding="utf-8")

    for label, text in [("tool-policies.json", raw_json), ("tool_policy.rs", rust_src), ("tool_policy.py", py_src)]:
        low = text.lower()
        assert "xdive" not in low, f"tool taint 'xdive' found in {label}"
        assert "jibran" not in low, f"personal taint found in {label}"
        assert "brianakhtar" not in low, f"home/user taint found in {label}"

    data = json.loads(raw_json)
    assert data["default_policy"] == "ask"
    assert isinstance(data["rules"], list) and len(data["rules"]) > 0
    assert isinstance(data["budgets"], list) and len(data["budgets"]) > 0
    for r in data["rules"]:
        assert {"actor_pattern", "tool_pattern", "verb_pattern", "mode", "require_not_dnd", "priority"} <= set(r)
        assert r["mode"] in {"auto", "ask", "off"}


def test_release_binaries_have_zero_home_path_leaks():
    home = os.environ.get("HOME", str(Path.home()))
    for artifact in (_lib_path(), _bin_path()):
        assert artifact.is_file(), f"missing compiled release artifact: {artifact}"
        out = subprocess.check_output(["strings", str(artifact)], text=True, errors="ignore")
        leak_count = sum(1 for line in out.splitlines() if home in line)
        assert leak_count == 0, f"found {leak_count} HOME path leaks in {artifact}"


def test_rust_ffi_evaluate_tool_policy_json_direct():
    lib = ctypes.CDLL(str(_lib_path()))
    for sym_name in ("evaluate_tool_policy_json", "action_gate_evaluate_tool_policy_json"):
        fn = getattr(lib, sym_name)
        fn.argtypes = [ctypes.c_char_p]
        fn.restype = ctypes.c_void_p
    lib.action_gate_free_string.argtypes = [ctypes.c_void_p]
    lib.action_gate_free_string.restype = None

    req = {
        "actor": "raccoon:bandit",
        "tool": "pantry_api",
        "verb": "read_inventory",
        "cost_usd": 0.02,
        "availability_state": "open",
        "spent": {"daily": 1.0, "weekly": 2.0, "monthly": 3.0},
    }
    ptr = lib.evaluate_tool_policy_json(json.dumps(req).encode("utf-8"))
    assert ptr
    try:
        parsed = json.loads(ctypes.string_at(ptr).decode("utf-8"))
    finally:
        lib.action_gate_free_string(ptr)

    assert parsed["decision"] == "auto"
    assert parsed["matched_rule_id"] == "safe-read-auto"
    assert set(parsed["budget_remaining"].keys()) == {"daily", "weekly", "monthly"}
    assert parsed["budget_remaining"]["daily"] == pytest.approx(8.98)
    assert parsed["budget_remaining"]["weekly"] == pytest.approx(47.98)
    assert parsed["budget_remaining"]["monthly"] == pytest.approx(146.98)
    assert isinstance(parsed["elapsed_us"], int)
    assert parsed["reason"]


def test_cli_policy_and_sub_10_microsecond_benchmark():
    req = {
        "actor": "actor:alice",
        "tool": "alerts",
        "verb": "notify_desktop",
        "cost_usd": 0.0,
        "availability_state": "dnd",
    }
    ran = subprocess.run(
        [str(_bin_path()), "policy"],
        input=json.dumps(req).encode("utf-8"),
        capture_output=True,
        check=True,
    )
    resp = json.loads(ran.stdout.decode("utf-8"))
    assert resp["decision"] == "off"
    assert resp["matched_rule_id"] == "interruptive-notify-respect-dnd"

    bench = subprocess.run([str(_bin_path()), "bench-policy"], capture_output=True, check=True)
    stats = json.loads(bench.stdout.decode("utf-8"))
    assert stats["ok"] is True
    assert stats["runs"] >= 10_000
    assert stats["avg_us"] < 10.0, f"expected < 10 us avg, got {stats['avg_us']}"
    assert stats["p95_us"] < 10.0, f"expected < 10 us p95, got {stats['p95_us']}"


def test_3state_rules_priority_specificity_and_open_actors():
    pol = _sample_policy()

    # Open actor symmetry: human, ai, script, raccoon all follow identical DATA rules
    for actor in ("human:maya", "ai:planner-9", "script:cron", "raccoon:42"):
        dec = evaluate_tool_policy(actor, "docs_v3", "read_section", cost_usd=0.01, policy=pol)
        assert dec.decision == "auto"
        assert dec.matched_rule_id == "any-read-auto"

    # Unmatched verb uses default_policy ("ask")
    unmatched = evaluate_tool_policy("human:maya", "deployer", "launch_rocket", cost_usd=0.0, policy=pol)
    assert unmatched.decision == "ask"
    assert unmatched.matched_rule_id is None

    # Guest write blocked ("off")
    guest_write = evaluate_tool_policy("guest:sam", "repo", "write_patch", cost_usd=0.0, policy=pol)
    assert guest_write.decision == "off"
    assert guest_write.matched_rule_id == "guest-write-off"

    # High-priority exact match overrides
    owner_write = evaluate_tool_policy("owner:root", "vault", "write_secret", cost_usd=0.25, policy=pol)
    assert owner_write.decision == "auto"
    assert owner_write.matched_rule_id == "exact-owner-override"

    # Specificity tie-break at equal priority + fail-closed unknown mode
    tie_pol = {
        "default_policy": "ask",
        "rules": [
            {
                "id": "broad",
                "actor_pattern": "*",
                "tool_pattern": "*",
                "verb_pattern": "op*",
                "mode": "auto",
                "priority": 50,
            },
            {
                "id": "specific",
                "actor_pattern": "guest:*",
                "tool_pattern": "*",
                "verb_pattern": "op*",
                "mode": "off",
                "priority": 50,
            },
            {
                "id": "malformed-mode",
                "actor_pattern": "weird:*",
                "tool_pattern": "*",
                "verb_pattern": "*",
                "mode": "yolo",
                "priority": 900,
            },
        ],
        "budgets": [],
    }
    assert evaluate_tool_policy("guest:x", "t", "op_run", policy=tie_pol).decision == "off"
    assert evaluate_tool_policy("other:x", "t", "op_run", policy=tie_pol).decision == "auto"
    assert evaluate_tool_policy("weird:x", "t", "op_run", policy=tie_pol).decision == "ask"


def test_dnd_and_lock_availability_gating():
    pol = _sample_policy()

    # Open state allows notify rule
    open_res = evaluate_tool_policy("human:a", "notify_chime", "ping_room", availability_state="open", policy=pol)
    assert open_res.decision == "auto"

    # DND and lock gate `require_not_dnd: true` to "off" by default
    for state in ("dnd", "DND", "lock", "Lock"):
        res = evaluate_tool_policy("human:a", "notify_chime", "ping_room", availability_state=state, policy=pol)
        assert res.decision == "off", state
        assert "require_not_dnd" in res.reason

    # Per-rule `on_dnd: "ask"` override for VIP actors
    vip = evaluate_tool_policy("vip:lead", "notify_chime", "ping_room", availability_state="dnd", policy=pol)
    assert vip.decision == "ask"
    assert vip.matched_rule_id == "notify-ask-on-dnd"

    # Non-DND-gated rule still runs during DND/lock
    read_dnd = evaluate_tool_policy("human:a", "docs", "read_file", availability_state="lock", policy=pol)
    assert read_dnd.decision == "auto"

    # Custom open availability state glob in DATA (zero closed enum)
    custom_pol = dict(pol, dnd_states=["streaming*", "deep_focus"])
    stream_res = evaluate_tool_policy(
        "human:a", "notify_chime", "ping_room", availability_state="streaming_live", policy=custom_pol
    )
    assert stream_res.decision == "off"


def test_per_call_cost_multi_window_and_custom_open_budgets():
    pol = _sample_policy()

    # Per-call cap ($0.10) exceeded -> auto escalates to ask
    over_call = evaluate_tool_policy("actor:a", "docs", "read_huge", cost_usd=0.15, policy=pol)
    assert over_call.decision == "ask"
    assert "per-call limit" in over_call.reason

    # Guest exceeds open custom "hourly" window ($0.20 + $0.08 > $0.25) -> off
    over_hourly = evaluate_tool_policy(
        "guest:zoe",
        "docs",
        "read_page",
        cost_usd=0.08,
        spent={"daily": 0.20, "weekly": 0.20, "monthly": 0.20, "windows": {"hourly": 0.20, "sprint_42": 0.10}},
        global_spent={"daily": 1.0, "weekly": 2.0, "monthly": 3.0},
        policy=pol,
    )
    assert over_hourly.decision == "off"
    assert "hourly budget" in over_hourly.reason
    assert over_hourly.budget_remaining["hourly"] == pytest.approx(0.05)
    assert over_hourly.budget_remaining["sprint_42"] == pytest.approx(0.40)
    assert over_hourly.budget_remaining["daily"] == pytest.approx(0.80)

    # Weekly budget exceeded -> ask on global cap
    over_weekly = evaluate_tool_policy(
        "actor:a",
        "docs",
        "read_page",
        cost_usd=0.05,
        spent={"daily": 0.5, "weekly": 39.99, "monthly": 39.99},
        policy=pol,
    )
    assert over_weekly.decision == "ask"
    assert "weekly budget" in over_weekly.reason

    # Monthly budget exceeded -> ask on global cap
    over_monthly = evaluate_tool_policy(
        "actor:a",
        "docs",
        "read_page",
        cost_usd=0.05,
        spent={"daily": 0.5, "weekly": 1.0, "monthly": 99.99},
        policy=pol,
    )
    assert over_monthly.decision == "ask"
    assert "monthly budget" in over_monthly.reason

    # Invalid negative / NaN / inf cost fails closed to off
    for bad in (-0.01, float("nan"), float("inf")):
        bad_res = evaluate_tool_policy("actor:a", "docs", "read_page", cost_usd=bad, policy=pol)
        assert bad_res.decision == "off"


def test_monotonic_spend_ledger_jsonl_persistence_and_enforcement(tmp_path: Path):
    ledger_file = tmp_path / "spend-ledger.jsonl"
    pol = _sample_policy()
    ts = 1_766_180_000.0  # fixed UTC timestamp for deterministic window buckets

    gate = ToolPolicyGate(policy=pol, ledger_path=ledger_file)

    # Monotonicity check: negative, NaN, bool rejected
    assert gate.ledger is not None
    with pytest.raises(ValueError):
        gate.ledger.record("guest:u1", "docs", "read_a", -0.1, ts=ts)
    with pytest.raises(ValueError):
        gate.ledger.record("guest:u1", "docs", "read_a", float("nan"), ts=ts)
    with pytest.raises(ValueError):
        gate.ledger.record("guest:u1", "docs", "read_a", True, ts=ts)  # type: ignore[arg-type]

    # Guest has hourly=0.25 cap (on_exceed="off") and per-call=0.10 cap.
    # Call 1 ($0.09) -> auto (hourly spent becomes 0.09, rem 0.16)
    d1 = gate.evaluate(
        "guest:u1",
        "docs",
        "read_1",
        cost_usd=0.09,
        ts=ts,
        custom_windows={"hourly": "2025-12-19T21"},
        record_on_auto=True,
    )
    assert d1.decision == "auto"
    assert d1.budget_remaining["hourly"] == pytest.approx(0.16)

    # Call 2 ($0.09) -> auto (hourly spent becomes 0.18, rem 0.07)
    d2 = gate.evaluate(
        "guest:u1",
        "docs",
        "read_2",
        cost_usd=0.09,
        ts=ts,
        custom_windows={"hourly": "2025-12-19T21"},
        record_on_auto=True,
    )
    assert d2.decision == "auto"
    assert d2.budget_remaining["hourly"] == pytest.approx(0.07)

    # Call 3 ($0.09) -> 0.18 + 0.09 = 0.27 > 0.25 -> OFF! (not recorded!)
    d3 = gate.evaluate(
        "guest:u1",
        "docs",
        "read_3",
        cost_usd=0.09,
        ts=ts,
        custom_windows={"hourly": "2025-12-19T21"},
        record_on_auto=True,
    )
    assert d3.decision == "off"
    assert d3.budget_remaining["hourly"] == pytest.approx(0.07)

    # Reload a brand-new SpendLedger from disk and confirm persistence + monotonicity
    reloaded = SpendLedger(ledger_file)
    snap = reloaded.actor_spent("guest:u1", ts=ts, custom_windows={"hourly": "2025-12-19T21"})
    assert snap["daily"] == pytest.approx(0.18)
    assert snap["windows"]["hourly"] == pytest.approx(0.18)
    lines = [ln for ln in ledger_file.read_text(encoding="utf-8").splitlines() if ln.strip()]
    assert len(lines) == 2


def test_integration_with_existing_safety_gate_and_backwards_compatibility(monkeypatch):
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    # 1. Existing SafetyGate callers keep working with zero breaking changes
    sg = SafetyGate(None, platform="macos")

    class _Cmd:
        def __init__(self, verb: str, args: dict, raw: str):
            self.verb = verb
            self.args = args
            self.raw = raw

    v_deny = asyncio.run(sg.check(_Cmd("type", {"text": "sudo rm -rf /"}, 'type "sudo rm -rf /"')))
    assert v_deny.action == "deny"

    v_ok = asyncio.run(sg.check(_Cmd("type", {"text": "hello"}, 'type "hello"')))
    assert v_ok.action == "allow"

    # 2. SafetyGate.check_action integrates Oasis 3-state gate cleanly
    dec = sg.check_action("actor:alice", "docs", "read_summary", cost_usd=0.01, availability_state="open")
    assert isinstance(dec, ToolPolicyDecision)
    assert dec.decision == "auto"

    # 3. Rust action_gate_eval_json integrates optional tool_policy_request monotonically
    res_gated = _rust_call_json(
        "action_gate_eval_json",
        {
            "cmd": {"verb": "type", "raw": 'type "hello"', "text": "hello"},
            "decider_score": 0.0,
            "tool_policy_request": {
                "actor": "actor:alice",
                "tool": "messenger",
                "verb": "send_dm",
                "cost_usd": 0.0,
                "availability_state": "dnd",
            },
        },
    )
    assert res_gated is not None
    assert res_gated["tool_policy"]["decision"] == "off"
    assert res_gated["verdict"]["action"] == "deny"

    # Hard shell deny is NEVER weakened by a tool policy returning "auto"
    res_hard = _rust_call_json(
        "action_gate_eval_json",
        {
            "cmd": {"verb": "type", "raw": 'type "sudo rm -rf /"', "text": "sudo rm -rf /"},
            "decider_score": 0.0,
            "tool_policy_request": {
                "actor": "actor:alice",
                "tool": "shell",
                "verb": "read_only",
                "cost_usd": 0.0,
                "availability_state": "open",
            },
        },
    )
    assert res_hard is not None
    assert res_hard["tool_policy"]["decision"] == "auto"
    assert res_hard["verdict"]["action"] == "deny"


def test_rust_ffi_and_python_fallback_parity():
    pol = _sample_policy()
    cases = [
        {
            "actor": "actor:alice",
            "tool": "docs",
            "verb": "read_item",
            "cost_usd": 0.02,
            "availability_state": "open",
            "spent": {"daily": 1.0, "weekly": 2.0, "monthly": 3.0},
            "policy": pol,
        },
        {
            "actor": "actor:alice",
            "tool": "notify_chime",
            "verb": "ping_user",
            "cost_usd": 0.0,
            "availability_state": "dnd",
            "spent": {},
            "policy": pol,
        },
        {
            "actor": "vip:boss",
            "tool": "notify_chime",
            "verb": "ping_user",
            "cost_usd": 0.0,
            "availability_state": "lock",
            "spent": {},
            "policy": pol,
        },
        {
            "actor": "guest:bob",
            "tool": "repo",
            "verb": "write_file",
            "cost_usd": 0.0,
            "availability_state": "open",
            "spent": {},
            "policy": pol,
        },
        {
            "actor": "guest:bob",
            "tool": "docs",
            "verb": "read_file",
            "cost_usd": 0.08,
            "availability_state": "open",
            "spent": {"daily": 0.2, "weekly": 0.2, "monthly": 0.2, "windows": {"hourly": 0.2}},
            "global_spent": {"daily": 1.0, "weekly": 2.0, "monthly": 3.0},
            "policy": pol,
        },
    ]
    for case in cases:
        rust_res = _rust_call_json("evaluate_tool_policy_json", case)
        assert rust_res is not None
        py_res = _evaluate_tool_policy_py(case, pol)
        assert rust_res["decision"] == py_res["decision"]
        assert rust_res["matched_rule_id"] == py_res["matched_rule_id"]
        assert rust_res["budget_remaining"] == py_res["budget_remaining"]
