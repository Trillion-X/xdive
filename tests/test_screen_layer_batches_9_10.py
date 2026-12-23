"""Comprehensive automated unit, HTTP API, and live Obscura DOM proof for Screen Layer Batches 9 & 10.

Covers all 20 Screen Layer Realization Ledger tasks:

Batch 9 (Trust, Safety, Governance, Privacy, Provenance & ADHD Focus Primitives):
- ledger:use:081 — See exactly what an AI is about to click before it does (`action-preview` + `/api/safety/action-preview` + DOM reticle)
- ledger:use:082 — Each AI's reasons pinned to its actions (`pin_reason` + `/api/items/{id}/reasons` + `/why` + DOM badge)
- ledger:use:083 — A safety-refused action shown with its refusal words (`safety-refusal` + `/api/safety/refusal` + verbatim DOM quote)
- ledger:use:084 — The kill switch as a big item you can hit (`kill-switch` + `/api/safety/kill-switch` + halts previews + persisted)
- ledger:use:085 — Spending shown live as a counter while an AI works (`/api/safety/spend` + `live-counter` + budget status + persisted)
- ledger:use:086 — Which files an AI touched, as items (`/api/safety/touched-files` + `file-preview` items + provenance links)
- ledger:use:088 — His own approvals as cards he taps (`/api/safety/approval-card` + `/api/decisions/{id}/respond` tap verdict)
- ledger:use:089 — Private screen areas masked on AI layers (`privacy-mask` + `/api/safety/privacy-mask` + `/api/items?viewer_kind=ai` redaction)
- ledger:use:090 — Who saw what, shown on each item (`record_seen` + `/api/items/{id}/seen` + DOM `item-seen-badge`)
- ledger:use:076 — ADHD: one thing on screen at a time, the rest hidden (`/api/accessibility/single-focus` + DOM hiding + Next/Prev HUD)

Batch 10 (Accessibility, Memory, & Live Creative/Interactive Flows):
- ledger:use:071 — Low vision: zoom and a voice describing any item (`/api/accessibility/low-vision` + `/describe/{id}` + DOM zoom/contrast)
- ledger:use:073 — Deaf users: everything said becomes placed captions (`/api/accessibility/deaf-captions` + stacked linked `voice-line` items)
- ledger:use:074 — Dyslexia: words read aloud with highlighting (`/api/accessibility/read-aloud` + DOM `.sl-read-word.is-active`)
- ledger:use:080 — Memory: "what was I doing" answered with the last layer (`/api/accessibility/what-was-i-doing` + persisted layer memory + recap)
- ledger:use:091 — AI characters racing to finish tasks (`/api/flows/character-race` + `actor-character` progress lanes & winner)
- ledger:use:092 — Live music that rises as work completes (`/api/audio/progress-music` + `progress_music_curve` + silence gate)
- ledger:use:093 — Confetti when a PR merges (`/api/flows/pr-merged-confetti` + confetti burst + `pr:merged` SFX)
- ledger:use:097 — Tic-tac-toe or chess against an AI on the layer (`board-game` + `/api/flows/board-game` + AI reply + DOM grids)
- ledger:use:098 — A gallery wall of everything made today (`/api/flows/today-gallery` + gallery layer & stats)
- ledger:use:099 — "Draw me a…": the AI sketches as you speak (`/api/flows/sketch-as-you-speak` + `sketch-shapes.json` + marks + SVG item)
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

_board_mod = load_tool_file("keep-a-space-board", "do-work/board_store.py", module_name="test_b910_board_store")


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
# 0. Open-DATA Registries & Zero Raw Color Hygiene Check
# ---------------------------------------------------------------------------
def test_batches_9_10_open_data_registries_and_token_hygiene() -> None:
    reg = _board_mod.load_item_kinds()
    by_kind = {row["kind"]: row for row in reg["kinds"]}
    expected = {
        "action-preview": ("ActionPreviewCard", "ledger:use:081"),
        "safety-refusal": ("SafetyRefusalCard", "ledger:use:083"),
        "kill-switch": ("KillSwitchCard", "ledger:use:084"),
        "privacy-mask": ("PrivacyMaskRect", "ledger:use:089"),
        "board-game": ("BoardGameCard", "ledger:use:097"),
    }
    for kind, (comp, ledger_id) in expected.items():
        assert kind in by_kind, f"missing item kind {kind}"
        assert by_kind[kind]["a2ui_component"] == comp
        assert by_kind[kind]["ledger_id"] == ledger_id

    audio = _board_mod.load_audio_profiles()
    assert "kill-switch" in audio["cues"]
    assert len(audio["progress_music_curve"]) >= 4

    shapes = _board_mod.load_sketch_shapes()
    assert {"house", "sun", "tree", "star", "mountain"}.issubset(set(shapes["shapes"].keys()))

    css_path = REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css"
    css = css_path.read_text(encoding="utf-8")
    idx = css.index("/* Batches 9 & 10:")
    added = css[idx:]
    assert re.findall(r"(?:#[0-9a-fA-F]{3,8}\b|rgba?\s*\()", added) == []


# ---------------------------------------------------------------------------
# 1. Batch 9 — ledger:use:081, 083, 084: Action Preview, Safety Refusal & Kill Switch
# ---------------------------------------------------------------------------
def test_batch9_action_preview_refusal_and_kill_switch(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    target = bridge.board_store.put(kind="note", title="Deploy Button", x=400, y=220, made_by="actor:jibran")

    with _ThreadedBridgeServer(bridge) as srv:
        # 081: Pre-action click preview linked to target
        c1, r1 = _http_json(
            f"{srv.url}/api/safety/action-preview",
            {
                "target_x": 450,
                "target_y": 250,
                "action_verb": "click",
                "target_label": "Deploy Button",
                "target_item_id": target["id"],
                "made_by": "actor:ai-ops",
                "reason": "Deploying verified release build",
            },
        )
        assert c1 == 200 and r1["ok"] is True
        preview_id = r1["item"]["id"]
        assert r1["item"]["kind"] == "action-preview"
        assert r1["item"]["data"]["status"] == "pending"
        assert r1["link"]["to_id"] == target["id"]

        # 083: Safety-refused action shown with exact verbatim refusal words
        exact_words = "Refused: cannot delete production database without signed approval."
        c_ref, r_ref = _http_json(
            f"{srv.url}/api/safety/refusal",
            {
                "refusal_words": exact_words,
                "attempted_action": "DROP TABLE orders",
                "rule_id": "safety:no-destructive-prod-sql",
                "made_by": "actor:ai-ops",
                "target_item_id": target["id"],
            },
        )
        assert c_ref == 200 and r_ref["item"]["kind"] == "safety-refusal"
        assert r_ref["item"]["data"]["refusalWords"] == exact_words
        assert r_ref["item"]["data"]["ruleId"] == "safety:no-destructive-prod-sql"

        # 084: Place & engage Kill Switch — immediately halts pending preview & blocks new previews
        c_ks_p, r_ks_p = _http_json(f"{srv.url}/api/safety/kill-switch", {"action": "place", "made_by": "actor:jibran"})
        assert c_ks_p == 200 and r_ks_p["item"]["kind"] == "kill-switch" and r_ks_p["kill_switch"]["engaged"] is False

        c_ks_e, r_ks_e = _http_json(
            f"{srv.url}/api/safety/kill-switch",
            {"action": "engage", "made_by": "actor:jibran", "reason": "Manual emergency halt"},
        )
        assert c_ks_e == 200 and r_ks_e["kill_switch"]["engaged"] is True
        assert preview_id in r_ks_e["halted_preview_ids"]
        assert bridge.board_store.get(preview_id)["data"]["status"] == "halted"

        # New preview refused while kill switch is engaged
        c_blk, r_blk = _http_json(
            f"{srv.url}/api/safety/action-preview",
            {"target_x": 100, "target_y": 100, "action_verb": "click", "made_by": "actor:ai-ops"},
        )
        assert c_blk == 409 and r_blk["blocked"] is True and r_blk["error"] == "kill_switch_engaged"

        # Persists across bridge restart
        reloaded = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
        assert reloaded.snapshot()["kill_switch"]["engaged"] is True

        # Reset allows previews and resolve works
        c_ks_r, r_ks_r = _http_json(f"{srv.url}/api/safety/kill-switch", {"action": "reset", "made_by": "actor:jibran"})
        assert c_ks_r == 200 and r_ks_r["kill_switch"]["engaged"] is False

        c2, r2 = _http_json(
            f"{srv.url}/api/safety/action-preview",
            {"target_x": 520, "target_y": 260, "action_verb": "click", "made_by": "actor:ai-ops"},
        )
        assert c2 == 200
        c_res, r_res = _http_json(
            f"{srv.url}/api/safety/action-preview/{r2['item']['id']}/resolve",
            {"decision": "confirmed", "made_by": "actor:jibran"},
        )
        assert c_res == 200 and r_res["status"] == "confirmed"


# ---------------------------------------------------------------------------
# 2. Batch 9 — ledger:use:082, 085, 086, 088, 089, 090, 076
# ---------------------------------------------------------------------------
def test_batch9_reasons_spend_files_approvals_privacy_seen_and_adhd_focus(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    work_item = bridge.board_store.put(
        kind="note",
        title="Refactor Router",
        x=160,
        y=140,
        width=220,
        height=120,
        layer_path="/workspace/work",
        made_by="actor:ai-coder",
        data={"text": "Secret token 999"},
    )
    public_item = bridge.board_store.put(
        kind="note",
        title="Public Release Notes",
        x=760,
        y=140,
        width=220,
        height=120,
        layer_path="/workspace/work",
        made_by="actor:jibran",
        data={"text": "Public changelog"},
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # 082: Pin AI's reason to its action + place linked rationale card + visible in /why
        c_r, r_r = _http_json(
            f"{srv.url}/api/items/{work_item['id']}/reasons",
            {
                "reason": "Reduced p99 latency by removing redundant lock",
                "action_id": "act:042",
                "evidence": ["bench:p99=12ms"],
                "made_by": "actor:ai-coder",
                "place_card": True,
            },
        )
        assert c_r == 200 and len(r_r["reasons"]) == 1 and r_r["card"] is not None and r_r["link"] is not None
        c_why, r_why = _http_json(f"{srv.url}/api/items/{work_item['id']}/why")
        assert c_why == 200 and len(r_why["pinned_reasons"]) == 1
        assert "redundant lock" in r_why["pinned_reasons"][0]["reason"]

        # 085: Live spend counter accumulation + budget cap warning/exceeded
        c_s1, r_s1 = _http_json(
            f"{srv.url}/api/safety/spend",
            {
                "made_by": "actor:ai-coder",
                "cost_usd": 0.45,
                "input_tokens": 12000,
                "output_tokens": 3000,
                "budget_usd": 1.0,
            },
        )
        assert c_s1 == 200 and r_s1["total_usd"] == pytest.approx(0.45) and r_s1["budget_status"] == "ok"
        assert r_s1["item"]["kind"] == "live-counter"

        c_s2, r_s2 = _http_json(
            f"{srv.url}/api/safety/spend",
            {"made_by": "actor:ai-reviewer", "cost_usd": 0.65, "input_tokens": 15000, "output_tokens": 4000},
        )
        assert c_s2 == 200 and r_s2["total_usd"] == pytest.approx(1.10) and r_s2["budget_status"] == "exceeded"
        assert len(r_s2["by_actor"]) == 2

        # 086: Which files an AI touched, as items linked to work item
        c_tf, r_tf = _http_json(
            f"{srv.url}/api/safety/touched-files",
            {
                "made_by": "actor:ai-coder",
                "task_item_id": work_item["id"],
                "layer_path": "/workspace/work",
                "files": [
                    {"path": "src/router.py", "operation": "write", "bytes_changed": 420, "summary": "Removed lock"},
                    {
                        "path": "tests/test_router.py",
                        "operation": "create",
                        "bytes_changed": 910,
                        "summary": "Added bench test",
                    },
                ],
            },
        )
        assert c_tf == 200 and r_tf["count"] == 2 and len(r_tf["links"]) == 2
        assert all(it["kind"] == "file-preview" for it in r_tf["items"])

        # 088: Tap-to-approve card wired into canonical decisions
        c_ap, r_ap = _http_json(
            f"{srv.url}/api/safety/approval-card",
            {"title": "Ship release v2.4?", "summary": "All 42 checks green", "made_by": "actor:ai-coder"},
        )
        assert c_ap == 200 and r_ap["decision"]["status"] == "pending"
        dec_id = r_ap["decision"]["decision_id"]
        c_tap, r_tap = _http_json(
            f"{srv.url}/api/decisions/{dec_id}/respond",
            {"choice_id": "approve", "modality": "tap", "actor": "actor:jibran"},
        )
        assert c_tap == 200 and r_tap["status"] == "approved" and r_tap["modality"] == "tap"

        # 089: Private screen area mask redacts underlying item on AI layer views, preserves human view
        c_pm, r_pm = _http_json(
            f"{srv.url}/api/safety/privacy-mask",
            {
                "x": 120,
                "y": 100,
                "width": 320,
                "height": 220,
                "label": "Bank Vault",
                "layer_path": "/workspace/work",
                "made_by": "actor:jibran",
            },
        )
        assert c_pm == 200 and r_pm["item"]["kind"] == "privacy-mask"
        c_chk, r_chk = _http_json(
            f"{srv.url}/api/safety/check-mask",
            {"x": 180, "y": 160, "layer_path": "/workspace/work"},
        )
        assert c_chk == 200 and r_chk["masked"] is True

        c_ai_items, r_ai_items = _http_json(f"{srv.url}/api/items?layer_path=/workspace/work&viewer_kind=ai")
        c_hu_items, r_hu_items = _http_json(f"{srv.url}/api/items?layer_path=/workspace/work&viewer_kind=human")
        ai_by_id = {it["id"]: it for it in r_ai_items["items"]}
        hu_by_id = {it["id"]: it for it in r_hu_items["items"]}
        assert ai_by_id[work_item["id"]]["masked"] is True
        assert ai_by_id[work_item["id"]]["title"] == "[MASKED PRIVATE AREA]"
        assert "Secret token" not in json.dumps(ai_by_id[work_item["id"]]["data"])
        assert ai_by_id[public_item["id"]]["masked"] is False
        assert hu_by_id[work_item["id"]]["title"] == "Refactor Router"

        # 090: Who saw what, recorded & shown per item
        c_seen1, r_seen1 = _http_json(f"{srv.url}/api/items/{public_item['id']}/seen", {"actor_id": "actor:jibran"})
        c_seen2, r_seen2 = _http_json(f"{srv.url}/api/items/{public_item['id']}/seen", {"actor_id": "actor:ai-coder"})
        c_seen3, r_seen3 = _http_json(f"{srv.url}/api/items/{public_item['id']}/seen", {"actor_id": "actor:jibran"})
        assert c_seen1 == 200 and c_seen2 == 200 and c_seen3 == 200
        seen_map = {s["actor_id"]: s for s in r_seen3["seen_by"]}
        assert seen_map["actor:jibran"]["count"] == 2
        assert seen_map["actor:ai-coder"]["count"] == 1

        # 076: ADHD single-item focus mode + step Next + persistence
        c_sf1, r_sf1 = _http_json(
            f"{srv.url}/api/accessibility/single-focus",
            {"enabled": True, "item_id": public_item["id"], "layer_path": "/workspace/work"},
        )
        assert c_sf1 == 200 and r_sf1["single_focus"]["enabled"] is True
        assert r_sf1["single_focus"]["focused_item_id"] == public_item["id"]
        assert r_sf1["single_focus"]["hidden_count"] >= 1

        c_sf2, r_sf2 = _http_json(
            f"{srv.url}/api/accessibility/single-focus", {"step": "next", "layer_path": "/workspace/work"}
        )
        assert c_sf2 == 200 and r_sf2["single_focus"]["focused_item_id"] != public_item["id"]


# ---------------------------------------------------------------------------
# 3. Batch 10 — ledger:use:071, 073, 074, 080: Accessibility & Memory
# ---------------------------------------------------------------------------
def test_batch10_accessibility_and_memory(tmp_path: Path) -> None:
    data_dir = tmp_path / "sl"
    bridge = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
    doc = bridge.board_store.put(
        kind="note",
        title="Morning Brief",
        x=120,
        y=120,
        layer_path="/workspace/morning",
        made_by="actor:ai-guide",
        data={"text": "Check release metrics before noon"},
    )
    bridge._record_layer_activity(
        "/workspace/morning", "Reviewed Morning Brief", made_by="actor:jibran", item_id=doc["id"]
    )

    with _ThreadedBridgeServer(bridge) as srv:
        # 071: Low vision zoom + spoken item description
        c_lv, r_lv = _http_json(
            f"{srv.url}/api/accessibility/low-vision",
            {"zoom": 1.85, "high_contrast": True, "describe_item_id": doc["id"], "made_by": "actor:jibran"},
        )
        assert c_lv == 200 and r_lv["low_vision"]["zoom"] == 1.85 and r_lv["low_vision"]["high_contrast"] is True
        assert "Morning Brief" in r_lv["description"]["spoken_text"]
        assert "Check release metrics" in r_lv["description"]["spoken_text"]

        c_desc, r_desc = _http_json(f"{srv.url}/api/accessibility/describe/{doc['id']}")
        assert c_desc == 200 and "Morning Brief" in r_desc["spoken_text"]

        # 073: Deaf users: everything said becomes stacked, linked placed captions
        c_dc1, r_dc1 = _http_json(
            f"{srv.url}/api/accessibility/deaf-captions",
            {"text": "Welcome everyone to the review.", "speaker": "actor:jibran", "layer_path": "/workspace/morning"},
        )
        c_dc2, r_dc2 = _http_json(
            f"{srv.url}/api/accessibility/deaf-captions",
            {
                "text": "Let us check the latency graph next.",
                "speaker": "actor:ai-guide",
                "layer_path": "/workspace/morning",
            },
        )
        assert c_dc1 == 200 and c_dc2 == 200
        assert r_dc1["item"]["kind"] == "voice-line" and r_dc2["item"]["kind"] == "voice-line"
        assert r_dc2["item"]["y"] > r_dc1["item"]["y"]
        assert r_dc2["link"]["from_id"] == r_dc1["item"]["id"] and r_dc2["link"]["to_id"] == r_dc2["item"]["id"]

        # 074: Dyslexia: word-by-word read-aloud highlighting
        c_ra1, r_ra1 = _http_json(
            f"{srv.url}/api/accessibility/read-aloud",
            {"item_id": doc["id"], "playing": True, "dyslexia_font": True, "rate_wpm": 140},
        )
        assert c_ra1 == 200 and r_ra1["read_aloud"]["active_word"]["word"] == "Check"
        assert len(r_ra1["read_aloud"]["words"]) == 5

        c_ra2, r_ra2 = _http_json(f"{srv.url}/api/accessibility/read-aloud", {"step": "next"})
        assert c_ra2 == 200 and r_ra2["read_aloud"]["word_index"] == 1
        assert r_ra2["read_aloud"]["active_word"]["word"] == "release"

        # 080: Memory: "what was I doing" answered with the last layer + recap card + persistence
        c_mem, r_mem = _http_json(
            f"{srv.url}/api/accessibility/what-was-i-doing",
            {"restore_layer": True, "place_recap_card": True, "made_by": "actor:jibran"},
        )
        assert c_mem == 200 and r_mem["last_layer_path"] == "/workspace/morning"
        assert r_mem["active_layer_path"] == "/workspace/morning"
        assert r_mem["recap_card"] is not None and "/workspace/morning" in r_mem["summary"]

        reloaded = ScreenLayerBridge(data_dir=data_dir, port=0, write_url_file=False)
        mem_after = reloaded.answer_what_was_i_doing()
        assert mem_after["last_layer_path"] == "/workspace/morning"


# ---------------------------------------------------------------------------
# 4. Batch 10 — ledger:use:091, 092, 093, 097, 098, 099: Creative & Interactive Flows
# ---------------------------------------------------------------------------
def test_batch10_race_music_confetti_games_gallery_and_sketch(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)

    with _ThreadedBridgeServer(bridge) as srv:
        # 091: AI characters racing to finish tasks
        c_race1, r_race1 = _http_json(
            f"{srv.url}/api/flows/character-race",
            {
                "race_id": "sprint-1",
                "layer_path": "/workspace/sprint",
                "racers": [
                    {"actor_id": "actor:ai-alpha", "name": "Alpha", "completed": 2, "total": 4},
                    {"actor_id": "actor:ai-beta", "name": "Beta", "completed": 3, "total": 4},
                ],
            },
        )
        assert c_race1 == 200 and r_race1["winner"] is None
        assert r_race1["leaderboard"][0]["actor_id"] == "actor:ai-beta"

        c_race2, r_race2 = _http_json(
            f"{srv.url}/api/flows/character-race",
            {
                "race_id": "sprint-1",
                "layer_path": "/workspace/sprint",
                "racers": [
                    {"actor_id": "actor:ai-alpha", "name": "Alpha", "completed": 4, "total": 4},
                    {"actor_id": "actor:ai-beta", "name": "Beta", "completed": 3, "total": 4},
                ],
            },
        )
        assert c_race2 == 200 and r_race2["winner"] == "actor:ai-alpha"
        alpha_item = next(it for it in r_race2["items"] if it["made_by"] == "actor:ai-alpha")
        assert alpha_item["data"]["expression"] == "celebrating"

        # 092: Live music that rises as work completes (and respects per-layer silence!)
        c_m1, r_m1 = _http_json(
            f"{srv.url}/api/audio/progress-music", {"completed": 1, "total": 10, "layer_path": "/workspace/sprint"}
        )
        c_m2, r_m2 = _http_json(
            f"{srv.url}/api/audio/progress-music", {"completed": 9, "total": 10, "layer_path": "/workspace/sprint"}
        )
        assert c_m1 == 200 and c_m2 == 200
        assert r_m2["tier"]["bpm"] > r_m1["tier"]["bpm"]
        assert len(r_m2["tier"]["active_stems"]) > len(r_m1["tier"]["active_stems"])

        _http_json(f"{srv.url}/api/layers/silence", {"layer_path": "/workspace/sprint", "silenced": True})
        c_m3, r_m3 = _http_json(
            f"{srv.url}/api/audio/progress-music", {"completed": 10, "total": 10, "layer_path": "/workspace/sprint"}
        )
        assert c_m3 == 200 and r_m3["mood"]["silenced"] is True and r_m3["mood"]["playing"] is False

        # 093: Confetti when a PR merges
        c_pr, r_pr = _http_json(
            f"{srv.url}/api/flows/pr-merged-confetti",
            {
                "pr_number": 412,
                "title": "Ship Screen Layer Batches 9 & 10",
                "repo": "xdive",
                "merged_by": "actor:jibran",
                "layer_path": "/workspace/ship",
            },
        )
        assert c_pr == 200 and r_pr["burst"]["preset"] == "confetti" and r_pr["burst"]["count"] >= 20
        assert r_pr["sfx"]["played"] is True

        # 097: Playable Tic-Tac-Toe AND Chess against an AI on the layer
        c_ttt_n, r_ttt_n = _http_json(
            f"{srv.url}/api/flows/board-game",
            {
                "action": "new",
                "game_type": "tic-tac-toe",
                "human_actor": "actor:jibran",
                "ai_actor": "actor:ai-chess",
                "layer_path": "/workspace/games",
            },
        )
        assert c_ttt_n == 200 and r_ttt_n["item"]["kind"] == "board-game"
        ttt_id = r_ttt_n["item"]["id"]

        c_ttt_m, r_ttt_m = _http_json(
            f"{srv.url}/api/flows/board-game",
            {"action": "move", "item_id": ttt_id, "move": {"cell": 0}, "human_actor": "actor:jibran"},
        )
        assert c_ttt_m == 200 and r_ttt_m["game"]["board"][0] == "X"
        assert "O" in r_ttt_m["game"]["board"]  # AI replied automatically
        assert len(r_ttt_m["game"]["moves"]) == 2

        c_ch_n, r_ch_n = _http_json(
            f"{srv.url}/api/flows/board-game",
            {
                "action": "new",
                "game_type": "chess",
                "human_actor": "actor:jibran",
                "ai_actor": "actor:ai-chess",
                "layer_path": "/workspace/games",
            },
        )
        assert c_ch_n == 200 and r_ch_n["game"]["gameType"] == "chess"
        ch_id = r_ch_n["item"]["id"]

        c_ch_m, r_ch_m = _http_json(
            f"{srv.url}/api/flows/board-game",
            {"action": "move", "item_id": ch_id, "move": {"from": "e2", "to": "e4"}, "human_actor": "actor:jibran"},
        )
        assert c_ch_m == 200 and len(r_ch_m["game"]["moves"]) == 2
        assert r_ch_m["game"]["moves"][0]["from"] == "e2" and r_ch_m["game"]["moves"][0]["to"] == "e4"
        assert r_ch_m["game"]["moves"][1]["side"] == "black"

        # 099: "Draw me a...": AI sketches incrementally as you speak
        c_sk1, r_sk1 = _http_json(
            f"{srv.url}/api/flows/sketch-as-you-speak",
            {
                "utterance": "Draw me a house",
                "session_id": "sk1",
                "made_by": "actor:ai-sketcher",
                "layer_path": "/workspace/sketch",
            },
        )
        assert c_sk1 == 200 and "house" in r_sk1["matched_shapes"] and r_sk1["new_strokes"] >= 2
        c_sk2, r_sk2 = _http_json(
            f"{srv.url}/api/flows/sketch-as-you-speak",
            {
                "utterance": "now add a sun and a tree",
                "session_id": "sk1",
                "made_by": "actor:ai-sketcher",
                "layer_path": "/workspace/sketch",
            },
        )
        assert c_sk2 == 200 and r_sk2["total_strokes"] > r_sk1["total_strokes"]
        assert {"house", "sun", "tree"}.issubset(set(r_sk2["item"]["data"]["shapes"]))
        assert "<svg" in r_sk2["item"]["data"]["svg"] and "<path" in r_sk2["item"]["data"]["svg"]
        assert len(bridge.marks_store.snapshot()["operations"]) >= r_sk2["total_strokes"]

        # 098: Gallery wall of everything made today
        c_gal, r_gal = _http_json(
            f"{srv.url}/api/flows/today-gallery",
            {"columns": 3, "made_by": "actor:jibran", "materialize": True},
        )
        assert c_gal == 200 and r_gal["total"] >= 5 and len(r_gal["items"]) == r_gal["total"]
        assert "board-game" in r_gal["by_kind"] and "svg-editor" in r_gal["by_kind"]


# ---------------------------------------------------------------------------
# 5. Live Obscura Browser DOM Proof for Batches 9 & 10
# ---------------------------------------------------------------------------
def test_live_obscura_dom_batches_9_10_components_and_overlays(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    bridge._clutter_budget["max_visible_items"] = 10
    lp = "/workspace/default"

    # Seed Batch 9 & 10 items on default layer
    note = bridge.board_store.put(
        kind="note",
        title="Priority Task",
        x=40,
        y=40,
        width=260,
        height=130,
        layer_path=lp,
        made_by="actor:jibran",
        data={"text": "Focus cleanly on one card at a time"},
    )
    bridge.pin_item_reason(note["id"], "Pinned as top release blocker", made_by="actor:ai-lead")
    bridge.board_store.record_seen(note["id"], "actor:jibran")
    bridge.board_store.record_seen(note["id"], "actor:ai-lead")

    bridge.preview_actor_action(
        target_x=360, target_y=60, action_verb="click", target_label="Publish", made_by="actor:ai-ops", layer_path=lp
    )
    bridge.place_safety_refusal(
        "Refused: external push blocked by policy.",
        attempted_action="git push --force",
        rule_id="safety:no-force-push",
        layer_path=lp,
        x=720,
        y=60,
    )
    bridge.handle_kill_switch("place", made_by="actor:jibran", layer_path=lp, x=40, y=300)
    bridge.place_privacy_mask(
        x=380, y=300, width=300, height=180, label="Private Keys", layer_path=lp, made_by="actor:jibran"
    )
    bridge.handle_board_game(
        action="new",
        game_type="tic-tac-toe",
        human_actor="actor:jibran",
        ai_actor="actor:ai-player",
        layer_path=lp,
        x=720,
        y=300,
    )

    # Enable low-vision zoom & dyslexia read-aloud highlighting
    bridge.set_low_vision_mode(zoom=1.5, high_contrast=True, made_by="actor:jibran")
    bridge.update_read_aloud(item_id=note["id"], word_index=2, playing=True, dyslexia_font=True)

    with _ThreadedBridgeServer(bridge) as srv:
        probe_all = _obscura_eval(
            f"{srv.url}/",
            """JSON.stringify({
              actionPreview: Boolean(document.querySelector('[data-testid="action-preview-card"]')),
              safetyRefusal: Boolean(document.querySelector('[data-testid="safety-refusal-card"]')),
              refusalWords: document.querySelector('[data-testid="safety-refusal-words"]')?.textContent || '',
              killSwitch: Boolean(document.querySelector('[data-testid="kill-switch-card"]')),
              killBtn: Boolean(document.querySelector('[data-testid="kill-switch-btn"]')),
              privacyMask: Boolean(document.querySelector('[data-testid="privacy-mask-rect"]')),
              boardGame: Boolean(document.querySelector('[data-testid="board-game-card"]')),
              tttCells: document.querySelectorAll('[data-testid="ttt-board-grid"] [data-cell-index]').length,
              reasonBadge: document.querySelector('[data-testid="item-reason-badge"]')?.textContent || '',
              seenBadge: document.querySelector('[data-testid="item-seen-badge"]')?.textContent || '',
              lowVisionZoom: document.querySelector('.sl-root')?.getAttribute('data-low-vision-zoom') || '',
              highContrast: Boolean(document.querySelector('.sl-root.is-high-contrast')),
              readAloudActiveWord: document.querySelector('[data-testid="read-aloud-bar"] .sl-read-word.is-active')?.textContent || '',
              readAloudDyslexiaFont: Boolean(document.querySelector('[data-testid="read-aloud-bar"].is-dyslexia-font')),
              totalCards: document.querySelectorAll('.sl-item-card').length,
            })""",
            wait_s=4,
        )
        assert probe_all["actionPreview"] is True
        assert probe_all["safetyRefusal"] is True
        assert "external push blocked by policy" in probe_all["refusalWords"]
        assert probe_all["killSwitch"] is True and probe_all["killBtn"] is True
        assert probe_all["privacyMask"] is True
        assert probe_all["boardGame"] is True and probe_all["tttCells"] == 9
        assert "top release blocker" in probe_all["reasonBadge"]
        assert "actor:jibran" in probe_all["seenBadge"] and "actor:ai-lead" in probe_all["seenBadge"]
        assert probe_all["lowVisionZoom"] == "1.5" and probe_all["highContrast"] is True
        assert probe_all["readAloudActiveWord"] == "on" and probe_all["readAloudDyslexiaFont"] is True
        assert probe_all["totalCards"] >= 6

        # Now enable ADHD Single-Focus mode and verify ONLY 1 card stays visible while the rest are hidden!
        bridge.set_single_focus(enabled=True, item_id=note["id"], layer_path=lp)
        probe_focus = _obscura_eval(
            f"{srv.url}/",
            """JSON.stringify({
              singleFocusActive: document.querySelector('.sl-root')?.getAttribute('data-single-focus-active') || '',
              focusHudVisible: document.querySelector('[data-testid="single-focus-hud"]')?.style?.display !== 'none',
              visibleCards: document.querySelectorAll('.sl-item-card:not(.is-single-focus-hidden)').length,
              hiddenCards: document.querySelectorAll('.sl-item-card.is-single-focus-hidden').length,
              targetId: document.querySelector('.sl-item-card.is-single-focus-target')?.getAttribute('data-item-id') || '',
            })""",
            wait_s=4,
        )
        assert probe_focus["singleFocusActive"] == "true"
        assert probe_focus["focusHudVisible"] is True
        assert probe_focus["visibleCards"] == 1
        assert probe_focus["hiddenCards"] >= 5
        assert probe_focus["targetId"] == note["id"]
