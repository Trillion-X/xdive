"""Comprehensive E2E tests for Plan 2 Task T4:
Multiplayer PartyRoom (`open | knock | lock | dnd`), persistent contacts/actors roster,
cross-computer Locket `DropEnvelope`, actor symmetry, zero tool taint, and live
`Hub.control` + `ScreenLayerBridge` HTTP 200 verification.
"""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
from types import SimpleNamespace

import pytest
from starlette.testclient import TestClient

from xdive import _budag
from xdive.server import Hub, shared_surfaces
from xdive.server.screen_layer_bridge import ScreenLayerBridge

_budag.ensure_tool_path("share-anything", "do-work/python")
from share_anything import drops as drops_mod  # noqa: E402
from share_anything import party as party_mod  # noqa: E402


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode("utf-8") + b"\n")
    reader.feed_eof()
    chunks = bytearray()

    class _FakeWriter:
        def write(self, data: bytes) -> None:
            chunks.extend(data)

        async def drain(self) -> None:
            pass

        def close(self) -> None:
            pass

    await hub.control(reader, _FakeWriter())
    return json.loads(bytes(chunks).decode("utf-8"))


# ------------------------------------------------------------------ 1. Zero Tool Taint & Open DATA


def test_zero_tool_taint_in_new_share_anything_files() -> None:
    tool_root = Path(__file__).resolve().parent.parent / "tools" / "share-anything"
    targets = [
        tool_root / "read-data" / "party-policies.json",
        tool_root / "read-data" / "drop-channels.json",
        tool_root / "do-work" / "python" / "share_anything" / "__init__.py",
        tool_root / "do-work" / "python" / "share_anything" / "party.py",
        tool_root / "do-work" / "python" / "share_anything" / "drops.py",
    ]
    for path in targets:
        assert path.is_file(), f"missing expected file: {path}"
        text = path.read_text(encoding="utf-8")
        assert "xdive" not in text.lower(), f"tool taint found in {path}"
        assert "is_ai" not in text, f"actor branch found in {path}"


def test_open_data_policies_and_channels_load_and_allow_custom_values(tmp_path: Path) -> None:
    policies = party_mod.load_party_policies()
    assert policies["posture_priority"]["lock"] > policies["posture_priority"]["dnd"]
    assert policies["posture_priority"]["dnd"] > policies["posture_priority"]["knock"]
    assert policies["posture_priority"]["knock"] > policies["posture_priority"]["open"]

    channels = drops_mod.load_drop_channels()
    for ch in ("screen_layer", "inbox", "email_draft", "webhook"):
        assert ch in channels["channels"]

    # Open extensibility: custom posture, custom payload_kind, and custom channel work without code edits.
    pstore = party_mod.PartyRoomStore(tmp_path / "party.json")
    dstore = drops_mod.DropStore(tmp_path / "drops.json", party_store=pstore)
    pstore.grant_actor("actor:alice", "actor:bob", grant_scope="custom_scope_xyz")
    pstore.set_posture("actor:alice", "studio_jam")
    env = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "hologram_blueprint",
        {"mesh_id": "m-42"},
        preferred_channel="carrier_pigeon_relay",
    )
    assert env.delivered_channel == "carrier_pigeon_relay"
    assert env.payload_kind == "hologram_blueprint"
    assert env.diverted is False


# ------------------------------------------------------------------ 2. Posture Priority & Schedules


@pytest.mark.parametrize(
    ("configured", "schedule", "expected"),
    [
        ("open", None, "open"),
        ("open", "dnd", "dnd"),
        ("open", {"dnd": True}, "dnd"),
        ("open", {"state": "dnd"}, "dnd"),
        ("open", "out_of_office", "dnd"),
        ("open", "lock", "lock"),
        ("open", {"locked": True}, "lock"),
        ("dnd", "open", "dnd"),
        ("dnd", "lock", "lock"),
        ("lock", "open", "lock"),
        ("lock", "dnd", "lock"),
        ("knock", "open", "knock"),
        ("knock", "busy", "dnd"),
        ("knock", ["open", {"active_windows": [{"posture": "streaming"}]}], "lock"),
    ],
)
def test_effective_posture_priority_order(configured: str, schedule, expected: str) -> None:
    assert party_mod.resolve_effective_posture(configured, schedule) == expected


# ------------------------------------------------------------------ 3. PartyRoom Knock Workflow


