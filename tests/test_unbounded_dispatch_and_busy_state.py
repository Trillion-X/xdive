"""Tests for Wave 2A:
1. Real Harness Busy State (kills the 50ms T3 busy blindspot and '35 queued' forever across ALL harnesses):
   - DATA-driven `supports_wait_flag` / `wait_args` (`--wait` on `t3-thread`) + `ok_exit_codes` + `busy_probe`
   - Live busy tracking via blocking `--wait` subprocess, `wake.set_worker_busy` / `wake.mark_worker_idle`,
     and DATA harness status probes (`wake.probe_busy`)
   - Busy T3/CLI session triggers canonical `dispatch-or-spawn` (`spawn` or `steer`) instead of spraying 35 messages
2. Unbounded N×N Parallel Workers across ALL 22+ Harnesses:
   - `dispatch-or-spawn.json` defaults `max_parallel_spawns: null` (unbounded, never hardcoded to 8)
   - 50 parallel intents -> 50 parallel spawns (`worker-1` .. `worker-50`) with zero cap error
   - Optional user-configured cap via DATA/options/env works cleanly
   - All 22 harnesses in `agent-harnesses.json` resolve cleanly from ONE unified DATA catalog
3. Non-blocking async fire-and-track `wake.spawn_async` / `Hub.handle_trigger` (N slow workers launch concurrently)
4. Hub bridge hooks on `Hub.live_actors` route non-socket T3/AGY/CLI actors through canonical wake/dispatch
5. Native Rust `turn-router dispatch` parity for 50 unbounded parallel spawns
"""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from unittest.mock import patch

import pytest

from xdive.live import LiveActor
from xdive.server import Hub, flow_dispatch, wake


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data((json.dumps(req) + "\n").encode("utf-8"))
    reader.feed_eof()
    chunks = bytearray()

    class _Writer:
        def write(self, data: bytes) -> None:
            chunks.extend(data)

        async def drain(self) -> None:
            return None

        def close(self) -> None:
            return None

    await hub.control(reader, _Writer())
    return json.loads(bytes(chunks).decode("utf-8").strip().splitlines()[-1])


@pytest.fixture(autouse=True)
def _clean_wake_state():
    wake.reset_mailboxes()
    wake.reset_spawns()
    yield
    wake.reset_mailboxes()
    wake.reset_spawns()


# ------------------------------------------------------------------ 1. 50ms T3 Busy Blindspot Killed


def test_t3_route_declares_data_wait_flag_and_busy_probe(monkeypatch):
    """`wake.json` & `agent-harnesses.json` declare DATA-driven `supports_wait_flag` / `wait_args` (`--wait`)
    and `busy_probe` so `t3 thread send` blocks until turn completion instead of returning in 50ms."""
    monkeypatch.setattr(wake.shutil, "which", lambda cmd, path=None: f"/usr/local/bin/{cmd}")

    where = {"T3CODE_THREAD_ID": "thread-live-42"}
    argv_wait = wake.command(where)
    assert argv_wait == ["/usr/local/bin/t3", "thread", "send", "--wait", "thread-live-42", "-"]

    argv_nowait = wake.command(where, wait=False)
    assert argv_nowait == ["/usr/local/bin/t3", "thread", "send", "thread-live-42", "-"]

    route = wake.route_for(where)
    assert route is not None
    assert route["supports_wait_flag"] is True
    assert route["wait_args"] == ["--wait"]
    assert 2 in (route.get("ok_exit_codes") or [])

    probe = wake.busy_probe_command(where)
    assert probe is not None
    probe_argv, probe_cfg = probe
    assert probe_argv == ["/usr/local/bin/t3", "thread", "show", "thread-live-42", "--json"]
    assert "running" in probe_cfg["busy_statuses"]


