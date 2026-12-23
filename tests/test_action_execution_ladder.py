"""Deterministic tests for V68: DATA-driven Action Execution Ladder (CLI/API/MCP before screen)."""

from __future__ import annotations

import asyncio
import json
import os
import statistics
import time
from pathlib import Path

from xdive import action_ladder
from xdive.act.executor import Executor
from xdive.act.quartz import DryRunBackend
from xdive.brain import Brain, BrainConfig
from xdive.brain.prompt import build_context
from xdive.clock import SessionClock
from xdive.decide.fake import FakeDecider
from xdive.providers.fake import FakeProvider
from xdive.safety import KillSwitch
from xdive.safety.gate import SafetyGate
from xdive.screen import FrameRing
from xdive.server import Hub
from xdive.server import dispatch as server_dispatch
from xdive.types import Frame


def test_structured_first_resolution_across_domains_and_apps():
    fs = action_ladder.resolve_ladder("Rename 1000 files in Downloads to lowercase")
    assert fs.domain == "filesystem"
    assert fs.selected_rung_id == "cli"
    assert fs.structured_first is True
    assert fs.used_fallback_to_screen is False
    assert fs.ordered_rungs[-1].rung_id == "screen_pixel"

    git_res = action_ladder.resolve_ladder("Check git status and run pytest")
    assert git_res.domain == "git_and_code"
    assert git_res.selected_rung_id == "cli"
    assert git_res.used_fallback_to_screen is False

    db_res = action_ladder.resolve_ladder("Run a SQL query against postgres calendar_tasks")
    assert db_res.domain == "database_and_data"
    assert db_res.selected_rung_id == "mcp"
    assert db_res.structured_first is True

    web_res = action_ladder.resolve_ladder("Read https://example.com", app="Dia")
    assert web_res.app == "company.thebrowser.dia"
    assert web_res.selected_rung_id == "mcp"
    assert web_res.selected.interface_detail == "tool:read-a-page-in-a-browser"

    notes_res = action_ladder.resolve_ladder("Create a note", app="Notes")
    assert notes_res.app == "com.apple.notes"
    assert notes_res.selected_rung_id == "app_api"
    assert "osascript" in (notes_res.selected.interface_detail or "")


def test_fallback_to_screen_only_when_no_structured_interface_or_all_failed():
    # Case 1: Only screen_pixel is available on a general task.
    only_screen = action_ladder.resolve_ladder(
        "Click an unlabeled custom widget",
        available_interfaces={"cli": False, "mcp": False, "app_api": False, "os_ax": False, "screen_pixel": True},
    )
    assert only_screen.selected_rung_id == "screen_pixel"
    assert only_screen.used_fallback_to_screen is True
    assert only_screen.structured_first is False
    skipped = {r["rung_id"]: r["reason"] for r in only_screen.fallback_reasons}
    assert skipped["cli"] == "interface_unavailable"
    assert skipped["mcp"] == "interface_unavailable"
    assert skipped["app_api"] == "interface_unavailable"
    assert skipped["os_ax"] == "interface_unavailable"

    # Case 2: Every structured rung failed -> falls back to screen_pixel with explicit reasons.
    after_failures = action_ladder.resolve_ladder(
        "Rename 1000 files in Downloads",
        failed_rungs={"cli", "mcp", "app_api", "os_ax"},
    )
    assert after_failures.selected_rung_id == "screen_pixel"
    assert after_failures.used_fallback_to_screen is True
    assert all(r["reason"] == "structured_call_failed" for r in after_failures.fallback_reasons)


def test_execute_with_ladder_runs_real_cli_first_and_never_touches_screen(tmp_path: Path):
    # Real 1,000-file rename via CLI rung on disk.
    for i in range(1000):
        (tmp_path / f"item_{i:04d}.txt").write_bytes(b"")

    called: list[str] = []

    def cli_rename(task, candidate):
        called.append(candidate.rung_id)
        count = 0
        for p in tmp_path.iterdir():
            if p.name.startswith("item_"):
                os.rename(p, tmp_path / p.name.replace("item_", "renamed_"))
                count += 1
        return {"ok": True, "renamed": count}

    def screen_click(task, candidate):
        called.append(candidate.rung_id)
        return {"ok": True, "clicked": 1000}

    outcome = action_ladder.execute_with_ladder(
        "Rename 1000 files in folder",
        handlers={"cli": cli_rename, "screen_pixel": screen_click},
        app="Finder",
    )
    assert outcome.ok is True
    assert outcome.executed_rung_id == "cli"
    assert outcome.used_fallback_to_screen is False
    assert called == ["cli"]
    assert outcome.output["renamed"] == 1000
    assert outcome.total_ms < 1000.0
    assert len(list(tmp_path.glob("renamed_*.txt"))) == 1000


