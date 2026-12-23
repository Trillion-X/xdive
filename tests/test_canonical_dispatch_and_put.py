"""Tests for canonical registry wiring in xdive:
1. screen-layer put-verb (put / list_placed / clear_placed -> placed.updated broadcast)
2. modality-agnostic dispatch-or-spawn (trigger op + busy-agent auto-spawn)
"""

from __future__ import annotations

import asyncio
import json
from unittest.mock import patch


from xdive.server import Hub, flow_dispatch, wake


class FakeSession:
    def __init__(self):
        self.events = []

    async def emit(self, event_type, **payload):
        self.events.append((event_type, payload))


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode() + b"\n")
    reader.feed_eof()
    chunks = bytearray()

    class FakeWriter:
        def write(self, data):
            chunks.extend(data)

        async def drain(self):
            pass

        def close(self):
            pass

    await hub.control(reader, FakeWriter())
    return json.loads(bytes(chunks).decode())


def test_put_list_clear_placed_uses_canonical_engine_and_broadcasts():
    asyncio.run(_test_put_list_clear())


async def _test_put_list_clear():
    hub = Hub(cfg=None)
    session = FakeSession()
    hub.sessions.add(session)

    res = await _send_control(
        hub,
        {
            "op": "put",
            "client": "t3-neon",
            "space": "screen",
            "item_kind": "text",
            "item_id": "persistent-note-1",
            "text": "Ethos V77-17 is live 100%",
            "persistence": "persistent",
            "made_by": "ai:neon",
            "at": {"x": 120, "y": 90},
        },
    )
    assert "error" not in res, res
    placed = res["value"]["placed"]
    assert placed["item_id"] == "persistent-note-1"
    assert placed["space"] == "screen"
    assert placed["kind"] == "text"
    assert placed["persistence"] == "persistent"
    assert placed["made_by"] == "ai:neon"
    assert placed["payload"] == {"text": "Ethos V77-17 is live 100%"}

    await asyncio.sleep(0)
    assert any(ev == "placed.updated" and len(p["items"]) == 1 for ev, p in session.events)

    listed = await _send_control(hub, {"op": "list_placed", "actor_ids": ["ai:neon"]})
    assert len(listed["value"]["items"]) == 1

    # Invalid persistence fails closed via canonical put-item.mjs
    bad = await _send_control(
        hub,
        {
            "op": "put",
            "space": "screen",
            "item_kind": "text",
            "text": "bad",
            "persistence": "magic_never",
            "made_by": "ai:neon",
        },
    )
    assert "error" in bad

    cleared = await _send_control(hub, {"op": "clear_placed", "item_id": "persistent-note-1"})
    assert cleared["value"]["removed"] == 1
    assert cleared["value"]["count"] == 0


def test_modality_agnostic_trigger_and_busy_auto_spawn():
    asyncio.run(_test_modality_agnostic_trigger())


async def _test_modality_agnostic_trigger():
    hub = Hub(cfg=None)
    l1 = hub.hearing.touch("t3-neon", "antigravity", name="Neon", where={"T3CODE_THREAD_ID": "thread-main"})
    l1.present = 1
    hub._active_wakes.add("t3-neon")  # Neon is busy on another turn

    # Dry-run gesture trigger while Neon is busy -> auto-spawns worker-1 with zero keywords
    res = await _send_control(
        hub,
        {
            "op": "trigger",
            "modality": "gesture",
            "payload": {"gesture": "two-finger-tap"},
            "dry_run": True,
        },
    )
    assert "error" not in res, res
    val = res["value"]
    assert val["ok"] is True
    assert val["modality"] == "gesture"
    assert val["actions"][0]["decision"] == "spawn"
    assert val["actions"][0]["actor"] == "worker-1"
    assert val["actions"][0]["reason"] == "all-matching-busy-auto-spawn"

    # Multi-intent voice flow while Neon is idle -> wakes Neon + auto-spawns 2 parallel workers
    hub._active_wakes.discard("t3-neon")
    spawned_calls = []
    woken_calls = []

    async def fake_spawn(argv, words):
        spawned_calls.append((argv, words))
        return f"thread-spawn-{len(spawned_calls)}", None

    async def fake_run(argv, words, chat):
        woken_calls.append((argv, chat))
        return None

    with (
        patch.object(wake, "command", return_value=["t3", "thread", "send", "thread-main", "-"]),
        patch.object(wake, "spawn_command", return_value=["t3", "thread", "start", ".", "-", "--json"]),
        patch.object(wake, "spawn", side_effect=fake_spawn),
        patch.object(wake, "run", side_effect=fake_run),
        patch.object(wake, "message", side_effect=lambda heard, name: f"{name}: {heard['text']}"),
    ):
        live = await _send_control(
            hub,
            {
                "op": "trigger",
                "modality": "voice",
                "intents": ["Check PR 45", "Build DMG", "Update bars"],
            },
        )
        await asyncio.sleep(0.05)

    assert "error" not in live, live
    assert len(live["value"]["woken"]) == 1
    assert len(live["value"]["spawned"]) == 2
    assert live["value"]["spawned"][0]["thread_id"] == "thread-spawn-1"
    assert live["value"]["spawned"][1]["thread_id"] == "thread-spawn-2"
    assert len(spawned_calls) == 2


