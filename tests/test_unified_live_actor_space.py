"""Tests for V80-18: Unified Two-Way Live Actor Space.

Verifies:
1. ONE unified deduplicated actor list across simulated live Antigravity subagents,
   persistent Antigravity/T3 sessions, active CLI/harness processes (Claude Code,
   Codex, OpenCode, Hermes, Pi), and socket-present actors (e.g. Neon on `op: "present"`).
2. Smooth ephemeral lifecycle: active subagent joins (`working`) -> finishes ->
   transitions to `dissolving` with `dissolving_progress` -> cleanly removed after
   grace window while persistent actors stay parked.
3. Real two-way steering (`actor_steer` / `route_to_actor` + Session voice/text)
   across `voice`, `text`, and `gesture` modalities for both socket-present actors
   and inbox/harness-bridged actors (with HMAC-SHA256 signed envelopes).
4. Zero fake actors (`Ada`, `Theo`, `Mina`) in live discovery or Hub runtime.
"""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path

import pytest

from xdive.config import Config
from xdive.live import (
    LiveActorRegistry,
    ProcessInfo,
    normalize_provider,
    safe_actor_filename,
    verify_steering_envelope,
)
from xdive.server import Hub
from xdive.server.session import Session

FORBIDDEN_FAKE_ACTORS = {"Ada", "Theo", "Mina"}


class FakeClock:
    def __init__(self, start: float = 1000.0, wall: float = 1_797_640_000.0) -> None:
        self.t = start
        self.wall = wall

    def mono(self) -> float:
        return self.t

    def wall_time(self) -> float:
        return self.wall

    def advance(self, seconds: float) -> None:
        self.t += seconds
        self.wall += seconds


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode() + b"\n")
    reader.feed_eof()
    chunks = bytearray()

    class FakeWriter:
        def write(self, data: bytes) -> None:
            chunks.extend(data)

        async def drain(self) -> None:
            pass

        def close(self) -> None:
            pass

    await hub.control(reader, FakeWriter())
    return json.loads(bytes(chunks).decode())


async def _start_present(hub: Hub, req: dict) -> tuple[asyncio.StreamReader, asyncio.Task, bytearray]:
    """Open a long-lived `op: "present"` socket connection on `hub` and wait for ack."""
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode() + b"\n")
    chunks = bytearray()
    acked = asyncio.Event()

    class PresentWriter:
        def write(self, data: bytes) -> None:
            chunks.extend(data)
            if b"\n" in chunks:
                acked.set()

        async def drain(self) -> None:
            pass

        def close(self) -> None:
            pass

    task = asyncio.create_task(hub.control(reader, PresentWriter()))
    await asyncio.wait_for(acked.wait(), timeout=2.0)
    return reader, task, chunks


def _write_agy_conversation(
    root: Path,
    conv_id: str,
    entries: list[dict],
    *,
    meta: dict | None = None,
    mtime: float | None = None,
) -> Path:
    conv_dir = root / "acct-hash" / "antigravity-acp" / "brain" / conv_id
    logs_dir = conv_dir / ".system_generated" / "logs"
    logs_dir.mkdir(parents=True, exist_ok=True)
    transcript = logs_dir / "transcript.jsonl"
    transcript.write_text("\n".join(json.dumps(e) for e in entries) + "\n", encoding="utf-8")
    if meta is not None:
        (conv_dir / "metadata.json").write_text(json.dumps(meta), encoding="utf-8")
    if mtime is not None:
        os.utime(transcript, (mtime, mtime))
    return transcript


# ------------------------------------------------------------------ 1. Unified Deduplicated Discovery