def test_party_open_auto_join_and_stranger_gate(tmp_path: Path) -> None:
    store = party_mod.PartyRoomStore(tmp_path / "party.json")
    store.set_posture("actor:host", "open")

    # Stranger without a grant does NOT silently auto-join an open room -> queued as pending knock.
    stranger_knock = store.knock("actor:stranger", "actor:host", note="Can I join?")
    assert stranger_knock.status == "pending"
    assert not store.has_live_session("actor:stranger", "actor:host")

    # Granted peer auto-joins immediately!
    store.grant_actor("actor:host", "actor:friend", grant_scope="view_draw")
    friend_knock = store.knock("actor:friend", "actor:host", note="Popping in!")
    assert friend_knock.status == "auto_joined"
    assert friend_knock.effective_posture == "open"
    assert friend_knock.room_session_id is not None
    assert store.has_live_session("actor:friend", "actor:host")


def test_party_knock_accept_and_decline_lifecycle(tmp_path: Path) -> None:
    store = party_mod.PartyRoomStore(tmp_path / "party.json")
    store.set_posture("actor:maya", "knock")

    # Knock -> Accept
    k1 = store.knock("actor:sam", "actor:maya", note="Quick screen review?")
    assert k1.status == "pending"
    assert k1.effective_posture == "knock"
    assert not store.has_live_session("actor:sam", "actor:maya")

    accepted = store.respond_knock(k1.knock_id, accept=True, grant_scope="view_draw")
    assert accepted.status == "accepted"
    assert accepted.grant_scope == "view_draw"
    assert accepted.grant_ref is not None
    assert accepted.room_session_id is not None
    assert store.has_live_session("actor:sam", "actor:maya")
    granted, _ref, caps = store.has_valid_grant("actor:sam", "actor:maya")
    assert granted is True
    assert "draw" in caps

    # Knock -> Decline
    k2 = store.knock("actor:pat", "actor:maya", note="Got a sec?")
    declined = store.respond_knock(k2.knock_id, accept=False)
    assert declined.status == "declined"
    assert not store.has_live_session("actor:pat", "actor:maya")
    granted_pat, _, _ = store.has_valid_grant("actor:pat", "actor:maya")
    assert granted_pat is False

    # Responding twice is refused
    with pytest.raises(ValueError, match="already declined"):
        store.respond_knock(k2.knock_id, accept=True)


def test_party_lock_and_dnd_refuse_knocks_politely_with_inbox_option(tmp_path: Path) -> None:
    store = party_mod.PartyRoomStore(tmp_path / "party.json")
    store.grant_actor("actor:host", "actor:friend", grant_scope="view_draw")

    # Lock refuses even a granted friend politely with inbox fallback.
    store.set_posture("actor:host", "lock")
    k_lock = store.knock("actor:friend", "actor:host", note="Hello?")
    assert k_lock.status == "refused"
    assert k_lock.effective_posture == "lock"
    assert k_lock.inbox_available is True
    assert "inbox" in k_lock.reason.lower()

    # Open configured posture overridden by DND schedule still refuses politely!
    store.set_posture("actor:host", "open", schedule_availability="dnd")
    k_dnd = store.knock("actor:friend", "actor:host", note="Urgent?")
    assert k_dnd.status == "refused"
    assert k_dnd.effective_posture == "dnd"
    assert k_dnd.inbox_available is True
    assert "inbox" in k_dnd.reason.lower()


# ------------------------------------------------------------------ 4. Persistent Contacts / Actors Roster


def test_persistent_roster_upsert_presence_list_and_reload(tmp_path: Path) -> None:
    path = tmp_path / "party-roster.json"
    store = party_mod.PartyRoomStore(path)

    store.roster_upsert(
        "actor:alex",
        display_name="Alex",
        kind="human",
        relationship="friend",
        presence_status="playing",
        activity="Playing Balatro",
        posture="open",
        share_link="https://signal.example.com/join/alex",
        tags=["gaming", "close"],
    )
    store.roster_upsert(
        "actor:codex-1",
        display_name="Builder AI",
        kind="ai",
        relationship="teammate",
        presence_status="working",
        activity="Running test suite",
        posture="knock",
        share_link="https://signal.example.com/join/codex-1",
        tags=["eng"],
    )
    store.roster_upsert(
        "actor:dana",
        display_name="Dana",
        kind="human",
        relationship="coworker",
        presence_status="offline",
        posture="lock",
        tags=["eng"],
    )

    # Update live presence
    updated = store.roster_presence("actor:dana", "online", activity="Design critique")
    assert updated["presence_status"] == "online"
    assert updated["online"] is True
    assert updated["activity"] == "Design critique"

    # Reload from disk and verify full persistence
    reloaded = party_mod.PartyRoomStore(path)
    all_entries = reloaded.roster_list()
    assert len(all_entries) == 3
    # Online/working/playing sort before offline; online (rank 10) comes first
    assert all_entries[0]["actor_id"] == "actor:dana"
    assert {e["actor_id"] for e in reloaded.roster_list(tag="eng")} == {"actor:codex-1", "actor:dana"}
    assert [e["actor_id"] for e in reloaded.roster_list(kind="ai")] == ["actor:codex-1"]
    assert [e["actor_id"] for e in reloaded.roster_list(status="playing")] == ["actor:alex"]
    alex = next(e for e in all_entries if e["actor_id"] == "actor:alex")
    assert alex["share_link"] == "https://signal.example.com/join/alex"
    assert alex["effective_posture"] == "open"


