"""End-to-end Obscura + pytest proof for Screen Layer Batch 4:
6 High-Leverage Vertical Flows & E2E Proofs.

Covers 6 Screen Layer Realization Ledger rows:
- ledger:item:089 — Window/web-page element-anchored AI explanation notes tracking live moves & scrolls
- ledger:use:016  — UI debugging: AI circles broken pixel -> attention_regions bbox/crop + side_card_anchor + DecisionCard
- ledger:use:011  — 3 AIs building in parallel on /ai/alpha, /ai/beta, /ai/gamma (independent opacity, solo, merge)
- ledger:use:012  — PR diff explained with arrows anchored to code lines (DiffCard + sticky notes + arrows)
- ledger:use:002  — 3 hook option cards picked by voice (`decision_respond(modality="voice")`)
- ledger:use:001  — Side-by-side contact-synced VideoCompare wrapping `compare-two-movements-side-by-side` + dual `make_video_frame_region` ink overlays
"""

from __future__ import annotations

import asyncio
import json
import re
import subprocess
import sys
import threading
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT / "src") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "src"))

from xdive.server.screen_layer_bridge import ScreenLayerBridge, parse_unified_diff  # noqa: E402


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


def _post_json(url: str, payload: dict) -> dict:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8"))


def test_ledger_item_089_window_anchored_notes_track_live_move_and_scroll(tmp_path: Path) -> None:
    """ledger:item:089 — Notes anchored to browser window elements follow live window moves & page scrolls."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)

    # Verify Swift bridge encoder exists and emits syncWindowBounds
    swift_src = (REPO_ROOT / "app" / "Sources" / "XdiveClient" / "UI" / "ScreenLayerHostController.swift").read_text(
        encoding="utf-8"
    )
    assert "scriptForWindowAnchorMove" in swift_src
    assert "syncWindowBounds" in swift_src

    anchor_res = bridge.anchor_note_to_window_element(
        window_id="browser:dia:win-42",
        window_frame={"x": 100, "y": 80, "width": 1000, "height": 800},
        element={
            "id": "cta-pricing",
            "role": "AXButton",
            "title": "Start Trial",
            "rect": {"x": 300, "y": 240, "width": 240, "height": 130},
        },
        note_text="This button opens the annual checkout modal with zero trial card gate.",
        actor="actor:ai-explainer",
    )
    assert anchor_res["ok"] is True
    note_id = anchor_res["item"]["id"]
    assert anchor_res["item"]["x"] == 300.0
    assert anchor_res["item"]["y"] == 240.0

    with _ThreadedBridgeServer(bridge) as srv:
        # Move browser window +200px right, +100px down, and scroll page down 40px
        move_res = _post_json(
            f"{srv.url}/api/window-anchors/move",
            {
                "window_id": "browser:dia:win-42",
                "window_frame": {"x": 300, "y": 180, "width": 1000, "height": 800},
                "scroll_dx": 0,
                "scroll_dy": 40,
            },
        )
        assert move_res["ok"] is True
        assert move_res["moved_count"] == 1
        moved_item = bridge.board_store.get(note_id)
        assert moved_item["x"] == 500.0
        assert moved_item["y"] == 300.0  # 240 + 100 window move - 40 scroll

        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            f"""(() => {{
              const b = window.xdiveLayerBridge;
              const before = b.getState().items.find(i => i.id === {json.dumps(note_id)});
              const moved = b.syncWindowBounds('browser:dia:win-42', {{ x: 400, y: 200, width: 1000, height: 800 }}, 0, 20);
              const after = b.getState().items.find(i => i.id === {json.dumps(note_id)});
              return JSON.stringify({{ beforeX: before?.x, beforeY: before?.y, moved, afterX: after?.x, afterY: after?.y }});
            }})()""",
        )
        assert dom["beforeX"] == 500.0
        assert dom["beforeY"] == 300.0
        assert dom["moved"] == 1
        assert dom["afterX"] == 600.0
        assert dom["afterY"] == 340.0


def test_ledger_use_016_ui_debug_circle_broken_pixel_e2e(tmp_path: Path) -> None:
    """ledger:use:016 — AI circles broken pixel -> bbox/crop + side_card_anchor + DecisionCard fix prompt."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        res = _post_json(
            f"{srv.url}/api/flows/debug-circle",
            {
                "cx": 420,
                "cy": 260,
                "radius": 24,
                "defect_title": "Clipped Checkout Border",
                "defect_summary": "2px horizontal overflow on checkout CTA pill.",
                "fix_prompt": "Set box-sizing: border-box and align padding to 8px token.",
            },
        )
        assert res["ok"] is True
        assert res["region"]["kind"] == "circle"
        assert res["region"]["crop_box"]["width"] > res["region"]["bbox"]["width"]
        assert res["region"]["side_card_anchor"]["x"] >= res["region"]["bbox"]["x"] + res["region"]["bbox"]["width"]

        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            """(() => {
              const marks = document.querySelectorAll('svg.sl-marks-svg g[data-mark-ref]').length;
              const decCard = document.querySelector('[data-a2ui-component="DecisionCard"]');
              const text = decCard ? decCard.textContent || '' : '';
              return JSON.stringify({ marks, hasDecisionCard: Boolean(decCard), text });
            })()""",
        )
        assert dom["marks"] >= 1
        assert dom["hasDecisionCard"] is True
        assert "Clipped Checkout Border" in dom["text"]
        assert "Apply CSS Fix" in dom["text"]