def test_unified_discovery_merges_antigravity_cli_and_socket_neon_without_duplicates(tmp_path: Path):
    async def run():
        clock = FakeClock()
        agy_root = tmp_path / "agy"
        t3_root = tmp_path / "t3"
        t3_root.mkdir()
        inbox_dir = tmp_path / "inbox"

        # 1. Active ephemeral Antigravity subagent (working)
        _write_agy_conversation(
            agy_root,
            "subagent-v80-18",
            [
                {
                    "step_index": 0,
                    "source": "SYSTEM",
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": "[Message] timestamp=2026-12-19T00:50:00Z sender=parent-1 content=You are implementing **V80-18: Unified Live Actor Space**",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "RUNNING",
                    "model": "gemini-4-neon-high",
                    "thinking": "Building local_actors.py discovery bridge",
                },
            ],
            meta={"role": "V80-18 Builder", "ephemeral": True},
            mtime=clock.wall - 2.0,
        )

        # 2. Antigravity conversation that ALSO connects over socket as `Neon` (must deduplicate!)
        _write_agy_conversation(
            agy_root,
            "conv-neon-main",
            [
                {
                    "step_index": 0,
                    "source": "USER",
                    "type": "USER_MESSAGE",
                    "status": "DONE",
                    "content": "Coordinate V80 release tracks",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "RUNNING",
                    "thinking": "Reviewing live actor space architecture",
                },
            ],
            meta={"name": "Neon", "ephemeral": False, "working_on": "Coordinating V80 swarm"},
            mtime=clock.wall - 1.0,
        )

        # 3. Active T3 Code thread
        t3_file = t3_root / "thread-42.json"
        t3_file.write_text(
            json.dumps(
                {
                    "thread_id": "t3-thread-42",
                    "title": "Design Polish",
                    "provider": "t3-code",
                    "status": "working",
                    "working_on": "Refining Liquid Glass motion",
                    "ephemeral": False,
                }
            ),
            encoding="utf-8",
        )
        os.utime(t3_file, (clock.wall - 3.0, clock.wall - 3.0))

        # 4. Simulated active CLI harness processes: Claude Code (persistent), Codex (ephemeral exec),
        #    OpenCode, Hermes, Pi, PLUS a duplicate Claude process that matches a socket actor!
        processes = [
            ProcessInfo(
                pid=4101,
                ppid=1,
                stat="S+",
                command="claude --cwd /workspace/xdive",
                cwd="/workspace/xdive",
            ),
            ProcessInfo(
                pid=4102,
                ppid=1,
                stat="S",
                command="codex exec --cd /workspace/freefall fix flaky test",
                cwd="/workspace/freefall",
            ),
            ProcessInfo(
                pid=4103,
                ppid=1,
                stat="S",
                command="opencode --cwd /workspace/app",
                cwd="/workspace/app",
            ),
            ProcessInfo(
                pid=4104,
                ppid=1,
                stat="S",
                command="hermes --dir /workspace/agent",
                cwd="/workspace/agent",
            ),
            ProcessInfo(
                pid=4105,
                ppid=1,
                stat="S",
                command="pi --cwd /workspace/tools",
                cwd="/workspace/tools",
            ),
            # Noise processes that must NEVER appear as actors
            ProcessInfo(pid=4199, ppid=1, stat="S", command="grep claude /tmp/log.txt"),
            ProcessInfo(pid=4200, ppid=1, stat="Z", command="codex exec zombie"),
        ]

        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[t3_root],
            process_scanner=lambda: list(processes),
            inbox_dir=inbox_dir,
            signing_key=b"test-signing-key-v80-18-00000001",
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)
        hub.hearing.clock = clock.mono

        # Connect socket-present Neon with matching AGY_CONVERSATION_ID
        reader, task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_neon",
                "kind": "antigravity",
                "name": "Neon",
                "provider": "antigravity",
                "ephemeral": False,
                "where": {"AGY_CONVERSATION_ID": "conv-neon-main"},
            },
        )
        try:
            res = await _send_control(hub, {"op": "actors_live"})
            assert "error" not in res, res
            val = res["value"]
            assert val["ok"] is True
            actors = val["actors"]

            # Zero fake actors
            names = {a["name"] for a in actors}
            assert not (names & FORBIDDEN_FAKE_ACTORS), f"Fake actors leaked: {names & FORBIDDEN_FAKE_ACTORS}"

            # Neon appears ONCE (deduplicated between socket `present` and Antigravity disk transcript)
            neons = [a for a in actors if a["name"] == "Neon"]
            assert len(neons) == 1, f"Duplicate Neon entries: {neons}"
            neon = neons[0]
            assert neon["provider"] == "antigravity"
            assert neon["ephemeral"] is False
            assert neon["transport"] == "socket"
            assert neon["session_id"] == "conv-neon-main"
            assert neon["working_on"] == "Coordinating V80 swarm"  # enriched from disk!

            # Ephemeral Antigravity subagent joined the exact same unified list
            sub = next(a for a in actors if a["name"] == "V80-18 Builder")
            assert sub["provider"] == "antigravity"
            assert sub["ephemeral"] is True
            assert sub["status"] == "working"
            assert sub["transport"] == "inbox"

            # All real providers present in ONE unified list
            providers = {a["provider"] for a in actors}
            assert {"antigravity", "claude", "codex", "t3-code", "opencode", "hermes", "pi"} <= providers

            # Claude Code (persistent) & Codex (ephemeral exec) flags and task extraction
            claude = next(a for a in actors if a["provider"] == "claude")
            assert claude["ephemeral"] is False
            assert claude["name"] == "Claude Code · xdive"

            codex = next(a for a in actors if a["provider"] == "codex")
            assert codex["ephemeral"] is True
            assert "fix flaky test" in (codex["working_on"] or "")

            # Published `hub.actors` uses live-compatible IDs/names (never `actor:` or `<Harness> in <folder>`)
            assert len(hub.actors) == len(actors)
            for seen in hub.actors:
                assert not seen["id"].startswith("actor:")
                assert " in " not in seen["name"]
                assert seen["provider"] in providers

            # Filtering on `actors_live`
            eph_only = await _send_control(hub, {"op": "actors_live", "ephemeral": True, "refresh": False})
            assert all(a["ephemeral"] is True for a in eph_only["value"]["actors"])
            claude_only = await _send_control(hub, {"op": "actors_live", "provider": "claude", "refresh": False})
            assert len(claude_only["value"]["actors"]) == 1
            assert claude_only["value"]["actors"][0]["provider"] == "claude"
        finally:
            reader.feed_eof()
            await task

    asyncio.run(run())


# ------------------------------------------------------------------ 2. Ephemeral Lifecycle