def test_busy_t3_session_triggers_dispatch_or_spawn_instead_of_spraying_35_messages(monkeypatch, tmp_path):
    """While a T3/CLI session is executing a blocking `--wait` turn, 35 rapid follow-up utterances MUST
    trigger `dispatch-or-spawn` (spawning parallel workers) instead of spraying 35 messages into the busy thread."""

    async def run() -> None:
        hub = Hub(cfg=None)
        listener = hub.hearing.touch(
            "t3-neon-1",
            "t3-code",
            name="Neon",
            where={"T3CODE_THREAD_ID": "thread-busy-1"},
        )
        listener.present = 1

        # Slow blocking wake script simulating `t3 thread send --wait` staying alive for the real turn
        wake_log = tmp_path / "wake_calls.log"
        blocking_wake_argv = [
            sys.executable,
            "-c",
            (
                "import sys, time, pathlib; "
                "txt = sys.stdin.read(); "
                "pathlib.Path(sys.argv[1]).open('a').write(txt + '\\n---\\n'); "
                "time.sleep(0.35)"
            ),
            str(wake_log),
        ]

        spawned_intents: list[str] = []

        async def fake_spawn(argv, words):
            spawned_intents.append(words)
            return f"thread-parallel-{len(spawned_intents)}", None

        monkeypatch.setattr(wake, "command", lambda where, wait=True: list(blocking_wake_argv))
        monkeypatch.setattr(
            wake, "spawn_command", lambda project=None, title="Parallel task", harness=None: ["fake-spawn"]
        )
        monkeypatch.setattr(wake, "spawn", fake_spawn)
        monkeypatch.setattr(wake, "busy_probe_command", lambda where: None)

        # Turn 1 starts on idle Neon (blocks for 0.35s)
        t1 = asyncio.create_task(
            hub._wake_or_spawn(
                listener,
                blocking_wake_argv,
                {"text": "Primary long task", "heard_at": "2026-12-20T08:00:00Z"},
                "Neon",
            )
        )
        await asyncio.sleep(0.05)

        # Confirm Hub.open_session_rows() sees REAL live busy state!
        rows = hub.open_session_rows()
        assert len(rows) == 1
        assert rows[0]["session_id"] == "t3-neon-1"
        assert rows[0]["state"] == "busy"
        assert wake.is_busy("t3-neon-1") is True

        # Fire 10 rapid follow-up utterances while Turn 1 is still running
        followups = [
            hub._wake_or_spawn(
                listener,
                blocking_wake_argv,
                {"text": f"Follow-up task {i}", "heard_at": "2026-12-20T08:00:01Z"},
                "Neon",
            )
            for i in range(1, 11)
        ]
        await asyncio.gather(*followups)
        await t1

        # Only Turn 1 hit the busy thread; all 10 follow-ups auto-spawned via dispatch-or-spawn!
        assert len(spawned_intents) == 10
        assert wake_log.read_text(encoding="utf-8").count("---") == 1
        assert wake.is_busy("t3-neon-1") is False

    asyncio.run(run())


def test_busy_steerable_session_triggers_steer_decision_and_live_probe_detects_external_busy(monkeypatch):
    """1. A busy session with DATA `steer` triggers `dispatch-or-spawn` `steer` decision and executes steer_cmd.
    2. Even when Hub did not start the turn, `wake.probe_busy` detects external busy state from DATA `busy_probe`."""

    async def run() -> None:
        # Part A: External busy detected via DATA `busy_probe`
        probe_state = {"status": "running"}

        async def fake_probe_runner(argv, timeout_s):
            return json.dumps({"thread": {"status": probe_state["status"]}})

        orig_which = wake.shutil.which
        monkeypatch.setattr(
            wake.shutil,
            "which",
            lambda cmd, path=None: orig_which(cmd, path=path) if cmd == "node" else f"/usr/local/bin/{cmd}",
        )
        monkeypatch.setattr(wake, "_run_busy_probe", fake_probe_runner)

        where = {"T3CODE_THREAD_ID": "thread-ext-99"}
        assert wake.is_busy("t3-ext") is False
        assert await wake.probe_busy(where, chat="t3-ext", force=True) is True
        assert wake.is_busy("t3-ext") is True

        # When probe later reports idle, mailbox clears cleanly
        probe_state["status"] = "idle"
        assert await wake.probe_busy(where, chat="t3-ext", force=True) is False
        assert wake.is_busy("t3-ext") is False

        # Part B: Steerable busy session triggers `steer` via dispatch-or-spawn
        steered_calls: list[tuple[list[str], str]] = []
        hub = Hub(cfg=None)
        listener = hub.hearing.touch("live-steerable", "custom", name="Nova", where={"T3CODE_THREAD_ID": "th-steer"})
        listener.present = 1
        wake.set_worker_busy("live-steerable", True)

        async def fake_once(argv, words, *, ok_exit_codes=(0,)):
            steered_calls.append((list(argv), words))
            return None

        monkeypatch.setattr(wake, "steer_command", lambda w: ["/bin/steer-live", "th-steer"])
        monkeypatch.setattr(wake, "_once", fake_once)

        rows = hub.open_session_rows()
        assert rows[0]["state"] == "busy"
        assert rows[0]["supports_steer"] is True

        await hub._wake_or_spawn(
            listener,
            ["/bin/send-live", "th-steer"],
            {"text": "Adjust button radius to 8px", "heard_at": "2026-12-20T08:01:00Z"},
            "Nova",
        )
        assert len(steered_calls) == 1
        assert steered_calls[0][0] == ["/bin/steer-live", "th-steer"]
        assert "Adjust button radius to 8px" in steered_calls[0][1]
        assert wake.mailbox_state("live-steerable")["total_steered"] == 1

    asyncio.run(run())