def test_ledger_use_011_three_ais_building_in_parallel_obscura(tmp_path: Path) -> None:
    """ledger:use:011 — 3 concurrent AI actors on /ai/alpha, /ai/beta, /ai/gamma with opacity, solo, and merge."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    ai_specs = [
        ("actor:alpha", "/ai/alpha", "Alpha", 40, 40, "Alpha builds API schema"),
        ("actor:beta", "/ai/beta", "Beta", 380, 40, "Beta builds React view"),
        ("actor:gamma", "/ai/gamma", "Gamma", 720, 40, "Gamma writes E2E tests"),
    ]
    for actor, path, name, x, y, text in ai_specs:
        bridge._ensure_layer(path, made_by=actor, name=name)
        bridge._put_board_item(
            {
                "kind": "sticky-note",
                "title": f"{name} Build Card",
                "x": x,
                "y": y,
                "layer_path": path,
                "made_by": actor,
                "data": {"title": f"{name} Build Card", "content": text, "author": actor},
            }
        )
        bridge.apply_mark_payload(
            {
                "operation": {
                    "id": f"mark:{name.lower()}:1",
                    "target": {"address": "screen:primary"},
                    "tool_ref": "tool:draw",
                    "style_ref": "style:primary-line",
                    "made_by": actor,
                    "layer_path": path,
                    "body": {
                        "coordinate_sets": [
                            {
                                "id": "s0",
                                "refs": [f"ref:{name.lower()}:1"],
                                "points": [{"values": [x, y + 200]}, {"values": [x + 120, y + 230]}],
                            }
                        ]
                    },
                }
            }
        )

    with _ThreadedBridgeServer(bridge) as srv:
        dom = _obscura_eval(
            f"{srv.url}/?interactive=1&hud=1",
            """(() => {
              const b = window.xdiveLayerBridge;
              b.setLayerOpacity('/ai/alpha', 0.4);
              b.setLayerOpacity('/ai/beta', 0.8);
              b.setLayerOpacity('/ai/gamma', 1.0);
              const opAlpha = b.getState().layers.find(l => l.path === '/ai/alpha')?.opacity;
              const opBeta = b.getState().layers.find(l => l.path === '/ai/beta')?.opacity;

              // Solo /ai/beta -> only Beta card visible
              b.setState({ soloLayerPath: '/ai/beta' });
              const soloVisible = [...document.querySelectorAll('.sl-item-card')].map(el => el.dataset.layerPath);

              // View all -> all 3 AI cards visible
              b.viewAllLayers();
              const allVisibleCount = document.querySelectorAll('.sl-item-card').length;

              // Merge all 3 AI layers while preserving original made_by provenance on every item & mark
              b.selectLayers(['/ai/alpha', '/ai/beta', '/ai/gamma']);
              const merged = b.mergeSelectedLayers('Parallel Build Merged');
              const stateAfter = b.getState();
              const itemMakers = [...new Set(stateAfter.items.map(i => i.made_by))].sort();
              const markMakers = [...new Set(stateAfter.operations.map(o => o.madeBy).filter(Boolean))].sort();
              return JSON.stringify({
                opAlpha,
                opBeta,
                soloVisible,
                allVisibleCount,
                mergedFrom: merged?.merged_from_layers || [],
                itemMakers,
                markMakers,
              });
            })()""",
        )
        assert dom["opAlpha"] == 0.4
        assert dom["opBeta"] == 0.8
        assert dom["allVisibleCount"] >= 3
        assert sorted(dom["mergedFrom"]) == ["/ai/alpha", "/ai/beta", "/ai/gamma"]
        assert dom["itemMakers"] == ["actor:alpha", "actor:beta", "actor:gamma"]
        assert dom["markMakers"] == ["actor:alpha", "actor:beta", "actor:gamma"]


def test_ledger_use_012_pr_diff_explained_with_arrows_obscura(tmp_path: Path) -> None:
    """ledger:use:012 — Unified PR diff parsed into DiffCard + explanation notes + anchored line arrows."""
    sample_diff = """diff --git a/src/auth.py b/src/auth.py