def test_ephemeral_subagent_dissolves_smoothly_while_persistent_actor_stays_parked(tmp_path: Path):
    clock = FakeClock()
    agy_root = tmp_path / "agy"
    inbox_dir = tmp_path / "inbox"

    # Active ephemeral subagent
    sub_transcript = _write_agy_conversation(
        agy_root,
        "sub-ephemeral-1",
        [
            {
                "step_index": 0,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "You are running as a subagent. Role: Audio Latency Auditor",
            },
            {
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "RUNNING",
                "thinking": "Profiling voice gate latency",
            },
        ],
        mtime=clock.wall - 1.0,
    )

    # Persistent Antigravity session (idle/parked)
    _write_agy_conversation(
        agy_root,
        "main-persistent-1",
        [
            {
                "step_index": 0,
                "source": "USER",
                "type": "USER_MESSAGE",
                "status": "DONE",
                "content": "Main workspace coordinator",
            },
            {
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Ready for next task.",
            },
        ],
        meta={"name": "Workspace Lead", "ephemeral": False, "status": "idle"},
        mtime=clock.wall - 5.0,
    )

    # Cold already-finished ephemeral subagent that was NEVER seen working (must not pollute live list!)
    _write_agy_conversation(
        agy_root,
        "sub-already-done",
        [
            {
                "step_index": 0,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "You are running as a subagent. Role: Old Finished Worker",
            },
            {
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [{"name": "send_message", "args": {"Recipient": "parent"}}],
            },
        ],
        mtime=clock.wall - 10.0,
    )

    registry = LiveActorRegistry(
        antigravity_roots=[agy_root],
        t3_roots=[],
        process_scanner=lambda: [],
        inbox_dir=inbox_dir,
        signing_key=b"test-signing-key-v80-18-00000002",
        clock=clock.mono,
        wall_clock=clock.wall_time,
        dissolve_grace_s=3.0,
        probe_v80_7=False,
    )

    # Step 1: Subagent joins while working; persistent actor is parked; old finished subagent excluded
    actors_t0 = registry.refresh()
    by_id = {a.id: a for a in actors_t0}
    assert "agy:sub-ephemeral-1" in by_id
    assert by_id["agy:sub-ephemeral-1"].ephemeral is True
    assert by_id["agy:sub-ephemeral-1"].status == "working"
    assert by_id["agy:sub-ephemeral-1"].dissolving_progress(clock.mono()) == 0.0
    assert "agy:main-persistent-1" in by_id
    assert by_id["agy:main-persistent-1"].ephemeral is False
    assert by_id["agy:main-persistent-1"].status == "idle"
    assert "agy:sub-already-done" not in by_id

    # Step 2: Subagent finishes its run -> transitions smoothly to `dissolving` (progress = 0.0)
    clock.advance(1.0)
    sub_transcript.write_text(
        json.dumps(
            {
                "step_index": 0,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": "You are running as a subagent. Role: Audio Latency Auditor",
            }
        )
        + "\n"
        + json.dumps(
            {
                "step_index": 2,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "Sent report.",
                "tool_calls": [{"name": "send_message", "args": {"Recipient": "parent"}}],
            }
        )
        + "\n",
        encoding="utf-8",
    )
    os.utime(sub_transcript, (clock.wall, clock.wall))

    actors_t1 = registry.refresh()
    sub_t1 = next(a for a in actors_t1 if a.id == "agy:sub-ephemeral-1")
    assert sub_t1.status == "dissolving"
    assert sub_t1.dissolving_progress(clock.mono()) == 0.0

    # Step 3: Mid-grace (1.5s / 3.0s) -> still dissolving smoothly at ~0.5 progress
    clock.advance(1.5)
    actors_t2 = registry.refresh()
    sub_t2 = next(a for a in actors_t2 if a.id == "agy:sub-ephemeral-1")
    assert sub_t2.status == "dissolving"
    assert sub_t2.dissolving_progress(clock.mono()) == pytest.approx(0.5, abs=0.01)

    # Step 4: Past grace window (+1.6s => 3.1s total) -> ephemeral actor cleanly removed, persistent actor stays parked!
    clock.advance(1.6)
    actors_t3 = registry.refresh()
    ids_t3 = {a.id for a in actors_t3}
    assert "agy:sub-ephemeral-1" not in ids_t3
    assert "agy:main-persistent-1" in ids_t3
    persistent = next(a for a in actors_t3 if a.id == "agy:main-persistent-1")
    assert persistent.status == "idle"
    assert persistent.ephemeral is False


# ------------------------------------------------------------------ 3. Real Two-Way Steering


