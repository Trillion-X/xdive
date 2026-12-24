"""Plan 3 Task T3 verification suite:
- Zero Tailwind-indigo (#6366f1 / 99, 102, 241) and zero dark-blue slate slop
- Canonical tools/screen-look token inheritance (dark/light + setTheme + per-layer look_ref/accent)
- Byte-identical sync between tools/screens/show/built and app Resources/ScreenLayer
- Draggable viewport-clamped drawing toolbar + interactive item drag/resize + SVG mark select/move
- Per-layer live opacity slider, multi-select checkboxes, Merge Selected (preserving made_by), View All
- Compact Sessions / Replay drawer emitting session:save, session:list, session:replay
All live browser assertions run in headless Obscura (zero Playwright / Chromium).
"""

from __future__ import annotations

import http.server
import json
import re
import shutil
import socketserver
import subprocess
import threading
from pathlib import Path

import pytest


REPO_ROOT = Path(__file__).resolve().parents[1]
SCREENS_SRC = REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host"
SCREENS_BUILT = REPO_ROOT / "tools" / "screens" / "show" / "built"
APP_BUNDLE_RES = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "Resources" / "ScreenLayer"
SCREEN_LOOK_HELPER = REPO_ROOT / "tools" / "screen-look" / "read-data" / "overlay-look-tokens.js"

FORBIDDEN_PATTERNS = [
    re.compile(r"#6366f1", re.IGNORECASE),
    re.compile(r"99\s*,\s*102\s*,\s*241"),
    re.compile(r"22\s*,\s*26\s*,\s*36"),
    re.compile(r"18\s*,\s*21\s*,\s*30"),
    re.compile(r"#0f1117", re.IGNORECASE),
    re.compile(r"#171a23", re.IGNORECASE),
    re.compile(r"#222634", re.IGNORECASE),
]

REQUIRED_LOOK_TOKENS = [
    "--surface-panel",
    "--surface-elevated",
    "--text-primary",
    "--text-secondary",
    "--border-subtle",
    "--accent-primary",
    "--radius-panel",
    "--radius-control",
    "--font-sans",
    "--shadow-floating",
]

# GitHub's machines don't have the obscura browser; a Mac that has it runs these three.
needs_obscura = pytest.mark.skipif(shutil.which("obscura") is None, reason="needs the obscura browser on PATH")


def _run_obscura_eval(url_query: str, js_expr: str) -> dict:
    class _QuietHandler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=str(SCREENS_BUILT), **kwargs)

        def log_message(self, fmt, *args):
            pass

    wrapped_js = f"(() => {{ try {{ return ({js_expr}); }} catch (err) {{ return JSON.stringify({{ __error: String(err && err.stack || err) }}); }} }})()"
    with socketserver.TCPServer(("127.0.0.1", 0), _QuietHandler) as httpd:
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            proc = subprocess.run(
                [
                    "obscura",
                    "fetch",
                    "--allow-private-network",
                    "--wait",
                    "1",
                    f"http://127.0.0.1:{port}/screen-layer-host.html?{url_query}",
                    "--eval",
                    wrapped_js,
                ],
                capture_output=True,
                text=True,
                check=True,
                timeout=30,
            )
        finally:
            httpd.shutdown()

    raw = proc.stdout.strip()
    outer = json.loads(raw)
    if isinstance(outer, dict) and "evaluation" in outer:
        ev = outer["evaluation"]
        parsed = json.loads(ev) if isinstance(ev, str) else ev
    else:
        parsed = json.loads(outer) if isinstance(outer, str) else outer
    assert isinstance(parsed, dict) and "__error" not in parsed, f"Obscura JS error: {parsed} (stderr={proc.stderr})"
    return parsed


def test_zero_indigo_and_slate_across_all_overlay_assets() -> None:
    targets = [
        *SCREENS_SRC.glob("*"),
        *SCREENS_BUILT.glob("*"),
        *APP_BUNDLE_RES.glob("*"),
        SCREEN_LOOK_HELPER,
    ]
    assert len(targets) >= 10
    for path in targets:
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")
        for pat in FORBIDDEN_PATTERNS:
            assert not pat.search(text), f"Forbidden off-brand color {pat.pattern!r} found in {path}"