--- a/src/auth.py
+++ b/src/auth.py
@@ -10,4 +10,5 @@ def verify_token(token):
     if not token:
         return False
-    return token == EXPECTED
+    return hmac.compare_digest(token, EXPECTED)
+    # Constant-time comparison prevents timing oracle
"""
    parsed = parse_unified_diff(sample_diff)
    assert len(parsed) == 1
    assert parsed[0]["filename"] == "src/auth.py"
    assert "hmac.compare_digest" in parsed[0]["after"]

    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        res = _post_json(
            f"{srv.url}/api/flows/pr-diff-explain",
            {
                "diff": sample_diff,
                "title": "Security Review",
                "annotations": [
                    {"line": 3, "text": "Replaces naive == with constant-time hmac.compare_digest."},
                    {"line": 4, "text": "Documents timing-attack mitigation inline."},
                ],
            },
        )
        assert res["ok"] is True
        assert len(res["note_items"]) == 2
        assert len(res["arrow_ops"]) == 2
        assert len(res["links"]) == 2

        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            """(() => {
              const diffCard = document.querySelector('[data-a2ui-component="DiffCard"]');
              const notes = document.querySelectorAll('[data-a2ui-component="StickyNote"]').length;
              const arrows = document.querySelectorAll('svg.sl-marks-svg g[data-mark-ref]').length;
              return JSON.stringify({
                hasDiffCard: Boolean(diffCard),
                diffText: diffCard ? diffCard.textContent || '' : '',
                notes,
                arrows,
              });
            })()""",
        )
        assert dom["hasDiffCard"] is True
        assert "src/auth.py" in dom["diffText"]
        assert "hmac.compare_digest" in dom["diffText"]
        assert dom["notes"] == 2
        assert dom["arrows"] == 2


def test_ledger_use_002_hook_options_as_cards_picked_by_voice_obscura(tmp_path: Path) -> None:
    """ledger:use:002 — 3 hook option cards + DecisionCard picked by voice (`modality='voice'`)."""
    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        placed = _post_json(
            f"{srv.url}/api/flows/hook-options",
            {
                "video_title": "Screen Layer Launch",
                "hooks": [
                    {"id": "hook-1", "label": "Speed Shock", "text": "Watch 3 AIs debug a live page in 4 seconds."},
                    {
                        "id": "hook-2",
                        "label": "Federer Split",
                        "text": "I put Federer's forehand on top of mine at exact contact.",
                    },
                    {
                        "id": "hook-3",
                        "label": "Zero Clutter",
                        "text": "Why your AI workspace hides everything you aren't talking about.",
                    },
                ],
            },
        )
        assert placed["ok"] is True
        assert len(placed["cards"]) == 3
        dec_id = placed["decision"]["decision_id"]

        picked = _post_json(
            f"{srv.url}/api/flows/hook-options/voice-pick",
            {
                "decision_id": dec_id,
                "spoken_text": "Let's go with option two, the Federer split hook",
                "actor": "actor:jibran",
            },
        )
        assert picked["ok"] is True
        assert picked["choice_id"] == "hook-2"
        assert picked["modality"] == "voice"
        assert picked["response"]["modality"] == "voice"
        assert picked["actor"] == "actor:jibran"

        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            """(() => {
              const hookCards = document.querySelectorAll('[data-a2ui-component="StickyNote"]').length;
              const decCard = document.querySelector('[data-a2ui-component="DecisionCard"]');
              return JSON.stringify({
                hookCards,
                hasDecisionCard: Boolean(decCard),
                decText: decCard ? decCard.textContent || '' : '',
              });
            })()""",
        )
        assert dom["hookCards"] == 3
        assert dom["hasDecisionCard"] is True
        assert "Federer Split" in dom["decText"]


def test_ledger_use_001_video_compare_contact_sync_and_dual_ink_obscura(tmp_path: Path) -> None:
    """ledger:use:001 — VideoCompare kind wraps compare-two-movements-side-by-side contact offset + dual ink overlay."""
    # Verify zero raw hex/rgba token compliance after adding VideoCompare
    src_css = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "screen-layer-host.css").read_text(
        encoding="utf-8"
    )
    assert not re.search(r"#[0-9a-fA-F]{3,8}\b", src_css), "Raw hex found in screen-layer-host.css"
    assert not re.search(r"\brgba?\(", src_css), "Raw rgb/rgba found in screen-layer-host.css"
    src_tsx = (REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host" / "a2ui-catalog.tsx").read_text(
        encoding="utf-8"
    )
    assert not re.search(r"#[0-9a-fA-F]{6}\b", src_tsx), "Raw hex found in a2ui-catalog.tsx"
    assert not re.search(r"\brgba?\(", src_tsx), "Raw rgb/rgba found in a2ui-catalog.tsx"

    bridge = ScreenLayerBridge(data_dir=tmp_path / "sl", port=0, write_url_file=False)
    with _ThreadedBridgeServer(bridge) as srv:
        res = _post_json(
            f"{srv.url}/api/flows/video-compare",
            {
                "title": "Federer vs Jibran Forehand Contact",
                "fps": 60,
                "left": {
                    "label": "Federer",
                    "contactSeconds": 1.45,
                    "mediaId": "clip:federer",
                    "annotationLabel": "Racquet face",
                },
                "right": {
                    "label": "Jibran",
                    "contactSeconds": 2.10,
                    "mediaId": "clip:jibran",
                    "annotationLabel": "Wrist lag",
                },
            },
        )
        assert res["ok"] is True
        assert res["left_region"]["space"] == "video_frame"
        assert res["right_region"]["space"] == "video_frame"
        assert res["left_region"]["time_ms"] == 1450.0
        assert res["right_region"]["time_ms"] == 2100.0
        assert res["left_region"]["frame_index"] == 87
        assert res["right_region"]["frame_index"] == 126

        dom = _obscura_eval(
            f"{srv.url}/?interactive=1",
            """(() => {
              const b = window.xdiveLayerBridge;
              const actions = [];
              b.onEvent((ev) => {
                if (ev.type === 'screen:action') actions.push(ev.payload);
              });
              const root = document.querySelector('[data-a2ui-component="VideoCompare"]');
              if (!root) return JSON.stringify({ missing: true });
              const leftPane = root.querySelector('[data-side-by-side-video="left"]');
              const rightPane = root.querySelector('[data-side-by-side-video="right"]');
              const leftInkBoxes = root.querySelectorAll('[data-video-ink-side="left"] rect.sl-a2ui-vc-ink-box').length;
              const rightInkBoxes = root.querySelectorAll('[data-video-ink-side="right"] rect.sl-a2ui-vc-ink-box').length;
              const playBtn = root.querySelector('[data-side-by-side-play]');
              const scrub = root.querySelector('[data-testid="video-compare-scrub"]');

              // Click left & right SVG ink overlays to draw new marks on BOTH clips + Play both
              const leftSvg = root.querySelector('[data-video-ink-side="left"]');
              const rightSvg = root.querySelector('[data-video-ink-side="right"]');
              leftSvg.dispatchEvent(new MouseEvent('click', { bubbles: true, clientX: 120, clientY: 80 }));
              rightSvg.dispatchEvent(new MouseEvent('click', { bubbles: true, clientX: 140, clientY: 90 }));
              playBtn.click();

              const markSides = actions
                .filter((a) => a.action === 'video-compare:mark')
                .map((a) => a.detail?.side);
              const played = actions.some((a) => a.action === 'video-compare:play');

              return JSON.stringify({
                leftStart: leftPane?.dataset.startS,
                rightStart: rightPane?.dataset.startS,
                leftSyncedTime: leftPane?.dataset.syncedTime,
                rightSyncedTime: rightPane?.dataset.syncedTime,
                leftInkBoxes,
                rightInkBoxes,
                markSides,
                played,
                hasPlayBtn: Boolean(playBtn),
                hasScrub: Boolean(scrub),
              });
            })()""",
        )
        assert dom["leftStart"] == "1.45"
        assert dom["rightStart"] == "2.1"
        assert dom["leftSyncedTime"] == "1.450"
        assert dom["rightSyncedTime"] == "2.100"
        assert dom["leftInkBoxes"] == 1
        assert dom["rightInkBoxes"] == 1
        assert dom["markSides"] == ["left", "right"]
        assert dom["played"] is True
        assert dom["hasPlayBtn"] is True
        assert dom["hasScrub"] is True
