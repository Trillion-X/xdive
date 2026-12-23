"""Comprehensive automated unit, HTTP API, persistence, token hygiene, and live Obscura DOM proof
for Screen Layer Final Batch (Swarm #111 — all remaining software-deliverable Screen Layer rows).

Covers:
- Cluster 1 (Circle-to-Explain): ledger:attention:006, 007, 008, 015
- Cluster 2 (Camera Control of a Game): ledger:game:001, 002, 005, 008, 010, 012
- Cluster 3 (Improve Box Upstream Fork & Demo): ledger:improve:004, 008
- Cluster 4 (Mirrors, Cross-Display, Multi-Device Row Sync & Watch Haptics):
  ledger:item:006, 007, 008, 072, 076, 077, 084
- Cluster 5 (Swing Coaching, Item-Kind Registry, Gauntlet Case Draw, Benchmarks, UI References,
  Graph-Canvas Camera Audit & V80-19 Bridge Surface):
  ledger:use:010, item-kind-data-rows, gauntlet-case-draw, ledger:reference:001,
  mobbin-21st-references, graph-canvas-camera-question, v80-19
"""

from __future__ import annotations

import asyncio
import json
import re
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT / "src") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "src"))

from xdive.server.screen_layer_bridge import ScreenLayerBridge  # noqa: E402


class _ThreadedBridgeServer:
    def __init__(self, bridge: ScreenLayerBridge) -> None:
        self.bridge = bridge
        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread: threading.Thread | None = None
        self._ready = threading.Event()
        self._stop_ev: asyncio.Event | None = None
        self.url: str = ""
        self._error: BaseException | None = None

    def __enter__(self) -> "_ThreadedBridgeServer":
        def _runner() -> None:
            loop = asyncio.new_event_loop()
            asyncio.set_event_loop(loop)
            self._loop = loop
            self._stop_ev = asyncio.Event()

            async def _main() -> None:
                try:
                    self.url = await self.bridge.start()
                except BaseException as exc:  # pragma: no cover
                    self._error = exc
                    self._ready.set()
                    return
                self._ready.set()
                await self._stop_ev.wait()
                await self.bridge.stop()

            try:
                loop.run_until_complete(_main())
            finally:
                loop.close()

        self._thread = threading.Thread(target=_runner, daemon=True)
        self._thread.start()
        assert self._ready.wait(timeout=10.0), "ScreenLayerBridge failed to start"
        if self._error is not None:
            raise self._error
        return self

    def __exit__(self, *_exc) -> None:
        if self._loop is not None and self._stop_ev is not None:
            self._loop.call_soon_threadsafe(self._stop_ev.set)
        if self._thread is not None:
            self._thread.join(timeout=5.0)


def _http_json(url: str, payload: dict | None = None, method: str | None = None) -> tuple[int, dict]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        headers={"Content-Type": "application/json"} if data is not None else {},
        method=method or ("POST" if payload is not None else "GET"),
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        return err.code, json.loads(err.read().decode("utf-8"))


def _obscura_eval(url: str, js_expr: str, *, wait_s: int = 4) -> dict:
    wrapped = (
        f"(() => {{ try {{ return ({js_expr}); }} "
        f"catch (err) {{ return JSON.stringify({{ __error: String(err && err.stack || err) }}); }} }})()"
    )
    proc = subprocess.run(
        [
            "obscura",
            "fetch",
            "--allow-private-network",
            "--wait",
            str(wait_s),
            url,
            "--eval",
            wrapped,
        ],
        capture_output=True,
        text=True,
        check=True,
        timeout=45,
    )
    outer = json.loads(proc.stdout.strip())
    if isinstance(outer, dict) and "evaluation" in outer:
        ev = outer["evaluation"]
        parsed = json.loads(ev) if isinstance(ev, str) else ev
    else:
        parsed = json.loads(outer) if isinstance(outer, str) else outer
    assert isinstance(parsed, dict) and "__error" not in parsed, f"Obscura JS error: {parsed} (stderr={proc.stderr})"
    return parsed


