"""Tests for canonical `tools/share-anything` sharing (grants + live shared screens & surfaces).

Verifies:
1. `brain_tools.json` declares `share-anything` as the single canonical owner of grants and
   live surface sharing, and `share-live-screens-and-surfaces` is retired.
2. `tools/where-each-tool-comes-from.json` records provenance for `share-anything` and no
   longer carries retired duplicate `share-live-screens-and-surfaces`.
3. Missing canonical `share-anything` tool fails closed with `FileNotFoundError`.
4. `Hub.control` exposes `surface_share`, `surface_publish`, `surface_join`, `surface_list`,
   `surface_draw`, and `surface_stop` delegating 100% to canonical `tools/share-anything/`.
5. CLI `share-surface` subcommand parses WebRTC P2P & bridge options cleanly.
"""

from __future__ import annotations

import asyncio
import json
import shutil
from importlib.resources import files
from pathlib import Path

import pytest

from xdive import cli, tools_root
from xdive.server import Hub, shared_surfaces

_REQUIRES_NODE = pytest.mark.skipif(shutil.which("node") is None, reason="node binary unavailable")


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


def test_brain_tools_and_provenance_declare_canonical_share_anything() -> None:
    rows = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))["tools"]
    assert "share-live-screens-and-surfaces" not in rows
    entry = rows["share-anything"]
    for expected in (
        "do-work/share-anything.mjs",
        "do-work/share_runtime.py",
        "do-work/surface_coords.py",
        "do-work/surface_coords.mjs",
        "do-work/surface_room.mjs",
        "do-work/signal_server.mjs",
        "do-work/capture_bridge.py",
        "read-data/share-anything.json",
        "read-data/share-label.mjs",
        "read-data/surface-policies.json",
        "show/viewer.html",
    ):
        assert expected in entry["files"]

    repo_root = Path(__file__).resolve().parent.parent
    assert not (repo_root / "tools" / "share-live-screens-and-surfaces").exists()
    where_path = repo_root / "tools" / "where-each-tool-comes-from.json"
    where = json.loads(where_path.read_text(encoding="utf-8"))
    assert "share-live-screens-and-surfaces" not in where["tools"]
    prov = where["tools"]["share-anything"]
    assert prov["at"] == "tools/share-anything"
    assert prov["from"]["repo"] == "https://github.com/Trillion-X/tool-registry.git"
    assert len(prov["copied_at_commit"]) == 40
    assert len(prov["copied_at_files_blake3"]) == 64


