"""Tests for Rust Wave 2C:
1. Native arm64 Decide-Once compiled auto-approve policy gate (`src/policy.rs`, `<100 µs`).
2. Native Rust `placed_items` algebra (`src/placed_items.rs`, `placed_items_op_json`) + refactored
   `xdive.server.placed_items` delegating directly to `libturn_router.dylib` (zero Node subprocess).
3. Native Rust monotonic `live_desk` hot-ring buffer + dedupe + window compaction (`src/ring.rs`,
   `live_ring_op_json`).
"""

from __future__ import annotations

import json
import subprocess
import time
from pathlib import Path

import pytest

from xdive._budag import ensure_voice_turn
from xdive.server import placed_items

ensure_voice_turn()
from voice_turn import _rust_bridge  # noqa: E402

_RUST_BIN = _rust_bridge.library_path().with_name("turn-router")


def test_rust_bridge_loaded_and_arm64_release_artifacts_present():
    assert _rust_bridge.is_loaded() is True
    lib_path = _rust_bridge.library_path()
    policy_lib_path = _rust_bridge.policy_library_path()
    action_gate_bin = policy_lib_path.with_name("action-gate")
    assert lib_path.is_file()
    assert _RUST_BIN.is_file()
    assert policy_lib_path.is_file()
    assert policy_lib_path.name.startswith("libaction_gate"), (
        f"expected canonical libaction_gate, got {policy_lib_path}"
    )
    assert "check-an-action-before-an-ai-takes-it" in str(policy_lib_path)
    assert action_gate_bin.is_file()
    out = subprocess.check_output(
        ["file", str(lib_path), str(_RUST_BIN), str(policy_lib_path), str(action_gate_bin)],
        text=True,
    )
    assert "arm64" in out


def test_policy_gate_compiles_open_auto_approve_rules_json_and_evaluates_deterministically(tmp_path: Path):
    rules_file = tmp_path / "auto-approve-rules.json"
    rules_doc = {
        "version": 1,
        "rules": [
            {
                "rule_id": "rule:pr9-auto",
                "pattern": "Run PR #9 verification suite",
                "tool": "proactive-next-step",
                "action_kind": "approve",
                "title": "PR #9 verification",
                "source_decision_id": "sug:pr-review-9",
                "approved_by": "actor:brian",
                "modality": "click",
                "enabled": True,
                "created_at": "2026-12-20T09:00:00Z",
            },
            {
                "rule_id": "rule:disabled-shell",
                "pattern": "rm -rf /tmp/demo",
                "tool": "shell",
                "action_kind": "exec",
                "approved_by": "actor:brian",
                "enabled": False,
            },
            {
                "rule_id": "rule:guard-prod",
                "pattern": "prod-*",
                "match_kind": "glob",
                "tool": "*",
                "action_kind": "deploy",
                "verdict": "needs_person",
                "priority": 100,
                "reason": "production_deploy_needs_person",
                "enabled": True,
            },
            {
                "rule_id": "rule:allow-deploy",
                "pattern": "prod-web",
                "tool": "deployer",
                "action_kind": "deploy",
                "priority": 10,
                "enabled": True,
            },
            {
                "rule_id": "rule:open-custom-kind",
                "pattern": "^sync:(staging|dev)/[a-z0-9-]+$",
                "match_kind": "regex",
                "tool": "custom-sync-daemon",
                "action_kind": "mirror_snapshot",
                "allowed_modalities": ["voice", "hotkey"],
                "min_confidence": 0.85,
                "expires_at_ms": 50_000,
                "require_attributes": {"dry_run": False, "env": "staging"},
                "approved_by": "actor:jibran",
                "enabled": True,
            },
        ],
    }
    rules_file.write_text(json.dumps(rules_doc), encoding="utf-8")

    compiled = _rust_bridge.compile_policy(rules_file)
    assert compiled["ok"] is True
    assert compiled["total_input_rules"] == 5
    assert compiled["compiled_rules"] == 4
    assert compiled["disabled_rules"] == 1
    policy_id = compiled["policy_id"]
    assert policy_id.startswith("policy:")

    try:
        # 1. Exact auto-approve hit (case-insensitive pattern; provenance modality "click" does NOT block "voice")
        v1 = _rust_bridge.evaluate_policy(
            {
                "tool": "proactive-next-step",
                "action_kind": "approve",
                "pattern": "run pr #9 verification suite",
                "modality": "voice",
            },
            policy_id=policy_id,
        )
        assert v1["ok"] is True
        assert v1["verdict"] == "auto_execute"
        assert v1["auto_execute"] is True
        assert v1["needs_person"] is False
        assert v1["rule_id"] == "rule:pr9-auto"
        assert v1["approved_by"] == "actor:brian"
        assert v1["elapsed_us"] < 100

        # 2. Disabled rule fails closed to needs_person
        v2 = _rust_bridge.evaluate_policy(
            {"tool": "shell", "action_kind": "exec", "pattern": "rm -rf /tmp/demo"},
            policy_id=policy_id,
        )
        assert v2["verdict"] == "needs_person"
        assert v2["auto_execute"] is False
        assert v2["needs_person"] is True
        assert v2["rule_id"] is None

        # 3. Higher-priority needs_person glob rule overrides exact auto_execute rule deterministically
        v3 = _rust_bridge.evaluate_policy(
            {"tool": "deployer", "action_kind": "deploy", "pattern": "prod-web"},
            policy_id=policy_id,
        )
        assert v3["verdict"] == "needs_person"
        assert v3["matched"] is True
        assert v3["rule_id"] == "rule:guard-prod"
        assert v3["reason"] == "production_deploy_needs_person"

        # 4. Open regex + modality + confidence + expiry + open attributes
        v4_ok = _rust_bridge.evaluate_policy(
            {
                "tool": "custom-sync-daemon",
                "action_kind": "mirror_snapshot",
                "pattern": "sync:staging/alpha-1",
                "modality": "voice",
                "confidence": 0.94,
                "now_ms": 40_000,
                "attributes": {"dry_run": False, "env": "staging"},
            },
            policy_id=policy_id,
        )
        assert v4_ok["auto_execute"] is True
        assert v4_ok["rule_id"] == "rule:open-custom-kind"

        # Below confidence threshold -> needs_person
        v4_low_conf = _rust_bridge.evaluate_policy(
            {
                "tool": "custom-sync-daemon",
                "action_kind": "mirror_snapshot",
                "pattern": "sync:staging/alpha-1",
                "modality": "voice",
                "confidence": 0.50,
                "now_ms": 40_000,
                "attributes": {"dry_run": False, "env": "staging"},
            },
            policy_id=policy_id,
        )
        assert v4_low_conf["auto_execute"] is False
        assert v4_low_conf["reason"].startswith("confidence_below_threshold:")

        # Expired -> needs_person
        v4_exp = _rust_bridge.evaluate_policy(
            {
                "tool": "custom-sync-daemon",
                "action_kind": "mirror_snapshot",
                "pattern": "sync:staging/alpha-1",
                "modality": "voice",
                "confidence": 0.94,
                "now_ms": 60_000,
                "attributes": {"dry_run": False, "env": "staging"},
            },
            policy_id=policy_id,
        )
        assert v4_exp["auto_execute"] is False
        assert v4_exp["reason"].startswith("expired:")
    finally:
        dropped = _rust_bridge.policy_op("drop", policy_id=policy_id)
        assert dropped["dropped"] is True


