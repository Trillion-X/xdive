"""End-to-end integration proof for Wave 2 Lane D:
1. Live Screen-Layer HTTP + WebSocket Host Bridge serves screen-layer-host.{html,js,css} (HTTP 200).
2. POST /api/marks + act legacy draw commands + POST /api/styles + POST /api/tools + hide_refs undo
   round-trip through canonical AddressedMarksStore and broadcast live over /ws.
3. POST /api/items (image, video, pdf, screen, unknown) + PATCH + DELETE round-trip through
   canonical SpaceBoardStore + item-kinds.json.
4. POST /api/screens/patch + POST /api/screens/revert round-trip strict RFC 6902 child recipe versions.
5. Canonical tools/share-anything grant/list/access/revoke round-trips with arbitrary actor_id
   (actor:raccoon-42, actor:claude-99, actor:maya — zero human-vs-AI split) and granular capabilities.
6. Unlimited dynamic Seats assigns 500 concurrent seats with names=[] (zero collisions, zero hex IDs)
   and VoiceGate on_reject emits voice_gate_rejected over the session connection.
"""

from __future__ import annotations

import asyncio
import json
import re
from pathlib import Path

import httpx
from starlette.testclient import TestClient

from xdive.config import Config
from xdive.server.screen_layer_bridge import ScreenLayerBridge
from xdive.server.seats import Seats
from xdive.server.session import Session
from xdive.server.shared_surfaces import ShareAnythingStore, share_label_for_target


