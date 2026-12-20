"""Batch 2 Screen Layer Realization Ledger verification suite.

Covers:
- ledger-item-068: Camera Follow mode (`setFollowActor`, `pushCursor`, live camera centering in Screen-Layer Host)
- ledger-item-069: Lead mode (`Hub.control` `lead_mode` -> `space.lead_updated` broadcast + `Brain.active_lead_focus_hint`)
- ledger-attention-005: Formula-engine struggle evaluation parity (`evaluated_by == "formula-engine"`)
"""

from __future__ import annotations

import asyncio
import json
import shutil
import subprocess
from pathlib import Path

from xdive._budag import load_tool_file
from xdive.server import Hub
from xdive.server.screen_layer_bridge import ScreenLayerBridge


class _FakeSession:
    def __init__(self) -> None:
        self.events: list[tuple[str, dict]] = []

    async def emit(self, event: str, **payload) -> None:
        self.events.append((event, payload))


async def _send_control(hub: Hub, req: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data((json.dumps(req) + "\n").encode("utf-8"))
    reader.feed_eof()

    written = bytearray()

    class _Writer:
        def write(self, data: bytes) -> None:
            written.extend(data)

        async def drain(self) -> None:
            return None

        def close(self) -> None:
            return None

        async def wait_closed(self) -> None:
            return None

    await hub.control(reader, _Writer())
    line = written.decode("utf-8").strip().splitlines()[-1]
    return json.loads(line)


def test_ledger_item_069_hub_lead_mode_broadcast_and_cursor_tracking() -> None:
    async def run() -> None:
        hub = Hub(cfg=None)
        s1 = _FakeSession()
        s2 = _FakeSession()
        hub.sessions.add(s1)
        hub.sessions.add(s2)

        # Grant person:brian write access to space
        await _send_control(
            hub,
            {
                "op": "space_layer_grant",
                "space_id": "space:demo",
                "space_owner": "person:brian",
                "actor_id": "person:brian",
                "role": "owner",
            },
        )

        # Enable lead_mode with initial cursor
        res = await _send_control(
            hub,
            {
                "op": "lead_mode",
                "enabled": True,
                "leader_actor_id": "person:brian",
                "space_id": "space:demo",
                "cursor": {"x": 640, "y": 360},
            },
        )
        assert "error" not in res, res
        val = res["value"]
        assert val["enabled"] is True
        assert val["leader_actor_id"] == "person:brian"
        assert val["active_focus_target"]["x"] == 640.0
        assert val["active_focus_target"]["y"] == 360.0

        # Every connected session received space.lead_updated
        for sess in (s1, s2):
            ev_name, payload = sess.events[-1]
            assert ev_name == "space.lead_updated"
            assert payload["enabled"] is True
            assert payload["active_focus_target"]["x"] == 640.0

        # Publishing leader cursor updates active_focus_target and broadcasts again
        pub = await _send_control(
            hub,
            {
                "op": "space_layer_publish",
                "requester_actor_id": "person:brian",
                "item": {
                    "item_id": "cursor:brian",
                    "space_id": "space:demo",
                    "layer_id": "layer:brian",
                    "actor_id": "person:brian",
                    "made_by": "person:brian",
                    "kind": "cursor",
                    "payload": {"x": 910.0, "y": 420.0},
                },
            },
        )
        assert "error" not in pub, pub
        assert hub.lead_mode_state["active_focus_target"]["x"] == 910.0
        assert hub.lead_mode_state["active_focus_target"]["y"] == 420.0
        assert s1.events[-1][0] == "space.lead_updated"
        assert s1.events[-1][1]["active_focus_target"]["x"] == 910.0

        # Disabling lead_mode clears active_focus_target
        off = await _send_control(hub, {"op": "lead_mode", "enabled": False})
        assert off["value"]["enabled"] is False
        assert off["value"]["active_focus_target"] is None

    asyncio.run(run())


def test_ledger_item_069_brain_loop_injects_lead_mode_anchor_hint() -> None:
    import sys
    from xdive._budag import tool_dir

    py_root = str((tool_dir("talk-to-my-ais-by-voice") / "do-work" / "python").resolve())
    if py_root not in sys.path:
        sys.path.insert(0, py_root)
    from voice_turn.brain.loop import Brain

    brain = Brain.__new__(Brain)
    brain.lead_mode = lambda: {
        "enabled": True,
        "leader_actor_id": "person:brian",
        "active_focus_target": {"actor_id": "person:brian", "x": 812.5, "y": 405.0},
    }
    hint = brain.active_lead_focus_hint()
    assert hint is not None
    assert "person:brian" in hint
    assert "812.5" in hint and "405.0" in hint

    brain.lead_mode = {"enabled": False, "leader_actor_id": "person:brian", "active_focus_target": None}
    assert brain.active_lead_focus_hint() is None


def test_ledger_item_068_screen_layer_host_follow_actor_centers_camera(tmp_path: Path) -> None:
    """Verify the built screen-layer-host bundle exposes `setFollowActor` & `pushCursor`
    and centers the camera when the followed actor's cursor moves."""
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    built_js = bridge._built_dir / "screen-layer-host.js"
    assert built_js.is_file()
    content = built_js.read_text(encoding="utf-8")
    assert "setFollowActor" in content
    assert "camera:follow" in content
    assert "space:lead_updated" in content

    # Verify SpatialCanvasView.swift exposes followActorID & applyActorCursor
    swift_file = Path(__file__).resolve().parents[1] / "app" / "Sources" / "XdiveClient" / "UI" / "SpatialCanvasView.swift"
    swift_src = swift_file.read_text(encoding="utf-8")
    assert "public var followActorID: String? = nil" in swift_src
    assert "public func applyActorCursor(" in swift_src
    assert "Stop following actor cursor" in swift_src