def test_policy_gate_sub_100us_benchmark_1001_rules_via_ffi_and_cli():
    rules = [
        {
            "rule_id": f"rule:{i:04d}",
            "tool": f"tool-{i % 25}",
            "action_kind": "approve",
            "pattern": f"action-pattern-{i:04d}",
            "enabled": True,
        }
        for i in range(1000)
    ]
    rules.append(
        {
            "rule_id": "rule:hot-target",
            "tool": "proactive-next-step",
            "action_kind": "approve",
            "pattern": "Ship Wave 2C",
            "approved_by": "actor:brian",
            "enabled": True,
        }
    )
    compiled = _rust_bridge.compile_policy({"version": 1, "rules": rules})
    pid = compiled["policy_id"]
    assert compiled["compiled_rules"] == 1001
    action = {"tool": "proactive-next-step", "action_kind": "approve", "pattern": "Ship Wave 2C"}

    try:
        # Warmup
        assert _rust_bridge.evaluate_policy(action, policy_id=pid)["auto_execute"] is True
        runs = 200
        rust_us_samples: list[int] = []
        t0 = time.perf_counter()
        for _ in range(runs):
            res = _rust_bridge.evaluate_policy(action, policy_id=pid)
            assert res["auto_execute"] is True
            assert res["rule_id"] == "rule:hot-target"
            rust_us_samples.append(int(res["elapsed_us"]))
        ffi_avg_us = (time.perf_counter() - t0) * 1_000_000.0 / runs
        rust_avg_us = sum(rust_us_samples) / len(rust_us_samples)
        assert rust_avg_us < 100.0, f"Rust eval avg {rust_avg_us:.2f}us >= 100us"
        assert ffi_avg_us < 1000.0, f"Full Python+ctypes FFI avg {ffi_avg_us:.2f}us too high"
    finally:
        _rust_bridge.policy_op("drop", policy_id=pid)

    # Also verify canonical release CLI `action-gate bench-auto-approve` reports <100us policy latency
    action_gate_bin = _rust_bridge.policy_library_path().with_name("action-gate")
    gate_bench_out = json.loads(subprocess.check_output([str(action_gate_bin), "bench-auto-approve"], text=True))
    assert gate_bench_out["ok"] is True
    assert gate_bench_out["policy_rules"] == 1001
    assert gate_bench_out["policy_avg_us"] < 100.0

    # Backwards-compatible CLI `turn-router bench` also reports <100us policy latency
    bench_out = json.loads(subprocess.check_output([str(_RUST_BIN), "bench"], text=True))
    assert bench_out["ok"] is True
    assert bench_out["policy_rules"] == 1001
    assert bench_out["policy_avg_us"] < 100.0


