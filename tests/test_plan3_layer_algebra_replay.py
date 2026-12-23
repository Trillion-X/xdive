"""Plan 3 Task T2 tests: Open LayerNode Algebra (Rust + Python) & Append-Only Session Replay.

Covers:
1. Open DATA defaults in `read-data/space-layer-policy.json` & zero tool taint.
2. Native arm64 Rust `libspace_layer_engine.dylib` + `space-layer-engine` CLI (`0` $HOME leaks, <1ms p95).
3. All 9 LayerNode algebra ops (`set_opacity`, `select_layers`, `merge_layers`, `flatten_layers`,
   `group_layers`, `duplicate_layer`, `reorder_layers`, `view_all`, `set_layer_look`), closure,
   actor symmetry, provenance preservation, and non-destructive undo.
4. Append-only NDJSON persistent session timeline, snapshots, listing, and deterministic `replay_session(at_ms)`.
5. All 12 thin socket control ops in `Hub.control` (`src/xdive/server/__init__.py`).
"""

from __future__ import annotations

import asyncio
import json
import math
import os
import subprocess
from pathlib import Path

import pytest

from xdive import tools_root
from xdive._budag import load_tool_file
from xdive.server import Hub, space_layers


def _tool_root() -> Path:
    return (tools_root.root() / "share-cursors-between-people-and-computers").resolve()


def _layer_algebra_mod():
    return load_tool_file(
        "share-cursors-between-people-and-computers",
        "do-work/layer_algebra.py",
        module_name="test_plan3_layer_algebra_mod",
    )


def _session_replay_mod():
    return load_tool_file(
        "share-cursors-between-people-and-computers",
        "do-work/session_replay.py",
        module_name="test_plan3_session_replay_mod",
    )


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode("utf-8") + b"\n")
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
    return json.loads(bytes(chunks).decode("utf-8"))


# ---------------------------------------------------------------------------
# 1. Policy DATA, Zero Tool Taint, Rust Engine & Zero $HOME Leak Proof
# ---------------------------------------------------------------------------


def test_policy_defaults_and_zero_xdive_taint_in_tool():
    root = _tool_root()
    policy = json.loads((root / "read-data" / "space-layer-policy.json").read_text(encoding="utf-8"))
    defaults = policy["layer_defaults"]
    assert defaults["visible"] is True
    assert defaults["opacity"] == 1.0
    assert defaults["blend_mode"] == "normal"
    assert defaults["locked"] is False
    assert defaults["selected"] is False
    assert defaults["look_ref"] is None
    assert "normal" in policy["blend_modes"]
    assert "multiply" in policy["blend_modes"]

    for rel in (
        "read-data/space-layer-policy.json",
        "do-work/layer_algebra.py",
        "do-work/session_replay.py",
        "do-work/space_layer.py",
        "do-work/_rust_bridge.py",
        "do-work/rust/src/lib.rs",
        "do-work/rust/src/main.rs",
    ):
        text = (root / rel).read_text(encoding="utf-8").lower()
        assert "xdive" not in text, f"unexpected product taint in {rel}"


def test_rust_space_layer_engine_zero_home_leaks_and_sub_ms_layer_algebra():
    root = _tool_root()
    home = os.environ["HOME"].encode("utf-8")
    for name in ("libspace_layer_engine.dylib", "space-layer-engine"):
        artifact = root / "do-work" / "rust" / "target" / "release" / name
        assert artifact.is_file()
        assert home not in artifact.read_bytes(), f"$HOME leaked in {artifact}"

    la = _layer_algebra_mod()
    assert la._RUST_BRIDGE is not None and la._RUST_BRIDGE.is_loaded() is True

    bin_path = root / "do-work" / "rust" / "target" / "release" / "space-layer-engine"
    bench = json.loads(subprocess.check_output([str(bin_path), "bench"], text=True))
    assert bench["ok"] is True
    assert bench["layer_algebra_p95_us"] < 1000.0

    # Verify CLI `layer-algebra` subcommand directly over stdin/stdout
    req = {
        "op": "set_opacity",
        "layers": [{"id": "l1", "space_id": "s1", "title": "Base", "opacity": 1.0}],
        "layer_id": "l1",
        "opacity": 0.42,
    }
    cli_out = json.loads(
        subprocess.check_output(
            [str(bin_path), "layer-algebra"],
            input=json.dumps(req),
            text=True,
        )
    )
    assert cli_out["ok"] is True
    assert cli_out["layers"][0]["opacity"] == pytest.approx(0.42)