# ------------------------------------------------------------------ 5. Locket DropEnvelope & Diversion


def test_locket_drops_grant_enforcement_routing_and_diversion(tmp_path: Path) -> None:
    pstore = party_mod.PartyRoomStore(tmp_path / "party.json")
    placed_on_screen: list[dict] = []
    dstore = drops_mod.DropStore(
        tmp_path / "drops.json",
        party_store=pstore,
        screen_layer_put_fn=lambda item: placed_on_screen.append(item) or {"ok": True, "id": item["id"]},
    )

    pstore.set_posture("actor:alice", "open")

    # 1. Stranger without grant is refused cleanly (fail-closed)
    with pytest.raises(drops_mod.DropPermissionError):
        dstore.send_drop(
            "actor:stranger",
            "actor:alice",
            "note",
            {"text": "spam"},
        )
    assert dstore.list_drops("actor:alice") == []
    assert len(placed_on_screen) == 0
    assert len(dstore.refusals()) == 1

    # 2. Authorized sender drops while recipient is OPEN -> lands directly on screen_layer!
    pstore.grant_actor("actor:alice", "actor:bob", grant_scope="view_draw")
    env_open = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "drawing",
        {"title": "Check this box", "strokes": [[10, 20, 80, 90]], "x": 200, "y": 150},
        preferred_channel="screen_layer",
    )
    assert env_open.delivered_channel == "screen_layer"
    assert env_open.diverted is False
    assert env_open.screen_layer_put is not None
    assert env_open.screen_layer_put["made_by"] == "actor:bob"
    assert env_open.audit_receipt["grant_verified"] is True
    assert len(env_open.audit_receipt["payload_digest_sha256"]) == 64
    assert len(placed_on_screen) == 1

    # 3. Recipient enters DND (even while configured open via schedule) -> auto-diverts cleanly to inbox!
    pstore.set_posture("actor:alice", "open", schedule_availability="dnd")
    env_dnd = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "note",
        {"text": "Coffee later?"},
        preferred_channel="screen_layer",
    )
    assert env_dnd.delivered_channel == "inbox"
    assert env_dnd.diverted is True
    assert env_dnd.recipient_effective_posture == "dnd"
    assert env_dnd.screen_layer_put is None
    assert env_dnd.audit_receipt["diverted"] is True
    assert len(placed_on_screen) == 1  # ZERO screen interruption!

    # 4. Recipient is LOCKED -> auto-diverts cleanly to inbox!
    pstore.set_posture("actor:alice", "lock", schedule_availability=None)
    env_lock = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "link",
        {"url": "https://example.com/pr/12"},
        preferred_channel="screen_layer",
    )
    assert env_lock.delivered_channel == "inbox"
    assert env_lock.diverted is True
    assert env_lock.recipient_effective_posture == "lock"
    assert len(placed_on_screen) == 1

    # 5. Recipient is KNOCK without live session -> diverts to inbox; WITH live session -> screen_layer!
    pstore.set_posture("actor:alice", "knock")
    env_knock_no_sess = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "note",
        {"text": "Not in room yet"},
        preferred_channel="screen_layer",
    )
    assert env_knock_no_sess.delivered_channel == "inbox"
    assert env_knock_no_sess.diverted is True

    k = pstore.knock("actor:bob", "actor:alice", note="Joining now")
    pstore.respond_knock(k.knock_id, accept=True)
    env_knock_live = dstore.send_drop(
        "actor:bob",
        "actor:alice",
        "note",
        {"text": "Now we are live together"},
        preferred_channel="screen_layer",
    )
    assert env_knock_live.delivered_channel == "screen_layer"
    assert env_knock_live.diverted is False
    assert len(placed_on_screen) == 2

    # 6. List, filter unread, ack, and verify persistence across reload
    inbox_unread = dstore.list_drops("actor:alice", channel="inbox", unread_only=True)
    assert len(inbox_unread) == 3
    acked = dstore.ack_drop(env_dnd.drop_id, actor_id="actor:alice")
    assert acked.acked is True
    assert acked.acked_at is not None

    reloaded_drops = drops_mod.DropStore(tmp_path / "drops.json", party_store=pstore)
    assert len(reloaded_drops.list_drops("actor:alice", channel="inbox", unread_only=True)) == 2
    assert len(reloaded_drops.list_drops("actor:alice", channel="screen_layer")) == 2

    # 7. Revoking grant immediately blocks future drops
    pstore.revoke_actor("actor:alice", "actor:bob")
    with pytest.raises(drops_mod.DropPermissionError):
        dstore.send_drop("actor:bob", "actor:alice", "note", {"text": "after revoke"})