def test_screen_look_helper_is_generic_and_enforces_colour_ladder() -> None:
    helper_text = SCREEN_LOOK_HELPER.read_text(encoding="utf-8")
    assert "xdive" not in helper_text.lower(), "tools/screen-look must remain 100% generic (zero xdive taint)"

    node_script = f"""
    import({json.dumps(str(SCREEN_LOOK_HELPER))}).then((m) => {{
      const dark = m.resolveOverlayLookTokens('trillion-black');
      const light = m.resolveOverlayLookTokens('trillion-light');
      const degraded = m.validateLookColour('red; background: url(evil)', '#ff1d1d');
      const layerOv = m.resolveLayerLookOverrides({{ look_ref: 'custom', accent: '#16865c' }}, dark);
      console.log(JSON.stringify({{
        darkScheme: dark.scheme,
        darkAccent: dark.palette['--accent-primary'],
        darkButtonBg: dark.palette['--button-primary-bg'],
        lightScheme: light.scheme,
        lightSurface: light.palette['--surface-panel'],
        lightText: light.palette['--text-primary'],
        degraded,
        layerAccent: layerOv?.vars?.['--accent-primary'],
        hasAllDarkTokens: {json.dumps(REQUIRED_LOOK_TOKENS)}.every((k) => Boolean(dark.palette[k])),
        hasAllLightTokens: {json.dumps(REQUIRED_LOOK_TOKENS)}.every((k) => Boolean(light.palette[k])),
      }}));
    }});
    """
    proc = subprocess.run(["node", "-e", node_script], capture_output=True, text=True, check=True)
    res = json.loads(proc.stdout.strip())
    assert res["darkScheme"] == "dark"
    assert res["darkAccent"] == "#ff1d1d"
    assert res["darkButtonBg"] == "#ff1d1d"
    assert res["lightScheme"] == "light"
    assert res["lightText"] == "#191919"
    assert res["degraded"] == "#ff1d1d"
    assert res["layerAccent"] == "#16865c"
    assert res["hasAllDarkTokens"] is True
    assert res["hasAllLightTokens"] is True


def test_built_css_defines_canonical_tokens_and_resources_are_synced() -> None:
    src_css = (SCREENS_SRC / "screen-layer-host.css").read_text(encoding="utf-8")
    built_css = (SCREENS_BUILT / "screen-layer-host.css").read_text(encoding="utf-8")

    # Source component stylesheet must have zero hex/rgba literals and zero text-transform: uppercase.
    # Stickers, their captions and the shade under a dropped file sit on the person's own pictures or
    # screen, so theirs do not follow the look.
    src_css = re.sub(r"(?m)^[^{}\n]*\.(?:sl-sticker|sl-meme|sl-root\.is-file-drop)[^{}]*\{[^}]*\}", "", src_css)
    assert not re.search(r"#[0-9a-fA-F]{3,8}\b", src_css), "Raw hex literal found in source screen-layer-host.css"
    assert not re.search(r"\brgba?\(", src_css), "Raw rgb/rgba literal found in source screen-layer-host.css"
    assert "text-transform: uppercase" not in src_css

    # Built stylesheet carries generated dark + light screen-look custom properties.
    assert "@media (prefers-color-scheme: light)" in built_css
    assert ':root[data-look-scheme="light"]' in built_css
    assert ':root[data-look-scheme="dark"]' in built_css
    for token in REQUIRED_LOOK_TOKENS:
        assert f"{token}:" in built_css, f"Missing generated screen-look token {token} in built CSS"

    # Bundled Resources/ScreenLayer copies match tools/screens/show/built 100%.
    for filename in ("screen-layer-host.css", "screen-layer-host.js", "screen-layer-host.html"):
        assert (APP_BUNDLE_RES / filename).read_bytes() == (SCREENS_BUILT / filename).read_bytes(), (
            f"Bundled Resources/ScreenLayer/{filename} is out of sync with tools/screens/show/built/{filename}"
        )