def test_execute_with_ladder_falls_back_on_structured_failure():
    called: list[str] = []

    def cli_fail(task, candidate):
        called.append(candidate.rung_id)
        raise RuntimeError("binary_not_permitted")

    def app_api_fail(task, candidate):
        called.append(candidate.rung_id)
        return {"ok": False, "error": "osascript_automation_denied"}

    def ax_succeed(task, candidate):
        called.append(candidate.rung_id)
        return {"ok": True, "action": "AXPress", "element": "#4"}

    def screen_fallback(task, candidate):
        called.append(candidate.rung_id)
        return {"ok": True, "clicked": (320, 480)}

    # Structured fallback stops at os_ax without ever reaching screen_pixel.
    out_ax = action_ladder.execute_with_ladder(
        "Export folder from Finder",
        handlers={"cli": cli_fail, "app_api": app_api_fail, "os_ax": ax_succeed, "screen_pixel": screen_fallback},
        app="Finder",
    )
    assert out_ax.ok is True
    assert out_ax.executed_rung_id == "os_ax"
    assert out_ax.used_fallback_to_screen is False
    assert called == ["cli", "app_api", "os_ax"]
    assert [a.ok for a in out_ax.attempts] == [False, False, True]

    # When every structured rung fails, screen_pixel runs as last resort.
    called.clear()
    out_screen = action_ladder.execute_with_ladder(
        "Export folder from Finder",
        handlers={
            "cli": cli_fail,
            "app_api": app_api_fail,
            "os_ax": lambda t, c: {"ok": False, "error": "ax_tree_empty"},
            "screen_pixel": screen_fallback,
        },
        app="Finder",
    )
    assert out_screen.ok is True
    assert out_screen.executed_rung_id == "screen_pixel"
    assert out_screen.used_fallback_to_screen is True
    assert [a.rung_id for a in out_screen.attempts] == ["cli", "app_api", "os_ax", "screen_pixel"]


def test_data_extensibility_zero_closed_enums(tmp_path: Path):
    custom_cfg_path = tmp_path / "custom-ladder.json"
    custom_cfg = {
        "policy": {"structured_first": True, "screen_rung_id": "screen_pixel"},
        "default_ladder": ["osc_udp", "midi_sysex", "screen_pixel"],
        "rungs": {
            "osc_udp": {
                "label": "OSC over UDP",
                "structured": True,
                "is_screen_fallback": False,
                "typical_latency_ms": 1,
            },
            "midi_sysex": {
                "label": "MIDI SysEx",
                "structured": True,
                "is_screen_fallback": False,
                "typical_latency_ms": 2,
            },
            "screen_pixel": {
                "label": "Screen Pixels",
                "structured": False,
                "is_screen_fallback": True,
                "typical_latency_ms": 500,
            },
        },
        "domains": {
            "daw_audio": {
                "patterns": ["\\b(?:tempo|bpm|fader|track\\s+mute|ableton)\\b"],
                "ladder": ["osc_udp", "midi_sysex", "screen_pixel"],
                "rationale": "Audio DAWs accept 1 ms OSC/MIDI messages directly.",
            }
        },
        "apps": {
            "com.ableton.live": {
                "aliases": ["Ableton Live"],
                "domain": "daw_audio",
                "ladder": ["osc_udp", "midi_sysex", "screen_pixel"],
                "interfaces": {"osc_udp": "udp://127.0.0.1:11000/live/song/set/tempo"},
            }
        },
    }
    custom_cfg_path.write_text(json.dumps(custom_cfg), encoding="utf-8")
    loaded = action_ladder.load_ladder_config(custom_cfg_path)

    res = action_ladder.resolve_ladder("Set tempo to 128 bpm", app="Ableton Live", config=loaded)
    assert res.domain == "daw_audio"
    assert res.selected_rung_id == "osc_udp"
    assert res.structured_first is True
    assert res.selected.interface_detail == "udp://127.0.0.1:11000/live/song/set/tempo"

    # Caller can also inject brand-new extra_rungs at runtime without editing any file.
    res_extra = action_ladder.resolve_ladder(
        "Set tempo to 128 bpm",
        app="Ableton Live",
        config=loaded,
        extra_rungs=[{"rung_id": "ableton_link_ipc", "label": "Ableton Link IPC", "structured": True, "insert_at": 0}],
    )
    assert res_extra.selected_rung_id == "ableton_link_ipc"
    assert res_extra.selected.source == "extra_data"