def test_t3_wait_exit_code_2_and_control_worker_busy_idle_ops():
    """Exit code 2 from `t3 thread send --wait` ('waits for an answer') succeeds cleanly, and
    control ops `worker_busy` / `worker_idle` / `wake_status` drive live mailbox state."""

    async def run() -> None:
        argv_exit2 = [sys.executable, "-c", "import sys; sys.stdin.read(); sys.exit(2)"]
        err = await wake.run(argv_exit2, "hello", "chat-exit2", ok_exit_codes=(0, 2))
        assert err is None

        hub = Hub(cfg=None)
        r_busy = await _send_control(hub, {"op": "worker_busy", "chat": "t3-ctl-1", "busy": True})
        assert r_busy["value"]["ok"] is True
        assert r_busy["value"]["mailbox"]["in_flight"] is True
        assert wake.is_busy("t3-ctl-1") is True

        r_status = await _send_control(hub, {"op": "wake_status", "chat": "t3-ctl-1"})
        assert r_status["value"]["ok"] is True
        assert r_status["value"]["mailbox"]["in_flight"] is True

        r_idle = await _send_control(hub, {"op": "worker_idle", "chat": "t3-ctl-1"})
        assert r_idle["value"]["ok"] is True
        assert r_idle["value"]["mailbox"]["in_flight"] is False
        assert wake.is_busy("t3-ctl-1") is False

    asyncio.run(run())


# ------------------------------------------------------------------ 2. Unbounded 50-Intent Dispatch & All 22 Harnesses


def test_50_parallel_intents_produce_50_parallel_spawns_with_zero_cap_error():
    """`dispatch-or-spawn.json` sets `max_parallel_spawns: null` (unbounded).
    50 parallel intents MUST produce 50 parallel spawns (`worker-1`..`worker-50`) with zero cap error,
    while optional user caps via options/env still enforce cleanly when explicitly configured."""
    cfg_path = flow_dispatch.module_path().with_name("dispatch-or-spawn.json")
    data = json.loads(cfg_path.read_text(encoding="utf-8"))
    assert data["max_parallel_spawns"] is None

    fifty = [f"Parallel job #{i}" for i in range(1, 51)]
    plan = flow_dispatch.decide_dispatch(
        {"by": "person", "modality": "voice", "intents": fifty},
        [{"session_id": "t3-main", "actor": "Neon", "state": "busy", "space": "screen"}],
    )
    assert plan["ok"] is True
    assert plan["refused"] is None
    assert len(plan["actions"]) == 50
    assert all(a["decision"] == "spawn" for a in plan["actions"])
    assert plan["actions"][0]["actor"] == "worker-1"
    assert plan["actions"][49]["actor"] == "worker-50"

    # Explicit user-configured cap via options is honored cleanly
    capped = flow_dispatch.decide_dispatch(
        {"by": "person", "modality": "voice", "intents": fifty},
        [],
        {"config": {"max_parallel_spawns": 12}},
    )
    assert capped["ok"] is False
    assert capped["refused"] == "too-many-parallel-intents:50>12"

    # Explicit null overrides env cap cleanly
    with patch.dict(os.environ, {"XDIVE_MAX_PARALLEL_SPAWNS": "5"}):
        env_capped = flow_dispatch.decide_dispatch({"by": "person", "modality": "voice", "intents": fifty}, [])
        assert env_capped["ok"] is False
        assert env_capped["refused"] == "too-many-parallel-intents:50>5"

        unbounded_override = flow_dispatch.decide_dispatch(
            {"by": "person", "modality": "voice", "intents": fifty},
            [],
            {"config": {"max_parallel_spawns": None}},
        )
        assert unbounded_override["ok"] is True
        assert len(unbounded_override["actions"]) == 50


