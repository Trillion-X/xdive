"""Comprehensive automated unit, HTTP API, and live Obscura DOM proof for Screen Layer Batches 5 & 6.

Covers all 15 Screen Layer Realization Ledger tasks:
Batch 5 (Core Item & Mark Verbs + Provenance/Governance):
- ledger:item:031 — Side-by-side video comparison synced at contact (canonical `video-compare` kind + dual ink)
- ledger:item:042 — Grab and move it (finger, mouse, voice) across items and marks
- ledger:item:043 — Resize, rotate, crop across board items and marks + live CSS/SVG DOM proof
- ledger:item:045 — Select another actor's items/marks and act on them (preserving made_by, respecting locks)
- ledger:item:046 — Lock an item/mark so only its maker changes or unlocks it (HTTP 403 + PermissionError)
- ledger:item:047 — Pin any item or mark to a window so it follows live window moves/resizes/scrolls
- ledger:item:048 — Pin items & marks to a moment in a video or audio file (visible only in active window)
- ledger:item:052 — Undo/redo per actor, never across actors (items + marks, repeated cycles, forward invalidation)
- ledger:item:056 — Vote/react on items (people and AIs alike, zero actor branching)

Batch 6 (Layer Organization, Search, Spotlight, Slide-Frame, Export & Import):
- ledger:item:051 — Turn a whole layer into a slide/frame (`slide-frame` item kind + live DOM renderer)
- ledger:item:061 — Search across all layers by words, look, or sound (items + marks)
- ledger:item:067 — Spotlight: dim everything but the item being talked about (items + marks + live DOM proof)
- ledger:item:070 — Auto-arrange items into grid, flow (link-DAG topological order), or timeline
- ledger:item:079 — Export a layer as video (real MP4), PDF (%PDF-1.4), PNG (valid PNG), or recipe (JSON+SHA256)
- ledger:item:080 — Import a Figma frame, Miro board, or Excalidraw file as canonical items, marks, and links
"""

from __future__ import annotations

import asyncio
import base64
import json
import struct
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

_board_mod = load_tool_file("keep-a-space-board", "do-work/board_store.py", module_name="test_b56_board_store")
_marks_mod = load_tool_file("addressed-marks", "do-work/marks_store.py", module_name="test_b56_marks_store")
_layer_io_mod = load_tool_file("keep-a-space-board", "do-work/layer_io.py", module_name="test_b56_layer_io")

SpaceBoardStore = _board_mod.SpaceBoardStore
parse_voice_move_command = _board_mod.parse_voice_move_command
AddressedMarksStore = _marks_mod.AddressedMarksStore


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
# 1. ledger:item:031 — Side-by-side video comparison synced at contact
# ---------------------------------------------------------------------------
def test_ledger_item_031_video_compare_item_kind_and_contact_sync(tmp_path: Path) -> None:
    kinds = _board_mod.load_item_kinds()
    vc = next((k for k in kinds["kinds"] if k.get("kind") == "video-compare"), None)
    assert vc is not None
    assert "ledger:item:031" in (vc.get("ledger_ids") or [])
    assert vc["a2ui_component"] == "VideoCompare"

    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    res = bridge.put_video_compare_flow(
        left_clip={"src": "/media/federer-forehand.mp4", "label": "Federer", "contactSeconds": 1.42},
        right_clip={"src": "/media/jibran-forehand.mp4", "label": "Jibran", "contactSeconds": 2.05},
        actor="actor:coach",
    )
    assert res["ok"] is True
    item = res["item"]
    assert item["kind"] == "video-compare"
    assert item["data"]["left"]["contactSeconds"] == pytest.approx(1.42)
    assert item["data"]["right"]["contactSeconds"] == pytest.approx(2.05)