def test_resolution_latency_is_sub_millisecond():
    # Warm pattern cache once, then measure 200 real resolutions.
    action_ladder.resolve_ladder("Rename 1000 files in Downloads", app="Finder")
    samples = []
    for _ in range(200):
        t0 = time.perf_counter()
        res = action_ladder.resolve_ladder("Rename 1000 files in Downloads", app="Finder")
        samples.append((time.perf_counter() - t0) * 1000.0)
        assert res.selected_rung_id == "cli"
    median_ms = statistics.median(samples)
    assert median_ms < 1.0, f"expected sub-millisecond ladder resolution, got median {median_ms:.4f} ms"


def test_planner_dispatcher_and_server_rpc_integration(monkeypatch):
    # 1. KV-cache prefix stability when action_ladder_hint is included in build_context.
    hint = action_ladder.planner_ladder_hint("Rename 1000 files in Downloads", app="Finder")
    assert "cli" in hint and "screen_pixel" in hint
    f1 = Frame(b"jpg1", 1280, 800, 1.0)
    f2 = Frame(b"jpg2", 1280, 800, 2.0)
    c1 = build_context(
        task="Rename 1000 files",
        frame=f1,
        turn=1,
        max_turns=5,
        held="none",
        confirmed=[],
        feedback=[],
        action_ladder_hint=hint,
    )
    c2 = build_context(
        task="Rename 1000 files",
        frame=f2,
        turn=2,
        max_turns=5,
        held="none",
        confirmed=[],
        feedback=[],
        action_ladder_hint=hint,
    )
    p1, _ = c1.split("\nScreenshot:", 1)
    p2, _ = c2.split("\nScreenshot:", 1)
    assert p1 == p2
    assert hint in p1

    # 2. Brain planner wiring (resolve + async dispatch + prompt hint injection).
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    clock = SessionClock()
    ring = FrameRing()
    ring.push(Frame(b"\xff\xd8f1", 1280, 800, 1.0))
    provider = FakeProvider(script=['done "renamed"\n'])
    ks = KillSwitch()
    decider = FakeDecider({"risk": 0, "step_done": 0.9})
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=Executor(DryRunBackend(), clock, ks),
        gate=SafetyGate(decider, platform="macos"),
        clock=clock,
        killswitch=ks,
        config=BrainConfig(max_turns=2, dry_run=True),
        printer=lambda _: None,
    )
    brain.action_ladder_interfaces = {"cli": True, "mcp": True, "os_ax": True, "screen_pixel": True}
    res = brain.resolve_action_ladder("Rename 1000 files in Downloads", app="Finder")
    assert res.selected_rung_id == "cli"

    async def _run_brain_dispatch():
        outcome = await brain.dispatch_with_action_ladder(
            "Rename 1000 files in Downloads",
            handlers={
                "cli": lambda t, c: {"ok": True, "via": "cli"},
                "screen_pixel": lambda t, c: {"ok": True, "via": "screen"},
            },
            app="Finder",
        )
        assert outcome.ok and outcome.executed_rung_id == "cli" and not outcome.used_fallback_to_screen
        run_res = await brain.run("Rename 1000 files in Downloads")
        assert run_res.status == "done"

    asyncio.run(_run_brain_dispatch())
    user_msg = provider.calls[0]["messages"][1].content
    assert "Action Execution Ladder" in user_msg
    assert "Command Line / Shell (cli)" in user_msg

    # 3. Dispatcher module & Server RPC handlers.
    disp_res = server_dispatch.resolve_action_ladder("Run git diff")
    assert disp_res.selected_rung_id == "cli"

    srv = Hub.__new__(Hub)
    rpc_res = asyncio.run(srv.handle_action_ladder_resolve({"task": "Rename 1000 files in Downloads", "app": "Finder"}))
    assert rpc_res["ok"] is True
    assert rpc_res["selected_rung_id"] == "cli"
    assert rpc_res["structured_first"] is True

    rpc_cfg = asyncio.run(srv.handle_action_ladder_config({}))
    assert rpc_cfg["ok"] is True
    assert "rungs" in rpc_cfg["config"]
    assert "cli" in rpc_cfg["config"]["rungs"]
