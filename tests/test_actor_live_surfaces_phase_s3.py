"""Phase S3 verification suite for xdive Actor Live Surfaces:

1. Interactive input routing (`tools/share-anything/do-work/input_router.py`):
   - Pixel-locked normalized `(u, v)` and letterboxed viewer `(vx, vy)` -> host target coords
     across multi-monitor origins, Retina backing scale, isolated virtual displays,
     background windows (`postToPid`), and remote WebRTC peers.
   - Fail-closed ACL + canonical `ShareAnythingStore` capability checks + explicit per-session
     host approval expiry & instant revocation.
   - Universal actor symmetry (`actor:maya`, `actor:claude-99`, `actor:raccoon-42` — zero human-vs-AI split).
   - Strictly zero host foreground focus stealing (`steals_focus == False`, `activates_target_app == False`).

2. Remote WebRTC peer tile state & live signaling glue (`webrtc_peer.py` + `signal_server.mjs` + `surface_room.mjs`):
   - Unified `SurfaceTile` contract holding local human, local AI, and remote WebRTC teammate tiles side-by-side.
   - Live loopback `signal_server.mjs` room creation, peer join, SDP offer/answer/ICE relay,
     frame upload/fetch round-trip, and fail-closed `POST /rooms/:id/input` approval + revocation.

3. Swift Phase S3 surfaces (`ActorSurfaceViewer.swift` + `SpatialCanvasView.swift`):
   - Verifies unified `SurfaceTile`, `SurfaceInputRouter`, `RemoteWebRTCSurfaceBridge`,
     `ActorSurfaceViewer` (`1` / `All` / `Spatial` modes), and `SpatialCanvasView` contracts,
     `@ViewState` CLT compatibility, and zero focus-stealing / zero `CGVirtualDisplay` allocation.
"""

from __future__ import annotations

import importlib.util
import re
import shutil
import sys
import urllib.error
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
SHARE_DO_WORK = REPO_ROOT / "tools" / "share-anything" / "do-work"
SWIFT_UI_DIR = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "UI"

_REQUIRES_NODE = pytest.mark.skipif(shutil.which("node") is None, reason="node binary unavailable")