def test_actor_steer_routes_voice_text_and_gesture_to_socket_and_inbox_and_harness_bridge(tmp_path: Path):
    async def run():
        clock = FakeClock()
        agy_root = tmp_path / "agy"
        inbox_dir = tmp_path / "inbox"
        signing_key = b"test-signing-key-v80-18-steering"

        _write_agy_conversation(
            agy_root,
            "sub-steer-1",
            [
                {
                    "step_index": 0,
                    "source": "SYSTEM",
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": "You are running as a subagent. Role: Design Critic",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "RUNNING",
                },
            ],
            mtime=clock.wall - 1.0,
        )

        processes = [
            ProcessInfo(
                pid=5201,
                ppid=1,
                stat="S+",
                command="claude --cwd /workspace/xdive",
                cwd="/workspace/xdive",
            )
        ]

        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[],
            process_scanner=lambda: list(processes),
            inbox_dir=inbox_dir,
            signing_key=signing_key,
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )

        # Register a V80-7 harness bridge hook for `claude-code`
        bridge_calls: list[tuple[str, dict]] = []

        def claude_bridge(actor, envelope):
            bridge_calls.append((actor.id, envelope))
            return {"accepted": True, "harness": actor.harness_id}

        registry.register_bridge_hook("claude-code", claude_bridge)

        hub = Hub(cfg=None, live_actor_registry=registry)
        hub.hearing.clock = clock.mono

        reader, task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_neon",
                "kind": "antigravity",
                "name": "Neon",
                "provider": "antigravity",
            },
        )
        try:
            # Refresh unified space
            live = await _send_control(hub, {"op": "actors_live"})
            assert live["value"]["count"] == 3

            # A. Steer socket-present Neon via VOICE, TEXT, and GESTURE
            for modality, text, gesture in (
                ("voice", "Neon check the build status", None),
                ("text", "Pause the deploy", None),
                ("gesture", "Focus this window", {"kind": "point", "x": 640, "y": 320}),
            ):
                receipt = await _send_control(
                    hub,
                    {
                        "op": "actor_steer",
                        "actor_id": "present:mcp_neon#neon",
                        "text": text,
                        "modality": modality,
                        **({"gesture": gesture} if gesture else {}),
                    },
                )
                assert "error" not in receipt, receipt
                val = receipt["value"]
                assert val["ok"] is True
                assert val["transport"] == "socket"
                assert val["delivered_via"] == ["socket"]
                assert val["socket_queued"] is True
                assert val["modality"] == modality
                assert val["actor_name"] == "Neon"

            neon_listener = hub.hearing.listeners["mcp_neon#neon"]
            assert len(neon_listener.heard) == 3
            assert [h["modality"] for h in neon_listener.heard] == ["voice", "text", "gesture"]
            assert neon_listener.heard[2]["gesture"] == {"kind": "point", "x": 640, "y": 320}

            # B. Steer inbox-backed Antigravity subagent via VOICE & GESTURE (signed JSONL inbox)
            sub_res = await _send_control(
                hub,
                {
                    "op": "actor_steer",
                    "actor_id": "agy:sub-steer-1",
                    "text": "Tighten the popover spacing by 2px",
                    "modality": "voice",
                },
            )
            assert "error" not in sub_res, sub_res
            sub_val = sub_res["value"]
            assert sub_val["transport"] == "inbox"
            assert sub_val["delivered_via"] == ["inbox"]
            assert sub_val["bridge_invoked"] is False
            inbox_file = Path(sub_val["inbox_path"])
            assert inbox_file.is_file()
            envelope = json.loads(inbox_file.read_text(encoding="utf-8").splitlines()[-1])
            assert envelope["actor_id"] == "agy:sub-steer-1"
            assert envelope["modality"] == "voice"
            assert envelope["text"] == "Tighten the popover spacing by 2px"
            assert verify_steering_envelope(envelope, signing_key) is True
            # Tamper detection
            tampered = {**envelope, "text": "tampered"}
            assert verify_steering_envelope(tampered, signing_key) is False

            # C. Steer Claude Code CLI actor via TEXT + registered V80-7 harness bridge hook
            claude_res = await _send_control(
                hub,
                {
                    "op": "actor_steer",
                    "actor_id": "Claude Code · xdive",  # resolves by name too!
                    "text": "Run pytest on local_actors",
                    "modality": "text",
                },
            )
            assert "error" not in claude_res, claude_res
            cval = claude_res["value"]
            assert cval["transport"] == "harness"
            assert cval["delivered_via"] == ["inbox", "harness"]
            assert cval["bridge_invoked"] is True
            assert cval["bridge_harness"] == "claude-code"
            assert cval["bridge_result"] == {"accepted": True, "harness": "claude-code"}
            assert len(bridge_calls) == 1
            assert verify_steering_envelope(bridge_calls[0][1], signing_key) is True

            # D. Validation / fail-closed error handling
            bad_mod = await _send_control(
                hub,
                {"op": "actor_steer", "actor_id": "agy:sub-steer-1", "text": "hi", "modality": "telepathy"},
            )
            assert "error" in bad_mod

            missing_actor = await _send_control(
                hub,
                {"op": "actor_steer", "actor_id": "nonexistent-actor", "text": "hi", "modality": "text"},
            )
            assert "error" in missing_actor

            empty_text = await _send_control(
                hub,
                {"op": "actor_steer", "actor_id": "agy:sub-steer-1", "text": "   ", "modality": "text"},
            )
            assert "error" in empty_text
        finally:
            reader.feed_eof()
            await task

    asyncio.run(run())