# ---------------------------------------------------------------------------
# 2. All 9 Open LayerNode Algebra Ops, Closure, Provenance & Undo
# ---------------------------------------------------------------------------


def test_space_layer_full_algebra_closure_provenance_and_undo(tmp_path: Path):
    la = _layer_algebra_mod()
    db_path = tmp_path / "space-layers.sqlite"
    store = space_layers.new_store(path=db_path)

    # Symmetric actors: human, coworker, AI, raccoon
    for actor_id, kind, role in (
        ("human:jibran", "person", "owner"),
        ("coworker:maya", "coworker", "member"),
        ("ai:nova", "ai", "member"),
        ("raccoon:bandit", "raccoon", "member"),
    ):
        store.grant(
            {
                "space_id": "space:studio",
                "actor_id": actor_id,
                "actor_kind": kind,
                "role": role,
                "state": "member",
            }
        )

    # Open custom blend_mode accepted (zero closed enum!)
    l_j = store.ensure_layer("layer:jibran", space_id="space:studio", title="Jibran", blend_mode="custom-ink")
    assert l_j.blend_mode == "custom-ink"
    assert l_j.opacity == 1.0
    assert l_j.look_ref is None

    # Publishing items onto new layers auto-creates default LayerNodes (0 -> auto-create)
    for item_id, lid, actor_id, kind, text in (
        ("item-1", "layer:jibran", "human:jibran", "person", "Hero frame"),
        ("item-2", "layer:maya", "coworker:maya", "coworker", "Copy tweak"),
        ("item-3", "layer:nova", "ai:nova", "ai", "AI arrow"),
        ("item-4", "layer:bandit", "raccoon:bandit", "raccoon", "Shiny pawprint"),
    ):
        store.publish(
            {
                "item_id": item_id,
                "space_id": "space:studio",
                "layer_id": lid,
                "actor_id": actor_id,
                "actor_kind": kind,
                "made_by": actor_id,
                "kind": "stroke",
                "payload": {"text": text},
            },
            requester_actor_id=actor_id,
        )

    assert len(store.list_layers("space:studio")) == 4

    # 1. set_opacity (valid, clamped, rejects NaN)
    store.set_opacity("layer:jibran", 0.72)
    store.set_opacity("layer:maya", 0.35)
    store.set_opacity("layer:nova", 1.8)  # clamped to 1.0
    store.set_opacity("layer:bandit", -0.25)  # clamped to 0.0
    assert store.get_layer("layer:jibran").opacity == pytest.approx(0.72)
    assert store.get_layer("layer:maya").opacity == pytest.approx(0.35)
    assert store.get_layer("layer:nova").opacity == pytest.approx(1.0)
    assert store.get_layer("layer:bandit").opacity == pytest.approx(0.0)
    with pytest.raises(ValueError):
        store.set_opacity("layer:jibran", math.nan)

    # 2. select_layers (replace, add, toggle, all, none, fail-closed invalid mode)
    r = store.select_layers(["layer:jibran"], mode="replace")
    assert r["selected_layer_ids"] == ["layer:jibran"]
    r = store.select_layers(["layer:maya", "layer:nova"], mode="add")
    assert set(r["selected_layer_ids"]) == {"layer:jibran", "layer:maya", "layer:nova"}
    r = store.select_layers(["layer:maya"], mode="toggle")
    assert set(r["selected_layer_ids"]) == {"layer:jibran", "layer:nova"}
    r = store.select_layers([], mode="all", space_id="space:studio")
    assert len(r["selected_layer_ids"]) == 4
    r = store.select_layers([], mode="none", space_id="space:studio")
    assert r["selected_layer_ids"] == []
    with pytest.raises(ValueError):
        store.select_layers(["layer:jibran"], mode="invalid-mode")

    # 3. view_all clears solo & hidden WITHOUT clobbering custom opacities (0.72, 0.35, 1.0, 0.0)
    store._layers["layer:jibran"].solo = True
    store.set_layer_hidden("space:studio", "layer:maya", True, requester_actor_id="human:jibran")
    assert store.get_layer("layer:maya").visible is False
    va = store.view_all("space:studio")
    assert va["ok"] is True
    for lid, expected_op in (
        ("layer:jibran", 0.72),
        ("layer:maya", 0.35),
        ("layer:nova", 1.0),
        ("layer:bandit", 0.0),
    ):
        node = store.get_layer(lid)
        assert node.visible is True
        assert node.solo is False
        assert node.opacity == pytest.approx(expected_op)

    # 4. set_layer_look (optional screen-look override + clear to inherit workspace default)
    store.set_layer_look("layer:nova", "look:blueprint-ink")
    assert store.get_layer("layer:nova").look_ref == "look:blueprint-ink"
    store.set_layer_look("layer:nova", None)
    assert store.get_layer("layer:nova").look_ref is None
    store.set_layer_look("layer:nova", "look:warm-paper")

    # 5. merge_layers preserves EVERY item's made_by + merged_from_layers[] + non-destructive undo
    store.select_layers(["layer:jibran", "layer:maya", "layer:nova"], mode="replace")
    selected = [l.id for l in store.list_layers("space:studio") if l.selected]
    merged = store.merge_layers(selected, "layer:jibran", preserve_provenance=True)
    assert merged["ok"] is True
    assert set(merged["merged_from_layers"]) == {"layer:maya", "layer:nova"}
    target_node = store.get_layer("layer:jibran")
    assert set(target_node.merged_from_layers) == {"layer:maya", "layer:nova"}
    assert store.get_layer("layer:maya").archived is True
    assert store.get_layer("layer:nova").archived is True

    items_after_merge = {it.item_id: it for it in store.read_space("space:studio", requester_actor_id="human:jibran")}
    assert items_after_merge["item-2"].layer_id == "layer:jibran"
    assert items_after_merge["item-2"].made_by == "coworker:maya"
    assert items_after_merge["item-2"].original_layer_id == "layer:maya"
    assert items_after_merge["item-3"].layer_id == "layer:jibran"
    assert items_after_merge["item-3"].made_by == "ai:nova"
    assert items_after_merge["item-3"].original_layer_id == "layer:nova"

    # Undo restores original layers & item assignments cleanly!
    undone = store.undo_last_layer_op()
    assert undone["ok"] is True
    assert undone["undone_op"] == "merge_layers"
    assert store.get_layer("layer:maya").archived is False
    assert store.get_layer("layer:nova").archived is False
    items_after_undo = {it.item_id: it for it in store.read_space("space:studio", requester_actor_id="human:jibran")}
    assert items_after_undo["item-2"].layer_id == "layer:maya"
    assert items_after_undo["item-3"].layer_id == "layer:nova"

    # Re-merge and verify closure: duplicate_layer, group_layers, reorder_layers, flatten_layers
    store.merge_layers(["layer:jibran", "layer:maya"], "layer:jibran", preserve_provenance=True)
    dup = store.duplicate_layer("layer:jibran", new_title="Jibran + Maya Snapshot")
    dup_id = dup["affected_layer_id"]
    assert dup_id == "layer:jibran:copy"
    assert store.get_layer(dup_id).title == "Jibran + Maya Snapshot"
    assert store.get_layer(dup_id).opacity == pytest.approx(0.72)

    grp = store.group_layers(["layer:jibran", "layer:nova"], "Collab Group")
    gid = grp["affected_layer_id"]
    assert store.get_layer(gid).is_group is True
    assert store.get_layer("layer:jibran").parent_id == gid
    assert store.get_layer("layer:nova").parent_id == gid

    store.reorder_layers(["layer:bandit", dup_id, "layer:nova", "layer:jibran"])
    ordered_ids = [l.id for l in store.list_layers("space:studio")]
    assert ordered_ids[:4] == ["layer:bandit", dup_id, "layer:nova", "layer:jibran"]

    # Flatten entire space into a brand-new layer while preserving every actor's made_by
    flat = store.flatten_layers("space:studio", "layer:flat-final", preserve_provenance=True)
    assert flat["ok"] is True
    assert flat["affected_layer_id"] == "layer:flat-final"
    flat_items = store.read_space("space:studio", requester_actor_id="human:jibran")
    assert all(it.layer_id == "layer:flat-final" for it in flat_items)
    assert {it.made_by for it in flat_items} == {
        "human:jibran",
        "coworker:maya",
        "ai:nova",
        "raccoon:bandit",
    }

    # SQLite persistence round-trip
    store.close()
    reloaded = space_layers.new_store(path=db_path)
    assert reloaded.get_layer("layer:flat-final") is not None
    assert len(reloaded.get_layer("layer:flat-final").merged_from_layers) >= 3
    reloaded.close()
    assert la.LayerNode is not None