def test_filter_actor_surfaces_via_canonical_module():
    surfaces = [
        {"id": "w1", "actor_id": "neon", "space": "window:Dia", "active": True},
        {"id": "w2", "actor_id": "worker-1", "space": "window:Premiere", "active": True},
    ]
    out = flow_dispatch.filter_actor_surfaces(surfaces, {"actor_ids": ["worker-1"], "include_unassigned": False})
    assert [s["id"] for s in out] == ["w2"]


def test_spawn_command_is_harness_agnostic_across_t3_claude_codex_agy(monkeypatch):
    # When t3 is absent, spawn_command falls back cleanly to claude/codex/agy with zero T3 coupling
    monkeypatch.delenv("XDIVE_SPAWN_HARNESS", raising=False)
    monkeypatch.setattr(wake.shutil, "which", lambda cmd, path=None: f"/bin/{cmd}" if cmd == "claude" else None)
    cmd = wake.spawn_command(project=".", title="No T3 needed")
    assert cmd == ["/bin/claude", "--print", "--output-format", "json"]

    # Explicit XDIVE_SPAWN_HARNESS=codex selects codex even if t3 is installed
    monkeypatch.setenv("XDIVE_SPAWN_HARNESS", "codex")
    monkeypatch.setattr(wake.shutil, "which", lambda cmd, path=None: f"/bin/{cmd}")
    cmd_codex = wake.spawn_command(project="/tmp/proj", title="Codex worker")
    assert cmd_codex == ["/bin/codex", "exec", "--cd", "/tmp/proj", "--json", "-"]

    # Explicit harness="agy" selects Antigravity CLI (headless --print mode from wake.json)
    cmd_agy = wake.spawn_command(project="/tmp/proj", harness="agy")
    assert cmd_agy == [
        "/bin/agy",
        "--add-dir",
        "/tmp/proj",
        "--print",
        "--input-format",
        "text",
        "--output-format",
        "json",
    ]

    # Unknown harness fails closed (None)
    assert wake.spawn_command(harness="nonexistent") is None


def test_board_persistence_save_and_restore(tmp_path):
    asyncio.run(_test_board_persistence(tmp_path))


async def _test_board_persistence(tmp_path):
    board_file = tmp_path / "screen-board.json"
    hub1 = Hub(cfg=None, board_path=board_file)
    res = await _send_control(
        hub1,
        {
            "op": "put",
            "space": "screen",
            "item_kind": "text",
            "item_id": "saved-note-1",
            "text": "Survives restart cleanly",
            "persistence": "persistent",
            "made_by": "ai:neon",
        },
    )
    assert "error" not in res, res
    assert board_file.exists()

    # Fresh Hub restores the persisted board automatically via canonical restoreBoardRecord
    hub2 = Hub(cfg=None, board_path=board_file)
    assert len(hub2.placed_items) == 1
    assert hub2.placed_items[0]["item_id"] == "saved-note-1"
    assert hub2.placed_items[0]["payload"]["text"] == "Survives restart cleanly"


def test_actor_surface_filter_controls_overlay_broadcast():
    asyncio.run(_test_actor_surface_filter())


