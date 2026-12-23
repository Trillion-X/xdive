"""Comprehensive automated unit, HTTP API, persistence, token hygiene, and live Obscura DOM proof
for Screen Layer Batches 11 & 12 (20 cohesive ledger tasks).

Batch 11 (Content Production Studio & Engineering Workbench — 10 tasks):
- ledger:use:003 — B-roll candidates on the layer, dragged into order (`BrollOrderCard` + `/api/flows/broll-order`)
- ledger:use:004 — Review a cut: circle a frame, the AI fixes that part (`CutFixCard` + `/api/flows/cut-review/*`)
- ledger:use:005 — Saved Instagram formats pinned beside the draft (`FormatReferenceCard` + `/api/flows/instagram-formats`)
- ledger:use:006 — Score a short with generated music picked from three items (`/api/flows/short-music*`)
- ledger:use:007 — Thumbnail layout with live variants as items (`ThumbnailVariantCard` + `/api/flows/thumbnail-variants*`)
- ledger:use:009 — Every caption seen timed on its clip (`TimedCaptionsClipCard` + `/api/flows/timed-captions*`)
- ledger:use:013 — A failing run's logs, graph and fix side by side (`/api/flows/failing-run-triage`)
- ledger:use:014 — An architecture sketch turned into a plan (`/api/flows/sketch-to-plan`)
- ledger:use:015 — Live task rows on a board grouped by builder (`BuilderTaskLaneCard` + `/api/flows/builder-task-board*`)
- ledger:use:017 — A database answer as a live chart (`/api/flows/db-live-chart*`)

Batch 12 (Business, Marketing, Legal, Hiring & Bookkeeping Ops — 10 tasks):
- ledger:use:061 — Investor updates from a live metrics layer exported to PDF (`/api/flows/investor-update-pdf` + `/api/exports/pdf/{id}`)
- ledger:use:062 — Marketplace listing previews placed and judged (`MarketplaceListingCard` + `/api/flows/marketplace-listings*`)
- ledger:use:063 — A pricing page A/B side by side (`PricingVariantCard` + `/api/flows/pricing-ab`)
- ledger:use:064 — Ad drafts as cards scored by a model (`AdDraftCard` + `/api/flows/ad-drafts`)
- ledger:use:065 — A content calendar as a draggable board (`ContentCalendarBoardCard` + `/api/flows/content-calendar*`)
- ledger:use:066 — Revenue per post pinned on each post card (`item-revenue-badge` + `/api/flows/post-revenue`)
- ledger:use:067 — Leads pinned with their latest messages (`LeadCard` + `/api/flows/leads*`)
- ledger:use:068 — Contracts with risky clauses highlighted by an AI (`ContractReviewCard` + `/api/flows/contract-review`)
- ledger:use:069 — Hiring: candidate cards with interview clips (`CandidateCard` + `/api/flows/hiring-candidates*`)
- ledger:use:070 — Bookkeeping: receipts placed and matched to bank rows (`BookkeepingMatchCard` + `/api/flows/bookkeeping/*`)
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


def _http_bytes(url: str) -> tuple[int, str, bytes]:
    with urllib.request.urlopen(url, timeout=15) as resp:
        return resp.status, str(resp.headers.get("Content-Type") or ""), resp.read()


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
def test_batches_11_12_open_data_and_token_hygiene() -> None:
    data_dir = REPO_ROOT / "tools" / "screens" / "read-data"
    kinds_doc = json.loads((data_dir / "screen-layer-kinds.json").read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in kinds_doc["kinds"]}
    expected_kinds = {
        "broll-sequence": ("BrollOrderCard", "ledger:use:003"),
        "cut-fix": ("CutFixCard", "ledger:use:004"),
        "format-reference": ("FormatReferenceCard", "ledger:use:005"),
        "thumbnail-variant": ("ThumbnailVariantCard", "ledger:use:007"),
        "timed-captions-clip": ("TimedCaptionsClipCard", "ledger:use:009"),
        "builder-task-lane": ("BuilderTaskLaneCard", "ledger:use:015"),
        "marketplace-listing": ("MarketplaceListingCard", "ledger:use:062"),
        "pricing-variant": ("PricingVariantCard", "ledger:use:063"),
        "ad-draft": ("AdDraftCard", "ledger:use:064"),
        "content-calendar-board": ("ContentCalendarBoardCard", "ledger:use:065"),
        "lead-card": ("LeadCard", "ledger:use:067"),
        "contract-review": ("ContractReviewCard", "ledger:use:068"),
        "candidate-card": ("CandidateCard", "ledger:use:069"),
        "bookkeeping-match": ("BookkeepingMatchCard", "ledger:use:070"),
    }
    for kind, (comp, ledger_id) in expected_kinds.items():
        assert kind in by_kind, f"missing screen-layer kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    studio = json.loads((data_dir / "content-studio.json").read_text(encoding="utf-8"))
    assert len(studio["short_music_presets"]) == 3
    assert len(studio["cut_fix_templates"]) >= 4

    ig = json.loads((data_dir / "instagram-formats.json").read_text(encoding="utf-8"))
    assert len(ig["formats"]) >= 4

    rubrics = json.loads((data_dir / "business-rubrics.json").read_text(encoding="utf-8"))
    assert len(rubrics["marketplace_rubric"]["criteria"]) == 5
    assert len(rubrics["ad_draft_rubric"]["banned_slop_phrases"]) >= 5
    assert len(rubrics["contract_risk_patterns"]) >= 6

    # Token hygiene: ZERO raw hex or rgb/rgba in Batches 11 & 12 CSS AND TSX additions
    css = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    added_css = css[css.index("/* Batches 11 & 12:") :]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added_css) == []

    tsx = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    added_tsx = tsx[tsx.index("  BrollOrderCard: ({ props") :]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added_tsx) == []


# ---------------------------------------------------------------------------
# 1. Batch 11 Part A — Content Production Studio (003, 004, 005, 006, 007, 009)
# ---------------------------------------------------------------------------
def test_batch11_content_studio_flows_and_persistence(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 003: B-roll candidates dragged into order
        c1, r1 = _http_json(
            f"{srv.url}/api/flows/broll-order",
            {
                "title": "Launch Reel B-Roll",
                "candidates": [
                    {"title": "Desk Wide Shot", "duration_s": 3.5},
                    {"title": "Phone Tap Closeup", "duration_s": 2.0},
                    {"title": "Live Screen Reveal", "duration_s": 4.5},
                ],
            },
        )
        assert c1 == 200 and r1["ok"] is True
        seq_id = r1["sequence"]["sequence_id"]
        clip_ids = [c["id"] for c in r1["clips"]]
        assert len(clip_ids) == 3 and r1["sequence"]["total_duration_s"] == 10.0

        # Simulate spatial drag: move clip 3 to the far left (x=5) and sync_from_positions!
        c_mv, _ = _http_json(f"{srv.url}/api/items", {"action": "move", "id": clip_ids[2], "x": 5.0, "y": 60.0})
        assert c_mv == 200
        c_ro, r_ro = _http_json(
            f"{srv.url}/api/flows/broll-order/reorder",
            {"sequence_id": seq_id, "sync_from_positions": True},
        )
        assert c_ro == 200 and r_ro["sequence"]["clip_item_ids"] == [clip_ids[2], clip_ids[0], clip_ids[1]]
        assert r_ro["summary_item"]["data"]["clips"][0]["item_id"] == clip_ids[2]

        # 004: Review a cut — circle a frame, AI fixes that part
        c_cf, r_cf = _http_json(
            f"{srv.url}/api/flows/cut-review/circle",
            {
                "clip_title": "Keynote Cut v1",
                "time_s": 12.4,
                "cx": 310,
                "cy": 195,
                "radius": 42,
                "instruction": "Blur the API key visible on the terminal window",
            },
        )
        assert c_cf == 200 and r_cf["fix"]["operation"] == "mask_blur"
        fix_id = r_cf["fix"]["fix_id"]
        c_ap, r_ap = _http_json(f"{srv.url}/api/flows/cut-review/{fix_id}/apply", {"actor": "actor:ai-editor"})
        assert c_ap == 200 and r_ap["fix"]["status"] == "applied"
        revs = r_ap["clip_item"]["data"]["cut_revisions"]
        assert len(revs) == 2 and revs[-1]["parent"] == "cut:v0" and revs[-1]["version"] == "cut:v1"

        # 005: Saved Instagram formats pinned beside the draft (+ custom format save)
        c_ig_get, r_ig_get = _http_json(f"{srv.url}/api/flows/instagram-formats")
        assert c_ig_get == 200 and len(r_ig_get["formats"]) >= 4
        c_ig, r_ig = _http_json(
            f"{srv.url}/api/flows/instagram-formats",
            {
                "draft_title": "Dec 20 Launch Carousel",
                "draft_text": "# Hook\nWe rebuilt our live layer.",
                "format_ids": ["ig-carousel-5-slide-hook"],
                "save_format": {
                    "id": "ig-custom-founder-note",
                    "name": "Founder Raw Note 4:5",
                    "surface": "single",
                    "aspect_ratio": "4:5",
                    "beats": ["1-line truth", "Screenshot receipt"],
                    "rules": ["Zero stock graphics"],
                },
            },
        )
        assert c_ig == 200 and len(r_ig["format_items"]) == 2
        assert r_ig["format_items"][0]["x"] > r_ig["draft_item"]["x"]

        # 006: Score a short with generated music picked from three items
        c_sm, r_sm = _http_json(f"{srv.url}/api/flows/short-music", {"short_title": "30s Product Demo"})
        assert c_sm == 200 and len(r_sm["track_items"]) == 3
        score_sid = r_sm["session"]["session_id"]
        chosen_tid = r_sm["track_items"][1]["data"]["trackId"]
        c_sp, r_sp = _http_json(
            f"{srv.url}/api/flows/short-music/pick",
            {"session_id": score_sid, "track_id": chosen_tid, "actor": "actor:jibran"},
        )
        assert c_sp == 200 and r_sp["short_item"]["data"]["scored_music_track"]["track_id"] == chosen_tid
        assert r_sp["selected_track_item"]["data"]["selected"] is True
        assert r_sp["decision"]["choice_id"] == chosen_tid and r_sp["decision"]["status"] == chosen_tid

        # 007: Thumbnail layout with live variants as items
        c_th, r_th = _http_json(
            f"{srv.url}/api/flows/thumbnail-variants",
            {
                "video_title": "Screen Layer Launch",
                "variants": [
                    {"id": "vA", "headline": "10X FASTER CANVAS", "badge": "LIVE", "ctr_score": 6.4},
                    {"id": "vB", "headline": "STOP SWITCHING TABS", "badge": "DEMO", "ctr_score": 8.9},
                ],
            },
        )
        assert c_th == 200 and len(r_th["items"]) == 2
        v_b_id = r_th["items"][1]["id"]
        c_th_u, r_th_u = _http_json(
            f"{srv.url}/api/flows/thumbnail-variants/{v_b_id}",
            {"headline": "ONE LAYER FOR EVERY AI", "selected": True},
            method="PATCH",
        )
        assert c_th_u == 200 and r_th_u["item"]["data"]["headline"] == "ONE LAYER FOR EVERY AI"
        assert r_th_u["item"]["data"]["selected"] is True

        # 009: Every caption seen timed on its clip
        c_tc, r_tc = _http_json(
            f"{srv.url}/api/flows/timed-captions",
            {
                "title": "Demo Clip Captions",
                "duration_s": 15.0,
                "cues": [
                    {"start_s": 0.0, "end_s": 4.0, "text": "Watch every AI work on one layer."},
                    {"start_s": 4.1, "end_s": 9.5, "text": "Circle any frame to fix it instantly."},
                    {"start_s": 9.6, "end_s": 15.0, "text": "Ship with live receipts."},
                ],
                "current_time_s": 1.0,
            },
        )
        assert c_tc == 200 and r_tc["active_cue_index"] == 0
        tc_id = r_tc["item"]["id"]
        c_sk, r_sk = _http_json(f"{srv.url}/api/flows/timed-captions/{tc_id}/seek", {"time_s": 6.2})
        assert c_sk == 200 and r_sk["active_cue_index"] == 1
        assert "Circle any frame" in r_sk["active_caption"]

    # Restart persistence proof
    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert seq_id in bridge2._broll_sequences
    assert bridge2._broll_sequences[seq_id]["clip_item_ids"] == [clip_ids[2], clip_ids[0], clip_ids[1]]
    assert bridge2._cut_reviews[fix_id]["status"] == "applied"
    assert any(f["id"] == "ig-custom-founder-note" for f in bridge2.list_saved_instagram_formats())
    assert bridge2._short_music_scores[score_sid]["selected_track_id"] == chosen_tid


# ---------------------------------------------------------------------------
# 2. Batch 11 Part B — Engineering Workbench (013, 014, 015, 017)
# ---------------------------------------------------------------------------
def test_batch11_engineering_workbench_flows(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 013: Failing run's logs, graph and fix side by side
        c_tr, r_tr = _http_json(
            f"{srv.url}/api/flows/failing-run-triage",
            {
                "run_id": "run-9821",
                "logs": ["[INFO] booting worker", "[ERROR] KeyError: 'layer_path' at bridge.py:412"],
                "steps": [
                    {"id": "s1", "label": "Ingest payload", "status": "done"},
                    {"id": "s2", "label": "Normalize layer", "status": "failed"},
                    {"id": "s3", "label": "Broadcast WS", "status": "skipped"},
                ],
                "diff_filename": "src/xdive/server/bridge.py",
                "diff_before": "lp = body['layer_path']",
                "diff_after": "lp = str(body.get('layer_path') or '/workspace/default')",
                "root_cause": "Missing fallback when layer_path omitted in payload",
            },
        )
        assert c_tr == 200
        assert r_tr["logs_item"]["x"] < r_tr["graph_item"]["x"] < r_tr["fix_item"]["x"]
        assert len(r_tr["links"]) == 2
        assert len(bridge.board_store.list_reasons(r_tr["fix_item"]["id"])) == 1

        # 014: Architecture sketch turned into a plan (topological phases)
        c_ap, r_ap = _http_json(
            f"{srv.url}/api/flows/sketch-to-plan",
            {
                "title": "Event Sync Pipeline",
                "nodes": [
                    {"id": "ui", "label": "React Canvas"},
                    {"id": "store", "label": "Event Store"},
                    {"id": "api", "label": "Sync API"},
                ],
                "edges": [
                    {"from": "store", "to": "api"},
                    {"from": "api", "to": "ui"},
                ],
            },
        )
        assert c_ap == 200 and len(r_ap["phases"]) == 3
        assert r_ap["phases"][0][0]["id"] == "store"
        assert r_ap["phases"][1][0]["id"] == "api"
        assert r_ap["phases"][2][0]["id"] == "ui"
        assert "<svg" in r_ap["sketch_item"]["data"]["svg"]
        assert "## Phased Execution Order" in r_ap["plan_item"]["data"]["content"]
        assert len(r_ap["milestone_items"]) == 3

        # 015: Live task rows on a board grouped by builder (human + AI actor-agnostic)
        c_tb, r_tb = _http_json(
            f"{srv.url}/api/flows/builder-task-board",
            {
                "tasks": [
                    {"id": "t1", "title": "Build B-roll rail", "builder": "actor:jibran", "status": "Done"},
                    {"id": "t2", "title": "Wire PDF export", "builder": "actor:ai-builder", "status": "In progress"},
                    {"id": "t3", "title": "Run Obscura proof", "builder": "actor:ai-builder", "status": "To do"},
                ]
            },
        )
        assert c_tb == 200 and set(r_tb["lanes"].keys()) == {"actor:jibran", "actor:ai-builder"}
        board_id = r_tb["board"]["board_id"]
        c_tm, r_tm = _http_json(
            f"{srv.url}/api/flows/builder-task-board/move",
            {"board_id": board_id, "task_id": "t2", "builder": "actor:jibran", "status": "Done"},
        )
        assert c_tm == 200 and r_tm["lanes"]["actor:jibran"]["data"]["doneCount"] == 2
        assert r_tm["lanes"]["actor:ai-builder"]["data"]["totalCount"] == 1

        # 017: Database answer as a live chart + live refresh
        c_db, r_db = _http_json(
            f"{srv.url}/api/flows/db-live-chart",
            {
                "query_label": "Tasks Closed by Batch",
                "sql": "SELECT batch, closed FROM batch_progress ORDER BY batch;",
                "columns": ["batch", "closed"],
                "rows": [["B9", 10], ["B10", 10], ["B11", 8]],
                "chart_type": "bar",
            },
        )
        assert c_db == 200 and len(r_db["chart_item"]["data"]["data"]) == 3
        qid = r_db["query_item"]["id"]
        c_rf, r_rf = _http_json(
            f"{srv.url}/api/flows/db-live-chart/{qid}/refresh",
            {"rows": [["B9", 10], ["B10", 10], ["B11", 10], ["B12", 10]]},
        )
        assert c_rf == 200 and len(r_rf["chart_item"]["data"]["data"]) == 4
        assert r_rf["chart_item"]["data"]["data"][-1] == {"label": "B12", "value": 10.0}

    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert board_id in bridge2._builder_task_boards
    assert qid in bridge2._db_live_charts


# ---------------------------------------------------------------------------
# 3. Batch 12 Part A — Business, Marketing & Revenue Ops (061..066)
# ---------------------------------------------------------------------------
def test_batch12_business_marketing_and_pdf_export(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    # Seed live metrics on /workspace/metrics for Investor Update PDF
    bridge._put_board_item(
        {
            "kind": "live-counter",
            "title": "Monthly Recurring Revenue",
            "layer_path": "/workspace/metrics",
            "made_by": "actor:cfo-ai",
            "data": {"title": "MRR", "value": 48500, "unit": "$"},
        }
    )
    bridge._put_board_item(
        {
            "kind": "live-counter",
            "title": "Active Teams",
            "layer_path": "/workspace/metrics",
            "made_by": "actor:cfo-ai",
            "data": {"title": "Active Teams", "value": 142, "unit": ""},
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # 061: Investor update exported from live metrics layer to real binary PDF
        c_pdf, r_pdf = _http_json(
            f"{srv.url}/api/flows/investor-update-pdf",
            {
                "layer_path": "/workspace/metrics",
                "title": "Trillion X Investor Update",
                "period": "December 2026",
                "highlights": ["Screen Layer passed 68% completion", "Zero raw hex tokens across host"],
                "asks": ["Warm intros to design-led devtool founders"],
            },
        )
        assert c_pdf == 200 and r_pdf["byte_size"] > 300
        status_b, ctype, raw_pdf = _http_bytes(f"{srv.url}{r_pdf['pdf_url']}")
        assert status_b == 200 and "application/pdf" in ctype
        assert raw_pdf.startswith(b"%PDF-1.4") and b"%%EOF" in raw_pdf
        assert b"48500" in raw_pdf and b"December 2026" in raw_pdf

        # 062: Marketplace listing previews placed and judged
        c_mk, r_mk = _http_json(
            f"{srv.url}/api/flows/marketplace-listings",
            {
                "listings": [
                    {
                        "id": "tool-screen-layer",
                        "title": "Screen Layer Spatial Canvas",
                        "seller": "Trillion X",
                        "category": "Workspace",
                        "price_label": "$29/mo",
                        "summary": "Live multiplayer layer for humans and AIs with 140+ A2UI primitives.",
                        "proof": "Verified in 190+ automated checks",
                        "screenshots": ["s1.png", "s2.png"],
                        "cta_label": "Install Now",
                    },
                    {
                        "id": "tool-thin",
                        "title": "Tool",
                        "summary": "Short",
                    },
                ]
            },
        )
        assert c_mk == 200 and r_mk["evaluations"][0]["score"] > r_mk["evaluations"][1]["score"]
        assert r_mk["evaluations"][0]["grade"] == "A"
        first_item_id = r_mk["items"][0]["id"]
        c_jg, r_jg = _http_json(
            f"{srv.url}/api/flows/marketplace-listings/{first_item_id}/judge",
            {"verdict": "approved", "note": "Clear proof and crisp preview"},
        )
        assert c_jg == 200 and r_jg["item"]["data"]["verdict"] == "approved"

        # 063: Pricing page A/B side by side
        c_ab, r_ab = _http_json(
            f"{srv.url}/api/flows/pricing-ab",
            {
                "experiment_name": "Pro Tier Anchor Test",
                "variant_a": {
                    "title": "Variant A (Flat)",
                    "conversion_rate_pct": 3.2,
                    "arpu_usd": 39.0,
                    "tiers": [{"name": "Pro", "price": "$39", "features": ["Unlimited layers"]}],
                },
                "variant_b": {
                    "title": "Variant B (Team Anchor)",
                    "conversion_rate_pct": 3.8,
                    "arpu_usd": 49.0,
                    "tiers": [
                        {"name": "Pro", "price": "$39", "features": ["Unlimited layers"]},
                        {"name": "Team", "price": "$79", "highlighted": True, "features": ["Shared vaults"]},
                    ],
                },
            },
        )
        assert c_ab == 200 and r_ab["leader"] == "B" and r_ab["lift_pct"] > 0
        assert r_ab["item_a"]["x"] < r_ab["item_b"]["x"]

        # 064: Ad drafts as cards scored by a model
        c_ad, r_ad = _http_json(
            f"{srv.url}/api/flows/ad-drafts",
            {
                "scorer_model": "copy-judge-v2",
                "drafts": [
                    {
                        "id": "slop",
                        "channel": "meta",
                        "headline": "Revolutionary AI Game Changer",
                        "primary_text": "Unlock your potential with synergy and guaranteed results.",
                        "cta": "",
                    },
                    {
                        "id": "proof",
                        "channel": "meta",
                        "headline": "Ship 20 UI features in 14 minutes",
                        "primary_text": "Measured across 312 live tests: every AI places cards on one shared screen layer at <1 ms overhead.",
                        "cta": "Watch Live Demo",
                    },
                ],
            },
        )
        assert c_ad == 200 and r_ad["items"][0]["data"]["draftId"] == "proof"
        assert r_ad["items"][0]["data"]["score"] > r_ad["items"][1]["data"]["score"]
        assert len(r_ad["items"][1]["data"]["flags"]) >= 2

        # 065: Content calendar as a draggable board
        c_cal, r_cal = _http_json(
            f"{srv.url}/api/flows/content-calendar",
            {
                "dates": ["2026-12-21", "2026-12-22", "2026-12-23"],
                "entries": [
                    {"title": "Launch Thread", "channel": "x", "date": "2026-12-21"},
                    {"title": "Reel Breakdown", "channel": "instagram", "date": "2026-12-22"},
                ],
            },
        )
        assert c_cal == 200
        cal_id = r_cal["calendar"]["calendar_id"]
        post_id = r_cal["card_items"][0]["id"]
        day3_x = r_cal["calendar"]["col_x"]["2026-12-23"]
        # Spatial drag reschedule via target_x!
        c_rs, r_rs = _http_json(
            f"{srv.url}/api/flows/content-calendar/reschedule",
            {"calendar_id": cal_id, "item_id": post_id, "target_x": day3_x + 12.0},
        )
        assert c_rs == 200 and r_rs["scheduled_date"] == "2026-12-23"
        assert r_rs["item"]["data"]["scheduled_date"] == "2026-12-23"

        # 066: Revenue per post pinned on each post card
        c_rv, r_rv = _http_json(
            f"{srv.url}/api/flows/post-revenue",
            {
                "attributions": [
                    {"item_id": post_id, "revenue_usd": 4250.50, "orders": 17, "source": "stripe"},
                    {"title": "YouTube Deep Dive", "revenue_usd": 1980.00, "orders": 9, "source": "stripe"},
                ]
            },
        )
        assert c_rv == 200 and r_rv["total_usd"] == 6230.50
        assert r_rv["items"][0]["data"]["revenue_badge"]["revenue_usd"] == 4250.50
        assert r_rv["counter_item"]["data"]["value"] == 6230.50


# ---------------------------------------------------------------------------
# 4. Batch 12 Part B — CRM Leads, Contracts, Hiring & Bookkeeping (067..070)
# ---------------------------------------------------------------------------
def test_batch12_crm_legal_hiring_and_bookkeeping(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 067: Leads pinned with their latest messages
        c_ld, r_ld = _http_json(
            f"{srv.url}/api/flows/leads",
            {
                "leads": [
                    {
                        "id": "lead-maya",
                        "name": "Maya Chen",
                        "company": "Northstar Labs",
                        "stage": "demo-booked",
                        "deal_value_usd": 24000,
                        "channel": "linkedin",
                        "latest_message": {
                            "sender": "Maya Chen",
                            "direction": "inbound",
                            "text": "Can we try it with 8 engineers Tuesday?",
                        },
                    }
                ]
            },
        )
        assert c_ld == 200
        lead_item_id = r_ld["items"][0]["id"]
        c_lm, r_lm = _http_json(
            f"{srv.url}/api/flows/leads/{lead_item_id}/message",
            {"sender": "Brian", "direction": "outbound", "text": "Confirmed for Tuesday 2pm CST!", "stage": "pilot"},
        )
        assert c_lm == 200 and r_lm["item"]["data"]["stage"] == "pilot"
        assert len(r_lm["item"]["data"]["messages"]) == 2
        assert "Tuesday 2pm CST" in r_lm["item"]["data"]["latestMessage"]["text"]

        # 068: Contracts with risky clauses highlighted by an AI
        c_ct, r_ct = _http_json(
            f"{srv.url}/api/flows/contract-review",
            {
                "title": "Enterprise MSA Draft",
                "clauses": [
                    {"id": "c1", "heading": "Payment Terms", "text": "Invoices are due Net 30 in USD."},
                    {
                        "id": "c2",
                        "heading": "Liability",
                        "text": "Vendor accepts unlimited liability for all consequential damages.",
                    },
                    {
                        "id": "c3",
                        "heading": "Renewal",
                        "text": "This agreement shall automatically renew unless 90 days prior written notice is delivered.",
                    },
                    {
                        "id": "c4",
                        "heading": "Intellectual Property",
                        "text": "Contractor assigns all right, title, and interest including pre-existing intellectual property.",
                    },
                ],
            },
        )
        assert c_ct == 200 and r_ct["high_risk_count"] == 2 and r_ct["risk_score"] >= 70
        assert r_ct["clauses"][0]["severity"] == "none"
        assert r_ct["clauses"][1]["risk_id"] == "unlimited-liability"
        assert r_ct["clauses"][2]["risk_id"] == "auto-renewal-lockin"
        assert r_ct["clauses"][3]["risk_id"] == "broad-ip-assignment"
        assert len(r_ct["redline_notes"]) == 3

        # 069: Hiring — candidate cards with interview clips
        c_hr, r_hr = _http_json(
            f"{srv.url}/api/flows/hiring-candidates",
            {
                "role": "Systems Engineer",
                "candidates": [
                    {
                        "id": "cand-eli",
                        "name": "Eli Rivera",
                        "stage": "screening",
                        "score": 4.7,
                        "summary": "Built deterministic CRDT sync engines in Rust & Swift.",
                        "clips": [
                            {
                                "id": "clip1",
                                "title": "CRDT Architecture Deep Dive",
                                "timestamp": "04:12",
                                "quote": "We eliminated lock contention with append-only logs.",
                                "url": "files://interviews/eli-clip1.mp4",
                            }
                        ],
                    }
                ],
            },
        )
        assert c_hr == 200 and len(r_hr["candidate_items"]) == 1 and len(r_hr["clip_items"]) == 1
        cand_id = r_hr["candidate_items"][0]["id"]
        c_st, r_st = _http_json(
            f"{srv.url}/api/flows/hiring-candidates/{cand_id}/stage",
            {"stage": "offer", "note": "Unanimous strong hire"},
        )
        assert c_st == 200 and r_st["item"]["data"]["stage"] == "offer"

        # 070: Bookkeeping — receipts placed and matched to bank rows
        c_bk, r_bk = _http_json(
            f"{srv.url}/api/flows/bookkeeping/reconcile",
            {
                "receipts": [
                    {
                        "id": "r1",
                        "merchant": "Figma Inc",
                        "amount": 45.00,
                        "date": "2026-12-10",
                        "category": "Software",
                    },
                    {
                        "id": "r2",
                        "merchant": "Backblaze B2",
                        "amount": 18.75,
                        "date": "2026-12-12",
                        "category": "Cloud",
                    },
                    {
                        "id": "r3",
                        "merchant": "Local Coffee Roasters",
                        "amount": 9.50,
                        "date": "2026-12-15",
                        "category": "Meals",
                    },
                ],
                "bank_rows": [
                    {
                        "id": "b1",
                        "date": "2026-12-11",
                        "description": "POS DEBIT FIGMA.COM SAN FRANCISCO",
                        "amount": -45.00,
                    },
                    {"id": "b2", "date": "2026-12-13", "description": "BACKBLAZE CLOUD STORAGE", "amount": -18.75},
                ],
            },
        )
        assert c_bk == 200
        recon = r_bk["reconciliation"]
        assert recon["matched_count"] == 2 and recon["unmatched_count"] == 1
        assert recon["total_matched_usd"] == 63.75
        c_cf, r_cf = _http_json(
            f"{srv.url}/api/flows/bookkeeping/confirm",
            {"reconciliation_id": recon["reconciliation_id"], "receipt_id": "r1"},
        )
        assert c_cf == 200 and r_cf["match"]["status"] == "confirmed"

    bridge2 = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    assert recon["reconciliation_id"] in bridge2._bookkeeping
    assert bridge2._bookkeeping[recon["reconciliation_id"]]["matches"][0]["status"] == "confirmed"


# ---------------------------------------------------------------------------
# 5. Live Obscura Browser DOM Proof for Batches 11 & 12
# ---------------------------------------------------------------------------
def test_live_obscura_dom_batches_11_12_components(tmp_path: Path) -> None:
    # Probe A: Batch 11 A2UI components on /workspace/default
    bridge_a = ScreenLayerBridge(data_dir=tmp_path / "sl_a", port=0, write_url_file=False)
    bridge_a._clutter_budget["max_visible_items"] = 20
    lp = "/workspace/default"

    bridge_a.place_broll_candidates(
        [{"title": "Clip A", "duration_s": 3.0}, {"title": "Clip B", "duration_s": 4.0}],
        layer_path=lp,
    )
    bridge_a.review_cut_circle_frame(time_s=5.5, instruction="Crop tighter on presenter", layer_path=lp)
    bridge_a.pin_instagram_formats(format_ids=["ig-carousel-5-slide-hook"], layer_path=lp)
    bridge_a.place_thumbnail_variants(
        [{"id": "t1", "headline": "LIVE LAYER", "badge": "NEW", "ctr_score": 9.1}], layer_path=lp
    )
    bridge_a.place_timed_captions_clip(
        title="Caption Sync Demo",
        duration_s=10.0,
        cues=[
            {"start_s": 0.0, "end_s": 5.0, "text": "First timed caption"},
            {"start_s": 5.1, "end_s": 10.0, "text": "Second timed caption"},
        ],
        current_time_s=2.0,
        layer_path=lp,
    )
    bridge_a.sync_builder_task_board(
        [{"id": "k1", "title": "Ship Batch 11", "builder": "actor:jibran", "status": "Done"}],
        layer_path=lp,
    )

    with _ThreadedBridgeServer(bridge_a) as srv_a:
        probe_a = _obscura_eval(
            f"{srv_a.url}/",
            """JSON.stringify({
              brollCard: Boolean(document.querySelector('[data-testid="broll-order-card"]')),
              brollSlots: document.querySelectorAll('[data-testid="broll-slot"]').length,
              cutFixCard: Boolean(document.querySelector('[data-testid="cut-fix-card"]')),
              formatRefCard: Boolean(document.querySelector('[data-testid="format-reference-card"]')),
              thumbCard: Boolean(document.querySelector('[data-testid="thumbnail-variant-card"]')),
              thumbHeadline: document.querySelector('[data-testid="thumbnail-headline"]')?.textContent || '',
              timedCaptionsCard: Boolean(document.querySelector('[data-testid="timed-captions-clip-card"]')),
              activeCaption: document.querySelector('[data-testid="active-caption-overlay"]')?.textContent || '',
              builderLaneCard: Boolean(document.querySelector('[data-testid="builder-task-lane-card"]')),
            })""",
            wait_s=4,
        )
        assert probe_a["brollCard"] is True and probe_a["brollSlots"] == 2
        assert probe_a["cutFixCard"] is True
        assert probe_a["formatRefCard"] is True
        assert probe_a["thumbCard"] is True and probe_a["thumbHeadline"] == "LIVE LAYER"
        assert probe_a["timedCaptionsCard"] is True and "First timed caption" in probe_a["activeCaption"]
        assert probe_a["builderLaneCard"] is True

    # Probe B: Batch 12 A2UI components + item-revenue-badge on /workspace/default
    bridge_b = ScreenLayerBridge(data_dir=tmp_path / "sl_b", port=0, write_url_file=False)
    bridge_b._clutter_budget["max_visible_items"] = 20

    bridge_b.place_and_judge_marketplace_listings(
        [
            {
                "id": "m1",
                "title": "Screen Layer Kit",
                "price_label": "$29",
                "summary": "Measured across 100 workflows.",
                "cta_label": "Install",
            }
        ],
        layer_path=lp,
    )
    bridge_b.place_pricing_ab_compare(
        {"title": "A", "conversion_rate_pct": 3.0, "arpu_usd": 30, "tiers": [{"name": "Starter", "price": "$30"}]},
        {
            "title": "B",
            "conversion_rate_pct": 4.2,
            "arpu_usd": 45,
            "tiers": [{"name": "Pro", "price": "$45", "highlighted": True}],
        },
        layer_path=lp,
    )
    bridge_b.place_scored_ad_drafts(
        [
            {
                "id": "a1",
                "headline": "Cut review time by 70%",
                "primary_text": "Tested with 40 teams on live canvas.",
                "cta": "Start Free",
            }
        ],
        layer_path=lp,
    )
    bridge_b.place_content_calendar(
        [{"title": "Launch Day Post", "channel": "x", "date": "2026-12-21"}],
        dates=["2026-12-21", "2026-12-22"],
        layer_path=lp,
    )
    bridge_b.pin_revenue_on_posts(
        [{"title": "Viral Demo Post", "revenue_usd": 3890.0, "orders": 14}],
        layer_path=lp,
    )
    bridge_b.place_leads_with_messages(
        [
            {
                "id": "l1",
                "name": "Alex Park",
                "company": "Acme",
                "stage": "negotiation",
                "deal_value_usd": 18000,
                "latest_message": {"sender": "Alex", "text": "Send the order form."},
            }
        ],
        layer_path=lp,
    )
    bridge_b.review_contract_clauses(
        title="MSA Check",
        clauses=[
            {
                "id": "cl1",
                "heading": "Liability",
                "text": "Party assumes unlimited liability for consequential damages.",
            }
        ],
        layer_path=lp,
    )
    bridge_b.place_hiring_candidates(
        [
            {
                "id": "c1",
                "name": "Samira Patel",
                "role": "Staff Engineer",
                "stage": "onsite",
                "score": 4.8,
                "clips": [
                    {"id": "ic1", "title": "System Design", "timestamp": "11:04", "quote": "Keep state deterministic."}
                ],
            }
        ],
        layer_path=lp,
    )
    bridge_b.reconcile_receipts_and_bank_rows(
        [{"id": "rc1", "merchant": "Vercel", "amount": 20.0, "date": "2026-12-10"}],
        [{"id": "bk1", "date": "2026-12-10", "description": "VERCEL INC", "amount": -20.0}],
        layer_path=lp,
    )

    with _ThreadedBridgeServer(bridge_b) as srv_b:
        probe_b = _obscura_eval(
            f"{srv_b.url}/",
            """JSON.stringify({
              marketplaceCard: Boolean(document.querySelector('[data-testid="marketplace-listing-card"]')),
              pricingCards: document.querySelectorAll('[data-testid="pricing-variant-card"]').length,
              adDraftCard: Boolean(document.querySelector('[data-testid="ad-draft-card"]')),
              contentCalBoard: Boolean(document.querySelector('[data-testid="content-calendar-board-card"]')),
              revenueBadge: document.querySelector('[data-testid="item-revenue-badge"]')?.textContent || '',
              leadCard: Boolean(document.querySelector('[data-testid="lead-card"]')),
              leadLatestMsg: document.querySelector('[data-testid="lead-latest-message"]')?.textContent || '',
              contractCard: Boolean(document.querySelector('[data-testid="contract-review-card"]')),
              riskyClauses: document.querySelectorAll('[data-testid="risky-clause"]').length,
              candidateCard: Boolean(document.querySelector('[data-testid="candidate-card"]')),
              interviewClips: document.querySelectorAll('[data-testid="candidate-interview-clip"]').length,
              bookkeepingCard: Boolean(document.querySelector('[data-testid="bookkeeping-match-card"]')),
            })""",
            wait_s=4,
        )
        assert probe_b["marketplaceCard"] is True
        assert probe_b["pricingCards"] == 2
        assert probe_b["adDraftCard"] is True
        assert probe_b["contentCalBoard"] is True
        assert "$3,890.00" in probe_b["revenueBadge"]
        assert probe_b["leadCard"] is True and "Send the order form." in probe_b["leadLatestMsg"]
        assert probe_b["contractCard"] is True and probe_b["riskyClauses"] >= 1
        assert probe_b["candidateCard"] is True and probe_b["interviewClips"] >= 1
        assert probe_b["bookkeepingCard"] is True