def test_placed_items_rust_delegation_parity_and_zero_node_subprocess(tmp_path: Path):
    # Verify placed_items.py no longer uses Node subprocesses
    src = Path(placed_items.__file__).read_text(encoding="utf-8")
    assert "subprocess" not in src
    assert "_node" not in src

    items: list[dict] = []
    p1, items = placed_items.put_item(
        items,
        {
            "space": "screen",
            "item_kind": "text",
            "item_id": "note:1",
            "text": "Wave 2C native Rust",
            "persistence": "persistent",
            "made_by": "ai:neon",
            "at": {"x": 42, "y": 84},
        },
    )
    assert p1["item_id"] == "note:1"
    assert p1["payload"] == {"text": "Wave 2C native Rust"}
    assert p1["at"] == {"x": 42, "y": 84}

    # Upsert replaces same item_id without duplicates
    p1b, items = placed_items.put_item(
        items,
        {
            "space": "window:Dia",
            "item_kind": "card",
            "item_id": "note:1",
            "text": "Updated in Rust",
            "persistence": "persistent",
            "made_by": "ai:neon",
        },
    )
    assert len(items) == 1
    assert p1b["space"] == "window:Dia"

    # Second actor + ephemeral tour item
    _, items = placed_items.put_item(
        items,
        {
            "space": "canvas:desk",
            "item_kind": "custom_widget_v9",
            "item_id": "widget:2",
            "payload": {"score": 99},
            "made_by": "ai:worker-2",
        },
    )
    _, items = placed_items.put_item(
        items,
        {
            "space": "screen",
            "item_kind": "card",
            "item_id": "tour:active",
            "text": "Guide card",
            "persistence": "ephemeral",
            "made_by": "xdive-guide",
        },
    )
    assert len(items) == 3

    # list_items & filter_by_actors
    assert [it["item_id"] for it in placed_items.list_items(items, {"actor_ids": ["ai:worker-2"]})] == ["widget:2"]
    assert [it["item_id"] for it in placed_items.filter_by_actors(items, ["ai:neon"])] == ["note:1"]
    assert len(placed_items.filter_by_actors(items, [])) == 3

    # Fail-closed refusals
    with pytest.raises(ValueError, match="persistence"):
        placed_items.put_item(items, {"space": "screen", "item_kind": "text", "persistence": "bogus", "made_by": "x"})
    with pytest.raises(ValueError, match="space"):
        placed_items.put_item(items, {"space": "unknown_prefix:abc", "item_kind": "text", "made_by": "x"})

    # Open DATA config overrides (zero hardcoded prefixes/modes!)
    custom = _rust_bridge.placed_items_op(
        "put",
        [],
        {"space": "holodeck:bridge", "item_kind": "hologram", "persistence": "quantum", "made_by": "raccoon:bandit"},
        config={"space_prefixes": ["holodeck"], "persistence_modes": ["quantum"], "default_persistence": "quantum"},
    )
    assert custom["ok"] is True
    assert custom["placed"]["space"] == "holodeck:bridge"
    assert custom["placed"]["persistence"] == "quantum"

    # Ephemeral/tour pruning & board save/load round-trip
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "tour:active", "persistence": "persistent"}) is True
    assert placed_items.is_ephemeral_or_tour_item({"item_id": "note:1", "persistence": "persistent"}) is False
    board_path = tmp_path / "board.json"
    saved = placed_items.save_board_file(board_path, items)
    assert saved["type"] == "record:screen-board"
    assert {it["item_id"] for it in saved["items"]} == {"note:1", "widget:2"}

    loaded = placed_items.load_board_file(board_path)
    assert {it["item_id"] for it in loaded} == {"note:1", "widget:2"}

    # Clear filtered + clear all
    removed, after_clear = placed_items.clear_items(items, {"made_by": "ai:worker-2"})
    assert removed == 1 and len(after_clear) == 2
    removed_all, empty = placed_items.clear_items(after_clear, {})
    assert removed_all == 2 and empty == []


