"""Comprehensive automated unit, HTTP API, persistence, token hygiene, and live Obscura DOM proof
for Screen Layer Batches 17 & 18 (20 cohesive ledger tasks).

Batch 17 (Multi-Device, Cross-Surface & Ambient Layers — 10 tasks):
- ledger:use:051 — Point on the phone and the Mac does it (`PhoneToMacRelayCard` + `/api/flows/phone-to-mac*`)
- ledger:use:052 — Point on the Mac and the phone does it via mirroring (`MacToPhoneMirrorCard` + `/api/flows/mac-to-phone*`)
- ledger:use:053 — Glance at the Watch for what each AI is doing now (`WatchAiGlanceCard` + `/api/flows/watch-ai-glance*`)
- ledger:use:054 — The other Mac's screen as an item, steered from here (`RemoteMacMirrorCard` + `/api/flows/remote-mac-steer*`)
- ledger:use:055 — Camera photo straight onto the layer (`CameraPhotoDropCard` + `/api/flows/camera-photo-drop*`)
- ledger:use:056 — Speak while walking; the layer is built when he sits down (`WalkingVoiceLayerCard` + `/api/flows/walking-voice-layer*`)
- ledger:use:057 — Move a layer from the Mac to an iPad drawing surface (`IpadSurfaceHandoffCard` + `/api/flows/ipad-handoff*`)
- ledger:use:058 — The projector as a wall canvas (`ProjectorWallCanvasCard` + `/api/flows/projector-wall*`)
- ledger:use:059 — The car: audio-only items read aloud (`CarAudioBriefCard` + `/api/flows/car-audio-brief*`)
- ledger:use:060 — Headphones: silent mouthed commands place items (`SilentHeadphoneCommandCard` + `/api/flows/silent-headphone-cmd*`)

Batch 18 (Talk-to-Your-Editor Complete Flow + Flagship Voice & Open-Source Demos — 10 tasks):
- ledger:talk:002 — AI finds sources and tweets while the person speaks (`LiveSourceFinderCard` + `/api/flows/talk-editor/sources*`)
- ledger:talk:003 — Sources and tweets placed beside the draft, each as an item (`DraftSourceShelfCard` + `/api/flows/talk-editor/place-sources`)
- ledger:talk:004 — The draft itself is a screen kind row; the AI edits it in place (`InPlaceDraftEditorCard` + `/api/flows/talk-editor/draft*`)
- ledger:talk:005 — Critique on request, checked against the person's voice and copy rules (`VoiceCopyCritiqueCard` + `/api/flows/talk-editor/critique`)
- ledger:talk:006 — Words come from workflow:make-one-piece-of-content-from-audience-to-publish (`ContentWorkflowDraftCard` + `/api/flows/talk-editor/workflow-sync`)
- ledger:talk:007 — No context switching: draft, sources and critique stay on one layer (`SingleLayerEditorialDeskCard` + `/api/flows/talk-editor/unified-layer`)
- ledger:talk:010 — Edge: a source is not found, the draft says so and does not invent one (`MissingSourceNoticeCard` + `/api/flows/talk-editor/missing-source`)
- ledger:talk:011 — Demo script for talk-to-your-editor, one click, no global input (`TalkEditorDemoRunnerCard` + `/api/flows/talk-editor/demo*`)
- ledger:use:095 — His cloned voice on a character explaining the product (`ClonedVoiceExplainerCard` + `/api/flows/cloned-voice-explainer*`)
- ledger:use:100 — The open-source demo itself: point, speak, the screen fills with things (`OpenSourcePointSpeakDemoCard` + `/api/flows/open-source-demo*`)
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
# 0. Open-DATA Catalogs & Zero Raw Hex/RGBA Token Hygiene
# ---------------------------------------------------------------------------
def test_batches_17_18_open_data_and_token_hygiene() -> None:
    data_dir = REPO_ROOT / "tools" / "screens" / "read-data"
    kinds_doc = json.loads((data_dir / "screen-layer-kinds.json").read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in kinds_doc["kinds"]}
    expected_kinds = {
        "phone-to-mac-relay": ("PhoneToMacRelayCard", "ledger:use:051"),
        "mac-to-phone-mirror": ("MacToPhoneMirrorCard", "ledger:use:052"),
        "watch-ai-glance": ("WatchAiGlanceCard", "ledger:use:053"),
        "remote-mac-mirror": ("RemoteMacMirrorCard", "ledger:use:054"),
        "camera-photo-drop": ("CameraPhotoDropCard", "ledger:use:055"),
        "walking-voice-layer": ("WalkingVoiceLayerCard", "ledger:use:056"),
        "ipad-surface-handoff": ("IpadSurfaceHandoffCard", "ledger:use:057"),
        "projector-wall-canvas": ("ProjectorWallCanvasCard", "ledger:use:058"),
        "car-audio-brief": ("CarAudioBriefCard", "ledger:use:059"),
        "silent-headphone-command": ("SilentHeadphoneCommandCard", "ledger:use:060"),
        "talk-live-sources": ("LiveSourceFinderCard", "ledger:talk:002"),
        "talk-source-shelf": ("DraftSourceShelfCard", "ledger:talk:003"),
        "talk-draft-row": ("InPlaceDraftEditorCard", "ledger:talk:004"),
        "talk-voice-critique": ("VoiceCopyCritiqueCard", "ledger:talk:005"),
        "talk-content-workflow": ("ContentWorkflowDraftCard", "ledger:talk:006"),
        "talk-unified-layer": ("SingleLayerEditorialDeskCard", "ledger:talk:007"),
        "talk-missing-source": ("MissingSourceNoticeCard", "ledger:talk:010"),
        "talk-editor-demo": ("TalkEditorDemoRunnerCard", "ledger:talk:011"),
        "cloned-voice-explainer": ("ClonedVoiceExplainerCard", "ledger:use:095"),
        "open-source-point-speak-demo": ("OpenSourcePointSpeakDemoCard", "ledger:use:100"),
    }
    for kind, (comp, ledger_id) in expected_kinds.items():
        assert kind in by_kind, f"missing screen-layer kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    multi = json.loads((data_dir / "multidevice-surfaces.json").read_text(encoding="utf-8"))
    assert multi["mirror_policy"]["global_input"] is False
    assert multi["car_audio_policy"]["audio_only_filter"] is True
    assert "note" in multi["silent_headphone_lexicon"]

    talk = json.loads((data_dir / "talk-editor-studio.json").read_text(encoding="utf-8"))
    assert talk["content_workflow_id"] == "workflow:make-one-piece-of-content-from-audience-to-publish"
    assert talk["missing_source_policy"]["never_invent"] is True
    assert talk["talk_demo_script"]["one_click"] is True
    assert talk["talk_demo_script"]["global_input"] is False

    # Strict token hygiene: 0 raw hex / rgb / rgba / hsl in CSS, new open-DATA JSONs, and new TSX renderers
    raw_color_re = re.compile(r"(#[0-9a-fA-F]{3,8}\b|rgba?\s*\(|hsla?\s*\()")
    css_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    assert not raw_color_re.findall(css_text), (
        f"Raw colors found in screen-layer-host.css: {raw_color_re.findall(css_text)}"
    )
    for fname in ("multidevice-surfaces.json", "talk-editor-studio.json"):
        txt = (data_dir / fname).read_text(encoding="utf-8")
        assert not raw_color_re.findall(txt), f"Raw colors found in {fname}"

    tsx_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    b1718_renderer_start = tsx_text.index("PhoneToMacRelayCard: ({ props }")
    b1718_renderer_slice = tsx_text[b1718_renderer_start:]
    assert not raw_color_re.findall(b1718_renderer_slice), (
        f"Raw colors found in Batches 17-18 TSX renderers: {raw_color_re.findall(b1718_renderer_slice)}"
    )
    for _kind, (comp, _lid) in expected_kinds.items():
        assert f"{comp}:" in tsx_text, f"missing A2UI component {comp} in a2ui-catalog.tsx"


# ---------------------------------------------------------------------------
# 1. Batch 17 Part A (ledger:use:051 - 055): Phone<->Mac, Watch, Remote Mac, Camera Photo
# ---------------------------------------------------------------------------
def test_batch17_part_a_phone_mac_watch_remote_camera(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 051: Point on phone -> Mac executes at mapped coordinates
        code, r0 = _http_json(
            f"{srv.url}/api/flows/phone-to-mac",
            {"phone_name": "Jibran iPhone", "mac_name": "MacBook Pro", "viewport_width": 1600, "viewport_height": 1000},
        )
        assert code == 200 and r0["ok"] is True
        relay_id = r0["relay"]["relay_id"]
        code, r1 = _http_json(
            f"{srv.url}/api/flows/phone-to-mac/{relay_id}/point",
            {
                "x_pct": 50.0,
                "y_pct": 25.0,
                "action": "place-note",
                "label": "Fix hero CTA",
                "note_text": "Tighten CTA copy",
            },
        )
        assert code == 200 and r1["event"]["mac_x"] == 800.0 and r1["event"]["mac_y"] == 250.0
        assert r1["placed_item"] is not None and len(r1["mark_ops"]) >= 1

        # 052: Point on Mac -> Phone acts via mirroring (no global input)
        code, m0 = _http_json(f"{srv.url}/api/flows/mac-to-phone", {"phone_name": "Jibran iPhone"})
        assert code == 200 and m0["mirror"]["global_input"] is False
        mirror_id = m0["mirror"]["mirror_id"]
        code, m1 = _http_json(
            f"{srv.url}/api/flows/mac-to-phone/{mirror_id}/tap",
            {"x_pct": 35.0, "y_pct": 72.0, "gesture": "tap", "label": "Open Messages"},
        )
        assert code == 200 and m1["tap"]["delivered_via"] == "iphone-mirroring"
        assert len(m1["mirror"]["taps"]) == 1

        # 053: Glance at Watch for what each AI is doing now
        code, w0 = _http_json(
            f"{srv.url}/api/flows/watch-ai-glance",
            {
                "watch_name": "Apple Watch Ultra",
                "actors": [
                    {
                        "actor": "actor:lisa",
                        "name": "Lisa",
                        "task": "Building Screen Layer",
                        "status": "working",
                        "progress_pct": 80,
                    },
                    {
                        "actor": "actor:qa",
                        "name": "QA Bot",
                        "task": "Waiting on deploy tap",
                        "status": "needs-approval",
                        "progress_pct": 95,
                    },
                ],
            },
        )
        assert code == 200 and w0["glance"]["pending_approvals"] == 1
        glance_id = w0["glance"]["glance_id"]
        code, w1 = _http_json(
            f"{srv.url}/api/flows/watch-ai-glance/{glance_id}/status",
            {"target_actor": "actor:qa", "task": "All tests green", "status": "done", "progress_pct": 100},
        )
        assert code == 200 and w1["glance"]["pending_approvals"] == 0
        code, w_get = _http_json(f"{srv.url}/api/flows/watch-ai-glance/{glance_id}")
        assert code == 200 and len(w_get["glance"]["actors"]) == 2

        # 054: Other Mac's screen as an item, steered from here
        code, rm0 = _http_json(
            f"{srv.url}/api/flows/remote-mac-steer",
            {"remote_mac_name": "Studio Mac", "remote_host": "studio.local", "scale": 0.5},
        )
        assert code == 200
        remote_id = rm0["remote"]["remote_id"]
        code, rm1 = _http_json(
            f"{srv.url}/api/flows/remote-mac-steer/{remote_id}/steer",
            {"mode": "pointer", "summary": "Click Run Build", "x": 200.0, "y": 150.0},
        )
        assert code == 200 and rm1["command"]["remote_x"] == 400.0 and rm1["command"]["remote_y"] == 300.0

        # 055: Camera photo straight onto the layer
        code, cam0 = _http_json(
            f"{srv.url}/api/flows/camera-photo-drop",
            {"caption": "Architecture Whiteboard", "source_device": "iphone-camera", "image_ref": "camera://wb-42"},
        )
        assert code == 200 and len(cam0["photo"]["content_hash"]) == 64
        photo_id = cam0["photo"]["photo_id"]
        code, cam1 = _http_json(
            f"{srv.url}/api/flows/camera-photo-drop/{photo_id}/annotate",
            {"x_pct": 42.0, "y_pct": 61.0, "note": "Keep this queue boundary"},
        )
        assert code == 200 and len(cam1["photo"]["annotations"]) == 1

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert relay_id in reloaded._phone_to_mac_relays
    assert mirror_id in reloaded._mac_to_phone_mirrors
    assert glance_id in reloaded._watch_ai_glances
    assert remote_id in reloaded._remote_mac_mirrors
    assert photo_id in reloaded._camera_photo_drops


# ---------------------------------------------------------------------------
# 2. Batch 17 Part B (ledger:use:056 - 060): Walking Voice, iPad, Projector, Car Audio, Headphones
# ---------------------------------------------------------------------------
def test_batch17_part_b_walking_ipad_projector_car_headphones(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 056: Speak while walking; layer built when he sits down
        code, wk0 = _http_json(
            f"{srv.url}/api/flows/walking-voice-layer",
            {
                "title": "Park Walk Braindump",
                "utterances": [{"text": "Keep the onboarding under 30 seconds", "kind": "sticky-note"}],
            },
        )
        assert code == 200 and wk0["session"]["status"] == "walking"
        walk_id = wk0["session"]["session_id"]
        code, wk1 = _http_json(
            f"{srv.url}/api/flows/walking-voice-layer/{walk_id}/utterance",
            {"text": "Record 60s open-source demo", "kind": "checklist"},
        )
        assert code == 200 and len(wk1["session"]["utterances"]) == 2
        code, wk2 = _http_json(f"{srv.url}/api/flows/walking-voice-layer/{walk_id}/materialize", {})
        assert code == 200 and wk2["session"]["status"] == "materialized"
        assert len(wk2["placed_items"]) == 2 and len(wk2["links"]) == 2

        # 057: Move a layer from Mac to iPad drawing surface and sync strokes back
        code, ip0 = _http_json(
            f"{srv.url}/api/flows/ipad-handoff",
            {"source_layer_path": "/workspace/walk-layer", "ipad_name": "iPad Pro 13"},
        )
        assert code == 200 and ip0["handoff"]["carried_item_ids"]
        handoff_id = ip0["handoff"]["handoff_id"]
        code, ip1 = _http_json(
            f"{srv.url}/api/flows/ipad-handoff/{handoff_id}/stroke",
            {
                "points": [{"x": 15, "y": 90}, {"x": 140, "y": 25}, {"x": 280, "y": 85}],
                "tool": "pen",
                "label": "Flow curve",
            },
        )
        assert code == 200 and len(ip1["handoff"]["strokes"]) == 1
        code, ip2 = _http_json(f"{srv.url}/api/flows/ipad-handoff/{handoff_id}/sync-back", {})
        assert code == 200 and ip2["handoff"]["synced_back"] is True and ip2["synced_marks"] == 1

        # 058: Projector as a wall canvas
        code, pw0 = _http_json(
            f"{srv.url}/api/flows/projector-wall",
            {"projector_name": "Main Studio Wall", "aspect_ratio": "21:9", "font_scale": 1.1},
        )
        assert code == 200 and pw0["wall"]["font_scale"] >= 1.4 and pw0["wall"]["high_contrast"] is True
        wall_id = pw0["wall"]["wall_id"]
        code, pw1 = _http_json(
            f"{srv.url}/api/flows/projector-wall/{wall_id}/pin",
            {"title": "Q4 Launch Roadmap", "zone": "Left Wall"},
        )
        assert code == 200 and len(pw1["wall"]["pinned_items"]) == 1

        # 059: The car: audio-only items read aloud (visual-only items excluded)
        code, car0 = _http_json(
            f"{srv.url}/api/flows/car-audio-brief",
            {
                "vehicle_name": "Rivian CarPlay",
                "items": [
                    {"title": "Dense Chart", "visual_only": True, "spoken_text": "Should be skipped"},
                    {"title": "Morning Priorities", "spoken_text": "Ship Screen Layer batches 17 and 18."},
                    {"title": "Standup Summary", "spoken_text": "All 20 A2UI cards verified with zero raw hex."},
                ],
            },
        )
        assert code == 200 and car0["brief"]["audio_only"] is True
        assert car0["brief"]["skipped_visual_count"] == 1 and len(car0["brief"]["queue"]) == 2
        brief_id = car0["brief"]["brief_id"]
        code, car1 = _http_json(f"{srv.url}/api/flows/car-audio-brief/{brief_id}/control", {"command": "next"})
        assert code == 200 and car1["brief"]["current_index"] == 1
        code, car2 = _http_json(f"{srv.url}/api/flows/car-audio-brief/{brief_id}/control", {"command": "bookmark"})
        assert code == 200 and car2["active_item"]["bookmarked"] is True

        # 060: Headphones: silent mouthed commands place items
        code, sh0 = _http_json(f"{srv.url}/api/flows/silent-headphone-cmd", {"headphone_model": "AirPods Pro IMU"})
        assert code == 200 and sh0["session"]["audible_voice_required"] is False
        sh_id = sh0["session"]["session_id"]
        code, sh1 = _http_json(
            f"{srv.url}/api/flows/silent-headphone-cmd/{sh_id}/mouth",
            {"token": "timer", "payload_text": "Deep Work Sprint", "confidence": 0.96},
        )
        assert code == 200 and sh1["placed_item"]["kind"] == "timer"
        code, sh2 = _http_json(
            f"{srv.url}/api/flows/silent-headphone-cmd/{sh_id}/mouth",
            {"token": "note", "payload_text": "Quiet cafe thought"},
        )
        assert code == 200 and sh2["placed_item"]["kind"] == "sticky-note"

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert walk_id in reloaded._walking_voice_layers
    assert handoff_id in reloaded._ipad_handoffs
    assert wall_id in reloaded._projector_walls
    assert brief_id in reloaded._car_audio_briefs
    assert sh_id in reloaded._silent_headphone_sessions


# ---------------------------------------------------------------------------
# 3. Batch 18 Part A (ledger:talk:002 - 006): Sources, Shelf, In-Place Draft, Critique, Workflow
# ---------------------------------------------------------------------------
def test_batch18_part_a_talk_editor_core(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # talk:002 — AI finds sources and tweets while the person speaks
        code, f0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/sources",
            {
                "topic": "Screen Layer Architecture",
                "candidate_pool": [
                    {
                        "id": "tw-1",
                        "kind": "tweet",
                        "title": "@jibran on zero context switching",
                        "url": "https://x.com/jibran/status/101",
                        "snippet": "Draft, sources, and critique belong on one screen layer.",
                        "tags": ["layer", "draft", "critique"],
                    },
                    {
                        "id": "art-2",
                        "kind": "article",
                        "title": "Spatial Canvas Benchmark",
                        "url": "https://example.org/canvas",
                        "snippet": "Sub-second rendering with open JSON data.",
                        "tags": ["canvas", "spatial"],
                    },
                ],
            },
        )
        assert code == 200
        finder_id = f0["finder"]["finder_id"]
        code, f1 = _http_json(
            f"{srv.url}/api/flows/talk-editor/sources/{finder_id}/speech",
            {"transcript_chunk": "I want the draft and critique on one screen layer with zero context switching"},
        )
        assert code == 200 and len(f1["matched"]) >= 1 and f1["matched"][0]["id"] == "tw-1"

        # talk:004 — Draft itself is a screen kind row; AI edits it in place
        code, d0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/draft",
            {"title": "Launch Essay", "body": "In today's fast-paced world, let us delve into screens."},
        )
        assert code == 200 and d0["item"]["kind"] == "talk-draft-row" and d0["draft"]["version"] == 1
        draft_id = d0["draft"]["draft_id"]
        draft_item_id = d0["item"]["id"]

        # talk:003 — Sources and tweets placed beside the draft, each as an item
        code, sh0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/place-sources",
            {"draft_item_id": draft_item_id, "sources": f1["finder"]["sources"]},
        )
        assert code == 200 and len(sh0["source_items"]) == 1 and len(sh0["links"]) == 1
        shelf_id = sh0["shelf"]["shelf_id"]

        # talk:005 — Critique detects AI-slop before edit, passes after clean in-place edit
        code, c_bad = _http_json(
            f"{srv.url}/api/flows/talk-editor/critique",
            {"draft_text": d0["draft"]["body"], "draft_id": draft_id},
        )
        assert code == 200 and c_bad["critique"]["passed"] is False and c_bad["critique"]["score"] < 100

        # Edit draft in place (same exact board item_id!)
        code, d1 = _http_json(
            f"{srv.url}/api/flows/talk-editor/draft/{draft_id}/edit",
            {
                "new_body": "Point, speak, and watch your screen fill.\nDraft, sources, and critique stay on one layer.",
                "summary": "Replaced AI slop with crisp hook",
                "editor": "actor:editor-ai",
            },
        )
        assert code == 200 and d1["in_place_same_item_id"] is True and d1["draft"]["version"] == 2

        code, c_good = _http_json(
            f"{srv.url}/api/flows/talk-editor/critique",
            {"draft_text": d1["draft"]["body"], "draft_id": draft_id},
        )
        assert code == 200 and c_good["critique"]["passed"] is True and c_good["critique"]["score"] == 100
        crit_id = c_good["critique"]["critique_id"]

        # talk:006 — Words come from workflow:make-one-piece-of-content-from-audience-to-publish
        code, wf0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/workflow-sync",
            {
                "run_id": "run:content-42",
                "audience": "Indie builders & AI founders",
                "hook": "Stop switching between six tabs to write one post.",
                "script": "Speak once. Sources land beside your draft and critique runs right there.",
                "packaging_title": "One Layer To Write Everything",
                "draft_id": draft_id,
            },
        )
        assert code == 200
        assert wf0["binding"]["workflow_id"] == "workflow:make-one-piece-of-content-from-audience-to-publish"
        assert wf0["synced_draft"]["version"] == 3
        binding_id = wf0["binding"]["binding_id"]

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert finder_id in reloaded._talk_source_finders
    assert shelf_id in reloaded._talk_source_shelves
    assert draft_id in reloaded._talk_drafts
    assert crit_id in reloaded._talk_critiques
    assert binding_id in reloaded._talk_workflow_bindings


# ---------------------------------------------------------------------------
# 4. Batch 18 Part B (ledger:talk:007, 010, 011 + ledger:use:095, 100)
# ---------------------------------------------------------------------------
def test_batch18_part_b_unified_missing_demo_cloned_opensource(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # talk:007 — No context switching: draft, sources and critique stay on one layer
        code, u0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/unified-layer",
            {
                "title": "Single Layer Writing Desk",
                "draft_body": "Write faster on one layer.\nZero tab hopping.",
                "sources": [{"kind": "tweet", "title": "Founder thread", "snippet": "One surface for everything"}],
                "layer_path": "/workspace/one-layer-desk",
            },
        )
        assert code == 200 and u0["desk"]["context_switches"] == 0
        assert u0["desk"]["layer_path"] == "/workspace/one-layer-desk"
        desk_id = u0["desk"]["desk_id"]

        # talk:010 — Edge: source not found -> draft says so and never invents one
        code, ms0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/missing-source",
            {
                "draft_text": "Local-first tools keep user data portable.",
                "requested_claims": [
                    "Local-first tools keep user data portable",
                    "Mars colony internet latency is 12 milliseconds",
                ],
                "available_sources": [
                    {
                        "title": "Local-First Software Essay",
                        "url": "https://inkandswitch.com/local-first/",
                        "snippet": "Portable user data on local devices",
                    }
                ],
            },
        )
        assert code == 200 and ms0["check"]["fabricated_count"] == 0 and ms0["check"]["never_invent"] is True
        assert len(ms0["check"]["verified_claims"]) == 1
        assert len(ms0["check"]["missing_claims"]) == 1
        assert "[SOURCE NOT FOUND — UNVERIFIED]" in ms0["check"]["annotated_draft"]
        check_id = ms0["check"]["check_id"]

        # talk:011 — One-click demo script for talk-to-your-editor, zero global input
        code, td0 = _http_json(
            f"{srv.url}/api/flows/talk-editor/demo",
            {"topic": "One-Click Editorial Flow", "run_all_stages": True},
        )
        assert code == 200 and td0["demo"]["one_click"] is True and td0["demo"]["global_input"] is False
        assert td0["demo"]["current_stage"] == len(td0["demo"]["stages"])
        talk_demo_id = td0["demo"]["demo_id"]

        # use:095 — His cloned voice on a character explaining the product
        code, cv0 = _http_json(
            f"{srv.url}/api/flows/cloned-voice-explainer",
            {
                "product_name": "Screen Layer",
                "character_id": "founder-guide",
                "consent_verified": True,
                "chapters": [
                    {"title": "Why Screen Layer", "spoken_line": "Point anywhere and speak."},
                    {"title": "Open Tools", "spoken_line": "Every card is open data you own."},
                ],
            },
        )
        assert code == 200 and cv0["explainer"]["consent_verified"] is True
        explainer_id = cv0["explainer"]["explainer_id"]
        code, cv1 = _http_json(
            f"{srv.url}/api/flows/cloned-voice-explainer/{explainer_id}/chapter",
            {"chapter_index": 1},
        )
        assert code == 200 and cv1["explainer"]["active_chapter_index"] == 1

        # use:100 — The open-source demo itself: point, speak, the screen fills with things
        code, os0 = _http_json(f"{srv.url}/api/flows/open-source-demo", {"title": "Screen Layer Open-Source Demo"})
        assert code == 200 and os0["demo"]["open_source"] is True and os0["demo"]["global_input"] is False
        os_demo_id = os0["demo"]["demo_id"]
        code, os1 = _http_json(
            f"{srv.url}/api/flows/open-source-demo/{os_demo_id}/point-speak",
            {"point_x": 640.0, "point_y": 140.0, "phrase": "put a live counter here"},
        )
        assert code == 200 and os1["placed_item"]["kind"] == "live-counter"
        code, os2 = _http_json(
            f"{srv.url}/api/flows/open-source-demo/{os_demo_id}/point-speak",
            {"point_x": 640.0, "point_y": 300.0, "phrase": "drop a checklist here"},
        )
        assert code == 200 and os2["placed_item"]["kind"] == "checklist"
        assert len(os2["demo"]["placed_item_ids"]) == 2

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert desk_id in reloaded._talk_editorial_desks
    assert check_id in reloaded._talk_missing_source_checks
    assert talk_demo_id in reloaded._talk_editor_demos
    assert explainer_id in reloaded._cloned_voice_explainers
    assert os_demo_id in reloaded._open_source_demos


# ---------------------------------------------------------------------------
# 5. Live Obscura Browser DOM Proof for ALL 20 Batch 17 & 18 A2UI Cards
# ---------------------------------------------------------------------------
def test_batches_17_18_live_obscura_dom_proof(tmp_path: Path) -> None:
    lp = "/"

    # Server A: Batch 17 (all 10 Multi-Device & Ambient A2UI cards)
    bridge_a = ScreenLayerBridge(data_dir=tmp_path / "batch17", port=0, write_url_file=False)
    pm = bridge_a.create_phone_to_mac_relay(phone_name="Jibran iPhone", mac_name="MacBook Pro", layer_path=lp)
    bridge_a.dispatch_phone_point_to_mac(
        pm["relay"]["relay_id"], x_pct=50.0, y_pct=30.0, action="click", label="Open Repo"
    )

    mp = bridge_a.create_mac_to_phone_mirror(phone_name="Jibran iPhone", layer_path=lp)
    bridge_a.relay_mac_point_to_phone(mp["mirror"]["mirror_id"], x_pct=40.0, y_pct=65.0, label="Tap Send")

    bridge_a.create_watch_ai_glance(
        watch_name="Watch Ultra",
        actors=[
            {"actor": "actor:lisa", "name": "Lisa", "task": "Shipping Batch 17", "status": "working"},
            {"actor": "actor:ops", "name": "Ops AI", "task": "Approve deploy", "status": "needs-approval"},
        ],
        layer_path=lp,
    )

    rm = bridge_a.create_remote_mac_mirror(remote_mac_name="Studio Mac", layer_path=lp)
    bridge_a.steer_remote_mac(rm["remote"]["remote_id"], mode="pointer", summary="Run tests", x=120.0, y=90.0)

    cam = bridge_a.drop_camera_photo_to_layer(caption="Studio Sketch", layer_path=lp)
    bridge_a.annotate_camera_photo(cam["photo"]["photo_id"], x_pct=55.0, y_pct=45.0, note="Focus here")

    wk = bridge_a.start_walking_voice_session(
        title="Walk Capture",
        utterances=[{"text": "Keep cards crisp", "kind": "sticky-note"}],
        target_layer_path=lp,
    )
    bridge_a.build_walking_layer_on_sitdown(wk["session"]["session_id"])

    ip = bridge_a.handoff_layer_to_ipad(source_layer_path=lp, ipad_name="iPad Pro", card_layer_path=lp)
    bridge_a.add_ipad_pencil_stroke(
        ip["handoff"]["handoff_id"], points=[{"x": 20, "y": 80}, {"x": 160, "y": 30}, {"x": 290, "y": 80}]
    )
    bridge_a.sync_ipad_layer_back_to_mac(ip["handoff"]["handoff_id"])

    pw = bridge_a.create_projector_wall_canvas(
        projector_name="Wall 4K", pinned_items=[{"zone": "Left", "title": "Metrics"}], layer_path=lp
    )
    bridge_a.pin_item_to_projector_wall(pw["wall"]["wall_id"], title="Demo Flow", zone="Right")

    bridge_a.create_car_audio_brief(
        vehicle_name="CarPlay",
        items=[{"title": "Daily Brief", "spoken_text": "All systems green for launch."}],
        layer_path=lp,
    )

    sh = bridge_a.start_silent_headphone_session(headphone_model="AirPods IMU", layer_path=lp)
    bridge_a.dispatch_silent_mouthed_command(sh["session"]["session_id"], token="note", payload_text="Silent idea")

    with _ThreadedBridgeServer(bridge_a) as srv_a:
        probe_a = _obscura_eval(
            f"{srv_a.url}/",
            """JSON.stringify({
              phoneToMac: Boolean(document.querySelector('[data-testid="phone-to-mac-relay-card"]')),
              phoneEvents: document.querySelectorAll('[data-testid="phone-mac-relay-event"]').length,
              macToPhone: Boolean(document.querySelector('[data-testid="mac-to-phone-mirror-card"]')),
              macPhoneGlobal: document.querySelector('[data-testid="mac-to-phone-mirror-card"]')?.getAttribute('data-global-input'),
              watchCard: Boolean(document.querySelector('[data-testid="watch-ai-glance-card"]')),
              watchActors: document.querySelectorAll('[data-testid="watch-actor-row"]').length,
              remoteMac: Boolean(document.querySelector('[data-testid="remote-mac-mirror-card"]')),
              cameraCard: Boolean(document.querySelector('[data-testid="camera-photo-drop-card"]')),
              cameraPins: document.querySelectorAll('[data-testid="camera-photo-pin"]').length,
              walkCard: Boolean(document.querySelector('[data-testid="walking-voice-layer-card"]')),
              walkStatus: document.querySelector('[data-testid="walking-voice-layer-card"]')?.getAttribute('data-status'),
              ipadCard: Boolean(document.querySelector('[data-testid="ipad-surface-handoff-card"]')),
              ipadSvg: Boolean(document.querySelector('[data-testid="ipad-pencil-svg"]')),
              ipadSynced: document.querySelector('[data-testid="ipad-surface-handoff-card"]')?.getAttribute('data-synced-back'),
              projectorCard: Boolean(document.querySelector('[data-testid="projector-wall-canvas-card"]')),
              projectorZones: document.querySelectorAll('[data-testid="projector-wall-zone"]').length,
              carCard: Boolean(document.querySelector('[data-testid="car-audio-brief-card"]')),
              carAudioOnly: document.querySelector('[data-testid="car-audio-brief-card"]')?.getAttribute('data-audio-only'),
              silentCard: Boolean(document.querySelector('[data-testid="silent-headphone-command-card"]')),
              silentAudible: document.querySelector('[data-testid="silent-headphone-command-card"]')?.getAttribute('data-audible-required'),
            })""",
            wait_s=4,
        )
        assert probe_a["phoneToMac"] is True and probe_a["phoneEvents"] == 1
        assert probe_a["macToPhone"] is True and probe_a["macPhoneGlobal"] == "false"
        assert probe_a["watchCard"] is True and probe_a["watchActors"] == 2
        assert probe_a["remoteMac"] is True
        assert probe_a["cameraCard"] is True and probe_a["cameraPins"] == 1
        assert probe_a["walkCard"] is True and probe_a["walkStatus"] == "materialized"
        assert probe_a["ipadCard"] is True and probe_a["ipadSvg"] is True and probe_a["ipadSynced"] == "true"
        assert probe_a["projectorCard"] is True and probe_a["projectorZones"] == 2
        assert probe_a["carCard"] is True and probe_a["carAudioOnly"] == "true"
        assert probe_a["silentCard"] is True and probe_a["silentAudible"] == "false"

    # Server B: Batch 18 (all 10 Talk-to-Your-Editor + Flagship Demo A2UI cards)
    bridge_b = ScreenLayerBridge(data_dir=tmp_path / "batch18", port=0, write_url_file=False)
    sf = bridge_b.start_talk_source_finder(
        topic="Screen Layer",
        candidate_pool=[
            {"id": "s1", "kind": "tweet", "title": "Zero context switching", "snippet": "One layer for draft"}
        ],
        layer_path=lp,
    )
    bridge_b.ingest_talk_speech_chunk(sf["finder"]["finder_id"], transcript_chunk="One layer for draft")
    dr = bridge_b.create_talk_draft_row(title="Keynote Draft", body="Point, speak, and ship.", layer_path=lp)
    bridge_b.edit_talk_draft_in_place(dr["draft"]["draft_id"], new_body="Point, speak, and watch your screen fill.")
    bridge_b.place_sources_beside_draft(
        draft_item_id=dr["item"]["id"],
        sources=[{"kind": "tweet", "title": "Proof Tweet", "snippet": "Live on screen"}],
        layer_path=lp,
    )
    bridge_b.run_talk_voice_critique(
        draft_text="Point, speak, and watch your screen fill.", draft_id=dr["draft"]["draft_id"], layer_path=lp
    )
    bridge_b.bind_draft_to_content_workflow(
        run_id="run:demo-99",
        audience="Founders",
        hook="Stop hopping tabs to write.",
        script="Keep draft, sources and critique on one layer.",
        layer_path=lp,
    )
    bridge_b.assemble_single_layer_editorial_desk(title="Unified Desk", draft_body="Zero tab switches.", layer_path=lp)
    bridge_b.verify_talk_draft_sources(
        draft_text="Checking claims.",
        requested_claims=["Unverified rumor"],
        available_sources=[],
        layer_path=lp,
    )
    bridge_b.run_talk_editor_demo(topic="Talk Editor Live Demo", run_all_stages=True, layer_path=lp)
    bridge_b.create_cloned_voice_explainer(
        product_name="Screen Layer",
        chapters=[{"title": "Overview", "spoken_line": "Everything stays on one canvas."}],
        layer_path=lp,
    )
    osd = bridge_b.start_open_source_demo(title="Open-Source Demo", layer_path=lp)
    bridge_b.trigger_open_source_point_speak(
        osd["demo"]["demo_id"], point_x=640.0, point_y=200.0, phrase="put a live counter here"
    )

    with _ThreadedBridgeServer(bridge_b) as srv_b:
        probe_b = _obscura_eval(
            f"{srv_b.url}/",
            """JSON.stringify({
              liveSources: Boolean(document.querySelector('[data-testid="talk-live-sources-card"]')),
              sourceShelf: Boolean(document.querySelector('[data-testid="talk-source-shelf-card"]')),
              draftRow: Boolean(document.querySelector('[data-testid="talk-draft-row-card"]')),
              draftVersion: Number(document.querySelector('[data-testid="talk-draft-row-card"]')?.getAttribute('data-version') || 0),
              critiqueCard: Boolean(document.querySelector('[data-testid="talk-voice-critique-card"]')),
              critiquePassed: document.querySelector('[data-testid="talk-voice-critique-card"]')?.getAttribute('data-passed'),
              workflowCard: Boolean(document.querySelector('[data-testid="talk-content-workflow-card"]')),
              workflowId: document.querySelector('[data-testid="talk-content-workflow-card"]')?.getAttribute('data-workflow-id'),
              unifiedCard: Boolean(document.querySelector('[data-testid="talk-unified-layer-card"]')),
              contextSwitches: Number(document.querySelector('[data-testid="talk-unified-layer-card"]')?.getAttribute('data-context-switches') ?? -1),
              missingCard: Boolean(document.querySelector('[data-testid="talk-missing-source-card"]')),
              fabricated: Number(document.querySelector('[data-testid="talk-missing-source-card"]')?.getAttribute('data-fabricated') ?? -1),
              talkDemoCard: Boolean(document.querySelector('[data-testid="talk-editor-demo-card"]')),
              talkDemoGlobal: document.querySelector('[data-testid="talk-editor-demo-card"]')?.getAttribute('data-global-input'),
              clonedVoiceCard: Boolean(document.querySelector('[data-testid="cloned-voice-explainer-card"]')),
              clonedConsent: document.querySelector('[data-testid="cloned-voice-explainer-card"]')?.getAttribute('data-consent-verified'),
              openSourceCard: Boolean(document.querySelector('[data-testid="open-source-demo-card"]')),
              openSourcePlaced: Number(document.querySelector('[data-testid="open-source-demo-card"]')?.getAttribute('data-placed') || 0),
            })""",
            wait_s=4,
        )
        assert probe_b["liveSources"] is True
        assert probe_b["sourceShelf"] is True
        assert probe_b["draftRow"] is True and probe_b["draftVersion"] == 2
        assert probe_b["critiqueCard"] is True and probe_b["critiquePassed"] == "true"
        assert probe_b["workflowCard"] is True
        assert probe_b["workflowId"] == "workflow:make-one-piece-of-content-from-audience-to-publish"
        assert probe_b["unifiedCard"] is True and probe_b["contextSwitches"] == 0
        assert probe_b["missingCard"] is True and probe_b["fabricated"] == 0
        assert probe_b["talkDemoCard"] is True and probe_b["talkDemoGlobal"] == "false"
        assert probe_b["clonedVoiceCard"] is True and probe_b["clonedConsent"] == "true"
        assert probe_b["openSourceCard"] is True and probe_b["openSourcePlaced"] == 1