@needs_obscura
def test_live_set_theme_and_per_layer_look_ref_in_obscura() -> None:
    js = """
    (() => {
      const b = window.xdiveLayerBridge;
      b.setInteractive(true);
      const initialAccent = getComputedStyle(document.documentElement).getPropertyValue('--accent-primary').trim();
      const initialScheme = document.documentElement.dataset.lookScheme;

      b.setTheme('trillion-light');
      const lightScheme = document.documentElement.dataset.lookScheme;
      const lightText = getComputedStyle(document.documentElement).getPropertyValue('--text-primary').trim();

      b.registerLook('studio-emerald', { mode: 'dark', accent: '#16865c' });
      b.setTheme('trillion-black');
      b.setLayers([
        { path: '/workspace/default', name: 'Base', made_by: 'actor:jibran', visible: true, opacity: 1 },
        { path: '/workspace/custom', name: 'Emerald', made_by: 'actor:claude', visible: true, opacity: 1, look_ref: 'studio-emerald' },
      ]);
      b.putItem({ id: 'i-custom', kind: 'note', title: 'Custom Look Card', layer_path: '/workspace/custom', x: 80, y: 80, width: 240, height: 140, data: { text: 'ok' } });
      const card = document.querySelector('[data-item-id="i-custom"]');
      return JSON.stringify({
        initialAccent,
        initialScheme,
        lightScheme,
        lightText,
        cardLookRef: card?.dataset?.lookRef || null,
        cardAccent: card?.style?.getPropertyValue('--accent-primary')?.trim() || null,
        rootAccent: getComputedStyle(document.documentElement).getPropertyValue('--accent-primary').trim(),
      });
    })()
    """
    res = _run_obscura_eval("offline=1&interactive=1&theme=dark", js)
    assert res["initialScheme"] == "dark"
    assert res["initialAccent"] == "#ff1d1d"
    assert res["lightScheme"] == "light"
    assert res["lightText"] == "#191919"
    assert res["cardLookRef"] == "studio-emerald"
    assert res["cardAccent"] == "#16865c"
    assert res["rootAccent"] == "#ff1d1d"


@needs_obscura
def test_draggable_toolbar_item_move_resize_and_mark_select_move_in_obscura() -> None:
    js = """
    (() => {
      const b = window.xdiveLayerBridge;
      const events = [];
      b.onEvent((ev) => events.push(ev));
      b.setInteractive(true);

      const mkPtr = (type, init) => {
        const ev = new PointerEvent(type, { bubbles: true, cancelable: true, ...init });
        for (const k of ['button', 'pointerId', 'clientX', 'clientY']) {
          if (k in init && ev[k] !== init[k]) {
            Object.defineProperty(ev, k, { value: init[k], configurable: true });
          }
        }
        return ev;
      };

      // 1. Drag toolbar via grip handle & verify floating coordinates + viewport clamp
      const handle = document.querySelector('[data-testid="toolbar-drag-handle"]');
      const rect = handle.getBoundingClientRect();
      handle.dispatchEvent(mkPtr('pointerdown', { button: 0, pointerId: 1, clientX: rect.left + 4, clientY: rect.top + 4 }));
      window.dispatchEvent(mkPtr('pointermove', { pointerId: 1, clientX: rect.left + 120, clientY: rect.top - 180 }));
      window.dispatchEvent(mkPtr('pointerup', { pointerId: 1, clientX: rect.left + 120, clientY: rect.top - 180 }));
      const afterDrag = b.getState();

      // Extreme drag out of bounds should clamp cleanly inside viewport
      handle.dispatchEvent(mkPtr('pointerdown', { button: 0, pointerId: 2, clientX: 200, clientY: 200 }));
      window.dispatchEvent(mkPtr('pointermove', { pointerId: 2, clientX: 99999, clientY: -9999 }));
      window.dispatchEvent(mkPtr('pointerup', { pointerId: 2, clientX: 99999, clientY: -9999 }));
      const afterClamp = b.getState();

      // 2. Drag placed item header & resize handle
      b.putItem({ id: 'card-move', kind: 'note', title: 'Movable', x: 100, y: 120, width: 260, height: 150, data: { text: 'drag me' } });
      const header = document.querySelector('[data-item-id="card-move"] .sl-item-header');
      header.dispatchEvent(mkPtr('pointerdown', { button: 0, pointerId: 3, clientX: 150, clientY: 130 }));
      window.dispatchEvent(mkPtr('pointermove', { pointerId: 3, clientX: 240, clientY: 210 }));
      window.dispatchEvent(mkPtr('pointerup', { pointerId: 3, clientX: 240, clientY: 210 }));

      const resizer = document.querySelector('[data-item-id="card-move"] [data-testid="item-resize-handle"]');
      resizer.dispatchEvent(mkPtr('pointerdown', { button: 0, pointerId: 4, clientX: 360, clientY: 270 }));
      window.dispatchEvent(mkPtr('pointermove', { pointerId: 4, clientX: 460, clientY: 350 }));
      window.dispatchEvent(mkPtr('pointerup', { pointerId: 4, clientX: 460, clientY: 350 }));
      const movedCard = b.getState().items.find((i) => i.id === 'card-move');

      // 3. Drawn SVG mark select & drag with Select/Move tool
      b.pushOperation({ id: 'op-line', kind: 'line', points: [[300, 300], [450, 300]], color: '#ff1d1d' });
      const selectBtn = document.querySelector('[data-tool-id="tool:select-move"]');
      selectBtn.click();
      const vp = document.querySelector('[data-testid="screen-layer-viewport"]');
      vp.dispatchEvent(mkPtr('pointerdown', { button: 0, pointerId: 5, clientX: 350, clientY: 300 }));
      vp.dispatchEvent(mkPtr('pointermove', { pointerId: 5, clientX: 410, clientY: 340 }));
      vp.dispatchEvent(mkPtr('pointerup', { pointerId: 5, clientX: 410, clientY: 340 }));
      const opsAfterMove = b.getState().operations;
      const moveOp = opsAfterMove.find((o) => o.toolRef === 'tool:select-move');

      return JSON.stringify({
        toolbarDock: afterDrag.toolbarDock,
        toolbarPos: afterDrag.toolbarPosition,
        clampedPos: afterClamp.toolbarPosition,
        innerWidth: window.innerWidth,
        innerHeight: window.innerHeight,
        movedCard: { x: movedCard.x, y: movedCard.y, width: movedCard.width, height: movedCard.height },
        hasToolbarMoveEvent: events.some((e) => e.type === 'toolbar:move'),
        hasItemMoveEvent: events.some((e) => e.type === 'item:move'),
        hasItemResizeEvent: events.some((e) => e.type === 'item:resize'),
        hasMarkMoveOp: Boolean(moveOp),
      });
    })()
    """
    res = _run_obscura_eval("offline=1&interactive=1&theme=dark", js)
    assert res["toolbarDock"] == "floating"
    assert res["toolbarPos"] is not None
    assert 8 <= res["clampedPos"]["x"] <= res["innerWidth"] - 8
    assert 8 <= res["clampedPos"]["y"] <= res["innerHeight"] - 8
    assert res["movedCard"] == {"x": 190, "y": 200, "width": 360, "height": 230}
    assert res["hasToolbarMoveEvent"] is True
    assert res["hasItemMoveEvent"] is True
    assert res["hasItemResizeEvent"] is True
    assert res["hasMarkMoveOp"] is True