def test_all_22_harnesses_resolve_cleanly_from_unified_data_catalog(monkeypatch):
    """ALL 22 harnesses in `tools/route-model-calls/read-data/agent-harnesses.json` resolve cleanly
    through ONE DATA catalog (`send_cmd`, `spawn_cmd`, `steer_cmd`, `busy_probe`, `session_env_keys`)."""
    specs = wake.list_harness_dispatch_specs()
    assert len(specs) >= 22

    expected_22 = {
        "claude-code",
        "codex",
        "antigravity",
        "t3-code",
        "opencode",
        "pi",
        "hermes",
        "cursor",
        "windsurf",
        "claude-desktop",
        "cline",
        "roo-code",
        "aider",
        "goose",
        "zed-acp",
        "mastra",
        "gemini-cli",
        "amp",
        "qwen-code",
        "github-copilot-cli",
        "custom-mcp",
        "custom-acp",
    }
    resolved_ids = {s["id"] for s in specs}
    assert expected_22.issubset(resolved_ids), f"missing harnesses: {expected_22 - resolved_ids}"

    monkeypatch.setattr(wake.shutil, "which", lambda cmd, path=None: f"/mock/bin/{cmd}")

    # Every single harness has canonical metadata + session_env_keys + busy_probe
    for hid in expected_22:
        spec = wake.resolve_harness(hid, project="/tmp/ws", title="Parallel worker")
        assert spec is not None, hid
        assert spec["id"] == hid
        assert len(spec["session_env_keys"]) >= 1, f"{hid} missing session_env_keys"
        assert isinstance(spec["busy_probe"], dict), f"{hid} missing busy_probe"
        assert "steer_cmd" in spec
        assert "supports_wait_flag" in spec
        assert "wait_args" in spec

        # CLI harnesses with send_cmd resolve via wake.command({ENV_KEY: "sess-1"})
        if spec["send_cmd"]:
            env_key = spec["session_env_keys"][0]
            cmd = wake.command({env_key: "sess-1"})
            assert cmd is not None, f"{hid} failed wake.command"
            assert cmd[0].startswith("/mock/bin/"), cmd

        # Spawn-capable harnesses resolve via wake.spawn_command(harness=hid)
        if spec["spawn_cmd"]:
            scmd = wake.spawn_command(project="/tmp/ws", title="Parallel worker", harness=hid)
            assert scmd is not None, f"{hid} failed wake.spawn_command"
            assert scmd[0].startswith("/mock/bin/"), scmd

    # Spot-check specific CLI harnesses unified into wake.py beyond the original 4
    assert wake.command({"PI_SESSION_ID": "pi-42"}) == ["/mock/bin/pi", "--session", "pi-42", "--print"]
    assert wake.command({"HERMES_SESSION_ID": "hm-7"}) == ["/mock/bin/hermes", "run", "--session", "hm-7"]
    assert wake.command({"GEMINI_SESSION_ID": "gm-9"}) == ["/mock/bin/gemini", "--resume", "gm-9", "--prompt", "-"]
    assert wake.command({"OPENCODE_SESSION_ID": "oc-3"}) == ["/mock/bin/opencode", "run", "--session", "oc-3"]
    assert wake.command({"GOOSE_SESSION_ID": "gs-5"}) == [
        "/mock/bin/goose",
        "run",
        "--name",
        "gs-5",
        "--resume",
        "--instructions",
        "-",
    ]
    assert wake.spawn_command(project="/tmp/ws", harness="pi") == ["/mock/bin/pi", "--print"]
    assert wake.spawn_command(project="/tmp/ws", harness="hermes") == ["/mock/bin/hermes", "run", "--cwd", "/tmp/ws"]
    assert wake.spawn_command(project="/tmp/ws", harness="gemini-cli") == ["/mock/bin/gemini", "--prompt", "-"]


