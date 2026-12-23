"""Comprehensive automated unit, HTTP API, and live Obscura DOM proof for Screen Layer Batches 7 & 8.

Covers all 20 Screen Layer Realization Ledger tasks:

Batch 7 (Rich Open-DATA Media, Spatial, Character, Pose, Camera, Burst & Handwriting Primitives):
- ledger:item:018 — 3D models (glTF/USDZ) you can rotate (`model-3d` kind + `Model3DViewer` interactive DOM)
- ledger:item:019 — Isometric scenes (`isometric-scene` kind + `IsometricScene` 2:1 projection + rotate DOM)
- ledger:item:021 — GIFs and Lottie animations (`animated-media` kind + `AnimatedMediaCard` GIF & Lottie DOM)
- ledger:item:022 — Little characters for each AI that walk, point, react (`actor-character` + `/character-action` + DOM)
- ledger:item:032 — Pose skeleton overlays on video (`pose-video` + `PoseSkeletonOverlay` joints/bones/angles DOM)
- ledger:item:033 — Generated music beds (ACE-Step) as items (`music-bed` + `MusicBedCard` BPM/stems/play DOM)
- ledger:item:034 — Sound effects attached to events (`audio-profiles.json` + `/api/sound-effects` + silence gate)
- ledger:item:037 — Emoji and reaction bursts (`reaction-burst` + `/api/items/{id}/burst` + live burst particles DOM)
- ledger:item:038 — Handwriting that becomes text (`AddressedMarksStore.recognize_handwriting` + `/api/marks/handwriting-to-text` + undo)
- ledger:item:040 — A live camera view (face, room) as an item (`live-camera` + `LiveCameraCard` source/mirror/pause DOM)

Batch 8 (Task Promotion, Single-Layer Sharing, Spatial/Ambient/Cue Audio, Silence, Ramble Mind Map, Video Notes & Files Moments):
- ledger:item:059 — Turn an item into a task (`promote_to_task` + `/api/items/{id}/to-task` + provenance link)
- ledger:item:074 — Share link to one layer only (scoped tokens, revocation, `/api/shared/{token}` & live `/shared/{token}` DOM isolation)
- ledger:item:082 — Spatial audio from where on screen the item is (stereo pan/elevation/gain + `/api/audio/spatial-preview` + live bridge)
- ledger:item:083 — Ambient music following the work's mood (`mood_profiles` + `/api/audio/mood` + silence gate)
- ledger:item:085 — A tiny sound when an AI picks up a spoken line (`spoken-line-pickup` cue on draft partial & speech focus)
- ledger:item:086 — A sound when two AIs hand work to each other (`POST /api/actors/handoff` provenance + panned `actor-handoff` cue)
- ledger:item:087 — Silence as a per-layer setting (`POST /api/layers/silence`, persisted across restart, hard mute across all audio)
- ledger:item:090 — An AI turns a voice ramble into a mind map as you speak (incremental `build_voice_ramble_mindmap` + `/api/flows/voice-ramble-mindmap`)
- ledger:item:092 — An AI watches a video item and drops time-stamped notes (`POST /api/items/{id}/video-notes`, media-pinned + linked)
- ledger:item:093 — An AI pulls the matching Files moment and places it beside you (`POST /api/flows/files-moment` byte-slice + link)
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

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT / "src") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "src"))

from xdive._budag import load_tool_file  # noqa: E402
from xdive.server.screen_layer_bridge import ScreenLayerBridge  # noqa: E402

_board_mod = load_tool_file("keep-a-space-board", "do-work/board_store.py", module_name="test_b78_board_store")
_layer_io_mod = load_tool_file("keep-a-space-board", "do-work/layer_io.py", module_name="test_b78_layer_io")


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


def _obscura_eval(url: str, js_expr: str, *, wait_s: int = 3) -> dict:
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
        timeout=40,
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
# 0. Open-DATA Registry & Zero Raw Color Hygiene Check
# ---------------------------------------------------------------------------
def test_batches_7_8_open_data_item_kinds_and_token_hygiene() -> None:
    reg = _board_mod.load_item_kinds()
    by_kind = {row["kind"]: row for row in reg["kinds"]}
    expected = {
        "model-3d": ("Model3DViewer", "ledger:item:018"),
        "isometric-scene": ("IsometricScene", "ledger:item:019"),
        "animated-media": ("AnimatedMediaCard", "ledger:item:021"),
        "actor-character": ("ActorCharacter", "ledger:item:022"),
        "pose-video": ("PoseSkeletonOverlay", "ledger:item:032"),
        "music-bed": ("MusicBedCard", "ledger:item:033"),
        "reaction-burst": ("ReactionBurst", "ledger:item:037"),
        "live-camera": ("LiveCameraCard", "ledger:item:040"),
    }
    for kind, (comp, ledger_id) in expected.items():
        assert kind in by_kind, f"missing item kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    css_path = REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css"
    css = css_path.read_text(encoding="utf-8")
    idx = css.index("/* Batches 7 & 8:")
    added = css[idx:]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added) == []


# ---------------------------------------------------------------------------
# 1. ledger:item:022 — Actor character walk, point, react (actor-agnostic)
# ---------------------------------------------------------------------------
def test_ledger_item_022_actor_character_walk_point_react(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    target = bridge.board_store.put(
        kind="sticky-note", title="Deploy Button", x=600, y=300, width=200, height=100, made_by="actor:jibran"
    )
    char = bridge.board_store.put(
        kind="actor-character",
        title="Lisa",
        x=100,
        y=120,
        made_by="actor:ai-lisa",
        data={"actorId": "actor:ai-lisa", "name": "Lisa", "state": "idle"},
    )

    with _ThreadedBridgeServer(bridge) as srv:
        c1, r1 = _http_json(
            f"{srv.url}/api/items/{char['id']}/character-action",
            {"action": "walk", "target_x": 320, "target_y": 240, "speech": "Heading over!", "made_by": "actor:ai-lisa"},
        )
        assert c1 == 200 and r1["ok"] is True
        assert (r1["item"]["x"], r1["item"]["y"]) == (320.0, 240.0)
        assert r1["item"]["data"]["state"] == "walk"
        assert r1["item"]["data"]["facing"] == "right"

        c2, r2 = _http_json(
            f"{srv.url}/api/items/{char['id']}/character-action",
            {
                "action": "point",
                "target_item_id": target["id"],
                "speech": "Look at Deploy Button",
                "made_by": "actor:ai-lisa",
            },
        )
        assert c2 == 200 and r2["item"]["data"]["state"] == "point"
        assert r2["item"]["data"]["pointTarget"]["itemId"] == target["id"]

        c3, r3 = _http_json(
            f"{srv.url}/api/items/{char['id']}/character-action",
            {"action": "react", "expression": "celebrating", "speech": "Tests green!", "made_by": "actor:ai-lisa"},
        )
        assert c3 == 200 and r3["item"]["data"]["state"] == "react"
        assert r3["item"]["data"]["expression"] == "celebrating"


# ---------------------------------------------------------------------------
# 2. ledger:item:034, 082, 083, 085, 086, 087 — Audio Engine, Spatial, Mood,
#    Spoken Pickup, Actor Handoff & Per-Layer Silence Persistence
# ---------------------------------------------------------------------------
def test_ledger_audio_suite_034_082_083_085_086_087(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    left_item = bridge.board_store.put(
        kind="note",
        title="Left Card",
        x=60,
        y=200,
        width=120,
        height=100,
        layer_path="/workspace/audio",
        made_by="actor:jibran",
    )
    right_item = bridge.board_store.put(
        kind="note",
        title="Right Card",
        x=1220,
        y=200,
        width=120,
        height=100,
        layer_path="/workspace/audio",
        made_by="actor:ai-1",
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # 034: Attach custom SFX and trigger it
        c_att, r_att = _http_json(
            f"{srv.url}/api/sound-effects",
            {
                "event_type": "build:shipped",
                "spec": {
                    "waveform": "triangle",
                    "frequencies_hz": [523.25, 1046.5],
                    "duration_ms": 180,
                    "volume": 0.22,
                },
                "made_by": "actor:jibran",
            },
        )
        assert c_att == 200 and r_att["binding"]["event_type"] == "build:shipped"

        c_trig, r_trig = _http_json(
            f"{srv.url}/api/sound-effects",
            {"event_type": "build:shipped", "trigger": True, "item_id": left_item["id"]},
        )
        assert c_trig == 200 and r_trig["played"] is True and r_trig["spatial"]["pan"] < -0.5

        # 082: Spatial audio left vs right screen position
        c_sp_l, sp_l = _http_json(
            f"{srv.url}/api/audio/spatial-preview",
            {"item_id": left_item["id"], "viewport_width": 1440, "viewport_height": 900},
        )
        c_sp_r, sp_r = _http_json(
            f"{srv.url}/api/audio/spatial-preview",
            {"item_id": right_item["id"], "viewport_width": 1440, "viewport_height": 900},
        )
        assert c_sp_l == 200 and c_sp_r == 200
        assert sp_l["pan"] < -0.7 and sp_r["pan"] > 0.7
        assert sp_l["effective_gain"] > 0

        # 083: Ambient music following work mood
        c_mood, r_mood = _http_json(
            f"{srv.url}/api/audio/mood",
            {"mood": "deep-focus", "layer_path": "/workspace/audio", "made_by": "actor:jibran"},
        )
        assert c_mood == 200 and r_mood["mood"] == "deep-focus" and r_mood["playing"] is True
        assert r_mood["profile"]["bpm"] == 68

        # 085: Spoken-line pickup sound automatically fires on draft partial & speech focus
        c_draft, r_draft = _http_json(
            f"{srv.url}/api/drafts/d-pickup/partial",
            {
                "transcript": "First point on launch readiness",
                "actor": "actor:jibran",
                "layer_path": "/workspace/audio",
            },
        )
        assert c_draft == 200
        assert r_draft["audio_cue"]["cue"] == "spoken-line-pickup"
        assert r_draft["audio_cue"]["played"] is True

        c_sf, r_sf = _http_json(
            f"{srv.url}/api/speech-focus",
            {"utterance": "Let us check the launch card", "actor": "actor:jibran", "layer_path": "/workspace/audio"},
        )
        assert c_sf == 200 and r_sf["audio_cue"]["cue"] == "spoken-line-pickup" and r_sf["audio_cue"]["played"] is True

        # 086: Sound when two AIs hand work to each other
        c_ho, r_ho = _http_json(
            f"{srv.url}/api/actors/handoff",
            {
                "from_actor": "actor:ai-researcher",
                "to_actor": "actor:ai-builder",
                "item_id": right_item["id"],
                "note": "Spec ready for build",
            },
        )
        assert c_ho == 200 and r_ho["audio_cue"]["cue"] == "actor-handoff" and r_ho["audio_cue"]["played"] is True
        assert r_ho["audio_cue"]["spatial"]["pan"] == pytest.approx(-0.5)
        assert r_ho["audio_cue"]["spatial"]["pan_to"] == pytest.approx(0.5)
        assert r_ho["comment"] is not None

        # 087: Silence as a per-layer setting suppresses ALL audio on /workspace/audio while leaving /workspace/default audible
        c_sil, r_sil = _http_json(
            f"{srv.url}/api/layers/silence",
            {"layer_path": "/workspace/audio", "silenced": True, "made_by": "actor:jibran"},
        )
        assert c_sil == 200 and r_sil["silenced"] is True

        _, sfx_muted = _http_json(
            f"{srv.url}/api/sound-effects", {"event_type": "build:shipped", "trigger": True, "item_id": left_item["id"]}
        )
        assert sfx_muted["played"] is False and sfx_muted["suppressed_reason"] == "layer_silenced"

        _, mood_muted = _http_json(f"{srv.url}/api/audio/mood", {"mood": "sprint", "layer_path": "/workspace/audio"})
        assert mood_muted["playing"] is False and mood_muted["silenced"] is True

        _, ho_muted = _http_json(
            f"{srv.url}/api/actors/handoff",
            {"from_actor": "actor:ai-1", "to_actor": "actor:ai-2", "layer_path": "/workspace/audio"},
        )
        assert (
            ho_muted["audio_cue"]["played"] is False and ho_muted["audio_cue"]["suppressed_reason"] == "layer_silenced"
        )

        _, sp_muted = _http_json(f"{srv.url}/api/audio/spatial-preview", {"item_id": left_item["id"]})
        assert sp_muted["silenced"] is True and sp_muted["effective_gain"] == 0.0

        # Another layer remains unsilenced!
        _, cue_other = _http_json(
            f"{srv.url}/api/audio/cue", {"cue": "spoken-line-pickup", "layer_path": "/workspace/default"}
        )
        assert cue_other["played"] is True

    # Silence persists across bridge restart!
    reloaded = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert reloaded.is_layer_silenced("/workspace/audio") is True
    assert reloaded.is_layer_silenced("/workspace/default") is False


# ---------------------------------------------------------------------------
# 3. ledger:item:037 — Emoji and reaction bursts
# ---------------------------------------------------------------------------
def test_ledger_item_037_reaction_burst_endpoint(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    card = bridge.board_store.put(
        kind="sticky-note", title="Launch Milestone", x=300, y=220, width=240, height=160, made_by="actor:jibran"
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/items/{card['id']}/burst",
            {"emoji": "🔥", "count": 14, "made_by": "actor:ai-coach", "persist_item": True},
        )
        assert code == 200 and res["ok"] is True
        assert res["burst"]["emoji"] == "🔥"
        assert res["burst"]["count"] == 14
        assert res["burst"]["x"] == pytest.approx(420.0)
        assert res["burst"]["y"] == pytest.approx(300.0)
        assert res["item"]["kind"] == "reaction-burst"
        assert res["sfx"]["event_type"] == "item:burst" and res["sfx"]["played"] is True


# ---------------------------------------------------------------------------
# 4. ledger:item:038 — Handwriting that becomes text (reversible via undo)
# ---------------------------------------------------------------------------
def test_ledger_item_038_handwriting_to_text_and_undo(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    # Closed loop stroke ('O') + vertical stroke ('I')
    op1 = bridge.marks_store.append_legacy_mark(
        {
            "shape": "pen",
            "points": [[120, 120], [160, 120], [160, 160], [120, 160], [122, 122]],
            "made_by": "actor:jibran",
            "layer_path": "/workspace/default",
        }
    )
    op2 = bridge.marks_store.append_legacy_mark(
        {
            "shape": "pen",
            "points": [[190, 120], [190, 165]],
            "made_by": "actor:jibran",
            "layer_path": "/workspace/default",
        }
    )
    refs = [f"{op1['id']}:set:0", f"{op2['id']}:set:0"]

    with _ThreadedBridgeServer(bridge) as srv:
        # Geometric recognition without hint
        rec_geom = bridge.marks_store.recognize_handwriting(refs, made_by="actor:jibran", hide_originals=False)
        assert rec_geom["text"] == "OI"
        assert rec_geom["bbox"]["x"] == pytest.approx(120.0)
        assert rec_geom["bbox"]["y"] == pytest.approx(120.0)

        # Full conversion endpoint with refined hint text -> replaces ink with note item
        code, res = _http_json(
            f"{srv.url}/api/marks/handwriting-to-text",
            {"refs": refs, "hint_text": "Ship by Friday", "target_kind": "sticky-note", "made_by": "actor:jibran"},
        )
        assert code == 200 and res["ok"] is True
        assert res["item"]["kind"] == "sticky-note"
        assert res["item"]["data"]["text"] == "Ship by Friday"
        assert res["item"]["data"]["source_mark_refs"] == refs
        assert res["item"]["x"] == pytest.approx(120.0)

        # Original ink marks are hidden, and undo restores them!
        assert len(bridge.marks_store.materialize()["paths"]) == 0
        bridge.marks_store.undo_by_actor("actor:jibran", count=1)
        assert len(bridge.marks_store.materialize()["paths"]) == 2


# ---------------------------------------------------------------------------
# 5. ledger:item:059 — Turn an item into a task
# ---------------------------------------------------------------------------
def test_ledger_item_059_turn_item_into_task(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    note = bridge.board_store.put(
        kind="sticky-note",
        title="Fix dark-mode border contrast",
        x=140,
        y=180,
        width=280,
        height=160,
        made_by="actor:jibran",
        data={"text": "Audit border-subtle token on dark overlay look"},
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/items/{note['id']}/to-task",
            {"assignee": "actor:ai-ui", "priority": "high", "made_by": "actor:jibran"},
        )
        assert code == 200 and res["ok"] is True
        task = res["task_item"]
        assert task["kind"] == "calendar-task"
        assert task["title"] == "Fix dark-mode border contrast"
        assert task["data"]["source_item_id"] == note["id"]
        assert task["data"]["assignee"] == "actor:ai-ui"
        assert task["data"]["priority"] == "high"
        assert res["link"]["from_id"] == note["id"]
        assert res["link"]["to_id"] == task["id"]
        assert res["link"]["label"] == "promoted-to-task"
        assert bridge.board_store.get(note["id"])["data"]["promoted_task_id"] == task["id"]


# ---------------------------------------------------------------------------
# 6. ledger:item:074 — Share link to one layer only (API + Revocation)
# ---------------------------------------------------------------------------
def test_ledger_item_074_single_layer_share_link_isolation_and_revocation(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    pub_item = bridge.board_store.put(
        kind="note", title="Public Deck Slide", x=100, y=100, layer_path="/share/deck", made_by="actor:jibran"
    )
    priv_item = bridge.board_store.put(
        kind="note", title="Private Vault Secret", x=100, y=100, layer_path="/private/vault", made_by="actor:jibran"
    )
    bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[10, 10], [80, 10]], "made_by": "actor:jibran", "layer_path": "/share/deck"}
    )
    bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[10, 10], [80, 10]], "made_by": "actor:jibran", "layer_path": "/private/vault"}
    )

    with _ThreadedBridgeServer(bridge) as srv:
        c_mk, r_mk = _http_json(
            f"{srv.url}/api/layers/share-link",
            {"layer_path": "/share/deck", "made_by": "actor:jibran", "label": "Investor Deck"},
        )
        assert c_mk == 200 and r_mk["ok"] is True
        token = r_mk["share_link"]["token"]

        c_get, snap = _http_json(f"{srv.url}/api/shared/{token}")
        assert c_get == 200 and snap["scoped_layer_path"] == "/share/deck"
        assert [it["id"] for it in snap["items"]] == [pub_item["id"]]
        assert priv_item["id"] not in [it["id"] for it in snap["items"]]
        assert all(op["layer_path"] == "/share/deck" for op in snap["operations"])
        assert [l["path"] for l in snap["layers"]] == ["/share/deck"]

        # Non-maker cannot revoke
        c_403, _ = _http_json(f"{srv.url}/api/layers/share-link/{token}?made_by=actor:stranger", method="DELETE")
        assert c_403 == 403

        # Maker revokes -> /api/shared/{token} returns 404
        c_del, r_del = _http_json(f"{srv.url}/api/layers/share-link/{token}?made_by=actor:jibran", method="DELETE")
        assert c_del == 200 and r_del["revoked"] is True
        c_404, _ = _http_json(f"{srv.url}/api/shared/{token}")
        assert c_404 == 404


# ---------------------------------------------------------------------------
# 7. ledger:item:090 — Voice ramble to incremental mind map
# ---------------------------------------------------------------------------
def test_ledger_item_090_voice_ramble_incremental_mindmap(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        c1, r1 = _http_json(
            f"{srv.url}/api/flows/voice-ramble-mindmap",
            {
                "map_id": "mm-launch",
                "utterance": "Launch strategy for Q1. First build the demo video; also prepare pricing tiers, then notify founding members.",
                "made_by": "actor:ai-scribe",
                "layer_path": "/workspace/brainstorm",
            },
        )
        assert c1 == 200 and r1["ok"] is True
        assert r1["root"]["data"]["mindmap_role"] == "root"
        assert len(r1["new_branches"]) >= 3
        assert len(r1["new_links"]) == len(r1["new_branches"])
        first_total = r1["total_nodes"]

        # Second streaming chunk appends ONLY new branches to the same root without duplicating
        c2, r2 = _http_json(
            f"{srv.url}/api/flows/voice-ramble-mindmap",
            {
                "map_id": "mm-launch",
                "utterance": "First build the demo video. Next schedule the live stream and finally measure retention.",
                "made_by": "actor:ai-scribe",
                "layer_path": "/workspace/brainstorm",
            },
        )
        assert c2 == 200 and r2["root"]["id"] == r1["root"]["id"]
        assert len(r2["new_branches"]) == 2
        assert r2["total_nodes"] == first_total + 2


# ---------------------------------------------------------------------------
# 8. ledger:item:092 — AI watches video item and drops time-stamped notes
# ---------------------------------------------------------------------------
def test_ledger_item_092_video_timestamp_notes(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    vid = bridge.board_store.put(
        kind="video",
        title="Forehand Drill",
        x=100,
        y=120,
        width=520,
        height=320,
        made_by="actor:jibran",
        data={"src": "/media/forehand.mp4", "media_ref": "vid:forehand-01"},
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/items/{vid['id']}/video-notes",
            {
                "made_by": "actor:ai-coach",
                "notes": [
                    {"time_ms": 1400, "duration_ms": 2000, "text": "Unit turn starts cleanly"},
                    {"time_ms": 5200, "duration_ms": 2500, "text": "Contact point slightly late"},
                ],
            },
        )
        assert code == 200 and res["ok"] is True
        assert len(res["notes"]) == 2
        assert len(res["links"]) == 2
        assert res["notes"][0]["media_anchor"]["media_ref"] == "vid:forehand-01"
        assert res["notes"][0]["media_anchor"]["time_ms"] == pytest.approx(1400.0)
        assert res["notes"][1]["media_anchor"]["time_ms"] == pytest.approx(5200.0)

        # Playback window filtering returns ONLY the active moment's note
        at_1600 = bridge.board_store.list(media_ref="vid:forehand-01", media_time_ms=1600, only_media_pinned=True)
        assert [n["id"] for n in at_1600] == [res["notes"][0]["id"]]
        at_5500 = bridge.board_store.list(media_ref="vid:forehand-01", media_time_ms=5500, only_media_pinned=True)
        assert [n["id"] for n in at_5500] == [res["notes"][1]["id"]]


# ---------------------------------------------------------------------------
# 9. ledger:item:093 — AI pulls matching Files moment and places it beside you
# ---------------------------------------------------------------------------
def test_ledger_item_093_matching_files_moment_placed_beside(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    draft = bridge.board_store.put(
        kind="markdown", title="Launch Script", x=120, y=140, width=380, height=260, made_by="actor:jibran"
    )
    bridge.register_files_moments(
        [
            {
                "id": "mom:1",
                "file_name": "2026-12-18/studio-broll.mov",
                "file_ref": "blake3:aaaa1111",
                "title": "Whiteboard Sketch Moment",
                "transcript": "Here is how the zero latency audio router works on stage",
                "time_ms": 42500,
                "byte_start": 1048576,
                "byte_end": 1572864,
                "confidence": 0.94,
            },
            {
                "id": "mom:2",
                "file_name": "2026-12-18/lunch.mov",
                "file_ref": "blake3:bbbb2222",
                "title": "Coffee Break",
                "transcript": "Ordering espresso",
                "time_ms": 9000,
                "byte_start": 0,
                "byte_end": 65536,
            },
        ]
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/flows/files-moment",
            {"query": "zero latency audio router", "near_item_id": draft["id"], "made_by": "actor:ai-files"},
        )
        assert code == 200 and res["found"] is True
        placed = res["item"]
        assert placed["kind"] == "file-byte-slice"
        assert placed["data"]["fileRef"] == "blake3:aaaa1111"
        assert placed["data"]["byteStart"] == 1048576
        assert placed["x"] > draft["x"] + draft["width"]
        assert res["link"]["from_id"] == draft["id"] and res["link"]["to_id"] == placed["id"]


# ---------------------------------------------------------------------------
# 10. Live Obscura DOM Proof: All 8 New Components (018, 019, 021, 022, 032,
#     033, 037, 040) + Spatial Audio + Silence + Reaction Burst + Shared View
# ---------------------------------------------------------------------------
def test_batches_7_8_live_obscura_dom_proof(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    bridge._clutter_budget["max_visible_items"] = 20
    bridge._clutter_budget["auto_collapse_unrelated"] = False
    lp = "/workspace/default"
    m3d = bridge.board_store.put(
        kind="model-3d",
        title="Chassis.glb",
        x=60,
        y=60,
        layer_path=lp,
        made_by="actor:jibran",
        data={"format": "glTF", "yawDeg": 30},
    )
    bridge.board_store.put(
        kind="isometric-scene",
        title="Cluster Map",
        x=540,
        y=60,
        layer_path=lp,
        made_by="actor:jibran",
        data={"gridSize": 4},
    )
    anim = bridge.board_store.put(
        kind="animated-media",
        title="Pulse.lottie",
        x=1080,
        y=60,
        layer_path=lp,
        made_by="actor:jibran",
        data={
            "mediaType": "lottie",
            "lottie": {"fr": 30, "ip": 0, "op": 60, "w": 240, "h": 160, "layers": [{"nm": "dot"}]},
        },
    )
    bridge.board_store.put(
        kind="actor-character",
        title="Lisa",
        x=60,
        y=460,
        layer_path=lp,
        made_by="actor:ai-lisa",
        data={"name": "Lisa", "state": "point", "expression": "focused", "speech": "Ready!"},
    )
    bridge.board_store.put(
        kind="pose-video",
        title="Serve Pose",
        x=360,
        y=460,
        layer_path=lp,
        made_by="actor:coach",
        data={
            "currentTimeSec": 0.5,
            "keyframes": [
                {
                    "timeSec": 0.5,
                    "joints": [{"name": "shoulder", "x": 0.4, "y": 0.3}, {"name": "elbow", "x": 0.55, "y": 0.45}],
                    "bones": [["shoulder", "elbow"]],
                    "angles": [{"label": "Elbow", "deg": 142, "x": 0.56, "y": 0.43}],
                }
            ],
        },
    )
    bridge.board_store.put(
        kind="music-bed",
        title="ACE-Step Focus Bed",
        x=940,
        y=460,
        layer_path=lp,
        made_by="actor:ai-music",
        data={"prompt": "warm minimal synth", "bpm": 96, "musicalKey": "D minor", "stems": ["drums", "pad"]},
    )
    burst_card = bridge.board_store.put(
        kind="reaction-burst",
        title="Hype Pad",
        x=60,
        y=880,
        layer_path=lp,
        made_by="actor:jibran",
        data={"emoji": "🎉"},
    )
    bridge.board_store.put(
        kind="live-camera",
        title="Face Cam",
        x=420,
        y=880,
        layer_path=lp,
        made_by="actor:jibran",
        data={"source": "face", "mirrored": True},
    )

    # Private layer item for shared-link isolation proof
    bridge.board_store.put(
        kind="note", title="Secret Other Layer", x=80, y=80, layer_path="/private/only", made_by="actor:jibran"
    )
    share = bridge.board_store.create_layer_share_link("/workspace/default", made_by="actor:jibran")

    with _ThreadedBridgeServer(bridge) as srv:
        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            f"""(() => {{
              const m3d = document.querySelector('[data-testid="model-3d-viewer"]');
              const iso = document.querySelector('[data-testid="isometric-scene"]');
              const anim = document.querySelector('[data-testid="animated-media-card"]');
              const ch = document.querySelector('[data-testid="actor-character"]');
              const pose = document.querySelector('[data-testid="pose-skeleton-overlay"]');
              const music = document.querySelector('[data-testid="music-bed-card"]');
              const rburst = document.querySelector('[data-testid="reaction-burst-card"]');
              const cam = document.querySelector('[data-testid="live-camera-card"]');

              // Interactive rotate check on Model3DViewer & IsometricScene
              const rotBtn = document.querySelector('[data-testid="model-3d-rotate-btn"]');
              if (rotBtn) rotBtn.click();
              const isoBtn = document.querySelector('[data-testid="iso-rotate-btn"]');
              if (isoBtn) isoBtn.click();

              // Trigger live reaction burst particles
              window.xdiveLayerBridge.triggerReactionBurst({{ emoji: '🚀', itemId: '{burst_card["id"]}', count: 6 }});
              const burstParticles = document.querySelectorAll('.sl-burst-particle[data-emoji="🚀"]').length;

              // Spatial audio + mood + silence gating on client bridge
              const spLeft = window.xdiveLayerBridge.getSpatialAudioParams('{m3d["id"]}');
              const spRight = window.xdiveLayerBridge.getSpatialAudioParams('{anim["id"]}');
              const moodLoud = window.xdiveLayerBridge.setWorkMood('deep-focus', '/workspace/default');
              window.xdiveLayerBridge.setLayerSilence('/workspace/default', true);
              const cueMuted = window.xdiveLayerBridge.emitAudioCue('spoken-line-pickup', {{ layerPath: '/workspace/default' }});
              const sfxMuted = window.xdiveLayerBridge.triggerSoundEffect('item:placed', {{ layerPath: '/workspace/default' }});

              const m3dNow = document.querySelector('[data-testid="model-3d-viewer"]');
              const isoNow = document.querySelector('[data-testid="isometric-scene"]');

              return JSON.stringify({{
                hasM3d: Boolean(m3dNow),
                m3dYawAfterClick: m3dNow && m3dNow.dataset.yaw,
                hasIso: Boolean(isoNow),
                isoRotAfterClick: isoNow && isoNow.dataset.rotation,
                hasAnim: Boolean(anim && anim.dataset.mediaType === 'lottie'),
                hasChar: Boolean(ch && ch.dataset.characterState === 'point'),
                poseJointCount: pose && Number(pose.dataset.jointCount),
                hasMusic: Boolean(music),
                hasReactionBurstCard: Boolean(rburst),
                hasCam: Boolean(cam && cam.dataset.source === 'face' && cam.dataset.mirrored === 'true'),
                burstParticles,
                spLeftPan: spLeft && spLeft.pan,
                spRightPan: spRight && spRight.pan,
                moodPlayed: moodLoud && moodLoud.played,
                cueMutedPlayed: cueMuted && cueMuted.played,
                cueMutedReason: cueMuted && cueMuted.suppressed_reason,
                sfxMutedPlayed: sfxMuted && sfxMuted.played,
              }});
            }})()""",
        )

        assert dom["hasM3d"] is True
        assert dom["m3dYawAfterClick"] == "75"
        assert dom["hasIso"] is True
        assert dom["isoRotAfterClick"] == "1"
        assert dom["hasAnim"] is True
        assert dom["hasChar"] is True
        assert dom["poseJointCount"] == 2
        assert dom["hasMusic"] is True
        assert dom["hasReactionBurstCard"] is True
        assert dom["hasCam"] is True
        assert dom["burstParticles"] == 6
        assert dom["spLeftPan"] < dom["spRightPan"]
        assert dom["moodPlayed"] is True
        assert dom["cueMutedPlayed"] is False
        assert dom["cueMutedReason"] == "layer_silenced"
        assert dom["sfxMutedPlayed"] is False

        # Live DOM proof for /shared/{token}: strictly loads ONLY /workspace/default items, never /private/only!
        shared_dom = _obscura_eval(
            f"{srv.url}/shared/{share['token']}",
            """(() => {
              const st = window.xdiveLayerBridge.getState();
              return JSON.stringify({
                sharedToken: window.__XDIVE_SHARED_TOKEN__,
                layerPaths: st.layers.map((l) => l.path),
                itemLayers: [...new Set(st.items.map((it) => it.layer_path))],
                hasSecret: st.items.some((it) => it.title === 'Secret Other Layer'),
                itemCount: st.items.length,
              });
            })()""",
        )
        assert shared_dom["sharedToken"] == share["token"]
        assert shared_dom["layerPaths"] == ["/workspace/default"]
        assert shared_dom["itemLayers"] == ["/workspace/default"]
        assert shared_dom["hasSecret"] is False
        assert shared_dom["itemCount"] == 8