# ---------------------------------------------------------------------------
# 3. Append-Only Persistent Session Timeline & Deterministic Replay
# ---------------------------------------------------------------------------


def test_session_replay_append_snapshot_list_and_deterministic_scrubbing(tmp_path: Path):
    sr = _session_replay_mod()
    store = sr.SessionReplayStore(tmp_path / "sessions")

    sid = "session:design-review-1"
    store.append_event(
        sid, "layer_create", "human:jibran", {"layer_id": "l:ink", "space_id": "s1", "title": "Ink"}, ts_ms=100
    )
    store.append_event(
        sid, "layer_create", "ai:nova", {"layer_id": "l:ai", "space_id": "s1", "title": "AI Notes"}, ts_ms=150
    )
    store.append_event(
        sid,
        "stroke_add",
        "human:jibran",
        {"item_id": "s-1", "layer_id": "l:ink", "space_id": "s1", "points": [[10, 10], [80, 90]], "color": "#111"},
        ts_ms=200,
    )
    store.append_event(
        sid,
        "item_place",
        "ai:nova",
        {
            "item_id": "card-1",
            "layer_id": "l:ai",
            "space_id": "s1",
            "kind": "card",
            "x": 100,
            "y": 120,
            "width": 200,
            "height": 80,
        },
        ts_ms=300,
    )
    store.append_event(
        sid,
        "item_move",
        "coworker:maya",
        {"item_id": "card-1", "x": 340, "y": 260},
        ts_ms=400,
    )
    store.append_event(
        sid,
        "item_resize",
        "coworker:maya",
        {"item_id": "card-1", "width": 320, "height": 140},
        ts_ms=500,
    )
    store.append_event(
        sid,
        "layer_set_opacity",
        "human:jibran",
        {"layer_id": "l:ink", "opacity": 0.45},
        ts_ms=600,
    )
    store.append_event(
        sid,
        "layer_set_solo",
        "human:jibran",
        {"layer_id": "l:ink", "solo": True},
        ts_ms=650,
    )
    store.append_event(
        sid,
        "layer_view_all",
        "human:jibran",
        {"space_id": "s1"},
        ts_ms=700,
    )
    store.append_event(
        sid,
        "layer_merge",
        "human:jibran",
        {"source_layer_ids": ["l:ink", "l:ai"], "target_layer_id": "l:ink", "preserve_provenance": True},
        ts_ms=800,
    )
    store.append_event(
        sid,
        "custom:laser_ping",
        "raccoon:bandit",
        {"x": 500, "y": 500},
        ts_ms=900,
    )

    # Save two snapshots to test ordering & limit
    final_replay = store.replay_session(sid)
    snap1 = store.save_session_snapshot(sid, "Design Review v1", final_replay, saved_at_ms=2000)
    snap2 = store.save_session_snapshot("session:older", "Older Sketch", {"layers": [], "items": []}, saved_at_ms=1000)
    assert snap1["identity"].startswith("1f:")
    assert snap2["identity"].startswith("1f:")

    # Reload from disk on a brand-new store instance (proves real NDJSON + JSON persistence)
    reloaded = sr.SessionReplayStore(tmp_path / "sessions")
    listed = reloaded.list_saved_sessions(limit=50)
    assert [s["session_id"] for s in listed] == [sid, "session:older"]
    assert listed[0]["event_count"] == 11
    assert listed[0]["duration_ms"] == 800
    assert len(reloaded.list_saved_sessions(limit=1)) == 1

    # Deterministic replay at t=250: only stroke s-1 exists, before card-1
    r250 = reloaded.replay_session(sid, at_ms=250)
    assert r250["applied_events"] == 3
    assert r250["total_events"] == 11
    assert [it["item_id"] for it in r250["items"]] == ["s-1"]
    assert len(r250["strokes"]) == 1
    assert len(r250["timeline"]) == 11  # full timeline always returned for UI scrubbing!

    # Replay at t=450: card-1 moved to (340, 260), still size (200, 80)
    r450 = reloaded.replay_session(sid, at_ms=450)
    card450 = next(it for it in r450["items"] if it["item_id"] == "card-1")
    assert (card450["x"], card450["y"], card450["width"], card450["height"]) == (340, 260, 200, 80)

    # Replay at t=700 (after view_all, before merge): both layers active & visible, l:ink opacity still 0.45!
    r700 = reloaded.replay_session(sid, at_ms=700)
    l_ink_700 = next(l for l in r700["layers"] if l["id"] == "l:ink")
    l_ai_700 = next(l for l in r700["layers"] if l["id"] == "l:ai")
    assert l_ink_700["visible"] is True and l_ink_700["solo"] is False
    assert l_ink_700["opacity"] == pytest.approx(0.45)
    assert l_ai_700["visible"] is True and l_ai_700["archived"] is False

    # Replay at end (at_ms=None / 900): l:ai merged into l:ink preserving ai:nova made_by + custom event preserved
    r_end = reloaded.replay_session(sid, at_ms=None)
    assert r_end["applied_events"] == 11
    l_ink_end = next(l for l in r_end["layers"] if l["id"] == "l:ink")
    assert l_ink_end["merged_from_layers"] == ["l:ai"]
    card_end = next(it for it in r_end["items"] if it["item_id"] == "card-1")
    assert card_end["layer_id"] == "l:ink"
    assert card_end["made_by"] == "ai:nova"
    assert card_end["original_layer_id"] == "l:ai"
    assert (card_end["width"], card_end["height"]) == (320, 140)
    assert len(r_end["custom_events"]) == 1 and r_end["custom_events"][0]["event_type"] == "custom:laser_ping"

    # Scrubbing backwards to t=450 is bit-for-bit identical to earlier r450
    assert reloaded.replay_session(sid, at_ms=450) == r450

    # Fail-closed session_id validation (no path traversal)
    with pytest.raises(ValueError):
        reloaded.append_event("../escape", "stroke_add", "alice", {})