def _load_share_module(name: str):
    if str(SHARE_DO_WORK) not in sys.path:
        sys.path.insert(0, str(SHARE_DO_WORK))
    mod_path = SHARE_DO_WORK / f"{name}.py"
    spec = importlib.util.spec_from_file_location(f"share_anything_s3_{name}", mod_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


# ---------------------------------------------------------------------------
# 1. Interactive Input Routing (Deterministic, Zero Focus Steal, Fail-Closed ACL)
# ---------------------------------------------------------------------------


def test_input_router_translates_click_scroll_drag_key_text_with_zero_focus_steal() -> None:
    ir = _load_share_module("input_router")
    dispatcher = ir.RecordingInputDispatcher()
    router = ir.InteractiveInputRouter(dispatcher=dispatcher)

    # Multi-monitor off-screen virtual display (origin at 1920, 120; 1280x800 logical; 2x Retina)
    router.register_target(
        {
            "surface_id": "vdisp:claude-1",
            "owner_actor": "actor:claude-99",
            "provider_id": "virtual_display",
            "display_id": 9001,
            "acl_mode": "control",
            "bounds": {
                "origin_x": 1920,
                "origin_y": 120,
                "width_pt": 1280,
                "height_pt": 800,
                "backing_scale": 2.0,
                "stream_w": 2560,
                "stream_h": 1600,
            },
        }
    )

    # Background window target (postToPid — never activates or steals focus)
    router.register_target(
        {
            "surface_id": "win:dia-4201",
            "owner_actor": "actor:maya",
            "provider_id": "desktop_independent_window",
            "window_id": 4201,
            "pid": 8812,
            "acl_mode": "control",
            "bounds": {
                "origin_x": 100,
                "origin_y": 80,
                "width_pt": 1000,
                "height_pt": 600,
                "backing_scale": 2.0,
                "stream_w": 2000,
                "stream_h": 1200,
            },
        }
    )

    # Remote WebRTC peer target
    router.register_target(
        {
            "surface_id": "surf:remote-mac",
            "owner_actor": "actor:teammate-sam",
            "provider_id": "webrtc_peer",
            "room_id": "room-s3-demo",
            "computer_id": "sam-macbook",
            "acl_mode": "control",
            "bounds": {
                "origin_x": 0,
                "origin_y": 0,
                "width_pt": 1440,
                "height_pt": 900,
                "backing_scale": 2.0,
                "stream_w": 2880,
                "stream_h": 1800,
            },
        }
    )

    # 1a. Click on isolated virtual display
    click_out = router.route(
        {
            "surface_id": "vdisp:claude-1",
            "actor_id": "actor:claude-99",
            "kind": "click",
            "u": 0.5,
            "v": 0.25,
            "modifiers": ["command", "shift"],
        },
        dispatch=True,
    )
    assert click_out["steals_focus"] is False
    assert click_out["activates_target_app"] is False
    assert click_out["delivery_mode"] == "virtual_display_isolated"
    assert click_out["post_target"]["kind"] == "virtual_display"
    assert click_out["post_target"]["display_id"] == 9001
    assert click_out["mapped"]["screen_x"] == 2560.0  # 1920 + 0.5 * 1280
    assert click_out["mapped"]["screen_y"] == 320.0  # 120 + 0.25 * 800
    assert click_out["mapped"]["pixel_x"] == 1280.0
    assert click_out["mapped"]["pixel_y"] == 400.0
    assert [e["kind"] for e in click_out["events"]] == ["mouseDown", "mouseUp"]
    assert click_out["events"][0]["modifiers"] == ["cmd", "shift"]
    assert click_out["dispatch_receipt"]["dispatched"] is True

    # 1b. Scroll + drag + double_click + key_tap + text on background window (pid-targeted)
    scroll_out = router.route(
        {
            "surface_id": "win:dia-4201",
            "actor_id": "actor:maya",
            "kind": "scroll",
            "u": 0.25,
            "v": 0.5,
            "dx": 0,
            "dy": -5,
        },
        dispatch=True,
    )
    assert scroll_out["delivery_mode"] == "background_window_pid"
    assert scroll_out["post_target"]["kind"] == "process"
    assert scroll_out["post_target"]["pid"] == 8812
    assert scroll_out["post_target"]["window_id"] == 4201
    assert scroll_out["steals_focus"] is False
    assert scroll_out["mapped"]["screen_x"] == 350.0  # 100 + 0.25 * 1000
    assert scroll_out["mapped"]["screen_y"] == 380.0  # 80 + 0.5 * 600
    assert scroll_out["events"][0]["dy"] == -5.0

    drag_out = router.route(
        {
            "surface_id": "win:dia-4201",
            "actor_id": "actor:maya",
            "kind": "drag",
            "u1": 0.1,
            "v1": 0.1,
            "u2": 0.9,
            "v2": 0.9,
        },
        dispatch=True,
    )
    assert [e["kind"] for e in drag_out["events"]] == ["mouseDown", "mouseDrag", "mouseUp"]
    assert drag_out["events"][0]["x"] == 200.0
    assert drag_out["events"][2]["x"] == 1000.0

    key_out = router.route(
        {
            "surface_id": "win:dia-4201",
            "actor_id": "actor:maya",
            "kind": "key_tap",
            "key": "return",
            "modifiers": ["cmd"],
        },
        dispatch=True,
    )
    assert [e["kind"] for e in key_out["events"]] == ["keyDown", "keyUp"]
    assert key_out["events"][0]["key"] == "return"

    text_out = router.route(
        {
            "surface_id": "win:dia-4201",
            "actor_id": "actor:maya",
            "kind": "text",
            "text": "ship phase s3",
        },
        dispatch=True,
    )
    assert text_out["events"] == [{"kind": "unicode", "text": "ship phase s3", "modifiers": []}]

    # 1c. Remote WebRTC peer routing carries normalized (u, v) over xdive-control channel
    router.approvals.approve("actor:raccoon-42", approved_by="actor:teammate-sam", surface_id="surf:remote-mac")
    remote_out = router.route(
        {
            "surface_id": "surf:remote-mac",
            "actor_id": "actor:raccoon-42",
            "kind": "right_click",
            "u": 0.5,
            "v": 0.5,
        },
        peer_acl_mode="control",
        dispatch=True,
    )
    assert remote_out["delivery_mode"] == "remote_webrtc_channel"
    assert remote_out["post_target"]["data_channel"] == "xdive-control"
    assert remote_out["post_target"]["room_id"] == "room-s3-demo"
    assert remote_out["events"][0]["button"] == "right"
    assert remote_out["steals_focus"] is False
    assert len(dispatcher.envelopes) == 6


def test_input_router_letterboxed_viewer_coords_and_outside_video_rejection() -> None:
    ir = _load_share_module("input_router")
    router = ir.InteractiveInputRouter()
    router.register_target(
        {
            "surface_id": "surf:16x9",
            "owner_actor": "actor:host",
            "provider_id": "virtual_display",
            "display_id": 77,
            "bounds": {
                "origin_x": 0,
                "origin_y": 0,
                "width_pt": 1600,
                "height_pt": 900,
                "backing_scale": 1.0,
                "stream_w": 1600,
                "stream_h": 900,
            },
        }
    )

    # Tall square-ish viewer (800x800) displaying 16:9 stream -> rendered rect is 800x450, offset_y=175
    inside = router.route(
        {
            "surface_id": "surf:16x9",
            "actor_id": "actor:host",
            "kind": "click",
            "vx": 400,
            "vy": 400,
            "viewer_rect": {"width": 800, "height": 800},
        }
    )
    assert inside["mapped"]["u"] == pytest.approx(0.5)
    assert inside["mapped"]["v"] == pytest.approx(0.5)
    assert inside["mapped"]["screen_x"] == pytest.approx(800.0)
    assert inside["mapped"]["screen_y"] == pytest.approx(450.0)

    # Top letterbox bar (vy=20 < offset_y=175) MUST fail closed
    with pytest.raises(ValueError, match="letterbox"):
        router.route(
            {
                "surface_id": "surf:16x9",
                "actor_id": "actor:host",
                "kind": "click",
                "vx": 400,
                "vy": 20,
                "viewer_rect": {"width": 800, "height": 800},
            }
        )


@_REQUIRES_NODE
def test_input_router_fail_closed_acl_grants_expiry_revocation_and_actor_symmetry(tmp_path: Path) -> None:
    sr = _load_share_module("share_runtime")
    ir = _load_share_module("input_router")

    grants = sr.ShareAnythingStore(tmp_path / "s3-grants.json")
    granted = grants.grant(
        target_type="surface-room",
        target_id="room-acl-s3",
        actor_ids=["actor:maya", "actor:claude-99", "actor:raccoon-42"],
        actor_capabilities={
            "actor:maya": ["view", "draw", "control"],
            "actor:claude-99": ["view", "draw", "control"],
            "actor:raccoon-42": ["view", "draw"],  # No control capability!
        },
        until="2099-01-01T00:00:00.000Z",
    )

    router = ir.InteractiveInputRouter(grant_store=grants)
    router.register_target(
        {
            "surface_id": "surf:shared-1",
            "owner_actor": "actor:host",
            "provider_id": "virtual_display",
            "display_id": 505,
            "acl_mode": "control",
            "grant_address": granted["grant"],
            "bounds": {"origin_x": 0, "origin_y": 0, "width_pt": 1280, "height_pt": 800, "backing_scale": 1.0},
        }
    )

    base_event = {"surface_id": "surf:shared-1", "kind": "click", "u": 0.5, "v": 0.5}

    # 1. Actor lacking 'control' capability in share-anything grant is refused fail-closed
    with pytest.raises(ir.InputRoutingAccessError) as exc_cap:
        router.route({**base_event, "actor_id": "actor:raccoon-42"}, peer_acl_mode="control")
    assert exc_cap.value.code == "GRANT_CONTROL_CAPABILITY_MISSING"

    # 2. Uninvited stranger actor is refused fail-closed
    with pytest.raises(ir.InputRoutingAccessError) as exc_stranger:
        router.route({**base_event, "actor_id": "actor:stranger"}, peer_acl_mode="control")
    assert exc_stranger.value.code == "GRANT_ACTOR_MISSING"

    # 3. View and draw modes are refused even for granted actors
    for bad_mode in ("view", "draw"):
        with pytest.raises(ir.InputRoutingAccessError) as exc_acl:
            router.route({**base_event, "actor_id": "actor:maya"}, peer_acl_mode=bad_mode)
        assert exc_acl.value.code == "ACL_CONTROL_REFUSED"

    # 4. Control mode WITHOUT explicit per-session approval is refused
    with pytest.raises(ir.InputRoutingAccessError) as exc_approval:
        router.route({**base_event, "actor_id": "actor:claude-99"}, peer_acl_mode="control", now_ms=1000.0)
    assert exc_approval.value.code == "ACL_CONTROL_APPROVAL_REQUIRED"

    # 5. Approve both human and AI identically -> both succeed before expiry
    router.approvals.approve(
        "actor:maya", approved_by="actor:host", surface_id="surf:shared-1", ttl_seconds=60, now_ms=1000.0
    )
    router.approvals.approve(
        "actor:claude-99", approved_by="actor:host", surface_id="surf:shared-1", ttl_seconds=60, now_ms=1000.0
    )

    for actor in ("actor:maya", "actor:claude-99"):
        ok = router.route({**base_event, "actor_id": actor}, peer_acl_mode="control", now_ms=30_000.0)
        assert ok["made_by"] == actor
        assert ok["effective_acl"] == "control"
        assert ok["steals_focus"] is False

    # 6. After expiry -> refused automatically
    with pytest.raises(ir.InputRoutingAccessError) as exc_exp:
        router.route({**base_event, "actor_id": "actor:claude-99"}, peer_acl_mode="control", now_ms=90_000.0)
    assert exc_exp.value.code == "ACL_CONTROL_APPROVAL_REQUIRED"

    # 7. Instant revocation of approval -> refused immediately
    assert router.approvals.revoke("actor:maya", surface_id="surf:shared-1") is True
    with pytest.raises(ir.InputRoutingAccessError) as exc_rev:
        router.route({**base_event, "actor_id": "actor:maya"}, peer_acl_mode="control", now_ms=30_000.0)
    assert exc_rev.value.code == "ACL_CONTROL_APPROVAL_REQUIRED"

    # 8. Revoking canonical share-anything grant -> refused even if a new approval exists
    router.approvals.approve(
        "actor:maya", approved_by="actor:host", surface_id="surf:shared-1", ttl_seconds=60, now_ms=1000.0
    )
    grants.revoke(grant=granted["grant"], actor_id="actor:maya", op="end")
    with pytest.raises(ir.InputRoutingAccessError) as exc_grant_rev:
        router.route({**base_event, "actor_id": "actor:maya"}, peer_acl_mode="control", now_ms=30_000.0)
    assert exc_grant_rev.value.code == "GRANT_ACTOR_MISSING"


# ---------------------------------------------------------------------------
# 2. Remote WebRTC Peer Tile State & Live Signaling Server Glue
# ---------------------------------------------------------------------------


def test_unified_surface_tile_registry_holds_local_and_remote_actors_with_same_contract() -> None:
    wp = _load_share_module("webrtc_peer")
    reg = wp.SurfaceTileRegistry()

    t_local_ai = wp.SurfaceTile.from_local_surface(
        actor_id="actor:claude-99",
        actor_name="Claude",
        actor_kind="ai",
        provider_id="virtual_display",
        title="Claude Virtual Desktop",
    )
    t_local_human = wp.SurfaceTile.from_local_surface(
        actor_id="actor:jibran",
        actor_name="Jibran",
        actor_kind="person",
        provider_id="desktop_independent_window",
        title="Dia Browser",
    )
    t_remote_peer = wp.SurfaceTile.from_remote_surface(
        {
            "surface_id": "surf-sam-display",
            "owner_actor": "actor:sam",
            "owner_name": "Sam",
            "owner_actor_kind": "person",
            "computer_id": "sam-macbook-pro",
            "title": "Sam's Studio Display",
            "width": 1920,
            "height": 1080,
            "fps": 30,
            "acl_mode": "control",
            "frame_seq": 3,
        },
        room_id="room-team-space",
        signal_url="https://signal.example.com",
        token="tok123",
    )

    for tile in (t_local_ai, t_local_human, t_remote_peer):
        reg.upsert(tile)

    snap = reg.to_snapshot_payload()
    assert snap["count"] == 3
    assert snap["local_count"] == 2
    assert snap["remote_count"] == 1

    # Exact same SurfaceTile contract keys across local AI, local human, and remote WebRTC peer!
    key_sets = [set(row.keys()) for row in snap["tiles"]]
    assert key_sets[0] == key_sets[1] == key_sets[2]

    # Non-overlapping spatial auto-layout defaults
    coords = [(row["spatial"]["x"], row["spatial"]["y"]) for row in snap["tiles"]]
    assert len(set(coords)) == 3

    # Moving a tile updates spatial coordinates and promotes z_index cleanly
    moved = reg.move_tile(t_remote_peer.tile_id, x=640.0, y=-120.0)
    assert moved.spatial_x == 640.0
    assert moved.spatial_y == -120.0
    assert reg.list_tiles()[-1].tile_id == t_remote_peer.tile_id


@_REQUIRES_NODE
def test_webrtc_peer_live_signal_server_signaling_frames_and_acl_input_routing(tmp_path: Path) -> None:
    sr = _load_share_module("share_runtime")
    wp = _load_share_module("webrtc_peer")

    session = sr.SharedSurfaceSession(grants_store_path=tmp_path / "room-grants.json")
    try:
        shared = session.share(
            {
                "host": "127.0.0.1",
                "port": 0,
                "host_actor": "actor:host-jibran",
                "peer_actor": "actor:remote-maya",
                "peer_acl": "control",
                "surfaces": [
                    {
                        "surface_id": "surf-main",
                        "kind": "display",
                        "title": "Jibran Studio",
                        "width": 1600,
                        "height": 1000,
                        "acl_mode": "control",
                        "bounds": {
                            "origin_x": 0,
                            "origin_y": 0,
                            "width_pt": 1600,
                            "height_pt": 1000,
                            "backing_scale": 2.0,
                            "stream_w": 3200,
                            "stream_h": 2000,
                        },
                    }
                ],
            }
        )
        assert shared["ok"] is True
        room_id = shared["room_id"]
        signal_url = shared["signal_url"]
        maya_token = shared["invites"]["actor:remote-maya"]["token"]

        # Invite a second read-only spectator peer
        spectator_invite = session.join_link({"actor_id": "actor:spectator-bot", "acl_mode": "view"})
        spectator_token = spectator_invite["token"]

        # Remote peer joins via WebRTCPeerTileSession using a shared SurfaceTileRegistry that also holds a local tile!
        unified_registry = wp.SurfaceTileRegistry()
        unified_registry.upsert(
            wp.SurfaceTile.from_local_surface(
                actor_id="actor:local-claude",
                actor_name="Claude",
                actor_kind="ai",
                provider_id="virtual_display",
                title="Local Claude Virtual Display",
            )
        )

        host_peer = wp.WebRTCPeerTileSession(
            signal_url=signal_url,
            room_id=room_id,
            token=session.host_token,
            local_actor_id="actor:host-jibran",
        )
        remote_peer = wp.WebRTCPeerTileSession(
            signal_url=signal_url,
            room_id=room_id,
            token=maya_token,
            local_actor_id="actor:remote-maya",
            registry=unified_registry,
        )
        spectator_peer = wp.WebRTCPeerTileSession(
            signal_url=signal_url,
            room_id=room_id,
            token=spectator_token,
            local_actor_id="actor:spectator-bot",
        )

        joined = remote_peer.join()
        assert joined["ok"] is True
        assert joined["signaling_state"] == "connected"
        assert unified_registry.to_snapshot_payload()["local_count"] == 1
        assert unified_registry.to_snapshot_payload()["remote_count"] == 1

        # WebRTC SDP offer / answer / ICE candidate exchange over live signaling endpoints
        offer_res = host_peer.send_offer(
            sdp="v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n", surface_id="surf-main", to_actor="actor:remote-maya"
        )
        assert offer_res["ok"] is True
        assert offer_res["signal"] == "offer"

        answer_res = remote_peer.send_answer(
            sdp="v=0\r\no=- 2 1 IN IP4 127.0.0.1\r\n", surface_id="surf-main", to_actor="actor:host-jibran"
        )
        assert answer_res["ok"] is True
        assert answer_res["signal"] == "answer"

        ice_res = remote_peer.send_ice_candidate(
            candidate={"candidate": "candidate:1 1 UDP 2122252543 127.0.0.1 54321 typ host", "sdpMid": "0"},
            surface_id="surf-main",
            to_actor="actor:host-jibran",
        )
        assert ice_res["ok"] is True
        assert ice_res["signal"] == "ice"

        # Host uploads a real JPEG header payload -> remote peer fetches & binds it to unified SurfaceTile
        fake_jpeg = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9"
        up = host_peer.upload_frame("surf-main", fake_jpeg, content_type="image/jpeg")
        assert up["seq"] == 1

        fetched = remote_peer.fetch_latest_frame("surf-main")
        assert fetched["seq"] == 1
        assert fetched["bytes"] == fake_jpeg
        remote_tile = unified_registry.find_by_surface("surf-main", room_id=room_id)
        assert remote_tile is not None
        assert remote_tile.provider_id == "webrtc_peer"
        assert remote_tile.status == "streaming"
        assert remote_tile.frame_seq == 1

        # Interactive input routing over POST /rooms/:id/input:
        # a) View-only spectator MUST be refused (HTTP 403)
        with pytest.raises(urllib.error.HTTPError) as exc_view:
            spectator_peer.send_input("surf-main", {"kind": "click", "u": 0.5, "v": 0.5})
        assert exc_view.value.code == 403

        # b) Control peer WITHOUT host approval MUST be refused (HTTP 403)
        with pytest.raises(urllib.error.HTTPError) as exc_unapproved:
            remote_peer.send_input("surf-main", {"kind": "click", "u": 0.5, "v": 0.5})
        assert exc_unapproved.value.code == 403

        # c) Host grants explicit control approval -> remote click succeeds (HTTP 200) with zero focus steal!
        session.approve_control("actor:remote-maya", approved_by="actor:host-jibran", surface_id="surf-main")
        input_ok = remote_peer.send_input(
            "surf-main",
            {"kind": "click", "u": 0.25, "v": 0.75, "modifiers": ["cmd"]},
        )
        assert input_ok["ok"] is True
        ev = input_ok["event"]
        assert ev["steals_focus"] is False
        assert ev["activates_target_app"] is False
        assert ev["actor_id"] == "actor:remote-maya"
        assert ev["mapped"]["screen_x"] == pytest.approx(400.0)
        assert ev["mapped"]["screen_y"] == pytest.approx(750.0)

        # d) Host revokes control approval -> next input fails closed immediately (HTTP 403)
        session.revoke_control("actor:remote-maya", surface_id="surf-main")
        with pytest.raises(urllib.error.HTTPError) as exc_revoked:
            remote_peer.send_input("surf-main", {"kind": "click", "u": 0.25, "v": 0.75})
        assert exc_revoked.value.code == 403

        # e) Snapshot endpoint returns updated frame_seq for remote tile discovery
        refreshed = remote_peer.refresh_snapshot()
        assert len(refreshed) == 1
        assert refreshed[0].frame_seq == 1
    finally:
        session.stop()


# ---------------------------------------------------------------------------
# 3. Swift Phase S3 Files & Safety Invariant Proof
# ---------------------------------------------------------------------------


def test_swift_phase_s3_files_define_unified_tile_input_routing_webrtc_and_spatial_canvas() -> None:
    bridge_path = SWIFT_UI_DIR / "SurfaceTileBridge.swift"
    canvas_path = SWIFT_UI_DIR / "SpatialCanvasView.swift"
    window_path = REPO_ROOT / "app" / "Sources" / "XdiveApp" / "SurfaceViewerWindow.swift"
    legacy_dup_path = SWIFT_UI_DIR / "ActorSurfaceViewer.swift"

    assert bridge_path.is_file(), f"missing {bridge_path}"
    assert canvas_path.is_file(), f"missing {canvas_path}"
    assert window_path.is_file(), f"missing {window_path}"
    assert not legacy_dup_path.exists(), f"duplicate parallel viewer should be removed: {legacy_dup_path}"

    bridge_src = bridge_path.read_text(encoding="utf-8")
    canvas_src = canvas_path.read_text(encoding="utf-8")
    window_src = window_path.read_text(encoding="utf-8")

    # Unified SurfaceTile + Interactive Input Routing + Remote WebRTC Bridge in XdiveClient
    for symbol in (
        "public struct SurfaceTile:",
        "public enum SurfaceInputCoordMath",
        "public final class SurfaceInputRouter:",
        "public final class RemoteWebRTCSurfaceBridge:",
        "self.stealsFocus = false",
        "self.activatesTargetApp = false",
    ):
        assert symbol in bridge_src, f"expected {symbol!r} in SurfaceTileBridge.swift"

    # Real unified SurfaceViewerWindow wires 1 / All / Spatial + SpatialCanvasView + WebRTC + Interactive Input
    for symbol in (
        "struct SurfaceViewerView: View",
        "SpatialCanvasView(",
        "RemoteWebRTCSurfaceBridge",
        "SurfaceInputRouter",
        'viewMode == "single"',
        'viewMode == "all"',
        'viewMode == "spatial_canvas"',
        "showSpatialCanvas()",
    ):
        assert symbol in window_src, f"expected {symbol!r} in SurfaceViewerWindow.swift"

    # Spatial Canvas math, state, and pan/zoom multi-tile view
    for symbol in (
        "public struct SpatialTilePlacement:",
        "public enum SpatialCanvasMetrics",
        "public enum SpatialCanvasMath",
        "public final class SpatialCanvasState:",
        "public struct SpatialCanvasView<",
        "MagnificationGesture()",
        "DragGesture(",
    ):
        assert symbol in canvas_src, f"expected {symbol!r} in SpatialCanvasView.swift"

    # Hard rules: NEVER use bare @State macro (CLT compatibility -> @ViewState),
    # NEVER create CGVirtualDisplay or steal focus with activate(options:)
    bare_state_re = re.compile(r"@State\b(?!Object)")
    for path, src in ((bridge_path, bridge_src), (canvas_path, canvas_src), (window_path, window_src)):
        assert not bare_state_re.search(src), f"bare @State macro found in {path.name}; use @ViewState"
        assert ".activate(" not in src, f"unexpected focus-stealing .activate() call in {path.name}"
    for path, src in ((bridge_path, bridge_src), (canvas_path, canvas_src)):
        assert "CGVirtualDisplay" not in src, f"unexpected CGVirtualDisplay reference in {path.name}"