# ---------------------------------------------------------------------------
# 2. ledger:item:042 — Grab and move it (finger, mouse, voice)
# ---------------------------------------------------------------------------
def test_ledger_item_042_grab_and_move_finger_mouse_voice(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    item = bridge.board_store.put(kind="sticky-note", title="Roadmap Card", x=100, y=100, made_by="actor:jibran")
    op = bridge.marks_store.append_legacy_mark(
        {
            "shape": "arrow",
            "points": [[10, 20], [110, 20]],
            "made_by": "actor:jibran",
            "layer_path": "/workspace/default",
        }
    )
    ref = f"{op['id']}:set:0"

    # Finger delta move on item
    moved_finger = bridge.board_store.move_by(item["id"], 45, -20, made_by="actor:jibran", modality="finger")
    assert (moved_finger["x"], moved_finger["y"]) == (145.0, 80.0)
    assert moved_finger["last_input_modality"] == "finger"

    # Mouse absolute move on mark
    bridge.marks_store.move_mark(ref, 30, 50, made_by="actor:jibran", modality="mouse")
    mat = bridge.marks_store.materialize()
    assert mat["paths"][0]["points"][0]["values"] == [40.0, 70.0]
    assert mat["paths"][0]["last_input_modality"] == "mouse"

    # Voice move via HTTP endpoint (delta + absolute)
    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/items/voice-move",
            {"utterance": "move Roadmap Card right 120px", "actor": "actor:jibran"},
        )
        assert code == 200 and res["ok"] is True
        assert res["item"]["x"] == 265.0
        assert res["item"]["last_input_modality"] == "voice"

        code2, res2 = _http_json(
            f"{srv.url}/api/items/voice-move",
            {"utterance": "move Roadmap Card to 500, 320", "actor": "actor:jibran"},
        )
        assert code2 == 200 and res2["ok"] is True
        assert (res2["item"]["x"], res2["item"]["y"]) == (500.0, 320.0)


# ---------------------------------------------------------------------------
# 3. ledger:item:043 — Resize, rotate, crop (items + marks)
# ---------------------------------------------------------------------------
def test_ledger_item_043_resize_rotate_crop(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    item = bridge.board_store.put(
        kind="image", title="Hero Shot", x=120, y=90, width=400, height=300, made_by="actor:jibran"
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/items/{item['id']}/transform",
            {
                "width": 520,
                "height": 340,
                "rotation_deg": 375,  # normalizes to 15 deg
                "crop": {"x": 0.1, "y": 0.15, "width": 0.7, "height": 0.6, "unit": "ratio"},
                "made_by": "actor:jibran",
            },
        )
        assert code == 200 and res["ok"] is True
        it = res["item"]
        assert (it["width"], it["height"]) == (520.0, 340.0)
        assert it["rotation_deg"] == pytest.approx(15.0)
        assert it["crop"] == {"x": 0.1, "y": 0.15, "width": 0.7, "height": 0.6, "unit": "ratio"}

    # Mark transform (scale + 90-deg rotate + crop box)
    op = bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[0, 0], [100, 0]], "made_by": "actor:jibran", "layer_path": "/workspace/default"}
    )
    ref = f"{op['id']}:set:0"
    bridge.marks_store.transform_mark(
        ref,
        scale_x=2.0,
        scale_y=2.0,
        rotation_deg=90.0,
        origin=[0.0, 0.0],
        crop={"x": 0, "y": 0, "width": 120, "height": 120, "unit": "px"},
        made_by="actor:jibran",
    )
    mat = bridge.marks_store.materialize()
    pts = mat["paths"][0]["points"]
    assert pts[0]["values"] == [0.0, 0.0]
    assert pts[1]["values"][0] == pytest.approx(0.0, abs=1e-3)
    assert pts[1]["values"][1] == pytest.approx(200.0, abs=1e-3)
    assert mat["paths"][0]["rotation_deg"] == pytest.approx(90.0)
    assert mat["paths"][0]["crop"]["width"] == 120.0