def test_share_anything_store_grant_authorizes_locket_drop(tmp_path: Path) -> None:
    sa_grants = shared_surfaces.ShareAnythingStore(tmp_path / "share-grants.json")
    sa_grants.grant(
        target_type="drop-target",
        target_id="actor:recipient",
        actor_ids=["actor:remote-peer"],
        preset="draw",
        title="Recipient Drop Target",
    )
    pstore = party_mod.PartyRoomStore(tmp_path / "party.json", grants_store=sa_grants)
    pstore.set_posture("actor:recipient", "open")
    dstore = drops_mod.DropStore(tmp_path / "drops.json", party_store=pstore)

    env = dstore.send_drop(
        "actor:remote-peer",
        "actor:recipient",
        "image",
        {"url": "https://example.com/photo.png"},
        preferred_channel="screen_layer",
    )
    assert env.delivered_channel == "screen_layer"
    assert env.grant_ref == "sharing:actor:recipient"


# ------------------------------------------------------------------ 6. Actor Symmetry


def test_actor_symmetry_human_ai_and_raccoon_identical(tmp_path: Path) -> None:
    pstore = party_mod.PartyRoomStore(tmp_path / "party.json")
    dstore = drops_mod.DropStore(tmp_path / "drops.json", party_store=pstore)

    pairs = [
        ("actor:human-1", "human", "actor:human-2", "human"),
        ("actor:human-1", "human", "actor:ai-claude", "ai"),
        ("actor:ai-claude", "ai", "actor:ai-codex", "ai"),
        ("actor:raccoon-7", "raccoon", "actor:ai-codex", "ai"),
    ]
    for sender, skind, recipient, rkind in pairs:
        pstore.roster_upsert(sender, display_name=sender, kind=skind, presence_status="online", posture="open")
        pstore.roster_upsert(recipient, display_name=recipient, kind=rkind, presence_status="working", posture="open")
        pstore.grant_actor(recipient, sender, grant_scope="view_draw")

        k = pstore.knock(sender, recipient, note=f"sync from {sender}")
        assert k.status == "auto_joined"
        assert k.made_by == sender

        drop = dstore.send_drop(sender, recipient, "artifact", {"from": sender, "to": recipient})
        assert drop.delivered_channel == "screen_layer"
        assert drop.made_by == sender
        assert drop.audit_receipt["made_by"] == sender


# ------------------------------------------------------------------ 7. Hub.control + ScreenLayerBridge E2E