def test_screen_layer_bridge_serves_built_assets_and_marks_roundtrip(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(
        data_dir=tmp_path,
        port=0,
        url_file=tmp_path / "screen-layer-url",
    )
    with TestClient(bridge.app) as client:
        # 1. Built screen-layer-host.{html,js,css} all serve HTTP 200.
        r_html = client.get("/")
        assert r_html.status_code == 200
        assert "screen-layer-host" in r_html.text

        r_js = client.get("/screen-layer-host.js")
        assert r_js.status_code == 200
        assert len(r_js.content) > 500

        r_css = client.get("/screen-layer-host.css")
        assert r_css.status_code == 200
        assert len(r_css.content) > 100

        # 2. Custom style + custom tool + canonical mark + legacy act draw lines + hide_refs undo.
        r_style = client.post(
            "/api/styles",
            json={"id": "style:raccoon-ink", "label": "Raccoon Ink", "stroke": "#22c55e", "stroke_width": 4},
        )
        assert r_style.status_code == 200
        assert r_style.json()["style"]["id"] == "style:raccoon-ink"

        r_tool = client.post(
            "/api/tools",
            json={
                "id": "tool:hexagon",
                "label": "Hexagon",
                "body": {"coordinate_set": {"closed": True}, "mapper": {"kind": "polygon", "sides": 6, "closed": True}},
            },
        )
        assert r_tool.status_code == 200
        assert r_tool.json()["tool"]["id"] == "tool:hexagon"

        # Canonical mark via POST /api/marks
        r_mark = client.post(
            "/api/marks",
            json={
                "id": "mark:test-stroke-1",
                "target": {"address": "screen:primary"},
                "tool_ref": "tool:draw",
                "style_ref": "style:raccoon-ink",
                "made_by": "actor:maya",
                "layer_path": "/workspace/default",
                "body": {
                    "coordinate_sets": [
                        {
                            "id": "path:0",
                            "refs": ["ref:stroke-1"],
                            "points": [{"values": [10, 20]}, {"values": [90, 120]}],
                        }
                    ],
                    "effects": {},
                },
            },
        )
        assert r_mark.status_code == 200
        assert r_mark.json()["operation"]["id"] == "mark:test-stroke-1"

        # Legacy `act` draw commands via POST /api/marks {"lines": [...]}
        r_act = client.post(
            "/api/marks",
            json={
                "made_by": "actor:claude-99",
                "lines": ["circle 300 400 60", 'text 120 180 "Look here"'],
            },
        )
        assert r_act.status_code == 200
        ops = r_act.json()["operations"]
        assert len(ops) == 2
        assert ops[0]["tool_ref"] == "tool:ellipse"
        assert ops[1]["tool_ref"] == "tool:text"
        assert ops[1]["body"]["text"]["content"] == "Look here"
        assert ops[1]["body"]["text"]["box"] is False

        # Undo via append-only hide_refs
        r_undo = client.post("/api/marks", json={"action": "undo", "made_by": "actor:maya"})
        assert r_undo.status_code == 200
        undo_op = r_undo.json()["operation"]
        assert undo_op["tool_ref"] == "tool:erase"
        assert len(undo_op["body"]["effects"]["hide_refs"]) == 1

        # Verify materialized state persisted to AddressedMarksStore on disk
        mat = bridge.marks_store.materialize()
        assert len(mat["paths"]) == 2  # 3 marks created, 1 hidden by undo
        assert len(mat["hidden_refs"]) == 1

        # Reload fresh AddressedMarksStore from disk to prove persistence
        reloaded = bridge.marks_store.__class__(tmp_path / "addressed-marks")
        assert len(reloaded.list_operations()) == 4
        assert any(s["id"] == "style:raccoon-ink" for s in reloaded.list_styles())
        assert any(t["id"] == "tool:hexagon" for t in reloaded.list_tools())


def test_screen_layer_bridge_websocket_live_broadcast(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, url_file=tmp_path / "screen-layer-url")
    with TestClient(bridge.app) as client:
        with client.websocket_connect("/ws") as ws:
            initial = json.loads(ws.receive_text())
            assert initial["type"] == "state"
            assert "operations" in initial["state"]
            assert "items" in initial["state"]
            assert "layers" in initial["state"]

            # Posting an act draw command broadcasts live over /ws!
            r = client.post("/api/marks", json={"made_by": "actor:raccoon-42", "lines": ["arrow 10 10 200 200"]})
            assert r.status_code == 200
            ev = json.loads(ws.receive_text())
            assert ev["type"] == "mark:operation"
            assert ev["operation"]["tool_ref"] == "tool:arrow"
            assert ev["operation"]["made_by"] == "actor:raccoon-42"


def test_screen_layer_bridge_board_items_and_layers_and_recipe_versions(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, url_file=tmp_path / "screen-layer-url")
    with TestClient(bridge.app) as client:
        # 3. Put items of kinds: image, video, pdf, screen, unknown -> canonical SpaceBoardStore + item-kinds.json
        expected_owners = {
            "image": "show-any-file-as-itself",
            "video": "show-any-file-as-itself",
            "pdf": "show-any-file-as-itself",
            "screen": "screens",
            "totally-unknown-custom-kind": "link-card",
        }
        created_ids: dict[str, str] = {}
        for kind, expected_owner in expected_owners.items():
            res = client.post(
                "/api/items",
                json={
                    "kind": kind,
                    "title": f"Item {kind}",
                    "x": 100,
                    "y": 150,
                    "made_by": "actor:maya",
                    "data": (
                        {"recipe": {"title": "Counter Widget", "count": 1, "nodes": []}}
                        if kind == "screen"
                        else {"url": f"https://example.com/{kind}"}
                    ),
                },
            )
            assert res.status_code == 200, res.text
            item = res.json()["item"]
            assert item["renderer_owner"] == expected_owner
            created_ids[kind] = item["id"]

        # PATCH & DELETE item by id
        img_id = created_ids["image"]
        r_patch = client.patch(f"/api/items/{img_id}", json={"x": 420, "y": 310, "width": 640, "height": 480})
        assert r_patch.status_code == 200
        assert r_patch.json()["item"]["x"] == 420.0
        assert r_patch.json()["item"]["width"] == 640.0

        r_del = client.delete(f"/api/items/{created_ids['totally-unknown-custom-kind']}")
        assert r_del.status_code == 200
        assert r_del.json()["removed"] is True

        # Layers GET/POST/PATCH/DELETE
        r_layer = client.post("/api/layers", json={"name": "Annotations", "made_by": "actor:claude-99"})
        assert r_layer.status_code == 200
        assert any(l["path"] == "/workspace/annotations" for l in r_layer.json()["layers"])

        r_toggle = client.patch("/api/layers", json={"action": "toggle", "path": "/workspace/annotations"})
        assert r_toggle.status_code == 200
        toggled = next(l for l in r_toggle.json()["layers"] if l["path"] == "/workspace/annotations")
        assert toggled["visible"] is False

        # 4. POST /api/screens/patch + POST /api/screens/revert strict RFC 6902 child versions
        screen_id = created_ids["screen"]
        state_before = client.get("/api/state").json()
        root_tree = state_before["screen_recipes"][screen_id]
        root_ver_id = root_tree["rootId"]

        r_p1 = client.post(
            "/api/screens/patch",
            json={
                "item_id": screen_id,
                "parent_version_id": root_ver_id,
                "actor": "actor:claude-99",
                "note": "bump counter to 2",
                "ops": [{"op": "replace", "path": "/count", "value": 2}],
            },
        )
        assert r_p1.status_code == 200, r_p1.text
        v1 = r_p1.json()["version"]
        assert v1["parentId"] == root_ver_id
        assert v1["recipe"]["count"] == 2

        # Broken RFC 6902 patch MUST fail cleanly without mutating head
        r_bad = client.post(
            "/api/screens/patch",
            json={
                "item_id": screen_id,
                "actor": "actor:raccoon-42",
                "ops": [{"op": "replace", "path": "/nonexistent/field", "value": 99}],
            },
        )
        assert r_bad.status_code == 400

        # Revert to root version (append-only: history grows to 3 versions, head recipe equals root)
        r_rev = client.post(
            "/api/screens/revert",
            json={
                "item_id": screen_id,
                "target_version_id": root_ver_id,
                "actor": "actor:maya",
            },
        )
        assert r_rev.status_code == 200, r_rev.text
        rev_data = r_rev.json()
        assert rev_data["version"]["kind"] == "revert"
        assert rev_data["version"]["revertedToId"] == root_ver_id
        assert rev_data["version"]["recipe"]["count"] == 1
        assert len(rev_data["version_tree"]["versions"]) == 3


def test_live_http_server_publishes_url_file(tmp_path: Path) -> None:
    async def run() -> None:
        url_file = tmp_path / "screen-layer-url"
        bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, url_file=url_file)
        url = await bridge.start()
        try:
            assert url.startswith("http://127.0.0.1:")
            assert url_file.read_text(encoding="utf-8").strip() == url
            async with httpx.AsyncClient() as hc:
                r = await hc.get(f"{url}/")
                assert r.status_code == 200
                r_state = await hc.get(f"{url}/api/state")
                assert r_state.status_code == 200
                assert "operations" in r_state.json()
        finally:
            await bridge.stop()
        assert not url_file.exists()

    asyncio.run(run())