def test_session_voice_and_text_steer_unified_live_actor(tmp_path: Path):
    """Voice (`Session.listen`) and typed text (`input.text.append`) steer discovered live actors seamlessly."""

    async def run():
        clock = FakeClock()
        agy_root = tmp_path / "agy"
        inbox_dir = tmp_path / "inbox"
        signing_key = b"test-signing-key-v80-18-session!"

        _write_agy_conversation(
            agy_root,
            "sub-voice-target",
            [
                {
                    "step_index": 0,
                    "source": "SYSTEM",
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": "You are running as a subagent. Role: Nova",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "RUNNING",
                },
            ],
            mtime=clock.wall - 1.0,
        )

        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[],
            process_scanner=lambda: [],
            inbox_dir=inbox_dir,
            signing_key=signing_key,
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        registry.refresh()

        emitted: list[dict] = []

        class FakeWS:
            async def send(self, msg: str) -> None:
                emitted.append(json.loads(msg))

        cfg = Config(provider="fake:demo", decider="fake", stt="fake:noop", data_dir=str(tmp_path / "data"))
        session = Session(cfg, FakeWS())
        session.live_actors = registry

        # Voice utterance naming live subagent "Nova"
        await session.listen(b"", transcript="Nova, check the unit tests")
        # Typed text targeting by explicit `actor_id` (e.g. clicked chip focus)
        await session.receive(
            json.dumps(
                {
                    "type": "input.text.append",
                    "data": {"text": "Also run ruff check", "actor_id": "agy:sub-voice-target"},
                }
            )
        )

        inbox_file = inbox_dir / f"{safe_actor_filename('agy:sub-voice-target')}.jsonl"
        assert inbox_file.is_file()
        lines = [json.loads(line) for line in inbox_file.read_text(encoding="utf-8").splitlines()]
        assert len(lines) == 2
        assert lines[0]["modality"] == "voice"
        assert "check the unit tests" in lines[0]["text"]
        assert lines[1]["modality"] == "text"
        assert lines[1]["text"] == "Also run ruff check"
        assert all(verify_steering_envelope(row, signing_key) for row in lines)
        assert any(
            ev.get("type") == "computer.label.updated" and ev.get("data", {}).get("detail") == "Sent to Nova"
            for ev in emitted
        )
        await session.close()

    asyncio.run(run())


# ------------------------------------------------------------------ 4. Zero Fake Actors & Safety


def test_zero_fake_actors_in_empty_live_discovery(tmp_path: Path):
    clock = FakeClock()
    registry = LiveActorRegistry(
        antigravity_roots=[tmp_path / "empty-agy"],
        t3_roots=[tmp_path / "empty-t3"],
        process_scanner=lambda: [],
        inbox_dir=tmp_path / "inbox",
        signing_key=b"test-signing-key-v80-18-empty000",
        clock=clock.mono,
        wall_clock=clock.wall_time,
        probe_v80_7=False,
    )
    hub = Hub(cfg=None, live_actor_registry=registry)
    res = asyncio.run(_send_control(hub, {"op": "actors_live"}))
    assert res["value"]["ok"] is True
    assert res["value"]["actors"] == []
    assert hub.actors == []

    # L030: old duplicated src/xdive/live/local_actors.py is deleted; canonical tool lives in tools/
    repo_root = Path(__file__).resolve().parents[1]
    assert not (repo_root / "src" / "xdive" / "live" / "local_actors.py").exists()
    local_actors_src = repo_root / "tools" / "actor-rows-from-ai-sessions" / "do-work" / "local_actors.py"
    src_text = local_actors_src.read_text(encoding="utf-8")
    for fake in FORBIDDEN_FAKE_ACTORS:
        assert f'"{fake}"' not in src_text
        assert f"'{fake}'" not in src_text


def test_provider_normalization_and_safe_inbox_filenames():
    assert normalize_provider("antigravity") == "antigravity"
    assert normalize_provider("agy") == "antigravity"
    assert normalize_provider("claude-code") == "claude"
    assert normalize_provider("anthropic") == "claude"
    assert normalize_provider("codex") == "codex"
    assert normalize_provider("openai") == "openai"
    assert normalize_provider("t3-code") == "t3-code"
    assert normalize_provider("opencode") == "opencode"
    assert normalize_provider("hermes") == "hermes"
    assert normalize_provider("pi-agent") == "pi"
    assert normalize_provider("cursor-agent") == "cursor"

    # Path traversal defense on inbox filenames
    safe = safe_actor_filename("../../etc/passwd")
    assert "/" not in safe
    assert ".." not in safe
    assert safe


def test_deduplicates_socket_present_claude_with_running_cli_process_by_session_id(tmp_path: Path):
    async def run():
        clock = FakeClock()
        processes = [
            ProcessInfo(
                pid=6101,
                ppid=1,
                stat="S+",
                command="claude --resume sess-claude-99 --cwd /workspace/xdive",
                cwd="/workspace/xdive",
            )
        ]
        registry = LiveActorRegistry(
            antigravity_roots=[],
            t3_roots=[],
            process_scanner=lambda: list(processes),
            inbox_dir=tmp_path / "inbox",
            signing_key=b"test-signing-key-v80-18-dedupe99",
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)
        hub.hearing.clock = clock.mono

        reader, task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_claude_1",
                "kind": "claude-code",
                "name": "Claude Worker",
                "where": {"CLAUDE_CODE_SESSION_ID": "sess-claude-99"},
            },
        )
        try:
            res = await _send_control(hub, {"op": "actors_live"})
            actors = res["value"]["actors"]
            assert len(actors) == 1, f"Expected single deduplicated actor, got {actors}"
            actor = actors[0]
            assert actor["name"] == "Claude Worker"
            assert actor["provider"] == "claude"
            assert actor["transport"] == "socket"
            assert actor["session_id"] == "sess-claude-99"
            assert actor["pid"] == 6101
            assert actor["cwd"] == "/workspace/xdive"
        finally:
            reader.feed_eof()
            await task

    asyncio.run(run())