@needs_obscura
def test_layer_algebra_opacity_multiselect_merge_view_all_and_session_replay_in_obscura() -> None:
    js = """
    (() => {
      const b = window.xdiveLayerBridge;
      const events = [];
      b.onEvent((ev) => events.push(ev));
      b.setInteractive(true);
      b.setLayers([
        { path: '/workspace/a', name: 'Layer A', made_by: 'actor:jibran', visible: true, opacity: 1 },
        { path: '/workspace/b', name: 'Layer B', made_by: 'actor:claude', visible: true, opacity: 1 },
        { path: '/workspace/c', name: 'Layer C', made_by: 'actor:maya', visible: false, opacity: 0 },
      ]);
      b.pushOperation({ id: 'op-a', kind: 'line', points: [[40, 40], [180, 40]], layer_path: '/workspace/a', made_by: 'actor:jibran' });
      b.pushOperation({ id: 'op-b', kind: 'line', points: [[40, 90], [180, 90]], layer_path: '/workspace/b', made_by: 'actor:claude' });
      b.putItem({ id: 'item-b', kind: 'note', title: 'From B', layer_path: '/workspace/b', made_by: 'actor:claude', x: 50, y: 120, width: 220, height: 120, data: { text: 'hello' } });
      b.setState({ layersHudOpen: true });

      // 1. Live opacity slider on Layer B -> 40%
      const sliderB = document.querySelector('[data-testid="layer-opacity-slider"][data-layer-path="/workspace/b"]');
      sliderB.value = '40';
      sliderB.dispatchEvent(new Event('input', { bubbles: true }));
      sliderB.dispatchEvent(new Event('change', { bubbles: true }));
      const cardBOpacity = document.querySelector('[data-item-id="item-b"]')?.style?.opacity;
      const markBOpacity = document.querySelector('g[data-layer-path="/workspace/b"]')?.getAttribute('opacity');

      // 2. Solo Layer A, then click View All -> restores Layer C visibility & clears solo!
      document.querySelector('[data-testid="layer-solo-btn"][data-layer-path="/workspace/a"]').click();
      const soloBeforeViewAll = b.getState().soloLayerPath;
      document.querySelector('[data-testid="layers-view-all"]').click();
      const stateAfterViewAll = b.getState();

      // 3. Multi-select checkboxes for Layer A + Layer B -> Merge Selected (preserves made_by!)
      const checkA = document.querySelector('[data-testid="layer-select-checkbox"][data-layer-path="/workspace/a"]');
      const checkB = document.querySelector('[data-testid="layer-select-checkbox"][data-layer-path="/workspace/b"]');
      checkA.checked = true;
      checkA.dispatchEvent(new Event('change', { bubbles: true }));
      checkB.checked = true;
      checkB.dispatchEvent(new Event('change', { bubbles: true }));
      const mergeBtn = document.querySelector('[data-testid="layers-merge-selected"]');
      const mergeDisabledBeforeClick = mergeBtn.disabled;
      mergeBtn.click();
      const stateAfterMerge = b.getState();
      const mergedItemB = stateAfterMerge.items.find((i) => i.id === 'item-b');
      const mergedOpB = stateAfterMerge.operations.find((o) => o.id === 'op-b');
      const mergedTargetLayer = stateAfterMerge.layers.find((l) => l.path === '/workspace/a');

      // 4. Open Sessions drawer -> Save session, Refresh (session:list), and Scrub Replay (session:replay)
      document.querySelector('[data-testid="sessions-toggle"]').click();
      const nameInput = document.querySelector('[data-testid="session-name-input"]');
      nameInput.value = 'Sprint Review';
      document.querySelector('[data-testid="session-save-btn"]').click();
      document.querySelector('[data-testid="session-list-btn"]').click();
      const scrubber = document.querySelector('[data-testid="session-replay-scrubber"]');
      scrubber.value = '50';
      scrubber.dispatchEvent(new Event('input', { bubbles: true }));
      const replayMarksCount = document.querySelectorAll('g[data-mark-ref]').length;

      return JSON.stringify({
        cardBOpacity,
        markBOpacity,
        soloBeforeViewAll,
        soloAfterViewAll: stateAfterViewAll.soloLayerPath,
        allVisibleAfterViewAll: stateAfterViewAll.layers.every((l) => l.visible && l.opacity > 0),
        mergeDisabledBeforeClick,
        layerCountAfterMerge: stateAfterMerge.layers.length,
        mergedFromLayers: mergedTargetLayer?.merged_from_layers || [],
        mergedItemBLayer: mergedItemB?.layer_path,
        mergedItemBMadeBy: mergedItemB?.made_by,
        mergedOpBLayer: mergedOpB?.layerPath,
        mergedOpBMadeBy: mergedOpB?.madeBy,
        replayMarksCount,
        eventTypes: [...new Set(events.map((e) => e.type))],
      });
    })()
    """
    res = _run_obscura_eval("offline=1&interactive=1&theme=dark", js)
    assert res["cardBOpacity"] == "0.4"
    assert res["markBOpacity"] == "0.4"
    assert res["soloBeforeViewAll"] == "/workspace/a"
    assert res["soloAfterViewAll"] is None
    assert res["allVisibleAfterViewAll"] is True
    assert res["mergeDisabledBeforeClick"] is False
    assert res["layerCountAfterMerge"] == 2
    assert res["mergedFromLayers"] == ["/workspace/a", "/workspace/b"]
    assert res["mergedItemBLayer"] == "/workspace/a"
    assert res["mergedItemBMadeBy"] == "actor:claude"
    assert res["mergedOpBLayer"] == "/workspace/a"
    assert res["mergedOpBMadeBy"] == "actor:claude"
    assert res["replayMarksCount"] == 1
    for expected_ev in (
        "layer:opacity",
        "layer:view_all",
        "layer:select",
        "layer:merge",
        "session:save",
        "session:list",
        "session:replay",
    ):
        assert expected_ev in res["eventTypes"], f"Expected bridge event {expected_ev!r} in {res['eventTypes']}"