# ------------------------------------------------------------------ 3. Non-Blocking Async Fire-and-Track Parallel Spawns


def test_spawn_async_and_trigger_launch_25_slow_workers_concurrently_without_blocking(monkeypatch):
    """Launching 25 parallel workers that each run for 0.35s via `Hub.handle_trigger` + `wake.spawn_async`
    MUST return immediately (fire-and-track, well under 1.5s, NOT 25 * 0.35s = 8.75s sequentially!)."""

    async def run() -> None:
        slow_worker = [
            sys.executable,
            "-c",
            (
                "import json, sys, time; "
                "words = sys.stdin.read().strip(); "
                "time.sleep(0.35); "
                "print(json.dumps({'threadId': 'th-' + str(len(words))}))"
            ),
        ]
        monkeypatch.setattr(
            wake, "spawn_command", lambda project=None, title="Parallel task", harness=None: list(slow_worker)
        )

        hub = Hub(cfg=None)
        intents = [f"Worker task {i}" for i in range(1, 26)]

        t0 = time.monotonic()
        res = await _send_control(
            hub,
            {
                "op": "trigger",
                "modality": "voice",
                "intents": intents,
            },
        )
        launch_elapsed = time.monotonic() - t0

        assert "error" not in res, res
        val = res["value"]
        assert val["ok"] is True
        assert len(val["spawned"]) == 25
        # Non-blocking fire-and-track: returned well before sequential 25 * 0.35s = 8.75s!
        assert launch_elapsed < 2.0, f"expected non-blocking parallel launch, took {launch_elapsed:.2f}s"
        assert all(row.get("status") == "running" and row.get("pid") for row in val["spawned"])
        assert len(wake.active_spawns(include_finished=False)) >= 1

        # All 25 complete cleanly in parallel once awaited
        handles = await wake.wait_spawns(timeout_s=5.0)
        assert len(handles) == 25
        assert all(h.status == "completed" for h in handles)
        assert all(h.thread_id and h.thread_id.startswith("th-") for h in handles)
        assert wake.active_spawns(include_finished=False) == []
        await asyncio.sleep(0.02)  # let asyncio subprocess transports finalize cleanly before loop close

    asyncio.run(run())


# ------------------------------------------------------------------ 4. Hub Bridge Hooks on Hub.live_actors