# ---------------------------------------------------------------------------
# 4. Thin Socket Glue in Hub.control (All 12 Plan 3 T2 Ops)
# ---------------------------------------------------------------------------


def test_hub_control_dispatches_all_12_layer_algebra_and_session_replay_ops():
    hub = Hub(cfg=None)

    async def _run():
        # Seed space & two layers via existing space_layer_grant + space_layer_publish
        for actor_id, role in (("alice", "owner"), ("ai:helper", "member")):
            res = await _send_control(
                hub,
                {"op": "space_layer_grant", "space_id": "space:hud", "actor_id": actor_id, "role": role},
            )
            assert "error" not in res, res

        for item_id, lid, actor_id in (
            ("mark-1", "layer:alice", "alice"),
            ("mark-2", "layer:ai", "ai:helper"),
        ):
            pub = await _send_control(
                hub,
                {
                    "op": "space_layer_publish",
                    "requester_actor_id": actor_id,
                    "item": {
                        "item_id": item_id,
                        "space_id": "space:hud",
                        "layer_id": lid,
                        "actor_id": actor_id,
                        "actor_kind": "person" if actor_id == "alice" else "ai",
                        "made_by": actor_id,
                        "kind": "stroke",
                        "payload": {"points": [[0, 0], [50, 50]]},
                    },
                },
            )
            assert "error" not in pub, pub

        sid = "session:hud-live"

        # 1. layer_set_opacity (auto-logged to session timeline via session_id)
        r_op = await _send_control(
            hub,
            {"op": "layer_set_opacity", "layer_id": "layer:alice", "opacity": 0.55, "session_id": sid, "ts_ms": 100},
        )
        assert r_op["value"]["ok"] is True

        # 2. layer_select
        r_sel = await _send_control(
            hub,
            {
                "op": "layer_select",
                "layer_ids": ["layer:alice", "layer:ai"],
                "mode": "replace",
                "session_id": sid,
                "ts_ms": 200,
            },
        )
        assert set(r_sel["value"]["selected_layer_ids"]) == {"layer:alice", "layer:ai"}

        # 3. layer_set_look
        r_look = await _send_control(
            hub,
            {
                "op": "layer_set_look",
                "layer_id": "layer:ai",
                "look_ref": "look:studio-light",
                "session_id": sid,
                "ts_ms": 250,
            },
        )
        assert r_look["value"]["ok"] is True

        # 4. layer_duplicate
        r_dup = await _send_control(
            hub,
            {"op": "layer_duplicate", "layer_id": "layer:ai", "new_title": "AI Backup"},
        )
        dup_id = r_dup["value"]["affected_layer_id"]
        assert dup_id == "layer:ai:copy"

        # 5. layer_group
        r_grp = await _send_control(
            hub,
            {"op": "layer_group", "layer_ids": ["layer:alice", dup_id], "group_title": "HUD Stack"},
        )
        assert r_grp["value"]["affected_layer_id"].startswith("group:")

        # 6. layer_reorder
        r_reo = await _send_control(
            hub,
            {"op": "layer_reorder", "ordered_layer_ids": [dup_id, "layer:ai", "layer:alice"]},
        )
        assert r_reo["value"]["layers"][0]["id"] == dup_id

        # 7. layer_view_all (preserves 0.55 opacity)
        r_va = await _send_control(hub, {"op": "layer_view_all", "space_id": "space:hud"})
        alice_node = next(l for l in r_va["value"]["layers"] if l["id"] == "layer:alice")
        assert alice_node["opacity"] == pytest.approx(0.55)
        assert alice_node["visible"] is True

        # 8. layer_merge
        r_mrg = await _send_control(
            hub,
            {
                "op": "layer_merge",
                "source_layer_ids": ["layer:alice", "layer:ai"],
                "target_layer_id": "layer:alice",
                "preserve_provenance": True,
            },
        )
        assert r_mrg["value"]["merged_from_layers"] == ["layer:ai"]

        # 9. layer_flatten
        r_flt = await _send_control(
            hub,
            {"op": "layer_flatten", "space_id": "space:hud", "target_layer_id": "layer:flat"},
        )
        assert r_flt["value"]["affected_layer_id"] == "layer:flat"

        # 10. session_save (auto-snapshots SpaceLayer state + optional events)
        r_save = await _send_control(
            hub,
            {
                "op": "session_save",
                "session_id": "session:socket-replay",
                "title": "Socket Replay Test",
                "space_id": "space:hud",
                "events": [
                    {
                        "event_type": "stroke_add",
                        "actor_id": "alice",
                        "ts_ms": 10,
                        "payload": {"item_id": "st1", "layer_id": "l1", "points": [[1, 2], [3, 4]]},
                    },
                    {
                        "event_type": "layer_set_opacity",
                        "actor_id": "alice",
                        "ts_ms": 20,
                        "payload": {"layer_id": "l1", "opacity": 0.3},
                    },
                ],
            },
        )
        assert r_save["value"]["ok"] is True
        assert r_save["value"]["snapshot"]["title"] == "Socket Replay Test"

        # 11. session_list
        r_list = await _send_control(hub, {"op": "session_list", "limit": 10})
        assert r_list["value"]["ok"] is True
        assert any(s["session_id"] == "session:socket-replay" for s in r_list["value"]["sessions"])

        # 12. session_replay (at_ms=10 before opacity change, and at_ms=20 after opacity change)
        r_rep10 = await _send_control(
            hub,
            {"op": "session_replay", "session_id": "session:socket-replay", "at_ms": 10},
        )
        assert r_rep10["value"]["layers"][0]["opacity"] == pytest.approx(1.0)
        assert len(r_rep10["value"]["strokes"]) == 1

        r_rep20 = await _send_control(
            hub,
            {"op": "session_replay", "session_id": "session:socket-replay", "at_ms": 20},
        )
        assert r_rep20["value"]["layers"][0]["opacity"] == pytest.approx(0.3)

        # Error handling check (missing required param fails closed)
        bad = await _send_control(hub, {"op": "layer_set_opacity", "layer_id": "missing"})
        assert "error" in bad

    asyncio.run(_run())