# ---------------------------------------------------------------------------
# 0. Open-DATA Catalogs & Strict 0 Raw Hex/RGBA Token Hygiene
# ---------------------------------------------------------------------------
def test_final_batch_open_data_and_token_hygiene() -> None:
    data_dir = REPO_ROOT / "tools" / "screens" / "read-data"
    kinds_doc = json.loads((data_dir / "screen-layer-kinds.json").read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in kinds_doc["kinds"]}
    assert len(by_kind) == len(kinds_doc["kinds"]), "Duplicate item kind found in screen-layer-kinds.json"

    expected_kinds = {
        "attention-region-capture": ("AttentionRegionCaptureCard", "ledger:attention:006"),
        "attention-region-answer": ("AttentionRegionAnswerCard", "ledger:attention:007"),
        "attention-answer-card": ("AttentionAnswerCard", "ledger:attention:008"),
        "circle-to-explain-demo": ("CircleToExplainDemoCard", "ledger:attention:015"),
        "camera-hand-watch": ("CameraHandWatchCard", "ledger:game:001"),
        "camera-frame-calibration": ("CameraFrameCalibrationCard", "ledger:game:002"),
        "game-steering-dispatch": ("GameSteeringDispatchCard", "ledger:game:005"),
        "ai-opponent-game": ("AiOpponentGameCard", "ledger:game:008"),
        "game-window-follow-guard": ("GameWindowFollowGuardCard", "ledger:game:010"),
        "camera-game-demo": ("CameraGameDemoCard", "ledger:game:012"),
        "improve-offer-upstream": ("ImproveOfferUpstreamCard", "ledger:improve:004"),
        "improve-box-demo": ("ImproveBoxDemoCard", "ledger:improve:008"),
        "mac-window-mirror": ("MacWindowMirrorCard", "ledger:item:006"),
        "iphone-mirror-item": ("IphoneMirrorItemCard", "ledger:item:007"),
        "other-mac-mirror-item": ("OtherMacMirrorItemCard", "ledger:item:008"),
        "remote-mac-layer-place": ("RemoteMacLayerPlaceCard", "ledger:item:076"),
        "wall-projector-layer": ("WallProjectorLayerCard", "ledger:item:077"),
        "multi-device-layer-sync": ("MultiDeviceLayerSyncCard", "ledger:item:072"),
        "watch-haptic-alert": ("WatchHapticAlertCard", "ledger:item:084"),
        "swing-coaching-cues": ("SwingCoachingCuesCard", "ledger:use:010"),
        "item-kind-registry": ("ItemKindRegistryCard", "screen-layer:item-kind-data-rows"),
        "gauntlet-case-draw": ("GauntletCaseDrawCard", "screen-layer:gauntlet-case-draw"),
        "reference-benchmark": ("ReferenceBenchmarkCard", "ledger:reference:001"),
        "ui-surface-references": ("UiSurfaceReferencesCard", "screen-layer:mobbin-21st-references"),
        "graph-canvas-camera-audit": ("CanvasCameraAuditCard", "screen-layer:graph-canvas-camera-question"),
        "hybrid-sync-embed": ("HybridSyncEmbedCard", "screen-layer:v80-19"),
    }
    for kind, (comp, ledger_id) in expected_kinds.items():
        assert kind in by_kind, f"missing screen-layer kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    raw_color_re = re.compile(r"(#[0-9a-fA-F]{3,8}\b|rgba?\s*\(|hsla?\s*\()")
    css_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    assert not raw_color_re.findall(css_text), (
        f"Raw colors found in screen-layer-host.css: {raw_color_re.findall(css_text)}"
    )

    new_data_files = (
        "attention-game-improve.json",
        "device-mirrors-and-sync.json",
        "gauntlet-case-matrix.json",
        "reference-benchmarks-and-ui.json",
    )
    for fname in new_data_files:
        txt = (data_dir / fname).read_text(encoding="utf-8")
        assert not raw_color_re.findall(txt), f"Raw colors found in {fname}"
        parsed = json.loads(txt)
        assert isinstance(parsed, dict) and parsed.get("about")

    tsx_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    final_slice = tsx_text[tsx_text.index("AttentionRegionCaptureCard: ({ props }") :]
    assert not raw_color_re.findall(final_slice), (
        f"Raw colors found in final batch TSX renderers: {raw_color_re.findall(final_slice)}"
    )


# ---------------------------------------------------------------------------
# 1. Cluster 1 (Circle-to-Explain: ledger:attention:006, 007, 008, 015)
# ---------------------------------------------------------------------------
def test_cluster1_circle_to_explain_and_persistence(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        s, cap_res = _http_json(
            f"{srv.url}/api/flows/attention/capture-region",
            {
                "mark_id": "mark:circle-chart",
                "points": [{"x": 140, "y": 110}, {"x": 380, "y": 240}],
                "pixel_payload_b64": "iVBORw0KGgoAAAANSUhEUg==",
                "layer_path": "/workspace/attention-test",
            },
        )
        assert s == 200 and cap_res["ok"] is True
        cap = cap_res["capture"]
        assert len(cap["pixel_digest"]) == 64
        assert cap["global_input"] is False
        assert cap["bounds"]["width"] >= 240.0

        s, ans_res = _http_json(
            f"{srv.url}/api/flows/attention/answer-region",
            {
                "capture_id": cap["capture_id"],
                "question": "Why did latency drop to 1.2ms here?",
                "model_route": "vision-fast-grounded",
            },
        )
        assert s == 200 and ans_res["ok"] is True
        ans = ans_res["answer"]
        assert ans["route_owner"] == "route-model-calls"
        assert ans["pixel_digest"] == cap["pixel_digest"]

        s, card_res = _http_json(
            f"{srv.url}/api/flows/attention/place-answer",
            {"answer_id": ans["answer_id"]},
        )
        assert s == 200 and card_res["ok"] is True
        card = card_res["card"]
        assert card["beside_mark"] is True
        assert card["layer_path"] == "/workspace/attention-test"
        assert card["x"] > cap["bounds"]["x"] + cap["bounds"]["width"]
        assert card["link_kind"] == "explains-mark"

        # One-click zero-global-input demo script
        s, demo_res = _http_json(
            f"{srv.url}/api/flows/attention/demo",
            {"auto_run_all": True, "layer_path": "/workspace/attention-demo"},
        )
        assert s == 200 and demo_res["ok"] is True
        demo = demo_res["demo"]
        assert demo["one_click"] is True and demo["global_input"] is False
        assert demo["current_stage"] == 4
        assert all(st["done"] for st in demo["stages"])
        assert demo["answer_item_id"]

    # Reload persistence proof
    reloaded = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    assert cap["capture_id"] in reloaded._attention_captures
    assert ans["answer_id"] in reloaded._attention_answers
    assert card["card_id"] in reloaded._attention_answer_cards
    assert demo["demo_id"] in reloaded._circle_explain_demos


# ---------------------------------------------------------------------------
# 2. Cluster 2 (Camera Control of a Game: ledger:game:001, 002, 005, 008, 010, 012)
# ---------------------------------------------------------------------------
def test_cluster2_camera_game_control_and_persistence(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # Watch hand/plate
        s, watch_res = _http_json(f"{srv.url}/api/flows/game/camera-watch", {"target_kind": "plate"})
        assert s == 200 and watch_res["watch"]["target_kind"] == "plate"
        watch_id = watch_res["watch"]["watch_id"]
        s, fr_res = _http_json(
            f"{srv.url}/api/flows/game/camera-watch/{watch_id}/frame",
            {"centroid_x": 0.52, "centroid_y": 0.48, "angle_deg": 24.5, "confidence": 0.97},
        )
        assert s == 200 and fr_res["watch"]["frame_count"] == 1 and fr_res["watch"]["latest_angle_deg"] == 24.5

        # Create uncalibrated calibration gate + steering target -> MUST refuse steering with HTTP 409!
        s, cal_res = _http_json(f"{srv.url}/api/flows/game/calibrate", {"watch_id": watch_id, "deadzone_deg": 4.0})
        assert s == 200 and cal_res["calibration"]["calibrated"] is False
        cal_id = cal_res["calibration"]["calibration_id"]

        s, steer_res = _http_json(
            f"{srv.url}/api/flows/game/steer",
            {
                "calibration_id": cal_id,
                "target_window_id": "win:racer-fixture",
                "target_app": "FixtureRacer",
                "window_bounds": {"x": 100, "y": 100, "width": 800, "height": 500},
            },
        )
        assert s == 200
        steer_id = steer_res["steering"]["steer_id"]

        # Steering before calibration MUST fail closed with 409
        s_refused, refused_body = _http_json(f"{srv.url}/api/flows/game/steer/{steer_id}/input", {"angle_deg": 20.0})
        assert s_refused == 409 and "calibration_required" in refused_body["error"]

        # Commit 4-corner calibration -> steering succeeds strictly scoped to target window
        s, cal_ok = _http_json(
            f"{srv.url}/api/flows/game/calibrate/{cal_id}/commit",
            {
                "corners": [{"x": 0, "y": 0}, {"x": 640, "y": 0}, {"x": 640, "y": 480}, {"x": 0, "y": 480}],
                "reprojection_error_px": 0.7,
            },
        )
        assert s == 200 and cal_ok["calibration"]["calibrated"] is True

        s, disp_res = _http_json(
            f"{srv.url}/api/flows/game/steer/{steer_id}/input", {"angle_deg": 22.5, "throttle": 0.8}
        )
        assert s == 200 and disp_res["dispatch"]["global_input"] is False
        assert disp_res["dispatch"]["steer"] == 0.5

        # AI opponent game reuses the EXACT same steering loop
        s, match_res = _http_json(f"{srv.url}/api/flows/game/ai-opponent", {"steer_id": steer_id, "mode": "rally-pong"})
        assert s == 200 and match_res["match"]["reuses_steering_loop"] is True
        match_id = match_res["match"]["match_id"]
        s, tick_res = _http_json(f"{srv.url}/api/flows/game/ai-opponent/{match_id}/tick", {"human_angle_deg": 18.0})
        assert s == 200 and tick_res["match"]["ticks"] == 1
        assert tick_res["human_dispatch"]["target_window_id"] == "win:racer-fixture"
        assert tick_res["ai_dispatch"]["target_window_id"] == "win:racer-fixture"

        # Window moves -> input stays inside moved window with 0 leak
        s, guard_res = _http_json(
            f"{srv.url}/api/flows/game/window-guard",
            {
                "steer_id": steer_id,
                "target_window_id": "win:racer-fixture",
                "bounds": {"x": 100, "y": 100, "width": 800, "height": 500},
            },
        )
        assert s == 200
        guard_id = guard_res["guard"]["guard_id"]
        s, move_res = _http_json(
            f"{srv.url}/api/flows/game/window-guard/{guard_id}/move",
            {"new_bounds": {"x": 640, "y": 310, "width": 800, "height": 500}, "angle_deg": -22.5},
        )
        assert s == 200 and move_res["guard"]["move_count"] == 1
        assert move_res["guard"]["delivered_count"] == 1 and move_res["guard"]["leaked_count"] == 0
        assert 640.0 <= move_res["dispatch"]["target_x"] <= 1440.0
        assert 310.0 <= move_res["dispatch"]["target_y"] <= 810.0

        # One-click fixture-target-only zero-global-input demo script
        s, demo_res = _http_json(f"{srv.url}/api/flows/game/demo", {"auto_run_all": True})
        assert s == 200 and demo_res["demo"]["one_click"] is True
        assert demo_res["demo"]["fixture_target_only"] is True
        assert demo_res["demo"]["global_input"] is False
        assert demo_res["demo"]["current_stage"] == 5

    reloaded = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    assert watch_id in reloaded._camera_hand_watches
    assert cal_id in reloaded._camera_calibrations and reloaded._camera_calibrations[cal_id]["calibrated"] is True
    assert steer_id in reloaded._game_steering_sessions
    assert match_id in reloaded._ai_opponent_games
    assert guard_id in reloaded._game_window_guards
    assert demo_res["demo"]["demo_id"] in reloaded._camera_game_demos


# ---------------------------------------------------------------------------
# 3. Cluster 3 (Improve Box Upstream Fork & Demo: ledger:improve:004, 008)
# ---------------------------------------------------------------------------
def test_cluster3_improve_upstream_and_demo(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # Place item + patch its recipe via real RFC 6902 patch_screen_item
        item = bridge._put_board_item(
            {
                "kind": "sticky-note",
                "title": "Forkable Card",
                "x": 50.0,
                "y": 50.0,
                "width": 300.0,
                "height": 180.0,
                "layer_path": "/workspace/improve",
                "made_by": "actor:person",
                "data": {"text": "v1", "recipe": {"title": "v1"}},
            }
        )
        bridge.patch_screen_item(
            item_id=item["id"],
            ops=[{"op": "replace", "path": "/title", "value": "v2 improved"}],
            actor="actor:person",
            note="Improve card title",
        )
        s, off_res = _http_json(
            f"{srv.url}/api/flows/improve/offer-upstream",
            {"source_item_id": item["id"], "summary": "Sharper title copy"},
        )
        assert s == 200 and off_res["offer"]["every_user_a_fork"] is True
        assert off_res["offer"]["offer_tool"] == "tool:offer-changes-between-a-copied-tool-and-its-source"
        assert len(off_res["offer"]["ops"]) == 1
        offer_id = off_res["offer"]["offer_id"]

        s, st_res = _http_json(f"{srv.url}/api/flows/improve/offer-upstream/{offer_id}/status", {"status": "accepted"})
        assert s == 200 and st_res["offer"]["status"] == "accepted"

        # One-click zero-global-input Improve Box demo
        s, demo_res = _http_json(f"{srv.url}/api/flows/improve/demo", {"auto_run_all": True})
        assert s == 200 and demo_res["demo"]["one_click"] is True and demo_res["demo"]["global_input"] is False
        assert demo_res["demo"]["current_stage"] == 4
        assert demo_res["demo"]["offer_id"]

    reloaded = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    assert offer_id in reloaded._improve_upstream_offers
    assert demo_res["demo"]["demo_id"] in reloaded._improve_box_demos


# ---------------------------------------------------------------------------
# 4. Cluster 4 (Mirrors, Remote-Mac Layer, Wall Projector, Multi-Device Row Sync & Watch Haptics)
# ---------------------------------------------------------------------------
def test_cluster4_mirrors_sync_and_watch_haptics(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # Seed a row on /workspace/shared-src so sync/placement/wall project real rows
        bridge._put_board_item(
            {
                "kind": "sticky-note",
                "title": "Launch Checklist",
                "x": 20.0,
                "y": 20.0,
                "width": 220.0,
                "height": 120.0,
                "layer_path": "/workspace/shared-src",
                "made_by": "actor:person",
                "data": {"text": "Ship Screen Layer"},
            }
        )

        # item:006 Mac window mirror
        s, mw = _http_json(
            f"{srv.url}/api/flows/mirrors/mac-window", {"window_id": "win:dia-42", "app_name": "Dia", "scale": 0.65}
        )
        assert s == 200 and mw["mirror"]["free_placement"] is True
        s, mw2 = _http_json(
            f"{srv.url}/api/flows/mirrors/mac-window/{mw['mirror']['mirror_id']}",
            {"scale": 0.85, "x": 320},
            method="PATCH",
        )
        assert s == 200 and mw2["mirror"]["frame_seq"] == 2 and mw2["mirror"]["scale"] == 0.85

        # item:007 iPhone Mirroring item
        s, ip = _http_json(
            f"{srv.url}/api/flows/mirrors/iphone", {"device_name": "Jibran's iPhone", "orientation": "portrait"}
        )
        assert s == 200 and ip["mirror"]["transport"] == "iphone-mirroring"
        s, ip2 = _http_json(
            f"{srv.url}/api/flows/mirrors/iphone/{ip['mirror']['mirror_id']}",
            {"orientation": "landscape"},
            method="PATCH",
        )
        assert s == 200 and ip2["mirror"]["orientation"] == "landscape" and ip2["mirror"]["frame_seq"] == 2

        # item:008 Other Mac Screen Sharing item
        s, om = _http_json(
            f"{srv.url}/api/flows/mirrors/other-mac", {"host_name": "studio-mac.local", "display_index": 1}
        )
        assert s == 200 and om["mirror"]["protocol"] == "screen-sharing-vnc"
        s, om2 = _http_json(
            f"{srv.url}/api/flows/mirrors/other-mac/{om['mirror']['mirror_id']}", {"scale": 0.9}, method="PATCH"
        )
        assert s == 200 and om2["mirror"]["frame_seq"] == 2

        # item:076 Place layer on other Mac from this one
        s, rp = _http_json(
            f"{srv.url}/api/flows/layers/place-on-remote-mac",
            {"source_layer_path": "/workspace/shared-src", "target_host": "studio-mac.local"},
        )
        assert s == 200 and rp["placement"]["item_count"] >= 1
        s, rp2 = _http_json(
            f"{srv.url}/api/flows/layers/place-on-remote-mac/{rp['placement']['placement_id']}/sync",
            {"ack_state": "synced"},
        )
        assert s == 200 and rp2["placement"]["revision"] == 2 and rp2["placement"]["ack_state"] == "synced"

        # item:077 Wall projector layer (enforces min_font_scale >= 1.4)
        s, wp = _http_json(
            f"{srv.url}/api/flows/layers/project-to-wall",
            {"source_layer_path": "/workspace/shared-src", "font_scale": 1.1, "keystone_deg": 4.5},
        )
        assert s == 200 and wp["projection"]["font_scale"] >= 1.4
        s, wp2 = _http_json(
            f"{srv.url}/api/flows/layers/project-to-wall/{wp['projection']['projection_id']}/calibrate",
            {"keystone_deg": -2.5, "font_scale": 1.8},
        )
        assert s == 200 and wp2["projection"]["keystone_deg"] == -2.5 and wp2["projection"]["font_scale"] == 1.8

        # item:072 Same layer as canonical ROWS across Mac, Phone & Watch
        s, md = _http_json(
            f"{srv.url}/api/flows/layers/multi-device-sync", {"source_layer_path": "/workspace/shared-src"}
        )
        assert s == 200 and md["sync"]["transport_mode"] == "canonical-layer-rows"
        assert md["sync"]["pixel_stream_fallback"] is False
        assert [sf["surface"] for sf in md["sync"]["surfaces"]] == ["mac", "phone", "watch"]
        s, md2 = _http_json(
            f"{srv.url}/api/flows/layers/multi-device-sync/{md['sync']['sync_id']}/delta",
            {"row_title": "Synced Delta Row"},
        )
        assert s == 200 and md2["sync"]["revision"] == 2
        assert all(sf["row_count"] >= 2 for sf in md2["sync"]["surfaces"])

        # item:084 Watch haptic tap matching WatchFeel.swift + repeat_gap_ms dedup guard
        s, wh1 = _http_json(
            f"{srv.url}/api/flows/watch/haptic-alert",
            {"ai_actor": "actor:ai:builder", "urgency": "approval", "now_ms": 100000},
        )
        assert s == 200 and wh1["throttled"] is False and wh1["alert"]["feel_name"] == "approval-needed"
        # Same feel inside 1500ms MUST be throttled (WatchFeel.swift invariant #3)
        s, wh2 = _http_json(
            f"{srv.url}/api/flows/watch/haptic-alert",
            {"ai_actor": "actor:ai:builder", "urgency": "approval", "now_ms": 100500},
        )
        assert s == 200 and wh2["throttled"] is True and wh2["alert"]["throttled_count"] == 1
        s, wh_ack = _http_json(f"{srv.url}/api/flows/watch/haptic-alert/{wh1['alert']['alert_id']}/ack", {})
        assert s == 200 and wh_ack["alert"]["acknowledged"] is True

    reloaded = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    assert mw["mirror"]["mirror_id"] in reloaded._mac_window_mirrors
    assert ip["mirror"]["mirror_id"] in reloaded._iphone_mirror_items
    assert om["mirror"]["mirror_id"] in reloaded._other_mac_mirror_items
    assert rp["placement"]["placement_id"] in reloaded._remote_mac_layer_places
    assert wp["projection"]["projection_id"] in reloaded._wall_projector_layers
    assert md["sync"]["sync_id"] in reloaded._multi_device_layer_syncs
    assert wh1["alert"]["alert_id"] in reloaded._watch_haptic_alerts


# ---------------------------------------------------------------------------
# 5. Cluster 5 (Swing Coaching, Item-Kind Registry, Gauntlet, Benchmark, UI Refs, Camera Audit, V80-19)
# ---------------------------------------------------------------------------
def test_cluster5_coaching_registry_gauntlet_benchmarks_and_governance(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # ledger:use:010 Playing swing coaching cues
        s, sw = _http_json(f"{srv.url}/api/flows/coaching/swing-cues", {"clip_title": "Topspin Forehand"})
        assert s == 200 and sw["session"]["playing"] is True and len(sw["session"]["active_cues"]) == 1
        s, sw2 = _http_json(
            f"{srv.url}/api/flows/coaching/swing-cues/{sw['session']['session_id']}/playback",
            {"current_time_ms": 1500, "playing": True, "playback_rate": 0.5},
        )
        assert s == 200 and sw2["active_cues"][0]["phase"] == "contact"

        # item-kind-data-rows
        s, ik = _http_json(f"{srv.url}/api/flows/item-kinds/audit", {})
        assert s == 200 and ik["audit"]["total_kinds"] >= 100
        assert ik["audit"]["duplicate_count"] == 0 and ik["audit"]["misowned_count"] == 0

        # gauntlet-case-draw (810 numeric + 7 non-numeric axes + 6 live code cases)
        s, gnt = _http_json(f"{srv.url}/api/flows/gauntlet/run-cases", {})
        assert s == 200 and gnt["run"]["non_numeric_axes_count"] == 7
        assert gnt["run"]["code_cases_passed"] == gnt["run"]["code_cases_total"] == 6

        # ledger:reference:001 exponential.at vs a2ui.ts benchmark
        s, ref = _http_json(f"{srv.url}/api/flows/reference-benchmark", {})
        assert s == 200 and ref["benchmark"]["adoption_decision"] == "keep-a2ui-v09-reference-only"
        assert ref["benchmark"]["dependency_added"] is False

        # mobbin-21st-references
        s, uir = _http_json(f"{srv.url}/api/flows/ui-surface-references", {})
        assert s == 200 and len(uir["references"]["surfaces"]) == 3
        assert {sf["surface_id"] for sf in uir["references"]["surfaces"]} == {
            "overlay_controls",
            "layer_panel",
            "item_picker",
        }

        # graph-canvas-camera-question
        s, cam = _http_json(f"{srv.url}/api/flows/graph-canvas-camera", {})
        assert s == 200 and cam["audit"]["single_camera_verified_in_code"] is True
        assert cam["audit"]["awaiting_human_confirmation"] is True

        # v80-19 hybrid sync & fail-closed HTTP 422 heavy-compute guard
        s_bad, bad_body = _http_json(f"{srv.url}/api/flows/hybrid-sync-embed", {"heavy_compute_target": "cloud"})
        assert s_bad == 422 and "heavy_compute_local_only" in bad_body["error"]
        s_ok, ok_body = _http_json(f"{srv.url}/api/flows/hybrid-sync-embed", {"heavy_compute_target": "local"})
        assert s_ok == 200 and ok_body["status"]["embed_package"] == "@trillion/xdive-embed"


# ---------------------------------------------------------------------------
# 6. Live Obscura Chromium DOM Proof for ALL 26 Final-Batch A2UI Components
# ---------------------------------------------------------------------------
def test_final_batch_live_obscura_dom_proof(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "state", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # Place all 26 cards onto the root layer "/" so Obscura renders every single one live!
        cap = bridge.capture_region_under_mark(
            mark_id="mark:obs", bounds={"x": 20, "y": 20, "width": 120, "height": 80}, layer_path="/"
        )
        ans = bridge.answer_captured_region(capture_id=cap["capture"]["capture_id"], question="Explain?")
        bridge.place_answer_card_beside_mark(answer_id=ans["answer"]["answer_id"])
        bridge.run_circle_to_explain_demo(auto_run_all=True, layer_path="/")

        w = bridge.start_camera_hand_watch(target_kind="plate", layer_path="/")
        bridge.ingest_camera_hand_frame(w["watch"]["watch_id"], centroid_x=0.5, centroid_y=0.5, angle_deg=15.0)
        cal = bridge.create_camera_calibration(watch_id=w["watch"]["watch_id"], layer_path="/")
        bridge.commit_camera_calibration(
            cal["calibration"]["calibration_id"],
            corners=[{"x": 0, "y": 0}, {"x": 640, "y": 0}, {"x": 640, "y": 480}, {"x": 0, "y": 480}],
        )
        st = bridge.create_game_steering_target(
            calibration_id=cal["calibration"]["calibration_id"],
            target_window_id="win:obs",
            layer_path="/",
        )
        bridge.dispatch_game_steering(st["steering"]["steer_id"], angle_deg=20.0)
        m = bridge.start_ai_opponent_game(steer_id=st["steering"]["steer_id"], layer_path="/")
        bridge.step_ai_opponent_game(m["match"]["match_id"], human_angle_deg=14.0)
        g = bridge.create_game_window_guard(
            steer_id=st["steering"]["steer_id"],
            target_window_id="win:obs",
            bounds={"x": 100, "y": 100, "width": 600, "height": 400},
            layer_path="/",
        )
        bridge.move_game_window_guard(
            g["guard"]["guard_id"], new_bounds={"x": 300, "y": 200, "width": 600, "height": 400}, angle_deg=-10.0
        )
        bridge.run_camera_game_demo(auto_run_all=True, layer_path="/")

        bridge.run_improve_box_demo(auto_run_all=True, layer_path="/")
        bridge.create_mac_window_mirror(window_id="win:dia", app_name="Dia", layer_path="/")
        bridge.create_iphone_mirror_item(device_name="iPhone", layer_path="/")
        bridge.create_other_mac_mirror_item(host_name="studio-mac.local", layer_path="/")
        bridge.place_layer_on_other_mac(source_layer_path="/", target_host="studio-mac.local", layer_path="/")
        bridge.project_layer_to_wall(source_layer_path="/", font_scale=1.6, layer_path="/")
        bridge.sync_layer_across_devices(source_layer_path="/", layer_path="/")
        bridge.trigger_watch_haptic_alert(
            ai_actor="actor:ai:builder", urgency="approval", now_ms=200000, layer_path="/"
        )
        sw = bridge.create_swing_coaching_overlay(clip_title="Serve Slow-Mo", layer_path="/")
        bridge.seek_swing_coaching_playback(sw["session"]["session_id"], current_time_ms=1600)
        bridge.audit_item_kind_registry(place_card=True, layer_path="/")
        bridge.run_gauntlet_screen_layer_cases(layer_path="/")
        bridge.publish_reference_benchmark(layer_path="/")
        bridge.publish_ui_surface_references(layer_path="/")
        bridge.publish_graph_canvas_camera_audit(layer_path="/")
        bridge.publish_hybrid_sync_embed_status(layer_path="/")

        expected_testids = [
            "attention-region-capture-card",
            "attention-region-answer-card",
            "attention-answer-card",
            "circle-to-explain-demo-card",
            "camera-hand-watch-card",
            "camera-frame-calibration-card",
            "game-steering-dispatch-card",
            "ai-opponent-game-card",
            "game-window-follow-guard-card",
            "camera-game-demo-card",
            "improve-offer-upstream-card",
            "improve-box-demo-card",
            "mac-window-mirror-card",
            "iphone-mirror-item-card",
            "other-mac-mirror-item-card",
            "remote-mac-layer-place-card",
            "wall-projector-layer-card",
            "multi-device-layer-sync-card",
            "watch-haptic-alert-card",
            "swing-coaching-cues-card",
            "item-kind-registry-card",
            "gauntlet-case-draw-card",
            "reference-benchmark-card",
            "ui-surface-references-card",
            "graph-canvas-camera-audit-card",
            "hybrid-sync-embed-card",
        ]
        js_expr = (
            "JSON.stringify((() => {"
            f"const ids = {json.dumps(expected_testids)};"
            "const present = {};"
            'for (const id of ids) { present[id] = document.querySelectorAll(`[data-testid="${id}"]`).length; }'
            "return { present, catalogSize: globalThis.__xdiveA2uiCatalog ? globalThis.__xdiveA2uiCatalog.size() : 0 };"
            "})())"
        )
        res = _obscura_eval(f"{srv.url}/", js_expr, wait_s=5)
        assert res["catalogSize"] > 100
        missing = [tid for tid in expected_testids if res["present"].get(tid, 0) < 1]
        assert not missing, f"Missing rendered Final Batch A2UI cards in live Obscura DOM: {missing}"