def test_hub_control_all_10_ops_and_live_screen_layer_bridge_http_200(tmp_path: Path) -> None:
    async def run() -> None:
        cfg = SimpleNamespace(data_dir=tmp_path, base_urls={}, voice_gate_enabled=False)
        hub = Hub(cfg, board_path=tmp_path / "board.json", profiles_path=tmp_path / "profiles.json")
        bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, url_file=tmp_path / "screen-layer-url")
        hub._screen_layer_bridge = bridge

        # 1. roster_upsert (human friend + AI teammate) & roster_list
        up1 = await _send_control(
            hub,
            {
                "op": "roster_upsert",
                "actor_id": "actor:jibran",
                "display_name": "Jibran",
                "kind": "human",
                "relationship": "owner",
                "presence_status": "online",
                "posture": "knock",
            },
        )
        assert up1["value"]["ok"] is True
        assert up1["value"]["entry"]["kind"] == "human"

        up2 = await _send_control(
            hub,
            {
                "op": "roster_upsert",
                "actor_id": "actor:codex",
                "display_name": "Codex Builder",
                "kind": "ai",
                "relationship": "teammate",
                "presence_status": "working",
                "activity": "Building Locket drops",
                "posture": "open",
            },
        )
        assert up2["value"]["ok"] is True

        rlist = await _send_control(hub, {"op": "roster_list"})
        assert rlist["value"]["count"] == 2

        # 2. party_knock + party_status + party_respond (accept grants + joins!)
        knocked = await _send_control(
            hub,
            {
                "op": "party_knock",
                "from_actor_id": "actor:codex",
                "to_actor_id": "actor:jibran",
                "note": "Ready to drop build preview",
            },
        )
        kid = knocked["value"]["knock"]["knock_id"]
        assert knocked["value"]["knock"]["status"] == "pending"

        status_before = await _send_control(hub, {"op": "party_status", "actor_id": "actor:jibran"})
        assert len(status_before["value"]["pending_knocks"]) == 1

        accepted = await _send_control(
            hub,
            {"op": "party_respond", "knock_id": kid, "accept": True, "grant_scope": "view_draw"},
        )
        assert accepted["value"]["knock"]["status"] == "accepted"

        # 3. party_set_mode -> open
        mode_open = await _send_control(
            hub,
            {"op": "party_set_mode", "actor_id": "actor:jibran", "posture": "open"},
        )
        assert mode_open["value"]["effective_posture"] == "open"

        # 4. Stranger drop_send is refused over socket!
        stranger_res = await _send_control(
            hub,
            {
                "op": "drop_send",
                "from_actor_id": "actor:uninvited",
                "to_actor_id": "actor:jibran",
                "payload_kind": "note",
                "payload": {"text": "unauthorized"},
            },
        )
        assert "error" in stranger_res
        assert "no valid grant" in stranger_res["error"]

        # 5. Authorized drop_send when OPEN lands live on ScreenLayerBridge!
        sent_open = await _send_control(
            hub,
            {
                "op": "drop_send",
                "from_actor_id": "actor:codex",
                "to_actor_id": "actor:jibran",
                "payload_kind": "card",
                "payload": {"title": "Build Green", "text": "All tests pass", "x": 220, "y": 180},
                "preferred_channel": "screen_layer",
            },
        )
        assert sent_open["value"]["ok"] is True
        drop_open = sent_open["value"]["drop"]
        assert drop_open["delivered_channel"] == "screen_layer"
        assert drop_open["diverted"] is False
        assert drop_open["audit_receipt"]["screen_layer_result"]["delivered"] is True

        # Verify ScreenLayerBridge HTTP 200 actually serves the dropped item!
        with TestClient(bridge.app) as client:
            r_items = client.get("/api/items")
            assert r_items.status_code == 200
            items = r_items.json()["items"]
            assert any(it["id"] == f"drop:{drop_open['drop_id']}" and it["made_by"] == "actor:codex" for it in items)

        # 6. profile_resolve with DND/focus overlay -> feeds schedule availability into party_set_mode & drop_send!
        resolved = await _send_control(
            hub,
            {
                "op": "profile_resolve",
                "profile_id": "base:default",
                "overlays": ["overlay:focus"],
                "context": {"in_meeting": True},
            },
        )
        assert resolved["value"]["ok"] is True
        avail = resolved["value"]["resolved"]["availability"]
        assert avail["state"] in ("dnd", "lock", "knock", "open")

        # 7. Switch to DND -> drop_send diverts to inbox without touching ScreenLayerBridge!
        mode_dnd = await _send_control(
            hub,
            {
                "op": "party_set_mode",
                "actor_id": "actor:jibran",
                "posture": "open",
                "schedule_availability": {"dnd": True},
            },
        )
        assert mode_dnd["value"]["effective_posture"] == "dnd"

        sent_dnd = await _send_control(
            hub,
            {
                "op": "drop_send",
                "from_actor_id": "actor:codex",
                "to_actor_id": "actor:jibran",
                "payload_kind": "note",
                "payload": {"text": "Silent inbox note during DND"},
                "preferred_channel": "screen_layer",
            },
        )
        drop_dnd = sent_dnd["value"]["drop"]
        assert drop_dnd["delivered_channel"] == "inbox"
        assert drop_dnd["diverted"] is True

        # Confirm ScreenLayerBridge still has ONLY the 1 open-mode drop (zero DND screen interruption!)
        with TestClient(bridge.app) as client:
            r_state = client.get("/api/state")
            assert r_state.status_code == 200
            item_ids = [it["id"] for it in r_state.json()["items"]]
            assert f"drop:{drop_open['drop_id']}" in item_ids
            assert f"drop:{drop_dnd['drop_id']}" not in item_ids

        # 8. drop_list & drop_ack over Hub.control
        dlist = await _send_control(
            hub,
            {"op": "drop_list", "actor_id": "actor:jibran", "channel": "inbox", "unread_only": True},
        )
        assert dlist["value"]["count"] == 1
        assert dlist["value"]["drops"][0]["drop_id"] == drop_dnd["drop_id"]

        acked = await _send_control(
            hub,
            {"op": "drop_ack", "drop_id": drop_dnd["drop_id"], "actor_id": "actor:jibran"},
        )
        assert acked["value"]["drop"]["acked"] is True

        dlist_after = await _send_control(
            hub,
            {"op": "drop_list", "actor_id": "actor:jibran", "channel": "inbox", "unread_only": True},
        )
        assert dlist_after["value"]["count"] == 0

    asyncio.run(run())