def test_ephemeral_cli_worker_exiting_dissolves_then_clears(tmp_path: Path):
    clock = FakeClock()
    running = [
        ProcessInfo(
            pid=7201,
            ppid=1,
            stat="S",
            command="codex exec --cd /workspace/xdive audit tests",
            cwd="/workspace/xdive",
        ),
        ProcessInfo(
            pid=7202,
            ppid=1,
            stat="S+",
            command="claude --cwd /workspace/xdive",
            cwd="/workspace/xdive",
        ),
    ]
    registry = LiveActorRegistry(
        antigravity_roots=[],
        t3_roots=[],
        process_scanner=lambda: list(running),
        inbox_dir=tmp_path / "inbox",
        signing_key=b"test-signing-key-v80-18-cliexit!",
        clock=clock.mono,
        wall_clock=clock.wall_time,
        dissolve_grace_s=2.0,
        probe_v80_7=False,
    )

    first = registry.refresh()
    assert len(first) == 2
    codex = next(a for a in first if a.provider == "codex")
    assert codex.ephemeral is True
    assert codex.status == "working"

    # Ephemeral codex exec finishes and exits; persistent claude stays running
    running.pop(0)
    clock.advance(0.5)
    mid = registry.refresh()
    codex_mid = next(a for a in mid if a.provider == "codex")
    assert codex_mid.status == "dissolving"
    assert codex_mid.dissolving_progress(clock.mono()) == 0.0

    clock.advance(1.0)
    mid2 = registry.refresh()
    codex_mid2 = next(a for a in mid2 if a.provider == "codex")
    assert codex_mid2.status == "dissolving"
    assert codex_mid2.dissolving_progress(clock.mono()) == pytest.approx(0.5, abs=0.01)

    clock.advance(1.2)
    final = registry.refresh()
    assert [a.provider for a in final] == ["claude"]


def test_real_local_discovery_smoke_never_crashes_and_never_injects_fake_actors(tmp_path: Path):
    registry = LiveActorRegistry(inbox_dir=tmp_path / "inbox", signing_key=b"test-signing-key-v80-18-smoke000")
    actors = registry.refresh()
    assert isinstance(actors, list)
    names = {a.name for a in actors}
    assert not (names & FORBIDDEN_FAKE_ACTORS), f"Fake actors found in real live discovery: {names}"
    for actor in actors:
        d = actor.to_live_dict()
        assert d["id"] and d["name"] and d["provider"]
        assert isinstance(d["ephemeral"], bool)
        assert d["status"] in ("working", "idle", "dissolving")
        assert d["transport"] in ("socket", "inbox", "harness", "wake")


