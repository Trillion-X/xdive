"""End-to-end pytest + Obscura verification for Screen Layer Batch 3:
Live Voice <-> Screen Layer Wiring.

Covers 5 Screen Layer Realization Ledger rows:
- ledger:talk:001 — Speak while drafting (partial -> commit -> mid-sentence barge-in interrupt)
- ledger:use:008  — Script lines appear as spoken, editable by touch/click (`POST /api/drafts/{id}/revise`)
- ledger:item:091 — Live captions of the room as `voice-line` items placed by speaker (`VoiceLineBubble`)
- ledger:item:096 — `"Undo what Lisa did"` / `"revert Lisa's changes"` actor-scoped undo (marks + board items)
- ledger:item:095 — DATA `clutter_budget` ("show just enough") collapsing unrelated items to pills on live speech focus
"""

from __future__ import annotations

import asyncio
import json
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path
from types import SimpleNamespace

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT / "src") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "src"))
if str(REPO_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"))

from voice_turn.server import session as session_mod  # noqa: E402
from voice_turn.server import turn_router  # noqa: E402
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


def _make_voice_session(tmp_path: Path, bridge: ScreenLayerBridge) -> session_mod.Session:
    cfg = SimpleNamespace(
        data_dir=str(tmp_path / "voice-data"),
        ring_size=4,
        stt="local",
        tts="local",
        voice=None,
        voice_server=None,
        line_join_ms=0,
        history_ttl_s=60.0,
        surface="agent_chat",
        turn_release_profile="snappy",
        fast_tier_policy="silent_ack",
    )
    sess = session_mod.Session(cfg)
    sess.speaker = None
    sess.screen_layer_bridge = bridge
    return sess


def test_spoken_drafting_stream_partial_commit_and_barge_in_rollback(tmp_path: Path) -> None:
    """ledger:talk:001 — Voice partials, commits, and mid-sentence barge-in wired to SpokenDraftStream."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    sess = _make_voice_session(tmp_path, bridge)
    draft_id = sess.enable_drafting_mode("draft:script-001", actor="actor:jibran")
    sess.active_speaker_id = "actor:jibran"
    sess.active_speaker_name = "Jibran"

    # 1. Partial transcript stages live preview mark without committing
    sess.early_text_seen("Hook one starts with the broken")
    state_mid = bridge.get_draft_state(draft_id)
    assert state_mid["pending_partial"] is not None
    assert "broken" in state_mid["pending_partial"]["text"]
    assert len(state_mid["committed_lines"]) == 0

    # 2. Final transcript commits line #1 as the person's words & places editable script-line item
    asyncio.run(sess.listen(b"", transcript="Hook one starts with the broken checkout screen."))
    state_after_1 = bridge.get_draft_state(draft_id)
    assert state_after_1["pending_partial"] is None
    assert len(state_after_1["committed_lines"]) == 1
    assert state_after_1["committed_lines"][0]["text"] == "Hook one starts with the broken checkout screen."
    assert state_after_1["committed_lines"][0]["actor"] == "actor:jibran"
    board_items = bridge.board_store.list(layer_path="/workspace/draft")
    assert len(board_items) == 1
    assert board_items[0]["data"]["editable"] is True
    assert board_items[0]["data"]["draft_id"] == draft_id

    # 3. Second partial + mid-sentence barge-in ("stop") discards ONLY staging partial; line #1 stays intact
    sess.early_text_seen("Actually wait let me start")
    assert bridge.get_draft_state(draft_id)["pending_partial"] is not None
    asyncio.run(sess.listen(b"", transcript="stop"))
    state_after_stop = bridge.get_draft_state(draft_id)
    assert state_after_stop["pending_partial"] is None
    assert len(state_after_stop["committed_lines"]) == 1
    assert state_after_stop["committed_text"] == "Hook one starts with the broken checkout screen."


def test_actor_scoped_voice_undo_isolates_lisa_from_sam(tmp_path: Path) -> None:
    """ledger:item:096 — 'Undo what Lisa did' reverts ONLY Lisa's marks & board items, preserving Sam's."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)

    # DATA-driven intent matching via turn-routing.json
    actors = [
        {"id": "actor:lisa", "name": "Lisa"},
        {"id": "actor:sam", "name": "Sam"},
    ]
    m1 = turn_router.match_actor_undo_intent("undo what Lisa did", actors=actors)
    assert m1 is not None and m1["actor_id"] == "actor:lisa" and m1["count"] == 1
    m2 = turn_router.match_actor_undo_intent("revert Lisa's 2 changes", actors=actors)
    assert m2 is not None and m2["actor_id"] == "actor:lisa" and m2["count"] == 2

    # Lisa and Sam both place board items AND draw marks (interleaved so Sam is newest!)
    lisa_item = bridge.board_store.put(kind="note", title="Lisa note", data={"text": "Lisa draft"}, made_by="actor:lisa")
    sam_item = bridge.board_store.put(kind="note", title="Sam note", data={"text": "Sam work"}, made_by="actor:sam")

    bridge.apply_mark_payload(
        {
            "operation": {
                "id": "mark:lisa-1",
                "target": {"address": "screen:primary"},
                "tool_ref": "tool:draw",
                "style_ref": "style:primary-line",
                "made_by": "actor:lisa",
                "layer_path": "/workspace/default",
                "body": {
                    "coordinate_sets": [
                        {"id": "c1", "refs": ["ref:lisa-1"], "points": [{"values": [10, 10]}, {"values": [90, 90]}]}
                    ]
                },
            }
        }
    )
    bridge.apply_mark_payload(
        {
            "operation": {
                "id": "mark:sam-1",
                "target": {"address": "screen:primary"},
                "tool_ref": "tool:draw",
                "style_ref": "style:primary-line",
                "made_by": "actor:sam",
                "layer_path": "/workspace/default",
                "body": {
                    "coordinate_sets": [
                        {"id": "c2", "refs": ["ref:sam-1"], "points": [{"values": [200, 10]}, {"values": [260, 80]}]}
                    ]
                },
            }
        }
    )

    sess = _make_voice_session(tmp_path, bridge)
    sess.fan_rows = lambda: [{"actor_id": "actor:lisa", "name": "Lisa"}, {"actor_id": "actor:sam", "name": "Sam"}]

    # Speak "undo what Lisa did" through Session.listen()
    asyncio.run(sess.listen(b"", transcript="undo what Lisa did"))

    # Lisa's board item and mark are reverted; Sam's board item and mark remain 100% intact
    remaining_ids = {it["id"] for it in bridge.board_store.list()}
    assert lisa_item["id"] not in remaining_ids
    assert sam_item["id"] in remaining_ids

    visible_mark_refs = {p["ref"] for p in bridge.marks_store.materialize()["paths"]}
    assert "ref:lisa-1" not in visible_mark_refs
    assert "ref:sam-1" in visible_mark_refs

    # Append-only durability: reloading SpaceBoardStore from disk produces identical state
    reloaded = type(bridge.board_store)(tmp_path / "sl" / "space-board")
    assert {it["id"] for it in reloaded.list()} == {sam_item["id"]}


def test_obscura_touch_edit_room_captions_and_clutter_budget(tmp_path: Path) -> None:
    """ledger:use:008, ledger:item:091, ledger:item:095 — Live Obscura proof of editable script lines,
    speaker-attributed room captions rendered by VoiceLineBubble, and DATA clutter-budget pill collapse."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    sess = _make_voice_session(tmp_path, bridge)

    # 1. Room captions by two speakers (ledger:item:091)
    sess.room_captions_enabled = True
    sess.active_speaker_id = "actor:jibran"
    sess.active_speaker_name = "Jibran"
    sess.enable_drafting_mode("draft:script-touch", actor="actor:jibran")
    asyncio.run(sess.listen(b"", transcript="First script line about pricing conversion."))

    sess.disable_drafting_mode()
    sess.active_speaker_id = "actor:maya"
    sess.active_speaker_name = "Maya"
    cap_maya = bridge.add_room_caption("actor:maya", "Maya agrees the pricing hook hits hardest.", speaker_name="Maya")
    assert cap_maya["kind"] == "voice-line"
    assert cap_maya["made_by"] == "actor:maya"

    # 2. Place 5 unrelated clutter items so total items exceed DATA max_visible_items (4)
    for idx in range(5):
        bridge.board_store.put(
            kind="note",
            title=f"Unrelated Backlog {idx + 1}",
            x=60 + idx * 90,
            y=340,
            data={"text": f"Backlog note number {idx + 1} about shipping boxes"},
            made_by="actor:ops",
        )

    # Set speech focus to "pricing" so unrelated items collapse to pills (ledger:item:095)
    bridge.update_speech_focus("Let's focus on pricing conversion right now", actor="actor:jibran")

    with _ThreadedBridgeServer(bridge) as srv:
        # Touch-edit line 0 via POST /api/drafts/{id}/revise (ledger:use:008)
        revise_req = urllib.request.Request(
            f"{srv.url}/api/drafts/draft%3Ascript-touch/revise",
            data=json.dumps({"index": 0, "text": "Revised pricing conversion opening line."}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(revise_req, timeout=10) as resp:
            rev_json = json.loads(resp.read().decode("utf-8"))
        assert rev_json["ok"] is True
        assert rev_json["item"]["data"]["text"] == "Revised pricing conversion opening line."

        # Verify live DOM in Obscura: editable script line, VoiceLineBubble captions, and clutter pills
        result = _obscura_eval(
            f"{srv.url}/?interactive=1",
            """(() => {
              const bridge = window.xdiveLayerBridge;
              if (!bridge) return JSON.stringify({ missing: true });
              const metrics = bridge.getClutterMetrics();
              const editors = [...document.querySelectorAll('[data-draft-editable="true"]')].map(el => ({
                draftId: el.dataset.draftId,
                value: el.value,
              }));
              const captions = [...document.querySelectorAll('[data-a2ui-component="VoiceLineBubble"]')].map(el => el.textContent || '');
              const collapsedPills = document.querySelectorAll('.sl-item-card.is-collapsed-pill').length;
              const expandedCards = document.querySelectorAll('.sl-item-card[data-collapsed="false"]').length;
              return JSON.stringify({
                metrics,
                editors,
                captionCount: captions.length,
                captionsText: captions.join(' | '),
                collapsedPills,
                expandedCards,
              });
            })()""",
            wait_s=4,
        )

        assert result["editors"], "Expected inline touch-editable script line editor in DOM"
        assert result["editors"][0]["draftId"] == "draft:script-touch"
        assert result["editors"][0]["value"] == "Revised pricing conversion opening line."

        assert result["captionCount"] >= 2, f"Expected >=2 VoiceLineBubble captions, got {result}"
        assert "Jibran" in result["captionsText"]
        assert "Maya" in result["captionsText"]

        # Clutter budget verification (ledger:item:095)
        metrics = result["metrics"]
        assert metrics["budgetRespected"] is True
        assert metrics["totalItems"] >= 7
        assert metrics["expandedItems"] <= metrics["maxVisibleItems"]
        assert result["collapsedPills"] >= 3
        assert result["expandedCards"] == metrics["expandedItems"]