def test_live_ring_monotonic_dedupe_compaction_and_open_modalities():
    rid = "test-wave2c-ring"
    created = _rust_bridge.live_ring_op(
        "create",
        ring_id=rid,
        config={
            "max_events": 4,
            "window_ms": 10_000,
            "max_text_chars": 64,
            "max_bytes": 4096,
            "dedupe_window_ms": 2_000,
        },
    )
    assert created["ok"] is True

    try:
        # 1. Append with open custom modality + dedupe within 2s window
        a1 = _rust_bridge.live_ring_op(
            "append",
            ring_id=rid,
            event={
                "actor": "sensor:desk",
                "modality": "lidar_gesture_v3",
                "text": "Wave   left hand",
                "monotonic_ms": 1_000,
                "context_refs": ["cam:1"],
            },
        )
        assert a1["ok"] is True and a1["deduped"] is False and a1["event"]["seq"] == 1

        # Backward timestamp clamped monotonically + whitespace-normalized duplicate folded!
        a2 = _rust_bridge.live_ring_op(
            "append",
            ring_id=rid,
            event={
                "actor": "sensor:desk",
                "modality": "lidar_gesture_v3",
                "text": "wave left hand",
                "monotonic_ms": 500,  # backward jump -> clamped to 1_000!
                "context_refs": ["cam:2"],
            },
        )
        assert a2["deduped"] is True
        assert a2["event"]["seq"] == 1
        assert a2["event"]["monotonic_ms"] == 1_000
        assert a2["event"]["repeat_count"] == 2
        assert a2["event"]["context_refs"] == ["cam:1", "cam:2"]

        # 2. Explicit dedupe_key deduplicates even when text updates slightly
        _rust_bridge.live_ring_op(
            "append",
            ring_id=rid,
            event={
                "actor": "screen",
                "modality": "screen_delta",
                "text": "Cursor focus changed",
                "dedupe_key": "focus:cursor",
                "monotonic_ms": 2_000,
            },
        )
        a3 = _rust_bridge.live_ring_op(
            "append",
            ring_id=rid,
            event={
                "actor": "screen",
                "modality": "screen_delta",
                "text": "Cursor focus changed again",
                "dedupe_key": "focus:cursor",
                "monotonic_ms": 2_500,
            },
        )
        assert a3["deduped"] is True and a3["event"]["repeat_count"] == 2

        # 3. Overflow eviction respects max_events=4
        for idx, t in enumerate((15_000, 16_000, 17_000, 18_000), start=1):
            _rust_bridge.live_ring_op(
                "append",
                ring_id=rid,
                event={
                    "actor": "person",
                    "modality": "voice",
                    "text": f"fresh command {idx}",
                    "monotonic_ms": t,
                },
            )
        stats = _rust_bridge.live_ring_op("stats", ring_id=rid)["stats"]
        assert stats["size"] == 4
        assert stats["evicted_total"] >= 2
        assert stats["deduped_total"] == 2

        # 4. Window compaction drops entries older than 2_500 ms at now=18_500
        compacted = _rust_bridge.live_ring_op(
            "compact",
            ring_id=rid,
            now_ms=18_500,
            window_ms=2_500,
        )
        assert compacted["ok"] is True
        assert compacted["result"]["removed_expired"] == 1  # t=15_000 expired (age 3500ms > 2500ms)
        assert compacted["result"]["remaining"] == 3

        # 5. Recent context builds bounded summary & modality list
        ctx = _rust_bridge.live_ring_op(
            "recent_context",
            ring_id=rid,
            now_ms=19_000,
            window_ms=5_000,
            max_items=2,
        )["context"]
        assert ctx["count"] == 2
        assert ctx["modalities"] == ["voice"]
        assert "fresh command 4" in ctx["summary"]

        # 6. Stateless mode works with raw `events` list without `ring_id`
        stateless = _rust_bridge.live_ring_op(
            "compact",
            config={"window_ms": 5_000, "dedupe_window_ms": 1_000},
            events=[
                {"seq": 1, "monotonic_ms": 1_000, "actor": "p", "modality": "voice", "text": "old"},
                {"seq": 2, "monotonic_ms": 9_000, "actor": "p", "modality": "voice", "text": "dup"},
                {"seq": 3, "monotonic_ms": 9_500, "actor": "p", "modality": "voice", "text": "dup"},
            ],
            now_ms=10_000,
        )
        assert stateless["ok"] is True
        assert stateless["result"]["removed_expired"] == 1
        assert stateless["result"]["merged_duplicates"] == 1
        assert len(stateless["all_events"]) == 1
        assert stateless["all_events"][0]["repeat_count"] == 2
    finally:
        dropped = _rust_bridge.live_ring_op("drop", ring_id=rid)
        assert dropped["dropped"] is True