def test_antigravity_parent_merges_with_socket_neon_while_all_subagents_get_roles_and_spoken_names(tmp_path: Path):
    """Bug 1 regression:
    - `agy acp --app-data-dir antigravity-acp` & macOS `.app/Contents/` helpers never emit noise rows.
    - `present:t3-neon-5bab9ceb#neon` merges with persistent parent `agy:7540c7ed-...` (zero duplicate parent).
    - ALL spawned subagents (`3339be72`, `80d8a5db`, `252a0324`) stay separate, stay `"working"` across
      Antigravity `GENERIC` tool-result rows, extract their real parent `invoke_subagent` Role, and get
      unique pronounceable call-names from `give-each-ai-a-name-and-voice` (never `"Antigravity · <8hex>"`).
    """

    async def run():
        clock = FakeClock()
        agy_root = tmp_path / "agy"
        inbox_dir = tmp_path / "inbox"

        parent_id = "7540c7ed-33d6-49d5-afe5-806169cb5839"
        child_a = "3339be72-e42d-44ad-ab7b-1c2d61513075"
        child_b = "80d8a5db-1111-4444-8888-aaaaaaaaaaaa"

        # Parent transcript spawning two subagents via invoke_subagent + GENERIC Created results
        _write_agy_conversation(
            agy_root,
            parent_id,
            [
                {
                    "step_index": 0,
                    "source": "USER",
                    "type": "USER_INPUT",
                    "status": "DONE",
                    "content": "<USER_REQUEST>Ship the fixes</USER_REQUEST>",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "tool_calls": [
                        {
                            "name": "invoke_subagent",
                            "args": {"Role": '"Voice Gate & Multi-Target Fixer"', "TypeName": '"self"'},
                        },
                        {
                            "name": "invoke_subagent",
                            "args": {"Role": '"Subagent Auto-Discovery Fixer"', "TypeName": '"self"'},
                        },
                    ],
                },
                {
                    "step_index": 2,
                    "source": "SYSTEM",
                    "type": "GENERIC",
                    "status": "DONE",
                    "content": (
                        "Created the following subagent:\n"
                        + json.dumps(
                            {
                                "conversationId": child_a,
                                "workspaceUris": ["file:///srv/test-home/dev/xdive"],
                            }
                        )
                    ),
                },
                {
                    "step_index": 3,
                    "source": "SYSTEM",
                    "type": "GENERIC",
                    "status": "DONE",
                    "content": (
                        "Created the following subagent:\n"
                        + json.dumps(
                            {
                                "conversationId": child_b,
                                "workspaceUris": ["file:///srv/test-home/dev/xdive"],
                            }
                        )
                    ),
                },
            ],
            mtime=clock.wall - 1.0,
        )

        # Child A currently mid-turn on a GENERIC tool result (must stay "working", NOT "idle"!)
        _write_agy_conversation(
            agy_root,
            child_a,
            [
                {
                    "step_index": 0,
                    "source": "SYSTEM",
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": f"[Message] timestamp=2026-12-19T14:13:19Z sender={parent_id} content=Fix voice gate",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "tool_calls": [{"name": "read_file", "args": {"Path": "/tmp/a.py"}}],
                },
                {
                    "step_index": 2,
                    "source": "SYSTEM",
                    "type": "GENERIC",
                    "status": "DONE",
                    "content": "Showing lines 1-50",
                },
            ],
            mtime=clock.wall - 12.0,
        )

        # Child B currently running a tool command
        _write_agy_conversation(
            agy_root,
            child_b,
            [
                {
                    "step_index": 0,
                    "source": "SYSTEM",
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": f"[Message] timestamp=2026-12-19T14:13:19Z sender={parent_id} content=Fix popover",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "RUNNING",
                    "tool_calls": [{"name": "run_command", "args": {"toolSummary": "Run unit tests"}}],
                },
            ],
            mtime=clock.wall - 2.0,
        )

        # Noise processes that MUST be filtered out (`agy acp ...`, Electron/Crashpad `.app/Contents/`)
        noise_procs = [
            ProcessInfo(
                pid=87115,
                ppid=49959,
                stat="Ss",
                command="/srv/test-home/.local/bin/agy acp --gemini-dir /tmp/g --app-data-dir antigravity-acp",
            ),
            ProcessInfo(
                pid=41227,
                ppid=49936,
                stat="S",
                command="/Applications/T3 Code (Nightly).app/Contents/Frameworks/T3 Code (Nightly) Helper (Renderer).app/Contents/MacOS/T3 Code",
            ),
            ProcessInfo(
                pid=81307,
                ppid=1,
                stat="S",
                command="/Applications/ChatGPT.app/Contents/Frameworks/Codex Framework.framework/Helpers/Codex (Aperitif).app/Contents/MacOS/Codex",
            ),
        ]

        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[],
            process_scanner=lambda: list(noise_procs),
            inbox_dir=inbox_dir,
            signing_key=b"test-signing-key-bug1-subagents!",
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)
        hub.hearing.clock = clock.mono

        reader, task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "t3-neon-5bab9ceb",
                "kind": "antigravity",
                "name": "Neon",
                "provider": "antigravity",
                "ephemeral": False,
                "where": {"T3CODE_THREAD_ID": "5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"},
            },
        )
        try:
            res = await _send_control(hub, {"op": "actors_live"})
            actors = res["value"]["actors"]
            ids = {a["id"] for a in actors}

            # Zero daemon/helper noise and zero duplicate parent `agy:7540c7ed-...`
            assert not any(aid.startswith("proc:") for aid in ids), f"Daemon/helper noise leaked: {actors}"
            assert f"agy:{parent_id}" not in ids, f"Parent session was not merged into socket Neon: {actors}"
            assert "present:t3-neon-5bab9ceb#neon" in ids

            # Both distinct child subagents MUST be present and working!
            assert f"agy:{child_a}" in ids
            assert f"agy:{child_b}" in ids
            assert len(actors) == 3

            sub_a = next(a for a in actors if a["id"] == f"agy:{child_a}")
            sub_b = next(a for a in actors if a["id"] == f"agy:{child_b}")
            assert sub_a["status"] == "working"
            assert sub_b["status"] == "working"
            assert sub_a["ephemeral"] is True
            assert sub_b["ephemeral"] is True
            assert not sub_a["name"].startswith("Antigravity · ")
            assert not sub_b["name"].startswith("Antigravity · ")
            assert "Voice Gate" in sub_a["name"]
            assert "Subagent Auto-Discovery" in sub_b["name"]
            assert sub_a["name"].split(" · ")[0] != sub_b["name"].split(" · ")[0]
            assert sub_a["cwd"] == "/srv/test-home/dev/xdive"
            assert sub_b["working_on"] == "Run unit tests"
        finally:
            reader.feed_eof()
            await task

    asyncio.run(run())


def test_hub_multi_target_selection_and_batch_actor_steer(tmp_path: Path):
    """Bug 2 regression: `set_targeted_actors` / `get_targeted_actors` (`[]` = ALL) + N×N `actor_steer`."""

    async def run():
        clock = FakeClock()
        agy_root = tmp_path / "agy"
        inbox_dir = tmp_path / "inbox"

        for cid, role in (("sub-one", "Alpha Worker"), ("sub-two", "Beta Worker"), ("sub-three", "Gamma Worker")):
            _write_agy_conversation(
                agy_root,
                cid,
                [
                    {
                        "step_index": 0,
                        "source": "SYSTEM",
                        "type": "SYSTEM_MESSAGE",
                        "status": "DONE",
                        "content": f"You are running as a subagent. Role: {role}",
                    },
                    {
                        "step_index": 1,
                        "source": "MODEL",
                        "type": "PLANNER_RESPONSE",
                        "status": "RUNNING",
                    },
                ],
                mtime=clock.wall - 1.0,
            )

        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[],
            process_scanner=lambda: [],
            inbox_dir=inbox_dir,
            signing_key=b"test-signing-key-bug2-multitarget",
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)
        await _send_control(hub, {"op": "actors_live"})

        # Default is ALL (`[]`)
        got0 = await _send_control(hub, {"op": "get_targeted_actors"})
        assert got0["value"]["targeted_actor_ids"] == []
        assert got0["value"]["mode"] == "all"

        # Select 2 of 3 agents
        set2 = await _send_control(
            hub,
            {"op": "set_targeted_actors", "targeted_actor_ids": ["agy:sub-one", "agy:sub-three", "agy:sub-one"]},
        )
        assert set2["value"]["targeted_actor_ids"] == ["agy:sub-one", "agy:sub-three"]
        assert set2["value"]["mode"] == "subset"
        assert hub.targeted_actor_ids == ["agy:sub-one", "agy:sub-three"]
        assert hub.live_actors.targeted_actor_ids == ["agy:sub-one", "agy:sub-three"]
        assert getattr(hub.hearing, "targeted_actor_ids", None) == ["agy:sub-one", "agy:sub-three"]

        # Multi-target steer reaches BOTH selected agents in one call
        steered = await _send_control(
            hub,
            {
                "op": "actor_steer",
                "targeted_actor_ids": ["agy:sub-one", "agy:sub-three"],
                "text": "Pause and report progress",
                "modality": "text",
            },
        )
        assert steered["value"]["ok"] is True
        assert steered["value"]["count"] == 2
        assert steered["value"]["actor_ids"] == ["agy:sub-one", "agy:sub-three"]

        # Clear back to ALL (`[]`)
        cleared = await _send_control(hub, {"op": "set_targeted_actors", "targeted_actor_ids": []})
        assert cleared["value"]["targeted_actor_ids"] == []
        assert cleared["value"]["mode"] == "all"

    asyncio.run(run())