def test_missing_canonical_surface_tool_fails_closed(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    empty_tools = tmp_path / "empty-tools"
    empty_tools.mkdir()
    empty_reg = tmp_path / "empty-registry"
    empty_reg.mkdir()
    monkeypatch.setattr(tools_root, "root", lambda: empty_tools)
    monkeypatch.setenv("XDIVE_TOOL_REGISTRY", str(empty_reg))

    with pytest.raises(FileNotFoundError, match="share-anything"):
        shared_surfaces.surface_tool_root()


def test_share_anything_preset_and_group_grants(tmp_path: Path) -> None:
    store = shared_surfaces.ShareAnythingStore(tmp_path / "grants.json")
    assert shared_surfaces.preset_capabilities("draw") == ["view", "draw", "cursor"]
    res = store.grant(
        target_type="display",
        target_id="display-1",
        actor_ids=["actor:maya"],
        group_ids=["group:design"],
        preset="draw",
        actor_capabilities={"actor:maya": ["view", "draw", "control"]},
        title="Main display",
    )
    assert res["actor_capabilities"]["actor:maya"] == ["view", "draw", "control"]
    assert res["actor_capabilities"]["group:design"] == ["view", "draw", "cursor"]


def test_canonical_coords_and_translator_work_in_xdive() -> None:
    coords = shared_surfaces.surface_coords_module()
    bridge = shared_surfaces.capture_bridge_module()

    bounds = {
        "origin_x": 320,
        "origin_y": 140,
        "width_pt": 1280,
        "height_pt": 720,
        "backing_scale": 2,
        "stream_w": 2560,
        "stream_h": 1440,
    }
    mapped = coords.normalized_to_host(0.5, 0.4, bounds)
    assert mapped["screen_x"] == 960.0
    assert mapped["screen_y"] == 428.0

    translator = bridge.OverlayEventTranslator(room_id="room-xdive-test")
    translator.register_surface(
        {
            "surface_id": "surf-video",
            "owner_actor": "host-user",
            "computer_id": "host-mac",
            "kind": "window",
            "title": "Video Window",
            "acl_mode": "draw",
            "bounds": bounds,
        }
    )

    with pytest.raises(PermissionError):
        translator.translate(
            {"surface_id": "surf-video", "actor_id": "spectator", "kind": "circle", "u": 0.5, "v": 0.4},
            peer_acl_mode="view",
        )

    out = translator.translate(
        {
            "surface_id": "surf-video",
            "actor_id": "guest-peer",
            "kind": "circle",
            "u": 0.5,
            "v": 0.4,
            "radius_norm": 0.05,
            "item_id": "guest-1",
        },
        peer_acl_mode="draw",
    )
    assert out["draw_lines"] == ["circle 1280 576 72 color=#00E5FF @guest-1"]


def test_cli_parses_share_surface_subcommand() -> None:
    parser = cli.build_parser()
    args = parser.parse_args(
        [
            "share-surface",
            "--host",
            "0.0.0.0",
            "--port",
            "8788",
            "--public-url",
            "https://signal.example.com",
            "--host-actor",
            "host-user",
            "--peer-actor",
            "guest-peer",
            "--peer-acl",
            "draw",
            "--bridge",
        ]
    )
    assert args.cmd == "share-surface"
    assert args.public_url == "https://signal.example.com"
    assert args.peer_actor == "guest-peer"
    assert args.peer_acl == "draw"
    assert args.bridge is True


@_REQUIRES_NODE
def test_hub_control_surface_share_join_draw_and_stop_end_to_end() -> None:
    async def run() -> None:
        hub = Hub(None)
        dispatched_calls: list[dict] = []

        class _FakeSession:
            async def call(self, **kwargs):
                dispatched_calls.append(kwargs)
                return ["ok"]

        hub.sessions.add(_FakeSession())
        try:
            shared = await _send_control(
                hub,
                {
                    "op": "surface_share",
                    "host": "127.0.0.1",
                    "port": 0,
                    "host_actor": "host-user",
                    "peer_actor": "guest-peer",
                    "peer_acl": "draw",
                    "surfaces": [
                        {
                            "surface_id": "surf-studio",
                            "kind": "display",
                            "title": "Studio Display",
                            "width": 2560,
                            "height": 1440,
                            "acl_mode": "draw",
                            "bounds": {
                                "origin_x": 0,
                                "origin_y": 0,
                                "width_pt": 2560,
                                "height_pt": 1440,
                                "backing_scale": 2,
                                "stream_w": 2560,
                                "stream_h": 1440,
                            },
                        }
                    ],
                },
            )
            assert "value" in shared, shared
            val = shared["value"]
            assert val["ok"] is True
            assert val["room_id"].startswith("room-")
            assert "guest-peer" in val["invites"]
            assert "room=" in val["invites"]["guest-peer"]["join_url"]

            # Mint a second read-only invite link via surface_join
            joined = await _send_control(
                hub,
                {"op": "surface_join", "actor_id": "spectator", "acl_mode": "view"},
            )
            assert joined["value"]["ok"] is True
            assert joined["value"]["acl_mode"] == "view"

            # List surfaces
            listed = await _send_control(hub, {"op": "surface_list"})
            assert listed["value"]["active"] is True
            assert len(listed["value"]["surfaces"]) == 1

            # Remote peer draws a circle at (0.5, 0.4) -> dispatched to active xdive session!
            drawn = await _send_control(
                hub,
                {
                    "op": "surface_draw",
                    "surface_id": "surf-studio",
                    "actor_id": "guest-peer",
                    "acl_mode": "draw",
                    "kind": "circle",
                    "u": 0.5,
                    "v": 0.4,
                    "radius_norm": 0.05,
                    "item_id": "guest-ring",
                },
            )
            assert drawn["value"]["dispatched_act"] is True
            assert drawn["value"]["draw_lines"] == ["circle 1280 576 72 color=#00E5FF @guest-ring"]
            assert len(dispatched_calls) == 1
            assert dispatched_calls[0]["op"] == "act"
            assert dispatched_calls[0]["by"] == "guest-peer"

            # View-only spectator draw is refused fail-closed!
            refused = await _send_control(
                hub,
                {
                    "op": "surface_draw",
                    "surface_id": "surf-studio",
                    "actor_id": "spectator",
                    "acl_mode": "view",
                    "kind": "circle",
                    "u": 0.5,
                    "v": 0.4,
                },
            )
            assert "error" in refused
            assert "view-only" in refused["error"]
        finally:
            stopped = await _send_control(hub, {"op": "surface_stop"})
            assert stopped["value"]["stopped"] is True

    asyncio.run(run())