def test_share_anything_actor_agnostic_grants_and_revocation(tmp_path: Path) -> None:
    store = ShareAnythingStore(tmp_path / "share-grants.json")

    # 5. Arbitrary actor_id (raccoon, AI, human — ONE kind of actor, zero human-vs-AI branches)
    meta = share_label_for_target("space-layer", "layer:design-review")
    assert meta["grant"] == "sharing:layer:design-review"

    granted = store.grant(
        target_type="space-layer",
        target_id="layer:design-review",
        actor_ids=["actor:raccoon-42", "actor:claude-99", "actor:maya"],
        actor_capabilities={
            "actor:raccoon-42": ["view", "annotate"],
            "actor:claude-99": ["view", "draw", "patch"],
            "actor:maya": ["view", "draw", "control"],
        },
        title="Design Review Layer",
        until="2099-01-01T00:00:00.000Z",
    )
    assert granted["grant"] == "sharing:layer:design-review"
    assert len(granted["people"]) == 3
    # Raw keys returned once, NEVER persisted to disk
    raw_disk = (tmp_path / "share-grants.json").read_text(encoding="utf-8")
    for p in granted["people"]:
        assert p["key"].startswith("shr_")
        assert p["key"] not in raw_disk

    # List & inspect grants
    listed = store.list_grants()
    assert len(listed) == 1
    assert listed[0]["state"] == "open"
    assert listed[0]["actor_capabilities"]["actor:raccoon-42"] == ["view", "annotate"]
    assert listed[0]["actor_capabilities"]["actor:claude-99"] == ["view", "draw", "patch"]

    # Revoke single actor instantaneously
    rev_one = store.revoke(grant=granted["grant"], actor_id="actor:raccoon-42", op="end")
    assert rev_one["removed"] == ["actor:raccoon-42"]
    after_one = store.access(grant=granted["grant"])
    remaining = {p["principal"] for p in after_one["people"]}
    assert remaining == {"actor:claude-99", "actor:maya"}

    # Revoke everyone instantaneously
    rev_all = store.revoke(grant=granted["grant"], op="end")
    assert set(rev_all["removed"]) == {"actor:claude-99", "actor:maya"}
    after_all = store.access(grant=granted["grant"])
    assert after_all["state"] == "stopped"
    assert after_all["people"] == []


def test_unlimited_seats_500_concurrent_and_voice_gate_rejected_event(tmp_path: Path) -> None:
    # 6a. Seats assigns 500 concurrent seats with names=[] (zero collisions, zero hex IDs)
    voices = [{"id": f"voice-{i}", "sex": "f" if i % 2 == 0 else "m"} for i in range(6)]
    seats = Seats(tmp_path / "seats.json", names=[], voices=voices)
    live_keys: list[str] = []
    assigned_names: set[str] = set()
    hex_like = re.compile(r"^[0-9a-fA-F]{6,}$")

    for i in range(500):
        key = f"session:deadbeef{i:04x}"
        live_keys.append(key)
        seat = seats.assign(key, live=live_keys, provider="claude-code", hint=f"agent session {i:04x}bit")
        name = seat["name"]
        assert name.isalpha(), f"seat name must be pure letters, got {name!r}"
        assert not hex_like.match(name), f"seat name must never look like hex, got {name!r}"
        assert name.casefold() not in assigned_names, f"duplicate seat name: {name!r}"
        assigned_names.add(name.casefold())
        assert seat["voice"] in {v["id"] for v in voices}
        assert seat["provider"] == "claude-code"
    assert len(assigned_names) == 500

    # 6b. VoiceGate on_reject emits {"type": "voice_gate_rejected", ...} over the client connection
    emitted: list[dict] = []

    class _FakeWS:
        async def send(self, raw: str) -> None:
            emitted.append(json.loads(raw))

    async def run_gate() -> None:
        s = Session(Config(), _FakeWS())
        assert callable(s.voice_gate.on_reject)
        s.voice_gate.on_reject(
            {
                "timestamp": 123456.0,
                "similarity": 0.31,
                "threshold": 0.62,
                "reason": "other",
                "speech_ms": 840.0,
            }
        )
        await asyncio.sleep(0.05)

    asyncio.run(run_gate())
    assert len(emitted) == 1
    assert emitted[0]["type"] == "voice_gate_rejected"
    assert emitted[0]["data"]["reason"] == "other"
    assert emitted[0]["data"]["similarity"] == 0.31
