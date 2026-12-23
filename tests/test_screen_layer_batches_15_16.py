"""Comprehensive automated unit, HTTP API, persistence, token hygiene, and live Obscura DOM proof
for Screen Layer Batches 15 & 16 (20 cohesive ledger tasks).

Batch 15 (Multiplayer Collaboration, Live Co-Editing & Remote Coaching Layer — 10 tasks):
- ledger:use:041 — Meeting notes on one layer, marked by author (`MeetingNotesBoardCard` + `/api/flows/meeting-notes*`)
- ledger:use:042 — Coaching a client remotely on their screen (`RemoteCoachingCard` + `/api/flows/remote-coaching*`)
- ledger:use:043 — Teacher drawing on 20 students' screens at once (`ClassroomBroadcastCard` + `/api/flows/classroom-broadcast*`)
- ledger:use:044 — Customer support pointing at the button on customer's screen (`SupportSpotlightCard` + `/api/flows/support-spotlight*`)
- ledger:use:045 — Helping a parent use their phone remotely (`RemotePhoneHelperCard` + `/api/flows/remote-phone-help*`)
- ledger:use:046 — Team brainstorm where AIs add ideas while people vote (`TeamBrainstormCard` + `/api/flows/team-brainstorm*`)
- ledger:use:047 — Sales demo with live data pinned beside the pitch (`SalesDemoDeckCard` + `/api/flows/sales-demo*`)
- ledger:use:048 — Interviews with live notes and a timeline of answers (`InterviewTimelineCard` + `/api/flows/interview-timeline*`)
- ledger:use:049 — Co-editing a document with visible cursors from people and AIs (`CoeditDocumentCard` + `/api/flows/coedit-doc*`)
- ledger:use:050 — Show-and-tell: share one layer by link (`SharedLayerShowcaseCard` + `/api/flows/share-layer*`)

Batch 16 (Dev/Design Collab, Accessible Guidance, Translation & Public Showcase Demos — 10 tasks):
- ledger:use:018 — An API explained on the docs page itself (`ApiDocsExplainerCard` + `/api/flows/api-docs-explain*`)
- ledger:use:019 — Design review with comments pinned to Figma items (`DesignReviewPinsCard` + `/api/flows/design-review*`)
- ledger:use:020 — Pair programming with two cursors on one file (`PairCodeEditorCard` + `/api/flows/pair-programming*`)
- ledger:use:072 — Motor limits: voice plus finger pointer instead of a mouse (`VoicePointerAssistCard` + `/api/flows/voice-pointer*`)
- ledger:use:075 — Older users: an AI points at exactly what to tap (`GuidedTapBeaconCard` + `/api/flows/guided-tap*`)
- ledger:use:077 — Kids: characters guide step by step (`KidsCharacterGuideCard` + `/api/flows/kids-guide*`)
- ledger:use:078 — Translation: live subtitles on any video item (`LiveTranslatedSubtitlesCard` + `/api/flows/live-subtitles*`)
- ledger:use:079 — Sign language: a camera item with a recognised-sign overlay (`SignLanguageOverlayCard` + `/api/flows/sign-language*`)
- ledger:use:094 — A "watch Lisa build it" stream page anyone can open (`WatchBuilderStreamCard` + `/api/flows/watch-stream*`)
- ledger:use:096 — A demo mode rebuilding a viral tweet live on screen (`ViralTweetRebuilderCard` + `/api/flows/viral-tweet-rebuild*`)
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
def test_batches_15_16_open_data_and_token_hygiene() -> None:
    data_dir = REPO_ROOT / "tools" / "screens" / "read-data"
    kinds_doc = json.loads((data_dir / "screen-layer-kinds.json").read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in kinds_doc["kinds"]}
    expected_kinds = {
        "meeting-notes-board": ("MeetingNotesBoardCard", "ledger:use:041"),
        "remote-coaching-session": ("RemoteCoachingCard", "ledger:use:042"),
        "classroom-broadcast-canvas": ("ClassroomBroadcastCard", "ledger:use:043"),
        "support-spotlight-guide": ("SupportSpotlightCard", "ledger:use:044"),
        "remote-phone-helper": ("RemotePhoneHelperCard", "ledger:use:045"),
        "team-brainstorm-board": ("TeamBrainstormCard", "ledger:use:046"),
        "sales-demo-deck": ("SalesDemoDeckCard", "ledger:use:047"),
        "interview-timeline-notes": ("InterviewTimelineCard", "ledger:use:048"),
        "coedit-document-board": ("CoeditDocumentCard", "ledger:use:049"),
        "shared-layer-showcase": ("SharedLayerShowcaseCard", "ledger:use:050"),
        "api-docs-explainer": ("ApiDocsExplainerCard", "ledger:use:018"),
        "design-review-pins": ("DesignReviewPinsCard", "ledger:use:019"),
        "pair-code-editor": ("PairCodeEditorCard", "ledger:use:020"),
        "voice-pointer-assist": ("VoicePointerAssistCard", "ledger:use:072"),
        "guided-tap-beacon": ("GuidedTapBeaconCard", "ledger:use:075"),
        "kids-character-guide": ("KidsCharacterGuideCard", "ledger:use:077"),
        "live-translated-subtitles": ("LiveTranslatedSubtitlesCard", "ledger:use:078"),
        "sign-language-overlay": ("SignLanguageOverlayCard", "ledger:use:079"),
        "watch-builder-stream": ("WatchBuilderStreamCard", "ledger:use:094"),
        "viral-tweet-rebuilder": ("ViralTweetRebuilderCard", "ledger:use:096"),
    }
    for kind, (comp, ledger_id) in expected_kinds.items():
        assert kind in by_kind, f"missing screen-layer kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    collab = json.loads((data_dir / "collaboration-studio.json").read_text(encoding="utf-8"))
    assert collab["support_spotlight"]["allow_remote_click"] is False
    assert collab["classroom_broadcast"]["default_max_students"] >= 20
    assert "view" in collab["share_link_scopes"]

    access = json.loads((data_dir / "access-demo-studio.json").read_text(encoding="utf-8"))
    assert len(access["voice_pointer_commands"]) >= 5
    assert "pip" in access["kids_guide_characters"]
    assert "HELLO" in access["sign_language_lexicon"]
    assert len(access["viral_tweet_rebuild_stages"]) == 4

    # Strict token hygiene: 0 raw hex / rgb / rgba / hsl in CSS, new open-DATA JSONs, and new TSX components
    raw_color_re = re.compile(r"(#[0-9a-fA-F]{3,8}\b|rgba?\s*\(|hsla?\s*\()")
    css_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    assert not raw_color_re.findall(css_text), (
        f"Raw colors found in screen-layer-host.css: {raw_color_re.findall(css_text)}"
    )
    for fname in ("collaboration-studio.json", "access-demo-studio.json"):
        txt = (data_dir / fname).read_text(encoding="utf-8")
        assert not raw_color_re.findall(txt), f"Raw colors found in {fname}"

    tsx_text = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    # Check our newly added Batches 15 & 16 schema and renderer slices specifically
    b1516_renderer_start = tsx_text.index("MeetingNotesBoardCard: ({ props }")
    b1516_renderer_slice = tsx_text[b1516_renderer_start:]
    assert not raw_color_re.findall(b1516_renderer_slice), (
        f"Raw colors found in Batches 15-16 TSX renderers: {raw_color_re.findall(b1516_renderer_slice)}"
    )
    for _kind, (comp, _lid) in expected_kinds.items():
        assert f"{comp}:" in tsx_text, f"missing A2UI component {comp} in a2ui-catalog.tsx"


# ---------------------------------------------------------------------------
# 1. Batch 15 Part A (ledger:use:041 - 045): Meeting, Coaching, Classroom, Support, Phone Help
# ---------------------------------------------------------------------------
def test_batch15_part_a_meeting_coaching_classroom_support_phone(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 041: Meeting notes marked by author (human + AI same model)
        code, m_res = _http_json(
            f"{srv.url}/api/flows/meeting-notes",
            {
                "title": "Monday Standup",
                "notes": [
                    {"author": "actor:jibran", "text": "Ship Screen Layer Batch 15 today", "tag": "goal"},
                    {"author": "actor:lisa-ai", "text": "All 20 A2UI cards use Screen Look tokens", "tag": "update"},
                ],
                "layer_path": "/workspace/standup",
            },
        )
        assert code == 200 and m_res["ok"] is True
        meeting_id = m_res["meeting"]["meeting_id"]
        assert len(m_res["sticky_items"]) == 2
        assert set(m_res["meeting"]["authors"]) == {"actor:jibran", "actor:lisa-ai"}

        code, m_add = _http_json(
            f"{srv.url}/api/flows/meeting-notes/{meeting_id}/note",
            {"author": "actor:brian", "text": "Verify zero raw hex colors", "tag": "check"},
        )
        assert code == 200 and len(m_add["meeting"]["notes"]) == 3
        assert "actor:brian" in m_add["meeting"]["authors"]

        # 042: Remote client screen coaching
        code, c_res = _http_json(
            f"{srv.url}/api/flows/remote-coaching",
            {
                "client_name": "Alex",
                "coach_name": "Jibran",
                "topic": "Stripe Webhook Setup",
                "client_layer_path": "/client/alex",
                "cues": [{"kind": "arrow", "label": "Open Webhooks tab", "target_x": 280, "target_y": 140}],
            },
        )
        assert code == 200 and c_res["ok"] is True and len(c_res["mark_ops"]) >= 1
        coach_id = c_res["session"]["session_id"]
        code, c_cue = _http_json(
            f"{srv.url}/api/flows/remote-coaching/{coach_id}/cue",
            {"label": "Copy signing secret", "target_x": 420, "target_y": 260, "kind": "circle"},
        )
        assert code == 200 and len(c_cue["session"]["cues"]) == 2

        # 043: Teacher drawing on 20 students' screens at once
        code, cl_res = _http_json(
            f"{srv.url}/api/flows/classroom-broadcast",
            {"title": "Geometry 101", "teacher": "actor:ms-patel"},
        )
        assert code == 200 and len(cl_res["classroom"]["students"]) == 20
        class_id = cl_res["classroom"]["classroom_id"]
        code, st_res = _http_json(
            f"{srv.url}/api/flows/classroom-broadcast/{class_id}/stroke",
            {
                "points": [{"x": 20, "y": 110}, {"x": 160, "y": 25}, {"x": 290, "y": 110}],
                "label": "Triangle ABC",
                "tool": "pen",
            },
        )
        assert code == 200 and st_res["delivered_count"] == 20
        assert len(st_res["delivered_layers"]) == 20

        # 044: Customer support pointing at the button (never remote clicking)
        code, sup_res = _http_json(
            f"{srv.url}/api/flows/support-spotlight",
            {
                "customer_name": "Sam",
                "agent_name": "Maya Support",
                "steps": [
                    {
                        "button_label": "Billing Settings",
                        "instruction": "Tap Billing Settings on the left",
                        "target_x": 180,
                        "target_y": 210,
                    },
                    {
                        "button_label": "Download Invoice",
                        "instruction": "Tap Download Invoice PDF",
                        "target_x": 540,
                        "target_y": 320,
                    },
                ],
            },
        )
        assert code == 200 and sup_res["spotlight"]["allow_remote_click"] is False
        ticket_id = sup_res["spotlight"]["ticket_id"]
        code, sup_c1 = _http_json(f"{srv.url}/api/flows/support-spotlight/{ticket_id}/confirm", {})
        assert code == 200 and sup_c1["completed"] is False and sup_c1["spotlight"]["current_step_index"] == 1
        code, sup_c2 = _http_json(f"{srv.url}/api/flows/support-spotlight/{ticket_id}/confirm", {})
        assert code == 200 and sup_c2["completed"] is True

        # 045: Helping a parent use their phone remotely
        code, ph_res = _http_json(
            f"{srv.url}/api/flows/remote-phone-help",
            {
                "parent_name": "Mom",
                "helper_name": "Jibran",
                "goal": "Share Family Photo",
                "steps": [
                    {"label": "Tap Green Messages Icon", "hint": "Bottom left corner", "x_pct": 22, "y_pct": 82},
                    {"label": "Tap Camera Icon", "hint": "Left of the text box", "x_pct": 18, "y_pct": 66},
                ],
            },
        )
        assert code == 200 and ph_res["ok"] is True
        ph_id = ph_res["session"]["session_id"]
        code, ph_next = _http_json(f"{srv.url}/api/flows/remote-phone-help/{ph_id}/step", {})
        assert code == 200 and ph_next["session"]["active_step"] == 1 and ph_next["completed"] is False

    # Persistence check across reload
    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert meeting_id in reloaded._meeting_notes
    assert coach_id in reloaded._remote_coaching
    assert class_id in reloaded._classroom_broadcasts
    assert ticket_id in reloaded._support_spotlights
    assert ph_id in reloaded._remote_phone_helpers


# ---------------------------------------------------------------------------
# 2. Batch 15 Part B (ledger:use:046 - 050): Brainstorm, Sales Demo, Interview, Co-Edit, Share Link
# ---------------------------------------------------------------------------
def test_batch15_part_b_brainstorm_sales_interview_coedit_share(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 046: Team brainstorm where AIs add ideas while people vote
        code, bs_res = _http_json(
            f"{srv.url}/api/flows/team-brainstorm",
            {
                "prompt": "Launch Day Viral Demos",
                "ideas": [{"id": "idea-human-1", "text": "Live rebuild of a tweet", "made_by": "actor:jibran"}],
            },
        )
        assert code == 200
        board_id = bs_res["board"]["board_id"]
        code, ai_idea = _http_json(
            f"{srv.url}/api/flows/team-brainstorm/{board_id}/idea",
            {"text": "Watch Lisa build an app live", "actor": "actor:lisa-ai"},
        )
        assert code == 200
        ai_idea_id = ai_idea["idea"]["id"]
        # People vote — duplicate vote by same voter overwrites cleanly rather than double-counting
        _http_json(
            f"{srv.url}/api/flows/team-brainstorm/{board_id}/vote",
            {"idea_id": ai_idea_id, "voter": "actor:jibran", "delta": 1},
        )
        _http_json(
            f"{srv.url}/api/flows/team-brainstorm/{board_id}/vote",
            {"idea_id": ai_idea_id, "voter": "actor:jibran", "delta": 1},
        )
        code, v_res = _http_json(
            f"{srv.url}/api/flows/team-brainstorm/{board_id}/vote",
            {"idea_id": ai_idea_id, "voter": "actor:brian", "delta": 1},
        )
        assert code == 200
        assert v_res["idea"]["score"] == 2
        assert v_res["board"]["ideas"][0]["id"] == ai_idea_id

        # 047: Sales demo with live data pinned beside the pitch
        code, sd_res = _http_json(
            f"{srv.url}/api/flows/sales-demo",
            {
                "title": "Q4 Enterprise Pitch",
                "slides": [
                    {"headline": "Sub-second Screen Layer", "bullets": ["Zero context switch", "Works across devices"]},
                    {"headline": "Customer ROI", "bullets": ["3.4x faster support resolution"]},
                ],
                "metrics": [
                    {"id": "arr", "label": "Live ARR", "value": 420000, "prefix": "$"},
                    {"id": "nps", "label": "NPS Score", "value": 74, "unit": " pts"},
                ],
            },
        )
        assert code == 200 and len(sd_res["counter_items"]) == 2
        demo_id = sd_res["demo"]["demo_id"]
        code, sd_ref = _http_json(
            f"{srv.url}/api/flows/sales-demo/{demo_id}/refresh",
            {"updates": {"arr": 485000}},
        )
        assert code == 200 and sd_ref["demo"]["metrics"][0]["value"] == 485000
        assert len(sd_ref["updated_counters"]) == 1

        # 048: Interviews with live notes and a timeline of answers
        code, iv_res = _http_json(
            f"{srv.url}/api/flows/interview-timeline",
            {
                "candidate_name": "Nadia",
                "role": "Systems Engineer",
                "entries": [
                    {
                        "timestamp_s": 180,
                        "question": "Walk through a tough bug",
                        "answer_summary": "Fixed WAL lock contention",
                        "signal": "strong-yes",
                    }
                ],
            },
        )
        assert code == 200
        iv_id = iv_res["interview"]["interview_id"]
        code, iv_add = _http_json(
            f"{srv.url}/api/flows/interview-timeline/{iv_id}/answer",
            {
                "timestamp_s": 60,
                "question": "Why Trillion?",
                "answer_summary": "Open local-first tool portability",
                "note": "Crisp clarity",
                "signal": "insight",
            },
        )
        assert code == 200 and [e["timestamp_s"] for e in iv_add["interview"]["entries"]] == [60, 180]

        # 049: Co-editing a document with visible cursors from people and AIs
        code, co_res = _http_json(
            f"{srv.url}/api/flows/coedit-doc",
            {
                "title": "Architecture Spec",
                "content": "# Screen Layer\nDraft line two",
                "initial_cursors": [{"actor": "actor:jibran", "label": "Jibran", "line": 1, "col": 6}],
            },
        )
        assert code == 200
        doc_id = co_res["document"]["doc_id"]
        code, co_ed = _http_json(
            f"{srv.url}/api/flows/coedit-doc/{doc_id}/edit",
            {
                "actor": "actor:lisa-ai",
                "label": "Lisa AI",
                "line": 2,
                "col": 14,
                "new_text": "Every actor uses the same cursor model.",
            },
        )
        assert code == 200 and co_ed["document"]["revision"] == 2
        assert len(co_ed["document"]["cursors"]) == 2
        assert co_ed["document"]["lines"][1] == "Every actor uses the same cursor model."

        # 050: Show-and-tell: share one layer by link
        code, sh_res = _http_json(
            f"{srv.url}/api/flows/share-layer",
            {"source_layer_path": "/workspace/sales-demo", "title": "Q4 Pitch Snapshot", "scope": "view"},
        )
        assert code == 200
        token = sh_res["share"]["token"]
        assert (
            sh_res["share"]["item_count"]
            if "item_count" in sh_res["share"]
            else len(sh_res["share"]["snapshot_items"]) >= 3
        )
        code, sh_get = _http_json(f"{srv.url}/api/flows/share-layer/{token}")
        assert code == 200 and sh_get["share"]["views"] == 1

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert board_id in reloaded._team_brainstorms
    assert demo_id in reloaded._sales_demos
    assert iv_id in reloaded._interview_timelines
    assert doc_id in reloaded._coedit_documents
    assert token in reloaded._shared_layer_links


# ---------------------------------------------------------------------------
# 3. Batch 16 Part A (ledger:use:018, 019, 020, 072, 075): API Docs, Figma, Pair, Voice+Pointer, Guided Tap
# ---------------------------------------------------------------------------
def test_batch16_part_a_apidocs_figma_pair_voicepointer_guidedtap(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 018: API explained on the docs page itself
        code, api_res = _http_json(
            f"{srv.url}/api/flows/api-docs-explain",
            {
                "method": "POST",
                "endpoint": "/v1/layers/items",
                "summary": "Places an item onto a spatial layer",
                "params": [
                    {
                        "name": "kind",
                        "type": "string",
                        "required": True,
                        "explanation": "Descriptor kind from screen-layer-kinds.json",
                    },
                    {"name": "layer_path", "type": "string", "required": False, "explanation": "Target layer path"},
                ],
                "sample_request": {"kind": "sticky-note"},
                "sample_response": {"ok": True, "id": "item:123"},
                "docs_url": "https://docs.trillion.dev/api/items",
            },
        )
        assert code == 200 and api_res["snippet_item"]["kind"] == "markdown"
        api_id = api_res["explainer"]["doc_id"]
        code, try_ok = _http_json(
            f"{srv.url}/api/flows/api-docs-explain/{api_id}/try", {"overrides": {"layer_path": "/demo"}}
        )
        assert (
            code == 200
            and try_ok["run"]["status"] == 200
            and try_ok["run"]["response"]["echo"]["layer_path"] == "/demo"
        )

        # 019: Design review with comments pinned to Figma items
        code, fig_res = _http_json(
            f"{srv.url}/api/flows/design-review",
            {
                "frame_name": "Checkout Modal v3",
                "figma_url": "https://figma.com/file/abc/checkout",
                "comments": [
                    {"x_pct": 30, "y_pct": 42, "author": "actor:jibran", "text": "Increase CTA padding to 16px"}
                ],
            },
        )
        assert code == 200 and len(fig_res["mark_ops"]) == 1
        rev_id = fig_res["review"]["review_id"]
        code, fig_pin = _http_json(
            f"{srv.url}/api/flows/design-review/{rev_id}/comment",
            {"x_pct": 72, "y_pct": 20, "author": "actor:design-ai", "text": "Check badge contrast token"},
        )
        assert code == 200 and len(fig_pin["review"]["comments"]) == 2
        cid = fig_pin["comment"]["id"]
        code, fig_resv = _http_json(
            f"{srv.url}/api/flows/design-review/{rev_id}/resolve",
            {"comment_id": cid, "status": "resolved"},
        )
        assert code == 200 and fig_resv["comment"]["status"] == "resolved"

        # 020: Pair programming with two cursors on one file
        code, pair_res = _http_json(
            f"{srv.url}/api/flows/pair-programming",
            {
                "filename": "router.ts",
                "language": "typescript",
                "code": "export function route(path: string) {\n  return path;\n}",
                "participants": [
                    {"actor": "actor:dev-a", "label": "Jibran", "line": 1, "col": 16},
                    {"actor": "actor:dev-b", "label": "Lisa AI", "line": 2, "col": 9},
                ],
            },
        )
        assert code == 200 and len(pair_res["session"]["cursors"]) == 2
        pair_id = pair_res["session"]["session_id"]
        code, pair_upd = _http_json(
            f"{srv.url}/api/flows/pair-programming/{pair_id}/update",
            {
                "actor": "actor:dev-b",
                "label": "Lisa AI",
                "line": 2,
                "col": 24,
                "replace_line": "  return path.trim() || '/';",
            },
        )
        assert code == 200 and pair_upd["session"]["revision"] == 2 and 2 in pair_upd["session"]["edited_lines"]

        # 072: Motor limits: voice plus finger pointer instead of a mouse
        code, vp_res = _http_json(
            f"{srv.url}/api/flows/voice-pointer",
            {"pointer_x": 220, "pointer_y": 160, "dwell_ms": 400},
        )
        assert code == 200
        vp_id = vp_res["session"]["session_id"]
        code, vp_cmd = _http_json(
            f"{srv.url}/api/flows/voice-pointer/{vp_id}/command",
            {"utterance": "place note here", "pointer_x": 310, "pointer_y": 240, "note_text": "Call doctor at 3pm"},
        )
        assert code == 200 and vp_cmd["event"]["action"] == "place_note"
        assert vp_cmd["placed_item"] is not None and vp_cmd["placed_item"]["x"] == 310.0

        # 075: Older users: an AI points at exactly what to tap
        code, gt_res = _http_json(
            f"{srv.url}/api/flows/guided-tap",
            {
                "goal": "Join Video Call",
                "steps": [
                    {
                        "button_name": "Green Join Button",
                        "plain_instruction": "Tap the big green button.",
                        "target_x": 320,
                        "target_y": 260,
                    },
                    {
                        "button_name": "Camera On",
                        "plain_instruction": "Tap the camera picture so family can see you.",
                        "target_x": 410,
                        "target_y": 460,
                    },
                ],
            },
        )
        assert code == 200 and len(gt_res["mark_ops"]) == 1
        gt_id = gt_res["guide"]["guide_id"]
        code, gt_c1 = _http_json(f"{srv.url}/api/flows/guided-tap/{gt_id}/confirm", {})
        assert code == 200 and gt_c1["guide"]["current_index"] == 1 and gt_c1["completed"] is False

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert api_id in reloaded._api_docs_explainers
    assert rev_id in reloaded._design_reviews
    assert pair_id in reloaded._pair_programming
    assert vp_id in reloaded._voice_pointer_assist
    assert gt_id in reloaded._guided_tap_beacons


# ---------------------------------------------------------------------------
# 4. Batch 16 Part B (ledger:use:077, 078, 079, 094, 096): Kids, Subtitles, Sign, Watch Stream, Viral Tweet
# ---------------------------------------------------------------------------
def test_batch16_part_b_kids_subtitles_sign_watchstream_viraltweet(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        # 077: Kids: characters guide step by step
        code, k_res = _http_json(
            f"{srv.url}/api/flows/kids-guide",
            {
                "quest_title": "Build a Paper Rocket",
                "character_id": "pip",
                "steps": [
                    {"prompt": "Fold the paper in half", "hint": "Line up the long corners!"},
                    {"prompt": "Fold the top triangles", "hint": "Make a pointy nose!"},
                ],
            },
        )
        assert code == 200 and k_res["guide"]["persona"]["name"] == "Pip the Fox"
        kid_id = k_res["guide"]["guide_id"]
        code, k_done = _http_json(f"{srv.url}/api/flows/kids-guide/{kid_id}/complete", {})
        assert code == 200 and k_done["guide"]["stars_earned"] == 1

        # 078: Translation: live subtitles on any video item
        code, sub_res = _http_json(
            f"{srv.url}/api/flows/live-subtitles",
            {
                "video_title": "Tokyo Design Talk",
                "source_lang": "ja",
                "target_lang": "en",
                "cues": [{"t_sec": 1.2, "source_text": "こんにちは", "translated_text": "Hello everyone"}],
            },
        )
        assert code == 200 and sub_res["video_item"]["kind"] == "video"
        sub_id = sub_res["subtitles"]["sub_id"]
        code, sub_push = _http_json(
            f"{srv.url}/api/flows/live-subtitles/{sub_id}/cue",
            {"t_sec": 5.5, "source_text": "ありがとうございます", "translated_text": "Thank you very much"},
        )
        assert code == 200 and len(sub_push["subtitles"]["cues"]) == 2

        # 079: Sign language: camera item with recognised-sign overlay
        code, sg_res = _http_json(
            f"{srv.url}/api/flows/sign-language",
            {
                "camera_label": "Desk Webcam",
                "signer_name": "Amina",
                "initial_signs": [{"gloss": "HELLO", "confidence": 0.97}],
            },
        )
        assert code == 200 and sg_res["overlay"]["transcript"] == "Hello"
        ov_id = sg_res["overlay"]["overlay_id"]
        code, sg_add = _http_json(
            f"{srv.url}/api/flows/sign-language/{ov_id}/sign",
            {"gloss": "THANK_YOU", "confidence": 0.96},
        )
        assert code == 200 and sg_add["overlay"]["transcript"] == "Hello Thank you"

        # 094: A "watch Lisa build it" stream page anyone can open
        code, ws_res = _http_json(
            f"{srv.url}/api/flows/watch-stream",
            {
                "builder_name": "Lisa",
                "project_title": "Spatial Budget Board",
                "public": True,
                "events": [{"kind": "plan", "summary": "Mapped open-DATA descriptors"}],
            },
        )
        assert code == 200 and ws_res["stream"]["public"] is True
        stream_id = ws_res["stream"]["stream_id"]
        code, ws_ev = _http_json(
            f"{srv.url}/api/flows/watch-stream/{stream_id}/event",
            {"kind": "code", "summary": "Rendered WatchBuilderStreamCard with Screen Look tokens"},
        )
        assert code == 200 and len(ws_ev["stream"]["events"]) == 2
        code, ws_get = _http_json(f"{srv.url}/api/flows/watch-stream/{stream_id}")
        assert code == 200 and ws_get["stream"]["viewers"] == 2

        # 096: A demo mode rebuilding a viral tweet live on screen
        code, vt_res = _http_json(
            f"{srv.url}/api/flows/viral-tweet-rebuild",
            {
                "tweet_author": "@levelsio",
                "tweet_text": "Built a real-time flight tracker dashboard in one afternoon",
                "tweet_url": "https://x.com/levelsio/status/123456",
            },
        )
        assert code == 200 and vt_res["demo"]["global_input"] is False
        vt_id = vt_res["demo"]["demo_id"]
        for _ in range(4):
            code, adv = _http_json(f"{srv.url}/api/flows/viral-tweet-rebuild/{vt_id}/advance", {})
            assert code == 200 and adv["artifact_item"] is not None
        assert adv["completed"] is True and len(adv["demo"]["artifact_items"]) == 4

    reloaded = ScreenLayerBridge(data_dir=tmp_path, port=0, write_url_file=False)
    assert kid_id in reloaded._kids_guides
    assert sub_id in reloaded._live_subtitles
    assert ov_id in reloaded._sign_language_overlays
    assert stream_id in reloaded._watch_builder_streams
    assert vt_id in reloaded._viral_tweet_rebuilds


# ---------------------------------------------------------------------------
# 5. Live Obscura DOM Proof across ALL 20 Batches 15 & 16 A2UI Components
# ---------------------------------------------------------------------------
def test_live_obscura_dom_batches_15_16_components(tmp_path: Path) -> None:
    # Server A: Batch 15 (10 rendered A2UI cards)
    bridge_a = ScreenLayerBridge(data_dir=tmp_path / "batch15", port=0, write_url_file=False)
    lp = "/"
    bridge_a.create_meeting_notes_layer(
        title="Product Sync",
        notes=[
            {"author": "actor:jibran", "text": "Ship collaboration layer"},
            {"author": "actor:lisa-ai", "text": "Zero raw hex verified"},
        ],
        layer_path=lp,
    )
    bridge_a.start_remote_coaching(
        client_name="Alex",
        topic="Dashboard Walkthrough",
        client_layer_path=lp,
        cues=[{"kind": "arrow", "label": "Click Deploy", "target_x": 220, "target_y": 140}],
    )
    cl = bridge_a.create_classroom_broadcast(title="Math Class", layer_path=lp)
    bridge_a.broadcast_teacher_stroke(
        cl["classroom"]["classroom_id"],
        points=[{"x": 20, "y": 100}, {"x": 150, "y": 30}, {"x": 280, "y": 100}],
        label="Parabola",
    )
    bridge_a.place_support_spotlight(
        customer_name="Sam",
        steps=[{"button_label": "Reset Key", "instruction": "Tap Reset Key", "target_x": 300, "target_y": 200}],
        layer_path=lp,
    )
    bridge_a.start_phone_help_session(
        parent_name="Mom",
        goal="Send Photo",
        steps=[{"label": "Tap Photos", "hint": "Rainbow flower icon", "x_pct": 30, "y_pct": 70}],
        layer_path=lp,
    )
    bs = bridge_a.create_brainstorm_board(
        prompt="Growth Ideas", ideas=[{"id": "i1", "text": "Open Demo", "made_by": "actor:jibran"}], layer_path=lp
    )
    bridge_a.add_brainstorm_idea(bs["board"]["board_id"], text="Live Tweet Rebuild", actor="actor:lisa-ai")
    bridge_a.place_sales_demo_with_live_data(
        title="Live Pitch",
        slides=[{"headline": "Why Now", "bullets": ["Instant layer sync"]}],
        metrics=[{"id": "arr", "label": "ARR", "value": 500000, "prefix": "$"}],
        layer_path=lp,
    )
    bridge_a.start_interview_notes(
        candidate_name="Nadia",
        entries=[
            {
                "timestamp_s": 45,
                "question": "Design approach?",
                "answer_summary": "Data-first open registries",
                "signal": "strong-yes",
            }
        ],
        layer_path=lp,
    )
    co = bridge_a.open_coedit_document(
        title="Launch Doc",
        content="Line one\nLine two",
        initial_cursors=[{"actor": "actor:jibran", "label": "Jibran", "line": 1, "col": 4}],
        layer_path=lp,
    )
    bridge_a.apply_coedit_operation(
        co["document"]["doc_id"], actor="actor:lisa-ai", label="Lisa AI", line=2, col=8, new_text="Co-edited live"
    )
    bridge_a.create_shared_layer_link(source_layer_path=lp, title="Live Showcase", scope="view", card_layer_path=lp)

    with _ThreadedBridgeServer(bridge_a) as srv_a:
        probe_a = _obscura_eval(
            f"{srv_a.url}/",
            """JSON.stringify({
              meetingCard: Boolean(document.querySelector('[data-testid="meeting-notes-board-card"]')),
              meetingRows: document.querySelectorAll('[data-testid="meeting-note-row"]').length,
              coachingCard: Boolean(document.querySelector('[data-testid="remote-coaching-card"]')),
              classroomCard: Boolean(document.querySelector('[data-testid="classroom-broadcast-card"]')),
              classroomSvg: Boolean(document.querySelector('[data-testid="classroom-broadcast-svg"]')),
              classroomStudents: Number(document.querySelector('[data-testid="classroom-broadcast-card"]')?.getAttribute('data-students') || 0),
              supportCard: Boolean(document.querySelector('[data-testid="support-spotlight-card"]')),
              supportRemoteClick: document.querySelector('[data-testid="support-spotlight-card"]')?.getAttribute('data-remote-click'),
              phoneCard: Boolean(document.querySelector('[data-testid="remote-phone-helper-card"]')),
              brainstormCard: Boolean(document.querySelector('[data-testid="team-brainstorm-card"]')),
              brainstormIdeas: document.querySelectorAll('[data-testid="brainstorm-idea-row"]').length,
              salesCard: Boolean(document.querySelector('[data-testid="sales-demo-deck-card"]')),
              interviewCard: Boolean(document.querySelector('[data-testid="interview-timeline-card"]')),
              coeditCard: Boolean(document.querySelector('[data-testid="coedit-document-card"]')),
              coeditCursors: document.querySelectorAll('[data-testid="coedit-cursor-badge"]').length,
              shareCard: Boolean(document.querySelector('[data-testid="shared-layer-showcase-card"]')),
              shareUrl: document.querySelector('[data-testid="shared-layer-url"]')?.textContent || '',
            })""",
            wait_s=4,
        )
        assert probe_a["meetingCard"] is True and probe_a["meetingRows"] == 2
        assert probe_a["coachingCard"] is True
        assert (
            probe_a["classroomCard"] is True and probe_a["classroomSvg"] is True and probe_a["classroomStudents"] == 20
        )
        assert probe_a["supportCard"] is True and probe_a["supportRemoteClick"] == "false"
        assert probe_a["phoneCard"] is True
        assert probe_a["brainstormCard"] is True and probe_a["brainstormIdeas"] == 2
        assert probe_a["salesCard"] is True
        assert probe_a["interviewCard"] is True
        assert probe_a["coeditCard"] is True and probe_a["coeditCursors"] == 2
        assert probe_a["shareCard"] is True and "/api/flows/share-layer/" in probe_a["shareUrl"]

    # Server B: Batch 16 (10 rendered A2UI cards)
    bridge_b = ScreenLayerBridge(data_dir=tmp_path / "batch16", port=0, write_url_file=False)
    bridge_b.place_api_docs_explainer(
        method="POST",
        endpoint="/v1/items",
        summary="Create placed item",
        params=[{"name": "kind", "type": "string", "required": True, "explanation": "Item kind"}],
        layer_path=lp,
    )
    bridge_b.place_design_review(
        frame_name="Hero Frame",
        comments=[{"x_pct": 40, "y_pct": 35, "author": "actor:jibran", "text": "Tighten headline spacing"}],
        layer_path=lp,
    )
    bridge_b.open_pair_programming(
        filename="engine.ts",
        code="const ok = true;\nexport default ok;",
        participants=[
            {"actor": "actor:dev-a", "label": "Jibran", "line": 1, "col": 6},
            {"actor": "actor:dev-b", "label": "Lisa AI", "line": 2, "col": 15},
        ],
        layer_path=lp,
    )
    vp = bridge_b.configure_voice_pointer_assist(pointer_x=200, pointer_y=150, layer_path=lp)
    bridge_b.execute_voice_pointer_command(
        vp["session"]["session_id"], utterance="tap here", pointer_x=240, pointer_y=180
    )
    bridge_b.place_guided_tap_beacon(
        goal="Open Photos",
        steps=[
            {"button_name": "Photos App", "plain_instruction": "Tap the flower icon", "target_x": 180, "target_y": 240}
        ],
        layer_path=lp,
    )
    bridge_b.start_kids_character_guide(
        quest_title="Draw a Star",
        character_id="pip",
        steps=[{"prompt": "Draw 5 points", "hint": "Start at the top!"}],
        layer_path=lp,
    )
    bridge_b.attach_live_subtitles(
        video_title="Keynote",
        source_lang="ja",
        target_lang="en",
        cues=[{"t_sec": 2.0, "source_text": "ようこそ", "translated_text": "Welcome everyone"}],
        layer_path=lp,
    )
    bridge_b.start_sign_language_overlay(
        camera_label="Studio Cam",
        initial_signs=[{"gloss": "HELLO", "confidence": 0.98}],
        layer_path=lp,
    )
    bridge_b.start_watch_builder_stream(
        builder_name="Lisa",
        project_title="Screen Layer",
        events=[{"kind": "ship", "summary": "20 A2UI cards verified live"}],
        layer_path=lp,
    )
    vt = bridge_b.start_viral_tweet_rebuild(
        tweet_author="@builder",
        tweet_text="Interactive spatial workspace in the browser",
        layer_path=lp,
    )
    bridge_b.advance_viral_tweet_stage(vt["demo"]["demo_id"])

    with _ThreadedBridgeServer(bridge_b) as srv_b:
        probe_b = _obscura_eval(
            f"{srv_b.url}/",
            """JSON.stringify({
              apiCard: Boolean(document.querySelector('[data-testid="api-docs-explainer-card"]')),
              figmaCard: Boolean(document.querySelector('[data-testid="design-review-pins-card"]')),
              figmaPins: document.querySelectorAll('[data-testid="figma-comment-pin"]').length,
              pairCard: Boolean(document.querySelector('[data-testid="pair-code-editor-card"]')),
              pairCursors: document.querySelectorAll('[data-testid="pair-cursor-badge"]').length,
              voicePtrCard: Boolean(document.querySelector('[data-testid="voice-pointer-assist-card"]')),
              guidedTapCard: Boolean(document.querySelector('[data-testid="guided-tap-beacon-card"]')),
              kidsCard: Boolean(document.querySelector('[data-testid="kids-character-guide-card"]')),
              subtitlesCard: Boolean(document.querySelector('[data-testid="live-translated-subtitles-card"]')),
              subtitleText: document.querySelector('[data-testid="live-subtitle-latest"]')?.textContent || '',
              signCard: Boolean(document.querySelector('[data-testid="sign-language-overlay-card"]')),
              signTranscript: document.querySelector('[data-testid="sign-transcript"]')?.textContent || '',
              watchCard: Boolean(document.querySelector('[data-testid="watch-builder-stream-card"]')),
              viralCard: Boolean(document.querySelector('[data-testid="viral-tweet-rebuilder-card"]')),
              viralGlobalInput: document.querySelector('[data-testid="viral-tweet-rebuilder-card"]')?.getAttribute('data-global-input'),
            })""",
            wait_s=4,
        )
        assert probe_b["apiCard"] is True
        assert probe_b["figmaCard"] is True and probe_b["figmaPins"] == 1
        assert probe_b["pairCard"] is True and probe_b["pairCursors"] == 2
        assert probe_b["voicePtrCard"] is True
        assert probe_b["guidedTapCard"] is True
        assert probe_b["kidsCard"] is True
        assert probe_b["subtitlesCard"] is True and "Welcome everyone" in probe_b["subtitleText"]
        assert probe_b["signCard"] is True and "Hello" in probe_b["signTranscript"]
        assert probe_b["watchCard"] is True
        assert probe_b["viralCard"] is True and probe_b["viralGlobalInput"] == "false"