async def _test_actor_surface_filter():
    hub = Hub(cfg=None)
    session = FakeSession()
    hub.sessions.add(session)
    await _send_control(
        hub,
        {
            "op": "put",
            "space": "screen",
            "item_kind": "text",
            "item_id": "n1",
            "text": "From Neon",
            "persistence": "persistent",
            "made_by": "ai:neon",
        },
    )
    await _send_control(
        hub,
        {
            "op": "put",
            "space": "screen",
            "item_kind": "text",
            "item_id": "w1",
            "text": "From Worker 1",
            "persistence": "persistent",
            "made_by": "ai:worker-1",
        },
    )
    res = await _send_control(hub, {"op": "set_actor_filter", "actor_ids": ["ai:worker-1"]})
    assert "error" not in res, res
    assert res["value"]["visible_count"] == 1
    await asyncio.sleep(0)
    last_placed = [p["items"] for ev, p in session.events if ev == "placed.updated"][-1]
    assert [it["item_id"] for it in last_placed] == ["w1"]

    # Clearing filter restores both
    cleared = await _send_control(hub, {"op": "set_actor_filter", "actor_ids": None})
    assert cleared["value"]["visible_count"] == 2


def test_guided_tours_and_proactive_approval_end_to_end():
    asyncio.run(_test_guided_tours_and_proactive())


async def _test_guided_tours_and_proactive():
    from xdive.server import tours as tours_mod

    assert tours_mod.matches_voice_phrase("hey show me how to use xdive") == "xdive-quickstart"
    hub = Hub(cfg=None)
    session = FakeSession()
    hub.sessions.add(session)

    # 1. List tours from pure DATA tours.json
    listed = await _send_control(hub, {"op": "tour", "action": "list"})
    assert "error" not in listed, listed
    assert listed["value"]["tours"][0]["id"] == "xdive-quickstart"
    assert listed["value"]["tours"][0]["steps"] == 6

    # 2. Start tour with live self-demonstration -> pins guide card + demo card
    started = await _send_control(
        hub, {"op": "tour", "action": "start", "tour_id": "xdive-quickstart", "demonstrate": True}
    )
    assert "error" not in started, started
    assert started["value"]["step"]["id"] == "talk-and-hear"
    assert started["value"]["placed"]["item_id"] == "tour:active"

    # 3. Live heard event -> canonical tools/guided-tours may-advance auto-advances to step 2
    advanced = await hub.record_tour_signal("xdive:heard")
    assert advanced is not None
    assert advanced["step"]["id"] == "put-persistent-card"

    # 4. Real op:put -> fires xdive:put -> auto-advances to step 3 (parallel-flow)
    put_res = await _send_control(
        hub,
        {
            "op": "put",
            "space": "screen",
            "item_kind": "text",
            "item_id": "user-try-1",
            "text": "I tried putting a card!",
            "persistence": "persistent",
            "made_by": "person",
        },
    )
    assert "error" not in put_res, put_res
    st3 = await _send_control(hub, {"op": "tour", "action": "status"})
    assert st3["value"]["step"]["id"] == "parallel-flow"

    # 5. Jump to proactive-approval step with live demo suggestion card + approve/dismiss gate
    jumped = await _send_control(
        hub, {"op": "tour", "action": "jump", "step_id": "proactive-approval", "demonstrate": True}
    )
    assert "error" not in jumped, jumped
    assert "tour-demo-suggestion" in hub.pending_suggestions

    decided = await _send_control(
        hub,
        {
            "op": "proactive_decide",
            "suggestion_id": "tour-demo-suggestion",
            "decision": "dismiss",
            "actor": "person",
        },
    )
    assert "error" not in decided, decided
    assert decided["value"]["decision"] == "dismiss"
    assert decided["value"]["dispatched"] is None
    st6 = await _send_control(hub, {"op": "tour", "action": "status"})
    assert st6["value"]["step"]["id"] == "skybridge-ready"

    # 6. Stop clears all tour cards cleanly
    stopped = await _send_control(hub, {"op": "tour", "action": "stop"})
    assert stopped["value"]["active"] is False
    assert not any(it["item_id"].startswith("tour:") for it in hub.placed_items)