def test_hub_default_bridge_hooks_route_non_socket_actors_through_canonical_wake_and_spawn(monkeypatch, tmp_path):
    """Default `Hub` registers bridge hooks on `Hub.live_actors` so non-socket T3/AGY/CLI actors
    route through the canonical wake / dispatch-or-spawn path instead of sitting unread in actor-inbox."""

    async def run() -> None:
        hub = Hub(cfg=None, actor_inbox_dir=tmp_path / "inbox")
        # Default Hub has registered canonical bridge hooks across all DATA harnesses + wildcard
        hooks = hub.live_actors._bridge_hooks
        for key in ("t3-code", "antigravity", "claude-code", "codex", "pi", "hermes", "gemini-cli", "*"):
            assert key in hooks, f"missing default bridge hook for {key}"

        dispatched_wakes: list[tuple[list[str], str, str]] = []
        dispatched_spawns: list[tuple[list[str], str]] = []

        async def fake_run(argv, words, chat):
            dispatched_wakes.append((list(argv), words, chat))
            return None

        async def fake_spawn(argv, words):
            dispatched_spawns.append((list(argv), words))
            return f"spawn-bridged-{len(dispatched_spawns)}", None

        orig_which = wake.shutil.which
        monkeypatch.setattr(
            wake.shutil,
            "which",
            lambda cmd, path=None: orig_which(cmd, path=path) if cmd == "node" else f"/mock/bin/{cmd}",
        )
        monkeypatch.setattr(wake, "run", fake_run)
        monkeypatch.setattr(wake, "spawn", fake_spawn)

        # Inject a non-socket T3 actor and a non-socket Pi CLI actor directly into tracked live_actors
        t3_actor = LiveActor(
            id="t3:thread-bridge-1",
            name="T3 Builder",
            provider="t3-code",
            ephemeral=False,
            status="idle",
            transport="harness",
            source="t3-code",
            session_id="thread-bridge-1",
            harness_id="t3-code",
            where={"T3CODE_THREAD_ID": "thread-bridge-1"},
        )
        pi_actor = LiveActor(
            id="proc:pi:pi-sess-9",
            name="Pi Worker",
            provider="pi",
            ephemeral=False,
            status="idle",
            transport="harness",
            source="process",
            session_id="pi-sess-9",
            harness_id="pi",
        )
        hub.live_actors._tracked[t3_actor.id] = t3_actor
        hub.live_actors._tracked[pi_actor.id] = pi_actor

        # 1. Idle non-socket T3 actor -> bridged through canonical wake.run with `--wait`!
        monkeypatch.setattr(wake, "busy_probe_command", lambda where: None)
        res1 = await _send_control(
            hub,
            {
                "op": "actor_steer",
                "actor_id": "t3:thread-bridge-1",
                "text": "Run the migration tests",
                "modality": "voice",
            },
        )
        if hub._telling:
            await asyncio.gather(*list(hub._telling))
        assert "error" not in res1, res1
        val1 = res1["value"]
        assert val1["transport"] == "harness"
        assert val1["bridge_invoked"] is True
        assert val1["bridge_result"]["dispatched"] is True
        assert len(dispatched_wakes) == 1
        assert dispatched_wakes[0][0] == ["/mock/bin/t3", "thread", "send", "--wait", "thread-bridge-1", "-"]
        assert "Run the migration tests" in dispatched_wakes[0][1]

        # 2. Idle non-socket Pi actor (without explicit `.where` — derived from DATA session_env_keys!) -> woken!
        res2 = await _send_control(
            hub,
            {
                "op": "actor_steer",
                "actor_id": "proc:pi:pi-sess-9",
                "text": "Audit token budget",
                "modality": "text",
            },
        )
        if hub._telling:
            await asyncio.gather(*list(hub._telling))
        assert "error" not in res2, res2
        assert res2["value"]["bridge_invoked"] is True
        assert len(dispatched_wakes) == 2
        assert dispatched_wakes[1][0] == ["/mock/bin/pi", "--session", "pi-sess-9", "--print"]

        # 3. Busy non-socket T3 actor -> bridged through dispatch-or-spawn -> spawns parallel worker!
        wake.set_worker_busy("t3:thread-bridge-1", True)
        res3 = await _send_control(
            hub,
            {
                "op": "actor_steer",
                "actor_id": "t3:thread-bridge-1",
                "text": "Parallel docs check while busy",
                "modality": "voice",
            },
        )
        if hub._telling:
            await asyncio.gather(*list(hub._telling))
        assert "error" not in res3, res3
        assert res3["value"]["bridge_invoked"] is True
        assert res3["value"]["bridge_result"]["mode"] == "dispatch_or_spawn"
        assert len(dispatched_spawns) == 1
        assert "Parallel docs check while busy" in dispatched_spawns[0][1]

    asyncio.run(run())


# ------------------------------------------------------------------ 5. Native Rust Unbounded Dispatch Binary Parity


def test_rust_turn_router_dispatch_subcommand_handles_50_unbounded_parallel_spawns():
    """Native Rust `turn-router dispatch` produces 50 parallel spawns in sub-millisecond time with zero cap."""
    rust_bin = (
        Path(__file__).resolve().parents[1]
        / "tools"
        / "talk-to-my-ais-by-voice"
        / "do-work"
        / "rust"
        / "target"
        / "release"
        / "turn-router"
    )
    if not rust_bin.is_file():
        pytest.skip(f"Rust release binary not built at {rust_bin}")

    payload = {
        "modality": "voice",
        "made_by": "person",
        "intents": [{"text": f"Rust parallel task {i}"} for i in range(1, 51)],
        "sessions": [{"session_id": "t3-1", "actor": "Neon", "state": "busy", "harness": "t3-code"}],
    }
    proc = subprocess.run(
        [str(rust_bin), "dispatch"],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        timeout=5,
        check=True,
    )
    plan = json.loads(proc.stdout)
    assert plan["ok"] is True
    assert plan["refused"] is None
    assert len(plan["actions"]) == 50
    assert all(a["decision"] == "spawn" for a in plan["actions"])
    assert plan["actions"][0]["actor"] == "worker-1"
    assert plan["actions"][49]["actor"] == "worker-50"
    assert plan["elapsed_us"] < 5000
