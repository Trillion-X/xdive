"""Comprehensive automated unit, HTTP API, persistence, token hygiene, and live Obscura DOM proof
for Screen Layer Batches 13 & 14 (20 cohesive ledger tasks).

Batch 13 (Learning, Study & Coaching Studio — 10 tasks):
- ledger:use:021 — Any article annotated as he reads (`ArticleAnnotatorCard` + `/api/flows/article-annotate*`)
- ledger:use:022 — Language learning with live captions and word cards (`LanguageStudyCard` + `/api/flows/language-study*`)
- ledger:use:023 — Math by voice with equations drawn step by step (`MathStepBoardCard` + `/api/flows/math-steps*`)
- ledger:use:024 — Video lecture paused with key points stacked beside it (`LectureKeypointsCard` + `/api/flows/lecture-keypoints`)
- ledger:use:025 — A book with notes and characters on the page (`BookCompanionCard` + `/api/flows/book-companion*`)
- ledger:use:026 — Code explained with arrows to each line (`CodeArrowExplainerCard` + `/api/flows/code-line-arrows`)
- ledger:use:027 — Tennis technique from pose lines over his swing (`SwingPoseCard` + `/api/flows/tennis-swing-pose`)
- ledger:use:028 — History as a timeline of placed images and maps (`HistoryTimelineCard` + `/api/flows/history-timeline`)
- ledger:use:029 — Flashcards from his own notes (`FlashcardDeckCard` + `/api/flows/flashcards*`)
- ledger:use:030 — A kid's homework helped with drawn hints, never the answer (`HomeworkHintCard` + `/api/flows/homework-hints*`)

Batch 14 (Personal Life & Daily Command Layer — 10 tasks):
- ledger:use:031 — Trip planning: map, flights and hotel cards on one layer (`TripPlannerCard` + `/api/flows/trip-plan`)
- ledger:use:032 — Shopping: three products side by side (`ProductCompareCard` + `/api/flows/shopping-compare`)
- ledger:use:033 — Recipes: steps with timers beside them (`RecipeStepsCard` + `/api/flows/recipe-timers*`)
- ledger:use:034 — Budgets: live money counters from his accounts (`BudgetAccountsCard` + `/api/flows/budget-counters*`)
- ledger:use:035 — Calendar: drag a meeting card to move it (`MeetingScheduleCard` + `/api/flows/calendar-meetings*`)
- ledger:use:036 — Photos: an AI finds a moment and places it (`PhotoMomentCard` + `/api/flows/photo-moment`)
- ledger:use:037 — Moving house: room layouts with furniture items (`RoomLayoutCard` + `/api/flows/room-layout*`)
- ledger:use:038 — Health: sleep and training charts (`HealthMetricsCard` + `/api/flows/health-charts`)
- ledger:use:039 — Messages: draft replies beside each message for approval (`MessageReplyApprovalCard` + `/api/flows/message-drafts*`)
- ledger:use:040 — Reminders: sticky notes appearing when they matter (`ContextualReminderCard` + `/api/flows/contextual-reminders*`)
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
def test_batches_13_14_open_data_and_token_hygiene() -> None:
    data_dir = REPO_ROOT / "tools" / "screens" / "read-data"
    kinds_doc = json.loads((data_dir / "screen-layer-kinds.json").read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in kinds_doc["kinds"]}
    expected_kinds = {
        "article-annotator": ("ArticleAnnotatorCard", "ledger:use:021"),
        "language-study": ("LanguageStudyCard", "ledger:use:022"),
        "math-step-board": ("MathStepBoardCard", "ledger:use:023"),
        "lecture-keypoints": ("LectureKeypointsCard", "ledger:use:024"),
        "book-reader-companion": ("BookCompanionCard", "ledger:use:025"),
        "code-arrow-explainer": ("CodeArrowExplainerCard", "ledger:use:026"),
        "swing-pose-analysis": ("SwingPoseCard", "ledger:use:027"),
        "history-timeline": ("HistoryTimelineCard", "ledger:use:028"),
        "flashcard-deck": ("FlashcardDeckCard", "ledger:use:029"),
        "homework-hint-coach": ("HomeworkHintCard", "ledger:use:030"),
        "trip-planner-board": ("TripPlannerCard", "ledger:use:031"),
        "product-compare": ("ProductCompareCard", "ledger:use:032"),
        "recipe-steps": ("RecipeStepsCard", "ledger:use:033"),
        "budget-accounts": ("BudgetAccountsCard", "ledger:use:034"),
        "meeting-schedule-board": ("MeetingScheduleCard", "ledger:use:035"),
        "photo-moment-card": ("PhotoMomentCard", "ledger:use:036"),
        "room-layout-planner": ("RoomLayoutCard", "ledger:use:037"),
        "health-metrics-chart": ("HealthMetricsCard", "ledger:use:038"),
        "message-reply-approval": ("MessageReplyApprovalCard", "ledger:use:039"),
        "contextual-reminder-note": ("ContextualReminderCard", "ledger:use:040"),
    }
    for kind, (comp, ledger_id) in expected_kinds.items():
        assert kind in by_kind, f"missing screen-layer kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    learning = json.loads((data_dir / "learning-studio.json").read_text(encoding="utf-8"))
    assert len(learning["math_voice_rules"]) >= 8
    assert "forehand" in learning["tennis_biomechanics_bands"]
    assert learning["homework_hint_policy"]["never_reveal_final_answer"] is True

    personal = json.loads((data_dir / "personal-life.json").read_text(encoding="utf-8"))
    assert len(personal["furniture_catalog"]) >= 6
    assert personal["calendar_slot_defaults"]["slot_minutes"] == 30

    # Token hygiene: ZERO raw hex or rgb/rgba in Batches 13 & 14 CSS AND TSX additions
    css = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    added_css = css[css.index("/* Batches 13 & 14:") :]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added_css) == []

    tsx = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    added_tsx = tsx[tsx.index("  ArticleAnnotatorCard: ({ props") :]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added_tsx) == []


# ---------------------------------------------------------------------------
# 1. Batch 13 Part A — Reading, Language, Voice Math, Lectures, Books (021-025)
# ---------------------------------------------------------------------------
def test_batch13_part_a_reading_language_math_lecture_book(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 021: Article annotated live as he reads
        c_art, r_art = _http_json(
            f"{srv.url}/api/flows/article-annotate",
            {
                "title": "Why Local-First Software Wins",
                "url": "https://example.org/local-first",
                "paragraphs": [
                    "Local-first software keeps the user's primary copy on their own device.",
                    "Network sync becomes a background enhancement rather than a hard failure mode.",
                ],
            },
        )
        assert c_art == 200 and r_art["ok"] is True
        art_id = r_art["article"]["article_id"]
        c_hi, r_hi = _http_json(
            f"{srv.url}/api/flows/article-annotate/{art_id}/highlight",
            {
                "paragraph_index": 1,
                "quote": "Network sync becomes a background enhancement",
                "note": "Matches Trillion local core!",
                "tag": "insight",
            },
        )
        assert c_hi == 200 and len(r_hi["article"]["annotations"]) == 1
        assert r_hi["link"]["label"] == "annotation:p2"

        # 022: Language learning with live captions and word cards
        c_lg, r_lg = _http_json(
            f"{srv.url}/api/flows/language-study",
            {
                "title": "Tokyo Cafe Listening",
                "target_language": "Japanese",
                "native_language": "English",
                "captions": [
                    {
                        "time_s": 1.2,
                        "target_text": "コーヒーを一つお願いします",
                        "phonetic": "Kōhī o hitotsu onegaishimasu",
                        "native_text": "One coffee, please.",
                    }
                ],
                "words": [
                    {
                        "word": "お願いします",
                        "reading": "onegaishimasu",
                        "meaning": "please (polite request)",
                        "pos": "phrase",
                    }
                ],
            },
        )
        assert c_lg == 200 and len(r_lg["word_items"]) == 1
        sess_id = r_lg["session"]["session_id"]
        c_lw, r_lw = _http_json(
            f"{srv.url}/api/flows/language-study/{sess_id}/word",
            {"word": "一つ", "reading": "hitotsu", "meaning": "one (general counter)", "pos": "counter"},
        )
        assert c_lw == 200 and len(r_lw["session"]["words"]) == 2

        # 023: Math by voice with equations drawn step by step
        c_m, r_m = _http_json(
            f"{srv.url}/api/flows/math-steps",
            {
                "problem_spoken": "x squared plus 2x minus 8 equals 0",
                "steps": [{"spoken": "(x plus 4) times (x minus 2) equals 0", "rule": "Factor quadratic"}],
            },
        )
        assert c_m == 200
        assert "x² + 2x - 8 = 0" == r_m["session"]["problem_equation"]
        math_id = r_m["session"]["session_id"]
        c_ms, r_ms = _http_json(
            f"{srv.url}/api/flows/math-steps/{math_id}/step",
            {"spoken": "x equals -4 or x equals 2", "rule": "Zero-product property"},
        )
        assert c_ms == 200 and len(r_ms["session"]["steps"]) == 3
        assert "x = -4 or x = 2" == r_ms["step"]["equation"]

        # 024: Video lecture paused with key points stacked beside it
        c_lc, r_lc = _http_json(
            f"{srv.url}/api/flows/lecture-keypoints",
            {
                "title": "Distributed Consensus 101",
                "paused_at_s": 425.0,
                "key_points": [
                    {
                        "time_s": 120.0,
                        "heading": "Quorum Intersection",
                        "summary": "Any two majorities share at least one node.",
                        "concept": "quorum",
                    },
                    {
                        "time_s": 425.0,
                        "heading": "Leader Leases",
                        "summary": "Bounded clock skew avoids split-brain reads.",
                        "concept": "leases",
                    },
                ],
            },
        )
        assert c_lc == 200 and len(r_lc["stacked_items"]) == 2 and r_lc["video_item"]["data"]["paused"] is True

        # 025: Book with notes and characters on the page
        c_bk, r_bk = _http_json(
            f"{srv.url}/api/flows/book-companion",
            {
                "book_title": "Dune",
                "chapter": "Chapter 4",
                "page_number": 78,
                "excerpt": "I must not fear. Fear is the mind-killer.",
                "characters": [
                    {
                        "name": "Paul Atreides",
                        "role": "Protagonist",
                        "trait": "Bene Gesserit trained heir",
                        "first_page": 3,
                    },
                    {
                        "name": "Gaius Helen Mohiam",
                        "role": "Reverend Mother",
                        "trait": "Tests Paul with the gom jabbar",
                        "first_page": 6,
                    },
                ],
            },
        )
        assert c_bk == 200 and len(r_bk["character_items"]) == 2
        book_id = r_bk["book"]["book_id"]
        c_bn, r_bn = _http_json(
            f"{srv.url}/api/flows/book-companion/{book_id}/note",
            {"page": 78, "quote": "Fear is the mind-killer", "note": "Core motif recurring through the desert trial."},
        )
        assert c_bn == 200 and len(r_bn["book"]["notes"]) == 1

    # Reload persistence verification
    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert art_id in bridge2._article_annotations and len(bridge2._article_annotations[art_id]["annotations"]) == 1
    assert sess_id in bridge2._language_study and len(bridge2._language_study[sess_id]["words"]) == 2
    assert math_id in bridge2._math_steps and len(bridge2._math_steps[math_id]["steps"]) == 3
    assert book_id in bridge2._book_companions and len(bridge2._book_companions[book_id]["notes"]) == 1


# ---------------------------------------------------------------------------
# 2. Batch 13 Part B — Code Arrows, Tennis Pose, History, Flashcards, Homework (026-030)
# ---------------------------------------------------------------------------
def test_batch13_part_b_code_tennis_history_flashcards_homework(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 026: Code explained with arrows to each line
        c_cd, r_cd = _http_json(
            f"{srv.url}/api/flows/code-line-arrows",
            {
                "filename": "binary_search.py",
                "language": "python",
                "code": "def search(arr, target):\n    lo, hi = 0, len(arr) - 1\n    while lo <= hi:\n        mid = (lo + hi) // 2\n        if arr[mid] == target:\n            return mid",
                "explanations": [
                    {"line": 2, "label": "Bounds", "explanation": "Inclusive search window [lo, hi]."},
                    {"line": 4, "label": "Midpoint", "explanation": "Splits remaining search space in half."},
                ],
            },
        )
        assert c_cd == 200 and len(r_cd["explainer"]["arrows"]) == 2 and len(r_cd["mark_ops"]) >= 2

        # 027: Tennis technique from pose lines over his swing (deliberate tight elbow -> triggers coaching cue!)
        c_tn, r_tn = _http_json(
            f"{srv.url}/api/flows/tennis-swing-pose",
            {
                "stroke": "forehand",
                "phase": "contact",
                "joints": {
                    "shoulder_r": {"x": 50.0, "y": 30.0},
                    "elbow_r": {"x": 65.0, "y": 45.0},
                    "wrist_r": {"x": 58.0, "y": 32.0},  # acute elbow angle (< 115 deg) -> triggers cue!
                    "hip_r": {"x": 50.0, "y": 55.0},
                    "knee_r": {"x": 52.0, "y": 75.0},
                    "ankle_r": {"x": 50.0, "y": 95.0},
                },
            },
        )
        assert c_tn == 200
        elbow_metric = next(a for a in r_tn["analysis"]["angles"] if a["metric"] == "elbow_deg")
        assert elbow_metric["status"] == "below" and elbow_metric["value"] < 115.0
        assert any(c["metric"] == "elbow_deg" for c in r_tn["analysis"]["cues"])

        # 028: History as a timeline of placed images and maps
        c_hs, r_hs = _http_json(
            f"{srv.url}/api/flows/history-timeline",
            {
                "title": "Age of Exploration",
                "events": [
                    {
                        "year": 1519,
                        "title": "Magellan Expedition Sails",
                        "place": "Seville",
                        "lat": 37.39,
                        "lon": -5.98,
                        "image_url": "https://example.org/magellan.jpg",
                    },
                    {
                        "year": 1492,
                        "title": "Atlantic Crossing",
                        "place": "Palos",
                        "lat": 37.23,
                        "lon": -6.89,
                        "image_url": "https://example.org/1492.jpg",
                    },
                ],
            },
        )
        assert c_hs == 200
        assert [ev["year"] for ev in r_hs["timeline"]["events"]] == [1492, 1519]
        assert len(r_hs["media_items"]) == 2 and r_hs["map_item"]["kind"] == "pin-map"

        # 029: Flashcards from his own notes (both text and existing layer notes)
        c_fc, r_fc = _http_json(
            f"{srv.url}/api/flows/flashcards-from-notes",
            {
                "title": "Networking Notes",
                "notes": [
                    "QUIC: Transport protocol over UDP with built-in TLS 1.3 and 0-RTT.",
                    "Idempotency -> Safe to retry a request without duplicating side effects.",
                ],
            },
        )
        assert c_fc == 200 and len(r_fc["deck"]["cards"]) == 2
        deck_id = r_fc["deck"]["deck_id"]
        card_id = r_fc["deck"]["cards"][0]["id"]
        c_rv, r_rv = _http_json(
            f"{srv.url}/api/flows/flashcards/{deck_id}/review",
            {"card_id": card_id, "rating": "easy"},
        )
        assert c_rv == 200 and r_rv["card"]["interval_days"] == 7 and r_rv["card"]["reviews"] == 1

        # 030: Kid's homework helped with drawn hints, NEVER revealing the answer!
        c_hw, r_hw = _http_json(
            f"{srv.url}/api/flows/homework-hints",
            {
                "problem": "Solve for x: 3x + 5 = 20",
                "subject": "algebra",
                "hidden_answer": "5",
                "custom_hints": [
                    {
                        "level": 1,
                        "diagram": "balance-scale",
                        "prompt": "Subtract the constant from both sides—do not jump straight to 5 yet!",
                    },
                    {"level": 2, "diagram": "arrow-steps", "prompt": "Now divide both sides by 3 to isolate x."},
                ],
            },
        )
        assert c_hw == 200
        hw = r_hw["session"]
        assert hw["answer_withheld"] is True
        assert hw["leak_blocked_count"] == 1
        assert " 5 " not in hw["hints"][0]["prompt"]
        assert "[try solving this step]" in hw["hints"][0]["prompt"]
        assert hw["hints"][0]["revealed"] is True and hw["hints"][1]["revealed"] is False
        c_hn, r_hn = _http_json(f"{srv.url}/api/flows/homework-hints/{hw['session_id']}/next-hint", {})
        assert (
            c_hn == 200 and r_hn["session"]["revealed_level"] == 2 and r_hn["session"]["hints"][1]["revealed"] is True
        )

    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert deck_id in bridge2._flashcard_decks and bridge2._flashcard_decks[deck_id]["cards"][0]["interval_days"] == 7
    assert (
        hw["session_id"] in bridge2._homework_hints and bridge2._homework_hints[hw["session_id"]]["revealed_level"] == 2
    )


# ---------------------------------------------------------------------------
# 3. Batch 14 Part A — Trip, Shopping, Recipes, Budgets, Draggable Calendar (031-035)
# ---------------------------------------------------------------------------
def test_batch14_part_a_trip_shopping_recipes_budgets_calendar(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 031: Trip planning: map, flights and hotel cards on one layer
        c_tr, r_tr = _http_json(
            f"{srv.url}/api/flows/trip-plan",
            {
                "destination": "Kyoto",
                "dates": "Apr 10–14",
                "stops": [
                    {"label": "KIX Airport", "lat": 34.43, "lon": 135.23},
                    {"label": "Gion", "lat": 35.00, "lon": 135.77},
                ],
                "flights": [
                    {
                        "carrier": "ANA",
                        "route": "SFO → KIX",
                        "depart": "12:10",
                        "arrive": "15:40",
                        "duration": "11h 30m",
                        "price_usd": 920.0,
                        "selected": True,
                    }
                ],
                "hotels": [
                    {
                        "name": "Ace Hotel Kyoto",
                        "neighborhood": "Nakagyo",
                        "nights": 4,
                        "nightly_usd": 240.0,
                        "rating": 4.8,
                        "selected": True,
                    }
                ],
            },
        )
        assert c_tr == 200 and r_tr["trip"]["estimated_total_usd"] == 1880.0
        assert (
            r_tr["map_item"]["kind"] == "pin-map" and len(r_tr["flight_items"]) == 1 and len(r_tr["hotel_items"]) == 1
        )

        # 032: Shopping: three products side by side
        c_sh, r_sh = _http_json(
            f"{srv.url}/api/flows/shopping-compare",
            {
                "title": "Espresso Grinders",
                "products": [
                    {
                        "id": "p1",
                        "name": "Niche Zero",
                        "price_usd": 650.0,
                        "rating": 4.8,
                        "specs": {"Burr": "63mm Conical", "Noise": "Low"},
                    },
                    {
                        "id": "p2",
                        "name": "DF64 Gen 2",
                        "price_usd": 399.0,
                        "rating": 4.6,
                        "specs": {"Burr": "64mm Flat", "Noise": "Medium"},
                    },
                    {
                        "id": "p3",
                        "name": "Lagom P64",
                        "price_usd": 1585.0,
                        "rating": 4.9,
                        "specs": {"Burr": "64mm Flat", "Noise": "Ultra-Low"},
                    },
                ],
            },
        )
        assert c_sh == 200 and len(r_sh["product_items"]) == 3
        assert r_sh["comparison"]["best_value_id"] == "p2" and r_sh["comparison"]["top_rated_id"] == "p3"

        # 033: Recipes: steps with timers beside them
        c_rc, r_rc = _http_json(
            f"{srv.url}/api/flows/recipe-timers",
            {
                "title": "Sourdough Focaccia",
                "servings": 6,
                "steps": [
                    {"instruction": "Mix flour, water, salt and olive oil.", "duration_s": 0},
                    {
                        "instruction": "Bulk ferment covered on counter.",
                        "duration_s": 3600,
                        "timer_label": "Bulk Ferment",
                    },
                    {"instruction": "Bake at 450F until golden.", "duration_s": 1320, "timer_label": "Oven Bake"},
                ],
            },
        )
        assert c_rc == 200 and len(r_rc["timer_items"]) == 2
        rec_id = r_rc["recipe"]["recipe_id"]
        c_rt, r_rt = _http_json(f"{srv.url}/api/flows/recipe-timers/{rec_id}/step", {"step_index": 1, "done": True})
        assert c_rt == 200 and r_rt["step"]["done"] is True

        # 034: Budgets: live money counters from his accounts
        c_bg, r_bg = _http_json(
            f"{srv.url}/api/flows/budget-counters",
            {
                "accounts": [
                    {"id": "chk", "name": "Checking", "kind": "checking", "balance_usd": 8400.0},
                    {"id": "sav", "name": "Treasury Savings", "kind": "savings", "balance_usd": 42000.0},
                ],
                "budgets": [{"category": "food", "limit_usd": 600.0, "spent_usd": 450.0}],
            },
        )
        assert c_bg == 200 and r_bg["budget_state"]["net_worth_usd"] == 50400.0 and len(r_bg["counter_items"]) == 2
        c_tx, r_tx = _http_json(
            f"{srv.url}/api/flows/budget-counters/transaction",
            {"account_id": "chk", "amount_usd": -120.0, "category": "food", "merchant": "Whole Foods"},
        )
        assert c_tx == 200 and r_tx["budget_state"]["net_worth_usd"] == 50280.0
        assert r_tx["budget_state"]["budgets"][0]["status"] == "warning"

        # 035: Calendar: drag a meeting card to move it (spatial Y -> nearest 30m slot + conflict detection!)
        c_cl, r_cl = _http_json(
            f"{srv.url}/api/flows/calendar-meetings",
            {
                "date": "2026-12-21",
                "meetings": [
                    {
                        "id": "m1",
                        "title": "Design Crit",
                        "start_time": "09:00",
                        "duration_min": 60,
                        "attendees": ["Jibran", "Brian"],
                    },
                    {
                        "id": "m2",
                        "title": "Infra Sync",
                        "start_time": "11:00",
                        "duration_min": 30,
                        "attendees": ["Brian"],
                    },
                ],
            },
        )
        assert c_cl == 200 and r_cl["schedule"]["conflicts"] == []
        sched_id = r_cl["schedule"]["schedule_id"]
        # origin_y=80, day_start=08:00, 48px/30min -> 11:00 is 6 slots = 80 + 6*48 = 368px! Drag m1 to Y=368 -> snaps to 11:00 -> conflicts with m2!
        c_mv, r_mv = _http_json(
            f"{srv.url}/api/flows/calendar-meetings/move",
            {"schedule_id": sched_id, "meeting_id": "m1", "sync_from_y": 368.0},
        )
        assert c_mv == 200 and r_mv["meeting"]["start_time"] == "11:00"
        assert len(r_mv["schedule"]["conflicts"]) == 1

    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert bridge2._budget_accounts["net_worth_usd"] == 50280.0
    assert (
        sched_id in bridge2._meeting_schedules
        and bridge2._meeting_schedules[sched_id]["meetings"][0]["start_time"] == "11:00"
    )


# ---------------------------------------------------------------------------
# 4. Batch 14 Part B — Photos, Moving House, Health, Message Drafts, Reminders (036-040)
# ---------------------------------------------------------------------------
def test_batch14_part_b_photos_room_health_messages_reminders(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 036: Photos: an AI finds a moment and places it
        c_ph, r_ph = _http_json(
            f"{srv.url}/api/flows/photo-moment",
            {
                "query": "golden hour tennis court Austin",
                "library": [
                    {
                        "id": "img1",
                        "title": "Office Whiteboard",
                        "location": "SF",
                        "tags": ["work", "whiteboard"],
                        "date": "2026-11-02",
                    },
                    {
                        "id": "img2",
                        "title": "Austin Sunset Rally",
                        "location": "Austin",
                        "caption": "Golden hour forehand on hard court",
                        "tags": ["tennis", "golden", "hour", "court"],
                        "date": "2026-12-05",
                    },
                ],
            },
        )
        assert c_ph == 200 and r_ph["photo"]["id"] == "img2" and r_ph["moment"]["score"] >= 0.8

        # 037: Moving house: room layouts with furniture items (AABB overlap detection + clear on move)
        c_rm, r_rm = _http_json(
            f"{srv.url}/api/flows/room-layout",
            {
                "room_name": "Living Room",
                "width_ft": 16.0,
                "depth_ft": 12.0,
                "furniture": [
                    {"id": "sofa", "preset": "sofa", "x_ft": 1.0, "y_ft": 1.0},
                    {"id": "table", "preset": "coffee_table", "x_ft": 2.0, "y_ft": 2.0},  # overlaps sofa (1..8, 1..4)!
                ],
            },
        )
        assert c_rm == 200 and len(r_rm["layout"]["overlaps"]) == 1
        layout_id = r_rm["layout"]["layout_id"]
        c_rf, r_rf = _http_json(
            f"{srv.url}/api/flows/room-layout/{layout_id}/move",
            {"furniture_id": "table", "x_ft": 2.0, "y_ft": 5.5, "rotate": False},
        )
        assert c_rf == 200 and r_rf["layout"]["overlaps"] == []

        # 038: Health: sleep and training charts
        c_hl, r_hl = _http_json(
            f"{srv.url}/api/flows/health-charts",
            {
                "title": "Weekly Sleep & Tennis Load",
                "days": [
                    {"day": "Mon", "sleep_hours": 7.6, "training_min": 45},
                    {"day": "Tue", "sleep_hours": 7.2, "training_min": 60},
                    {"day": "Wed", "sleep_hours": 8.1, "training_min": 30},
                    {"day": "Thu", "sleep_hours": 7.8, "training_min": 55},
                ],
            },
        )
        assert c_hl == 200 and r_hl["health"]["total_training_min"] == 190 and r_hl["health"]["readiness_score"] >= 85.0
        assert r_hl["sleep_chart"]["kind"] == "data-chart" and r_hl["training_chart"]["kind"] == "data-chart"

        # 039: Messages: draft replies beside each message for approval (never sent before approval!)
        c_mg, r_mg = _http_json(
            f"{srv.url}/api/flows/message-drafts",
            {
                "threads": [
                    {
                        "id": "msg-alex",
                        "sender": "Alex Chen",
                        "channel": "WhatsApp",
                        "incoming_text": "Are we still on for courts at 6pm?",
                        "draft_reply": "Yes! See you at court 3 at 6pm.",
                    }
                ]
            },
        )
        assert c_mg == 200
        rec_mg = r_mg["drafts"][0]["record"]
        assert rec_mg["status"] == "pending" and rec_mg["sent"] is False
        c_ap, r_ap = _http_json(
            f"{srv.url}/api/flows/message-drafts/msg-alex/decide",
            {"decision": "approve", "edited_reply": "Yes, bringing fresh balls—see you at court 3 at 6pm!"},
        )
        assert c_ap == 200 and r_ap["record"]["status"] == "approved" and r_ap["record"]["sent"] is True

        # 040: Reminders: sticky notes appearing ONLY when context matters
        c_r1, r_r1 = _http_json(
            f"{srv.url}/api/flows/contextual-reminders",
            {
                "title": "Ask Accountant",
                "text": "Confirm Q4 equipment depreciation schedule before filing.",
                "trigger_kind": "active_app",
                "trigger_value": "QuickBooks",
            },
        )
        assert c_r1 == 200 and r_r1["reminder"]["visible"] is False and r_r1["reminder"]["item_id"] is None
        rem_id = r_r1["reminder"]["reminder_id"]
        # Unrelated app -> stays hidden!
        c_ev0, r_ev0 = _http_json(f"{srv.url}/api/flows/contextual-reminders/evaluate", {"active_app": "Spotify"})
        assert c_ev0 == 200 and r_ev0["surfaced"] == [] and r_ev0["armed_count"] == 1
        # Matching app -> surfaces on the layer!
        c_ev1, r_ev1 = _http_json(
            f"{srv.url}/api/flows/contextual-reminders/evaluate",
            {"active_app": "QuickBooks Desktop", "layer_path": "/workspace/reminders"},
        )
        assert c_ev1 == 200 and len(r_ev1["surfaced"]) == 1 and r_ev1["surfaced"][0]["visible"] is True
        assert "QuickBooks" in r_ev1["surfaced"][0]["triggered_reason"]

    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert layout_id in bridge2._room_layouts and bridge2._room_layouts[layout_id]["overlaps"] == []
    assert bridge2._message_replies["msg-alex"]["sent"] is True
    assert rem_id in bridge2._contextual_reminders and bridge2._contextual_reminders[rem_id]["visible"] is True


# ---------------------------------------------------------------------------
# 5. Live Obscura Browser DOM Proof for ALL 20 Batches 13 & 14 Components
# ---------------------------------------------------------------------------
def test_live_obscura_dom_batches_13_14_components(tmp_path: Path) -> None:
    lp = "/workspace/default"

    # Probe A: All 10 Batch 13 A2UI components on /workspace/default
    bridge_a = ScreenLayerBridge(data_dir=tmp_path / "sl_13", port=0, write_url_file=False)
    bridge_a._clutter_budget["max_visible_items"] = 40

    bridge_a.place_annotated_article(
        "Systems Notes",
        ["Deterministic state simplifies debugging."],
        annotations=[{"paragraph_index": 0, "note": "Core principle", "tag": "insight"}],
        layer_path=lp,
    )
    bridge_a.place_language_study(
        title="Spanish Café",
        target_language="Spanish",
        native_language="English",
        captions=[{"target_text": "Un café con leche", "native_text": "A coffee with milk"}],
        words=[{"word": "leche", "meaning": "milk"}],
        layer_path=lp,
    )
    bridge_a.place_math_voice_steps(problem_spoken="x squared plus 1 equals 5", layer_path=lp)
    bridge_a.pause_lecture_stack_keypoints(
        title="Compilers 101",
        paused_at_s=95.0,
        key_points=[{"time_s": 95.0, "heading": "SSA Form", "summary": "Every variable is assigned once."}],
        layer_path=lp,
    )
    bridge_a.place_book_page_companion(
        book_title="The Hobbit",
        page_number=14,
        characters=[{"name": "Bilbo", "role": "Burglar"}],
        notes=[{"page": 14, "note": "Unexpected party begins."}],
        layer_path=lp,
    )
    bridge_a.explain_code_with_arrows(
        filename="fib.py",
        code="def fib(n):\n    return n if n < 2 else fib(n-1) + fib(n-2)",
        explanations=[{"line": 2, "explanation": "Base case for 0 and 1."}],
        layer_path=lp,
    )
    bridge_a.analyze_tennis_swing_pose(stroke="forehand", phase="contact", layer_path=lp)
    bridge_a.place_history_timeline(
        title="Printing Revolution",
        events=[{"year": 1440, "title": "Gutenberg Press", "place": "Mainz", "lat": 50.0, "lon": 8.27}],
        layer_path=lp,
    )
    bridge_a.generate_flashcards_from_notes(
        notes=["CAP Theorem: Choose consistency or availability under partition."], layer_path=lp
    )
    bridge_a.coach_homework_with_hints(problem="2x + 4 = 10", subject="algebra", hidden_answer="3", layer_path=lp)

    with _ThreadedBridgeServer(bridge_a) as srv_a:
        probe_a = _obscura_eval(
            f"{srv_a.url}/",
            """JSON.stringify({
              articleCard: Boolean(document.querySelector('[data-testid="article-annotator-card"]')),
              langCard: Boolean(document.querySelector('[data-testid="language-study-card"]')),
              mathCard: Boolean(document.querySelector('[data-testid="math-step-board-card"]')),
              lectureCard: Boolean(document.querySelector('[data-testid="lecture-keypoints-card"]')),
              bookCard: Boolean(document.querySelector('[data-testid="book-companion-card"]')),
              codeArrowCard: Boolean(document.querySelector('[data-testid="code-arrow-explainer-card"]')),
              swingCard: Boolean(document.querySelector('[data-testid="swing-pose-card"]')),
              swingSvg: Boolean(document.querySelector('[data-testid="swing-pose-svg"]')),
              historyCard: Boolean(document.querySelector('[data-testid="history-timeline-card"]')),
              flashcardDeck: Boolean(document.querySelector('[data-testid="flashcard-deck-card"]')),
              homeworkCard: Boolean(document.querySelector('[data-testid="homework-hint-card"]')),
              answerWithheld: document.querySelector('[data-testid="homework-hint-card"]')?.getAttribute('data-answer-withheld'),
            })""",
            wait_s=4,
        )
        assert probe_a["articleCard"] is True
        assert probe_a["langCard"] is True
        assert probe_a["mathCard"] is True
        assert probe_a["lectureCard"] is True
        assert probe_a["bookCard"] is True
        assert probe_a["codeArrowCard"] is True
        assert probe_a["swingCard"] is True and probe_a["swingSvg"] is True
        assert probe_a["historyCard"] is True
        assert probe_a["flashcardDeck"] is True
        assert probe_a["homeworkCard"] is True and probe_a["answerWithheld"] == "true"

    # Probe B: All 10 Batch 14 A2UI components on /workspace/default
    bridge_b = ScreenLayerBridge(data_dir=tmp_path / "sl_14", port=0, write_url_file=False)
    bridge_b._clutter_budget["max_visible_items"] = 40

    bridge_b.place_trip_plan(
        destination="Lisbon",
        flights=[{"carrier": "TAP", "route": "JFK → LIS", "price_usd": 640.0}],
        hotels=[{"name": "Bairro Alto", "nights": 3, "nightly_usd": 210.0}],
        layer_path=lp,
    )
    bridge_b.place_product_comparison(
        products=[
            {"id": "a", "name": "Prod A", "price_usd": 100.0, "rating": 4.5},
            {"id": "b", "name": "Prod B", "price_usd": 150.0, "rating": 4.9},
            {"id": "c", "name": "Prod C", "price_usd": 120.0, "rating": 4.2},
        ],
        layer_path=lp,
    )
    bridge_b.place_recipe_with_timers(
        title="Pasta", steps=[{"instruction": "Boil pasta", "duration_s": 540}], layer_path=lp
    )
    bridge_b.place_budget_counters(
        accounts=[{"id": "c1", "name": "Main", "balance_usd": 5200.0}],
        budgets=[{"category": "food", "limit_usd": 500.0, "spent_usd": 220.0}],
        layer_path=lp,
    )
    bridge_b.place_draggable_meetings(
        meetings=[{"id": "mt1", "title": "Standup", "start_time": "09:30", "duration_min": 30}],
        layer_path=lp,
    )
    bridge_b.find_and_place_photo_moment(
        query="beach sunset",
        library=[{"id": "p1", "title": "Malibu Sunset", "tags": ["beach", "sunset"], "date": "2026-12-01"}],
        layer_path=lp,
    )
    bridge_b.place_room_layout(
        room_name="Studio",
        width_ft=14.0,
        depth_ft=10.0,
        furniture=[{"id": "desk", "preset": "desk", "x_ft": 1.0, "y_ft": 1.0}],
        layer_path=lp,
    )
    bridge_b.place_health_charts(days=[{"day": "Mon", "sleep_hours": 7.8, "training_min": 50}], layer_path=lp)
    bridge_b.place_message_reply_drafts(
        threads=[{"id": "t1", "sender": "Maya", "incoming_text": "Lunch Friday?", "draft_reply": "Count me in!"}],
        layer_path=lp,
    )
    bridge_b.schedule_contextual_reminder(
        title="Bring Passport",
        text="Check passport before leaving.",
        trigger_kind="keyword",
        trigger_value="airport",
        layer_path=lp,
    )
    bridge_b.evaluate_contextual_reminders(keyword="heading to airport", layer_path=lp)

    with _ThreadedBridgeServer(bridge_b) as srv_b:
        probe_b = _obscura_eval(
            f"{srv_b.url}/",
            """JSON.stringify({
              tripCard: Boolean(document.querySelector('[data-testid="trip-planner-card"]')),
              productCard: Boolean(document.querySelector('[data-testid="product-compare-card"]')),
              productCols: document.querySelectorAll('[data-testid="product-compare-col"]').length,
              recipeCard: Boolean(document.querySelector('[data-testid="recipe-steps-card"]')),
              budgetCard: Boolean(document.querySelector('[data-testid="budget-accounts-card"]')),
              meetingCard: Boolean(document.querySelector('[data-testid="meeting-schedule-card"]')),
              photoCard: Boolean(document.querySelector('[data-testid="photo-moment-card"]')),
              roomCard: Boolean(document.querySelector('[data-testid="room-layout-card"]')),
              roomSvg: Boolean(document.querySelector('[data-testid="room-layout-svg"]')),
              healthCard: Boolean(document.querySelector('[data-testid="health-metrics-card"]')),
              replyCard: Boolean(document.querySelector('[data-testid="message-reply-approval-card"]')),
              reminderCard: Boolean(document.querySelector('[data-testid="contextual-reminder-card"]')),
              reminderReason: document.querySelector('[data-testid="reminder-trigger-reason"]')?.textContent || '',
            })""",
            wait_s=4,
        )
        assert probe_b["tripCard"] is True
        assert probe_b["productCard"] is True and probe_b["productCols"] == 3
        assert probe_b["recipeCard"] is True
        assert probe_b["budgetCard"] is True
        assert probe_b["meetingCard"] is True
        assert probe_b["photoCard"] is True
        assert probe_b["roomCard"] is True and probe_b["roomSvg"] is True
        assert probe_b["healthCard"] is True
        assert probe_b["replyCard"] is True
        assert probe_b["reminderCard"] is True and "airport" in probe_b["reminderReason"]