# ---------------------------------------------------------------------------
# 4 & 5. ledger:item:045 & ledger:item:046 — Cross-actor select/act + Maker lock
# ---------------------------------------------------------------------------
def test_ledger_item_045_and_046_cross_actor_select_act_and_maker_lock(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    unlocked_ai = bridge.board_store.put(kind="sticky-note", title="Draft A", x=100, y=100, made_by="actor:ai-alpha")
    locked_ai = bridge.board_store.put(kind="sticky-note", title="Sealed B", x=300, y=100, made_by="actor:ai-alpha")
    bridge.board_store.lock(locked_ai["id"], made_by="actor:ai-alpha")

    # Non-maker cannot lock/unlock or mutate locked item
    with pytest.raises(PermissionError):
        bridge.board_store.unlock(locked_ai["id"], made_by="actor:jibran")
    with pytest.raises(PermissionError):
        bridge.board_store.move(locked_ai["id"], 999, 999, made_by="actor:jibran")

    # HTTP 403 enforced for non-maker on locked item
    with _ThreadedBridgeServer(bridge) as srv:
        code_403, body_403 = _http_json(
            f"{srv.url}/api/items/{locked_ai['id']}/move",
            {"x": 999, "y": 999, "made_by": "actor:jibran"},
        )
        assert code_403 == 403 and body_403["ok"] is False

        # Select actor:ai-alpha's items as actor:jibran and act on them (ledger:item:045)
        code_sel, sel_res = _http_json(
            f"{srv.url}/api/items/select-by-actor",
            {"target_actor": "actor:ai-alpha", "acting_actor": "actor:jibran"},
        )
        assert code_sel == 200
        assert set(sel_res["selected_ids"]) == {unlocked_ai["id"], locked_ai["id"]}

        code_act, act_res = _http_json(
            f"{srv.url}/api/items/act-selected",
            {"action": "move_by", "acting_actor": "actor:jibran", "dx": 50, "dy": 25},
        )
        assert code_act == 200
        assert [it["id"] for it in act_res["acted_items"]] == [unlocked_ai["id"]]
        assert act_res["refused_locked_ids"] == [locked_ai["id"]]

        # Original maker preserved, acting actor recorded!
        updated = bridge.board_store.get(unlocked_ai["id"])
        assert updated["made_by"] == "actor:ai-alpha"
        assert updated["last_acted_by"] == "actor:jibran"
        assert (updated["x"], updated["y"]) == (150.0, 125.0)

        # Maker CAN still move and unlock their own locked item
        code_maker, maker_res = _http_json(
            f"{srv.url}/api/items/{locked_ai['id']}/move",
            {"x": 350, "y": 140, "made_by": "actor:ai-alpha"},
        )
        assert code_maker == 200 and maker_res["item"]["x"] == 350.0

    # Marks lock + cross-actor select & act
    op1 = bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[10, 10], [40, 10]], "made_by": "actor:ai-beta"}
    )
    op2 = bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[10, 30], [40, 30]], "made_by": "actor:ai-beta"}
    )
    r1, r2 = f"{op1['id']}:set:0", f"{op2['id']}:set:0"
    bridge.marks_store.lock_mark(r2, made_by="actor:ai-beta")
    refs = bridge.marks_store.select_marks_by_actor("actor:ai-beta")
    assert set(refs) == {r1, r2}
    mact = bridge.marks_store.act_on_marks(refs, action="move", acting_actor="actor:jibran", dx=20, dy=0)
    assert mact["acted_refs"] == [r1]
    assert mact["refused_locked_refs"] == [r2]