def test_rust_and_python_fallback_parity_and_module_level_session_api(tmp_path: Path):
    la = _layer_algebra_mod()
    sr = _session_replay_mod()

    layers = [
        {"id": "l1", "space_id": "s1", "title": "Base", "order": 0, "opacity": 1.0, "visible": True, "solo": True},
        {"id": "l2", "space_id": "s1", "title": "Ink", "order": 1, "opacity": 0.4, "visible": False, "solo": False},
    ]
    items = [
        {
            "item_id": "i1",
            "space_id": "s1",
            "layer_id": "l1",
            "actor_id": "a1",
            "made_by": "a1",
            "kind": "stroke",
            "version": 1,
        },
        {
            "item_id": "i2",
            "space_id": "s1",
            "layer_id": "l2",
            "actor_id": "a2",
            "made_by": "a2",
            "kind": "card",
            "version": 1,
        },
    ]

    ops = [
        {"op": "set_opacity", "layers": layers, "items": items, "layer_id": "l1", "opacity": 0.65},
        {"op": "select_layers", "layers": layers, "items": items, "layer_ids": ["l1", "l2"], "mode": "replace"},
        {"op": "view_all", "layers": layers, "items": items, "space_id": "s1"},
        {"op": "set_layer_look", "layers": layers, "items": items, "layer_id": "l2", "look_ref": "look:ink"},
        {"op": "group_layers", "layers": layers, "items": items, "layer_ids": ["l1", "l2"], "group_title": "Pair"},
        {
            "op": "duplicate_layer",
            "layers": layers,
            "items": items,
            "layer_id": "l1",
            "new_title": "Base Copy",
            "now": 500.0,
        },
        {"op": "reorder_layers", "layers": layers, "items": items, "ordered_layer_ids": ["l2", "l1"]},
        {
            "op": "merge_layers",
            "layers": layers,
            "items": items,
            "source_layer_ids": ["l1", "l2"],
            "target_layer_id": "l1",
            "now": 500.0,
        },
        {
            "op": "flatten_layers",
            "layers": layers,
            "items": items,
            "space_id": "s1",
            "target_layer_id": "l:flat",
            "now": 500.0,
        },
    ]
    for req in ops:
        rust_res = la.run_layer_algebra(req)
        py_res = la._eval_python_fallback(req)
        assert rust_res["op"] == py_res["op"]
        assert rust_res.get("affected_layer_id") == py_res.get("affected_layer_id")
        assert rust_res["selected_layer_ids"] == py_res["selected_layer_ids"]
        assert rust_res["merged_from_layers"] == py_res["merged_from_layers"]
        assert rust_res["layers"] == py_res["layers"]
        assert rust_res["items"] == py_res["items"]

    # Module-level session_replay functions with explicit base_dir
    sdir = tmp_path / "mod-level-sessions"
    sr.append_event(
        "sess-mod",
        "stroke_add",
        "human:1",
        {"item_id": "st-1", "layer_id": "l:0", "points": [[0, 0]]},
        ts_ms=10,
        base_dir=sdir,
    )
    sr.save_session_snapshot("sess-mod", "Module API", {"layers": [], "items": []}, saved_at_ms=20, base_dir=sdir)
    listed = sr.list_saved_sessions(limit=5, base_dir=sdir)
    assert len(listed) == 1 and listed[0]["session_id"] == "sess-mod"
    rep = sr.replay_session("sess-mod", at_ms=10, base_dir=sdir)
    assert len(rep["strokes"]) == 1 and rep["strokes"][0]["made_by"] == "human:1"