def test_t3_code_harness_never_overrides_actual_model_provider_for_socket_and_thread_actors(tmp_path: Path):
    """Regression: T3 Code is a multi-provider IDE harness and must NEVER override an actor's
    actual model/provider badge (`antigravity` / `gemini` / `claude` / `codex`)."""
    import sqlite3

    async def run():
        clock = FakeClock()
        db_path = tmp_path / "statev2.sqlite"
        con = sqlite3.connect(db_path)
        con.executescript(
            """
            CREATE TABLE orchestration_v2_projection_threads (
                thread_id TEXT PRIMARY KEY,
                default_provider TEXT,
                payload_json TEXT,
                updated_at TEXT
            );
            CREATE TABLE orchestration_v2_projection_provider_threads (
                provider_thread_id TEXT PRIMARY KEY,
                thread_id TEXT,
                provider TEXT,
                driver TEXT,
                status TEXT,
                last_run_ordinal INTEGER,
                updated_at TEXT,
                payload_json TEXT
            );
            """
        )
        con.execute(
            "INSERT INTO orchestration_v2_projection_threads VALUES (?, ?, ?, ?)",
            (
                "thread-alec-codex",
                "codex",
                json.dumps({"modelSelection": {"instanceId": "codex", "model": "gpt-6-luna"}}),
                "2026-12-20T07:00:00Z",
            ),
        )
        con.execute(
            "INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            ("pt-1", "thread-alec-codex", "codex", "codex", "active", 42, "2026-12-20T07:00:00Z", "{}"),
        )
        con.execute(
            "INSERT INTO orchestration_v2_projection_threads VALUES (?, ?, ?, ?)",
            (
                "thread-jennifer-agy",
                "antigravity",
                json.dumps({"modelSelection": {"instanceId": "antigravity", "model": "gemini-4-neon"}}),
                "2026-12-20T07:01:00Z",
            ),
        )
        con.execute(
            "INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            ("pt-2", "thread-jennifer-agy", "antigravity", "antigravity", "active", 88, "2026-12-20T07:01:00Z", "{}"),
        )
        con.execute(
            "INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            ("pt-3", "thread-claude-t3", "claudeAgent", "claudeAgent", "active", 10, "2026-12-20T07:02:00Z", "{}"),
        )
        con.commit()
        con.close()

        registry = LiveActorRegistry(
            antigravity_roots=[],
            t3_roots=[],
            t3_state_dbs=[db_path],
            process_scanner=lambda: [],
            inbox_dir=tmp_path / "inbox",
            signing_key=b"test-signing-key-t3-provider-regression",
            clock=clock.mono,
            wall_clock=clock.wall_time,
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)

        r1, t1, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_alec",
                "name": "Alec",
                "where": {"T3CODE_THREAD_ID": "thread-alec-codex"},
            },
        )
        r2, t2, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_jennifer",
                "name": "Jennifer",
                "where": {"T3CODE_THREAD_ID": "thread-jennifer-agy"},
            },
        )
        r3, t3, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_claude",
                "name": "Sam",
                "where": {"T3CODE_THREAD_ID": "thread-claude-t3"},
            },
        )
        r4, t4, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_gemini_kind",
                "name": "Kai",
                "kind": "gemini-cli",
                "where": {"T3CODE_THREAD_ID": "thread-not-in-db"},
            },
        )
        try:
            res = await _send_control(hub, {"op": "actors_live"})
            by_name = {a["name"]: a for a in res["value"]["actors"]}

            assert by_name["Alec"]["provider"] == "codex"
            assert by_name["Alec"]["harness_id"] == "t3-code"

            assert by_name["Jennifer"]["provider"] == "antigravity"
            assert by_name["Jennifer"]["harness_id"] == "t3-code"

            assert by_name["Sam"]["provider"] == "claude"
            assert by_name["Sam"]["harness_id"] == "t3-code"

            # MCP client kind also wins over T3CODE_THREAD_ID even without SQLite row.
            assert by_name["Kai"]["provider"] == "gemini"
            assert by_name["Kai"]["harness_id"] == "t3-code"
        finally:
            for r in (r1, r2, r3, r4):
                r.feed_eof()
            for t in (t1, t2, t3, t4):
                await t

    asyncio.run(run())