# ---------------------------------------------------------------------------
# 6. ledger:item:047 — Pin ANY item or mark to a window so it follows it
# ---------------------------------------------------------------------------
def test_ledger_item_047_pin_item_and_mark_to_window(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    chart = bridge.board_store.put(
        kind="chart", title="Revenue Chart", x=250, y=180, width=320, height=220, made_by="actor:jibran"
    )
    op = bridge.marks_store.append_legacy_mark(
        {"shape": "arrow", "points": [[200, 150], [260, 190]], "made_by": "actor:jibran"}
    )
    mref = f"{op['id']}:set:0"
    win_frame = {"x": 100, "y": 80, "width": 1000, "height": 800}

    bridge.marks_store.pin_mark_to_window(mref, "app:xcode:win-7", win_frame, made_by="actor:jibran")

    with _ThreadedBridgeServer(bridge) as srv:
        code_pin, pin_res = _http_json(
            f"{srv.url}/api/items/{chart['id']}/pin-window",
            {"window_id": "app:xcode:win-7", "window_frame": win_frame, "made_by": "actor:jibran"},
        )
        assert code_pin == 200 and pin_res["ok"] is True

        # Move window +150 right, +60 down, scroll down 20
        code_mv, mv_res = _http_json(
            f"{srv.url}/api/window-anchors/move",
            {
                "window_id": "app:xcode:win-7",
                "window_frame": {"x": 250, "y": 140, "width": 1000, "height": 800},
                "scroll_dx": 0,
                "scroll_dy": 20,
            },
        )
        assert code_mv == 200
        assert mv_res["moved_count"] == 1
        assert mv_res["moved_marks_count"] == 1

        moved_chart = bridge.board_store.get(chart["id"])
        assert moved_chart["x"] == pytest.approx(400.0)  # 250 + 150
        assert moved_chart["y"] == pytest.approx(220.0)  # 180 + 60 - 20

        mat = bridge.marks_store.materialize()
        assert mat["paths"][0]["points"][0]["values"] == [350.0, 190.0]  # 200+150, 150+60-20


# ---------------------------------------------------------------------------
# 7. ledger:item:048 — Pin items & marks to a moment in a video or audio file
# ---------------------------------------------------------------------------
def test_ledger_item_048_pin_to_media_moment(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    cue_item = bridge.board_store.put(kind="sticky-note", title="Contact Point", x=100, y=100, made_by="actor:coach")
    bridge.board_store.pin_to_media_moment(
        cue_item["id"], "video:serve-01", time_ms=4200, duration_ms=1500, made_by="actor:coach"
    )

    op = bridge.marks_store.append_legacy_mark(
        {"shape": "circle", "x": 200, "y": 200, "radius": 35, "made_by": "actor:coach"}
    )
    mref = f"{op['id']}:set:0"
    bridge.marks_store.pin_mark_to_media_moment(
        mref, "video:serve-01", time_ms=4200, duration_ms=1500, made_by="actor:coach"
    )

    # Outside window (1000ms and 6000ms) -> hidden
    assert bridge.board_store.list(media_ref="video:serve-01", media_time_ms=1000) == []
    assert bridge.board_store.list(media_ref="video:serve-01", media_time_ms=6000) == []
    assert bridge.marks_store.materialize(media_ref="video:serve-01", media_time_ms=1000)["paths"] == []

    # Inside window (4800ms) -> visible
    assert [it["id"] for it in bridge.board_store.list(media_ref="video:serve-01", media_time_ms=4800)] == [
        cue_item["id"]
    ]
    assert [
        p["ref"] for p in bridge.marks_store.materialize(media_ref="video:serve-01", media_time_ms=4800)["paths"]
    ] == [mref]


# ---------------------------------------------------------------------------
# 8. ledger:item:052 — Undo/redo per actor, never across actors
# ---------------------------------------------------------------------------
def test_ledger_item_052_undo_redo_per_actor_isolated(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    a_item = bridge.board_store.put(kind="note", title="Alpha Note", x=100, y=100, made_by="actor:alpha")
    b_item = bridge.board_store.put(kind="note", title="Beta Note", x=300, y=100, made_by="actor:beta")
    bridge.board_store.move(a_item["id"], 220, 180, made_by="actor:alpha")

    op_a = bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[0, 0], [50, 50]], "made_by": "actor:alpha"}
    )
    op_b = bridge.marks_store.append_legacy_mark(
        {"shape": "line", "points": [[10, 10], [60, 60]], "made_by": "actor:beta"}
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # Undo alpha -> reverts alpha's move & alpha's mark, NEVER touches beta!
        code_u, _ = _http_json(f"{srv.url}/api/undo-by-actor", {"actor_id": "actor:alpha", "count": 1})
        assert code_u == 200
        assert (bridge.board_store.get(a_item["id"])["x"], bridge.board_store.get(a_item["id"])["y"]) == (100.0, 100.0)
        assert (bridge.board_store.get(b_item["id"])["x"], bridge.board_store.get(b_item["id"])["y"]) == (300.0, 100.0)
        assert [p["operation_id"] for p in bridge.marks_store.materialize()["paths"]] == [op_b["id"]]

        # Redo beta does NOTHING (beta never undid anything)
        code_rb, rb = _http_json(f"{srv.url}/api/redo-by-actor", {"actor_id": "actor:beta", "count": 1})
        assert code_rb == 200 and rb["redone_items"] == [] and rb["redone_marks"] == []

        # Redo alpha restores alpha's move AND alpha's mark!
        code_ra, ra = _http_json(f"{srv.url}/api/redo-by-actor", {"actor_id": "actor:alpha", "count": 1})
        assert code_ra == 200
        assert len(ra["redone_items"]) == 1 and len(ra["redone_marks"]) == 1
        assert (bridge.board_store.get(a_item["id"])["x"], bridge.board_store.get(a_item["id"])["y"]) == (220.0, 180.0)
        assert {p["operation_id"] for p in bridge.marks_store.materialize()["paths"]} == {op_a["id"], op_b["id"]}

        # Repeated cycle: undo alpha again, then alpha makes a NEW forward op -> redo stack invalidated for alpha!
        _http_json(f"{srv.url}/api/undo-by-actor", {"actor_id": "actor:alpha", "count": 1})
        bridge.board_store.rotate(a_item["id"], 45.0, made_by="actor:alpha")
        _, ra2 = _http_json(f"{srv.url}/api/redo-by-actor", {"actor_id": "actor:alpha", "count": 1})
        assert ra2["redone_items"] == []


# ---------------------------------------------------------------------------
# 9. ledger:item:056 — Vote/react on items (people and AIs alike)
# ---------------------------------------------------------------------------
def test_ledger_item_056_vote_and_react_people_and_ais_alike(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    card = bridge.board_store.put(kind="sticky-note", title="Ship Idea", x=100, y=100, made_by="actor:jibran")

    with _ThreadedBridgeServer(bridge) as srv:
        for actor, react_key, vote in [
            ("actor:jibran", "fire", 1),
            ("actor:ai-lisa", "fire", 1),
            ("actor:ai-codex", "ship", 1),
            ("actor:raccoon", "fire", -1),
        ]:
            code, _ = _http_json(
                f"{srv.url}/api/items/{card['id']}/reactions",
                {"reaction": react_key, "made_by": actor, "vote": vote, "toggle": False},
            )
            assert code == 200

        code, summary = _http_json(f"{srv.url}/api/items/{card['id']}/reactions")
        assert code == 200
        assert set(summary["reactions"]["fire"]) == {"actor:jibran", "actor:ai-lisa", "actor:raccoon"}
        assert summary["reactions"]["ship"] == ["actor:ai-codex"]
        assert summary["score"] == 2  # 1 + 1 + 1 - 1


# ---------------------------------------------------------------------------
# 10. ledger:item:051 — Turn a whole layer into a slide/frame
# ---------------------------------------------------------------------------
def test_ledger_item_051_turn_layer_into_slide_frame(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    bridge._ensure_layer("/deck/intro", made_by="actor:jibran")
    i1 = bridge.board_store.put(
        kind="note",
        title="Headline",
        x=100,
        y=100,
        width=300,
        height=140,
        layer_path="/deck/intro",
        made_by="actor:jibran",
    )
    i2 = bridge.board_store.put(
        kind="chart",
        title="Growth",
        x=450,
        y=120,
        width=320,
        height=240,
        layer_path="/deck/intro",
        made_by="actor:jibran",
    )
    bridge.board_store.link_items(i1["id"], i2["id"], label="proves", made_by="actor:jibran")
    bridge.marks_store.append_legacy_mark(
        {"shape": "arrow", "points": [[400, 170], [450, 200]], "layer_path": "/deck/intro", "made_by": "actor:jibran"}
    )

    with _ThreadedBridgeServer(bridge) as srv:
        code, res = _http_json(
            f"{srv.url}/api/layers/to-slide",
            {"layer_path": "/deck/intro", "title": "Intro Slide", "made_by": "actor:jibran"},
        )
        assert code == 200 and res["ok"] is True
        slide = res["slide"]
        assert slide["kind"] == "slide-frame"
        assert slide["layer_path"] == "/slides"
        assert slide["data"]["source_layer_path"] == "/deck/intro"
        assert slide["data"]["item_count"] == 2
        assert slide["data"]["mark_count"] == 1
        assert slide["data"]["link_count"] == 1


# ---------------------------------------------------------------------------
# 11. ledger:item:061 — Search across all layers by words, look, or sound
# ---------------------------------------------------------------------------
def test_ledger_item_061_search_across_all_layers_words_look_sound(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    bridge.board_store.put(
        kind="note",
        title="Pricing Launch Memo",
        layer_path="/layer/strategy",
        made_by="actor:jibran",
        data={"text": "Annual discount unlocks retention"},
    )
    bridge.board_store.put(
        kind="image",
        title="Tennis Court Photo",
        layer_path="/layer/media",
        made_by="actor:ai-vision",
        data={"color": "terracotta-clay", "visual_description": "sunlit red clay court"},
    )
    bridge.board_store.put(
        kind="audio-waveform",
        title="Voice Take 3",
        layer_path="/layer/audio",
        made_by="actor:jibran",
        data={"transcript": "watch the wrist snap at contact", "audio_cue": "applause-burst"},
    )
    bridge.marks_store.append_legacy_mark(
        {
            "shape": "text",
            "text": "retention callout",
            "x": 50,
            "y": 50,
            "color": "#ff6600",
            "layer_path": "/layer/strategy",
            "made_by": "actor:jibran",
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        _, words_res = _http_json(f"{srv.url}/api/search?q=retention&mode=words")
        assert words_res["total"] == 2  # 1 item + 1 mark across layers
        assert len(words_res["items"]) == 1 and len(words_res["marks"]) == 1

        _, look_res = _http_json(f"{srv.url}/api/search?q=terracotta&mode=look")
        assert len(look_res["items"]) == 1
        assert look_res["items"][0]["layer_path"] == "/layer/media"

        _, sound_res = _http_json(f"{srv.url}/api/search?q=wrist+snap&mode=sound")
        assert len(sound_res["items"]) == 1
        assert sound_res["items"][0]["layer_path"] == "/layer/audio"


# ---------------------------------------------------------------------------
# 12. ledger:item:070 — Auto-arrange items into grid, flow, or timeline
# ---------------------------------------------------------------------------
def test_ledger_item_070_auto_arrange_grid_flow_timeline(tmp_path: Path) -> None:
    store = SpaceBoardStore(tmp_path / "board")
    a = store.put(kind="note", title="Step 1", x=900, y=500, width=200, height=100, made_by="actor:jibran")
    b = store.put(kind="note", title="Step 2", x=10, y=600, width=200, height=100, made_by="actor:jibran")
    c = store.put(kind="note", title="Step 3", x=400, y=20, width=200, height=100, made_by="actor:jibran")
    d = store.put(kind="note", title="Step 4", x=50, y=50, width=200, height=100, made_by="actor:jibran")
    store.link_items(a["id"], b["id"], label="next", made_by="actor:jibran")
    store.link_items(b["id"], c["id"], label="next", made_by="actor:jibran")
    store.link_items(c["id"], d["id"], label="next", made_by="actor:jibran")

    # Grid (2 columns)
    grid = store.auto_arrange("grid", columns=2, origin_x=80, origin_y=80, gap_x=20, gap_y=20, made_by="actor:jibran")
    assert grid["moved_count"] == 4
    xs_grid = [store.get(it["id"])["x"] for it in (a, b, c, d)]
    ys_grid = [store.get(it["id"])["y"] for it in (a, b, c, d)]
    assert xs_grid == [80.0, 300.0, 80.0, 300.0]
    assert ys_grid == [80.0, 80.0, 200.0, 200.0]

    # Flow (topological order along a -> b -> c -> d)
    flow = store.auto_arrange("flow", origin_x=80, origin_y=80, gap_x=20, made_by="actor:jibran")
    assert flow["moved_count"] == 4
    assert store.get(a["id"])["x"] < store.get(b["id"])["x"] < store.get(c["id"])["x"] < store.get(d["id"])["x"]

    # Timeline (ordered by media_anchor.time_ms: d=1000, b=2000, a=5000, c=9000)
    store.pin_to_media_moment(d["id"], "vid:1", 1000, made_by="actor:jibran")
    store.pin_to_media_moment(b["id"], "vid:1", 2000, made_by="actor:jibran")
    store.pin_to_media_moment(a["id"], "vid:1", 5000, made_by="actor:jibran")
    store.pin_to_media_moment(c["id"], "vid:1", 9000, made_by="actor:jibran")
    tl = store.auto_arrange("timeline", origin_x=80, origin_y=120, gap_x=20, made_by="actor:jibran")
    assert tl["moved_count"] == 4
    assert store.get(d["id"])["x"] < store.get(b["id"])["x"] < store.get(a["id"])["x"] < store.get(c["id"])["x"]


# ---------------------------------------------------------------------------
# 13. ledger:item:079 — Export a layer as video, PDF, PNG, or recipe
# ---------------------------------------------------------------------------
def test_ledger_item_079_export_layer_recipe_png_pdf_video(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    i1 = bridge.board_store.put(
        kind="note",
        title="Hook",
        x=80,
        y=80,
        width=260,
        height=140,
        layer_path="/workspace/default",
        made_by="actor:jibran",
    )
    i2 = bridge.board_store.put(
        kind="chart",
        title="CTR",
        x=400,
        y=100,
        width=280,
        height=160,
        layer_path="/workspace/default",
        made_by="actor:jibran",
    )
    bridge.board_store.link_items(i1["id"], i2["id"], label="lifts", made_by="actor:jibran")
    bridge.marks_store.append_legacy_mark(
        {
            "shape": "arrow",
            "points": [[340, 150], [400, 170]],
            "color": "#f59e0b",
            "layer_path": "/workspace/default",
            "made_by": "actor:jibran",
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # Recipe
        c_rec, rec = _http_json(
            f"{srv.url}/api/layers/export", {"layer_path": "/workspace/default", "format": "recipe"}
        )
        assert c_rec == 200 and rec["ok"] is True
        assert rec["recipe"]["schema"] == "trillion.screen-layer.recipe.v1"
        assert len(rec["recipe"]["items"]) == 2
        assert len(rec["recipe"]["marks"]) == 1
        assert len(rec["recipe"]["links"]) == 1

        # PNG (valid PNG magic + IHDR dimensions)
        c_png, png_res = _http_json(
            f"{srv.url}/api/layers/export",
            {"layer_path": "/workspace/default", "format": "png", "width": 320, "height": 180},
        )
        assert c_png == 200
        png_bytes = base64.b64decode(png_res["base64"])
        assert png_bytes.startswith(b"\x89PNG\r\n\x1a\n")
        w, h = struct.unpack(">II", png_bytes[16:24])
        assert (w, h) == (320, 180)
        assert b"IEND" in png_bytes[-16:]

        # PDF (valid %PDF-1.4 header + xref + EOF)
        c_pdf, pdf_res = _http_json(
            f"{srv.url}/api/layers/export", {"layer_path": "/workspace/default", "format": "pdf"}
        )
        assert c_pdf == 200
        pdf_bytes = base64.b64decode(pdf_res["base64"])
        assert pdf_bytes.startswith(b"%PDF-1.4")
        assert b"xref" in pdf_bytes and b"%%EOF" in pdf_bytes
        assert b"Hook [note]" in pdf_bytes

        # Video (real playable MP4 via ffmpeg with ftyp box)
        c_vid, vid_res = _http_json(
            f"{srv.url}/api/layers/export",
            {
                "layer_path": "/workspace/default",
                "format": "video",
                "width": 320,
                "height": 180,
                "fps": 4,
                "duration_s": 0.75,
            },
        )
        assert c_vid == 200
        mp4_bytes = base64.b64decode(vid_res["base64"])
        assert len(mp4_bytes) > 512
        assert b"ftyp" in mp4_bytes[:32]


# ---------------------------------------------------------------------------
# 14. ledger:item:080 — Import Excalidraw, Figma, and Miro boards as items
# ---------------------------------------------------------------------------
def test_ledger_item_080_import_excalidraw_figma_miro(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)

    excalidraw_doc = {
        "type": "excalidraw",
        "version": 2,
        "elements": [
            {"id": "ex-1", "type": "rectangle", "x": 10, "y": 20, "width": 200, "height": 100, "label": "Start"},
            {"id": "ex-2", "type": "text", "x": 300, "y": 20, "width": 200, "height": 80, "text": "Finish"},
            {
                "id": "ex-3",
                "type": "arrow",
                "x": 210,
                "y": 70,
                "points": [[0, 0], [90, 0]],
                "startBinding": {"elementId": "ex-1"},
                "endBinding": {"elementId": "ex-2"},
            },
        ],
    }

    figma_doc = {
        "document": {
            "id": "0:0",
            "type": "DOCUMENT",
            "children": [
                {
                    "id": "1:1",
                    "type": "FRAME",
                    "name": "Hero Frame",
                    "absoluteBoundingBox": {"x": 100, "y": 100, "width": 800, "height": 500},
                    "children": [
                        {
                            "id": "1:2",
                            "type": "TEXT",
                            "name": "Headline",
                            "characters": "Zero friction AI workspace",
                            "absoluteBoundingBox": {"x": 140, "y": 140, "width": 400, "height": 80},
                        },
                        {
                            "id": "1:3",
                            "type": "VECTOR",
                            "name": "Underline",
                            "absoluteBoundingBox": {"x": 140, "y": 230, "width": 200, "height": 4},
                        },
                    ],
                }
            ],
        }
    }

    miro_doc = {
        "data": [
            {
                "id": "m-1",
                "type": "sticky_note",
                "position": {"x": 50, "y": 50},
                "geometry": {"width": 220, "height": 180},
                "data": {"content": "Idea A"},
            },
            {
                "id": "m-2",
                "type": "card",
                "position": {"x": 360, "y": 50},
                "geometry": {"width": 240, "height": 160},
                "data": {"title": "Spec B"},
            },
            {
                "id": "m-c",
                "type": "connector",
                "startItem": {"id": "m-1"},
                "endItem": {"id": "m-2"},
                "captions": [{"content": "feeds"}],
            },
        ]
    }

    with _ThreadedBridgeServer(bridge) as srv:
        c1, r1 = _http_json(
            f"{srv.url}/api/layers/import", {"payload": excalidraw_doc, "layer_path": "/import/excalidraw"}
        )
        assert c1 == 200 and r1["format"] == "excalidraw"
        assert r1["counts"] == {"items": 2, "marks": 1, "links": 1}

        c2, r2 = _http_json(f"{srv.url}/api/layers/import", {"payload": figma_doc, "layer_path": "/import/figma"})
        assert c2 == 200 and r2["format"] == "figma"
        assert r2["counts"] == {"items": 2, "marks": 1, "links": 0}

        c3, r3 = _http_json(f"{srv.url}/api/layers/import", {"payload": miro_doc, "layer_path": "/import/miro"})
        assert c3 == 200 and r3["format"] == "miro"
        assert r3["counts"] == {"items": 2, "marks": 0, "links": 1}


# ---------------------------------------------------------------------------
# 15. Live Obscura DOM Proof: Spotlight (ledger:item:067), Rotate/Crop (043),
#     Lock (046), Media Moment (048), Reactions (056), Slide-Frame (051)
# ---------------------------------------------------------------------------
def test_batches_5_6_live_obscura_dom_proof(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    focus_item = bridge.board_store.put(
        kind="sticky-note",
        title="Focus Card",
        x=100,
        y=100,
        width=300,
        height=200,
        made_by="actor:jibran",
        data={"text": "Talking about this card right now"},
    )
    other_item = bridge.board_store.put(
        kind="note",
        title="Background Card",
        x=480,
        y=100,
        width=300,
        height=200,
        made_by="actor:ai-alpha",
        data={"text": "Other context"},
    )
    bridge.board_store.rotate(focus_item["id"], 12.0, made_by="actor:jibran")
    bridge.board_store.crop(
        focus_item["id"], x=0.05, y=0.05, width=0.9, height=0.9, unit="ratio", made_by="actor:jibran"
    )
    bridge.board_store.lock(focus_item["id"], made_by="actor:jibran")
    bridge.board_store.react(focus_item["id"], "thumbs-up", made_by="actor:jibran", vote=1, toggle=False)
    bridge.board_store.react(focus_item["id"], "thumbs-up", made_by="actor:ai-alpha", vote=1, toggle=False)
    bridge.board_store.pin_to_media_moment(
        other_item["id"], "vid:demo", time_ms=5000, duration_ms=2000, made_by="actor:ai-alpha"
    )
    slide_item = bridge.board_store.create_slide_from_layer(
        "/workspace/default",
        title="Captured Slide",
        target_layer_path="/workspace/default",
        made_by="actor:jibran",
    )
    bridge.marks_store.append_legacy_mark(
        {
            "shape": "line",
            "points": [[40, 40], [160, 40]],
            "made_by": "actor:jibran",
            "layer_path": "/workspace/default",
        }
    )
    bridge.set_spotlight(focus_item["id"], dim_opacity=0.2)

    with _ThreadedBridgeServer(bridge) as srv:
        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            f"""(() => {{
              const focusEl = document.querySelector('.sl-item-card[data-item-id="{focus_item["id"]}"]');
              const otherEl = document.querySelector('.sl-item-card[data-item-id="{other_item["id"]}"]');
              const slideEl = document.querySelector('.sl-item-card[data-item-id="{slide_item["id"]}"]');
              const markEl = document.querySelector('g[data-mark-ref]');
              const focusBody = focusEl ? focusEl.querySelector('.sl-item-body') : null;
              const reactPill = focusEl ? focusEl.querySelector('.sl-reaction-pill[data-reaction="thumbs-up"]') : null;
              const beforeMediaCount = document.querySelectorAll('.sl-item-card[data-item-id="{other_item["id"]}"]').length;

              // Scrub media playback OUTSIDE other_item's [5000..7000] window -> other_item hides
              window.xdiveLayerBridge.setMediaPlaybackTime('vid:demo', 1000);
              const hiddenAt1000 = document.querySelectorAll('.sl-item-card[data-item-id="{other_item["id"]}"]').length;

              // Scrub media playback INSIDE other_item's [5000..7000] window -> other_item reappears
              window.xdiveLayerBridge.setMediaPlaybackTime('vid:demo', 5500);
              const visibleAt5500 = document.querySelectorAll('.sl-item-card[data-item-id="{other_item["id"]}"]').length;

              return JSON.stringify({{
                focusSpotlight: focusEl && focusEl.dataset.spotlight,
                focusOpacity: focusEl && Number(focusEl.style.opacity),
                otherSpotlight: otherEl && otherEl.dataset.spotlight,
                otherOpacity: otherEl && Number(otherEl.style.opacity),
                markOpacity: markEl && Number(markEl.style.opacity),
                focusRotation: focusEl && focusEl.dataset.rotationDeg,
                focusCropped: focusBody && focusBody.dataset.cropped,
                focusLocked: focusEl && focusEl.dataset.locked,
                reactText: reactPill && reactPill.textContent,
                slideRendered: Boolean(slideEl && slideEl.querySelector('[data-testid="slide-frame-body"]')),
                beforeMediaCount,
                hiddenAt1000,
                visibleAt5500,
              }});
            }})()""",
        )

        assert dom["focusSpotlight"] == "focus"
        assert dom["focusOpacity"] == pytest.approx(1.0)
        assert dom["otherSpotlight"] == "dimmed"
        assert dom["otherOpacity"] == pytest.approx(0.2)
        assert dom["markOpacity"] == pytest.approx(0.2)
        assert dom["focusRotation"] == "12"
        assert dom["focusCropped"] == "true"
        assert dom["focusLocked"] == "true"
        assert dom["reactText"] == "thumbs-up 2"
        assert dom["slideRendered"] is True
        assert dom["beforeMediaCount"] == 1
        assert dom["hiddenAt1000"] == 0
        assert dom["visibleAt5500"] == 1