def test_local_owner_drop_send_with_note_and_surface_strokes_delivers_to_live_actor(tmp_path: Path) -> None:
    """Surface Viewer Drop regression: local owner dropping a typed note and/or drawn surface strokes
    onto a live local actor succeeds, persists the DropEnvelope, and routes directly to the actor's inbox,
    while uninvited strangers remain refused fail-closed."""
    from xdive.live import LiveActorRegistry

    async def run() -> None:
        agy_root = tmp_path / "agy"
        conv_dir = agy_root / "acct" / "antigravity-acp" / "brain" / "alec-surface-conv"
        logs_dir = conv_dir / ".system_generated" / "logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        (logs_dir / "transcript.jsonl").write_text(
            json.dumps(
                {"step_index": 0, "source": "USER", "type": "USER_MESSAGE", "status": "DONE", "content": "Ship UI"}
            )
            + "\n",
            encoding="utf-8",
        )
        (conv_dir / "metadata.json").write_text(json.dumps({"name": "Alec", "status": "working"}), encoding="utf-8")

        inbox_dir = tmp_path / "actor-inbox"
        registry = LiveActorRegistry(
            antigravity_roots=[agy_root],
            t3_roots=[],
            t3_state_dbs=[],
            process_scanner=lambda: [],
            inbox_dir=inbox_dir,
            signing_key=b"test-drop-signing-key",
            probe_v80_7=False,
        )
        cfg = SimpleNamespace(data_dir=tmp_path, base_urls={}, voice_gate_enabled=False)
        hub = Hub(
            cfg,
            board_path=tmp_path / "board.json",
            profiles_path=tmp_path / "profiles.json",
            live_actor_registry=registry,
        )
        await hub.sync_live_actors(publish=False)

        actor_id = "agy:alec-surface-conv"
        strokes = [
            {"id": "s1", "color": "#FF3B30", "width": 3.0, "normalized": True, "points": [[0.1, 0.2], [0.8, 0.7]]}
        ]

        # 1. Local owner drops typed note + drawn strokes -> succeeds & routes to Alec's inbox!
        sent = await _send_control(
            hub,
            {
                "op": "drop_send",
                "from_actor_id": "actor:local",
                "to_actor_id": actor_id,
                "payload_kind": "annotated_note",
                "payload": {"text": "Fix the header spacing here", "strokes": strokes, "stroke_count": 1},
                "preferred_channel": "screen_layer",
            },
        )
        assert "value" in sent
        assert sent["value"]["ok"] is True
        assert sent["value"]["drop_id"].startswith("drop:")
        assert sent["value"]["delivered_to_actor"] is True
        assert sent["value"]["steering"]["ok"] is True

        inbox_files = list(inbox_dir.glob("*.jsonl"))
        assert len(inbox_files) == 1
        envelope = json.loads(inbox_files[0].read_text(encoding="utf-8").splitlines()[-1])
        assert "Fix the header spacing here" in envelope["text"]
        assert envelope["gesture"]["kind"] == "surface_drop_sketch"
        assert envelope["gesture"]["stroke_count"] == 1

        # 2. Stranger remains strictly refused fail-closed!
        stranger = await _send_control(
            hub,
            {
                "op": "drop_send",
                "from_actor_id": "actor:uninvited",
                "to_actor_id": actor_id,
                "payload_kind": "note",
                "payload": {"text": "sneak in"},
            },
        )
        assert "error" in stranger
        assert "no valid grant" in stranger["error"]

    asyncio.run(run())
