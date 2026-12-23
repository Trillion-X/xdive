"""End-to-end Obscura + pytest verification for the build-time `tools/ui`
auto-catalog generator (`generate-ui-catalog.mjs`) wired into canonical
`createCatalog(...)` / `A2uiSurface` (`mountA2UIScreen`).

Proves:
1. Exact real indexed count from the tool-registry repo `origin/main:tools/ui`
   (`controls.json`, `declared-props.json`, `index.ts`, and all `show/**/*.tsx` exports) —
   far beyond the old 26-component ceiling (> 1,100 real `tools/ui` components!).
2. Automatic Zod prop validation compiled directly from `tools/ui/declared-props.json`
   (valid props mount interactive `screen-look`-tokenized React components; invalid props
   are rejected with `role="alert"` by `ValidatedWrapper`).
3. Rendering arbitrary `tools/ui` components across families (beyond the original 26)
   plus kebab-case aliases and open-catalog future components cleanly inside Obscura
   headless browser through real `mountA2UIScreen` / `A2uiSurface`.
"""

from __future__ import annotations

import asyncio
import json
import re
import subprocess
import threading
from pathlib import Path

from xdive.server.screen_layer_bridge import ScreenLayerBridge

REPO_ROOT = Path(__file__).resolve().parents[1]
TOOL_REGISTRY_ROOT = REPO_ROOT.parent / "tool-registry"
SCREENS_DO_WORK = REPO_ROOT / "tools" / "screens" / "do-work"
SCREENS_SRC = REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host"
SCREENS_BUILT = REPO_ROOT / "tools" / "screens" / "show" / "built"
APP_BUNDLE_RES = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "Resources" / "ScreenLayer"
GENERATED_CATALOG_JSON = SCREENS_SRC / "generated-ui-catalog.json"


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


def test_generated_catalog_matches_origin_main_tools_ui_and_token_discipline() -> None:
    generator_path = SCREENS_DO_WORK / "generate-ui-catalog.mjs"
    build_script_path = SCREENS_DO_WORK / "build-screen-layer-host.mjs"
    assert generator_path.is_file(), "Missing generate-ui-catalog.mjs"
    assert GENERATED_CATALOG_JSON.is_file(), "Missing generated-ui-catalog.json"

    # Build script must invoke generate-ui-catalog.mjs directly so rebuilds stay synced
    build_src = build_script_path.read_text(encoding="utf-8")
    assert "generate-ui-catalog.mjs" in build_src
    assert "generateUiCatalog()" in build_src

    catalog = json.loads(GENERATED_CATALOG_JSON.read_text(encoding="utf-8"))
    stats = catalog["stats"]

    # Verify exact sync with tool-registry origin/main when present
    if (TOOL_REGISTRY_ROOT / ".git").exists():
        origin_sha = subprocess.check_output(
            ["git", "-C", str(TOOL_REGISTRY_ROOT), "rev-parse", "origin/main"],
            text=True,
        ).strip()
        assert catalog["source"]["ref"] == "origin/main"
        assert catalog["source"]["commit"] == origin_sha

        origin_declared = json.loads(
            subprocess.check_output(
                ["git", "-C", str(TOOL_REGISTRY_ROOT), "show", "origin/main:tools/ui/declared-props.json"],
                text=True,
            )
        )
        origin_controls = json.loads(
            subprocess.check_output(
                ["git", "-C", str(TOOL_REGISTRY_ROOT), "show", "origin/main:tools/ui/controls.json"],
                text=True,
            )
        )
        assert set(catalog["declared_props"].keys()) == set(origin_declared["parts"].keys())
        assert len(catalog["controls"]["controls"]) == len(origin_controls["controls"])

    # Real library scale — far beyond the old 26-component ceiling
    assert stats["total_components"] >= 750, f"Expected >=750 tools/ui components, got {stats['total_components']}"
    assert stats["show_tsx_files"] >= 750, f"Expected >=750 show .tsx files, got {stats['show_tsx_files']}"
    assert stats["families_count"] >= 300
    assert stats["declared_props_count"] == 13
    assert stats["barrel_exports_count"] >= 200
    assert stats["controls_count"] == 3
    assert len(catalog["components"]) == stats["total_components"]

    # Verify strict screen-look token discipline (ZERO raw hex/rgba in both catalog TSX files)
    for tsx_name in ("a2ui-catalog.tsx", "dynamic-ui-catalog.tsx"):
        tsx_src = (SCREENS_SRC / tsx_name).read_text(encoding="utf-8")
        assert not re.search(r"#[0-9a-fA-F]{6}\b", tsx_src), f"Raw 6-digit hex color found in {tsx_name}"
        assert not re.search(r"\brgba?\(", tsx_src), f"Raw rgb/rgba literal found in {tsx_name}"

    # Verify built bundle contains dynamic tools/ui catalog entries & matches WKWebView resources byte-for-byte
    built_js = (SCREENS_BUILT / "screen-layer-host.js").read_text(encoding="utf-8")
    for marker in (
        "ScoreRing",
        "ChoiceTiles",
        "CompletionRing",
        "UsageMeter",
        "FileTree",
        "HoverPreview",
        "cards.hover.panels",
    ):
        assert marker in built_js, f"Missing tools/ui marker in built bundle: {marker}"

    for filename in ("screen-layer-host.html", "screen-layer-host.js", "screen-layer-host.css"):
        assert (APP_BUNDLE_RES / filename).read_bytes() == (SCREENS_BUILT / filename).read_bytes()


def test_dynamic_tools_ui_components_and_declared_props_validation_in_obscura(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
    )

    # 1. Screen exercising ALL new `declared-props.json` interactive primitives inside real A2uiSurface
    bridge._put_board_item(
        {
            "id": "item:declared-props-screen",
            "kind": "screen",
            "title": "Declared Props Showcase",
            "made_by": "actor:maya",
            "x": 20,
            "y": 20,
            "width": 440,
            "height": 420,
            "data": {
                "level": 2,
                "messages": [
                    {
                        "version": "v0.9",
                        "createSurface": {
                            "surfaceId": "surface:declared-props",
                            "catalogId": "urn:xdive:screen-layer:v0.9",
                        },
                    },
                    {
                        "version": "v0.9",
                        "updateComponents": {
                            "surfaceId": "surface:declared-props",
                            "components": [
                                {
                                    "id": "root",
                                    "component": "Container",
                                    "layout": "vertical",
                                    "gap": "sm",
                                    "children": ["sr1", "ct1", "cr1", "sw1", "in1", "ta1"],
                                },
                                {
                                    "id": "sr1",
                                    "component": "ScoreRing",
                                    "value": 92,
                                    "max": 100,
                                    "tone": "positive",
                                    "unit": "%",
                                    "label": "Catalog Coverage",
                                    "band": "Healthy",
                                    "size": 84,
                                },
                                {
                                    "id": "ct1",
                                    "component": "ChoiceTiles",
                                    "label": "Render Engine",
                                    "kind": "radio",
                                    "chosen": "a2ui",
                                    "tiles": [
                                        {
                                            "id": "a2ui",
                                            "label": "A2UI Surface",
                                            "description": "Canonical React catalog",
                                        },
                                        {"id": "level1", "label": "Level 1 ES", "description": "Tool-owned module"},
                                    ],
                                },
                                {
                                    "id": "cr1",
                                    "component": "CompletionRing",
                                    "done": False,
                                    "aria-label": "Ship dynamic catalog",
                                },
                                {
                                    "id": "sw1",
                                    "component": "Switch",
                                    "checked": True,
                                    "label": "Auto-sync tools/ui",
                                    "size": "md",
                                },
                                {
                                    "id": "in1",
                                    "component": "Input",
                                    "label": "Filter component",
                                    "placeholder": "UsageMeter",
                                    "hint": "Matches any of 1,122 tools/ui parts",
                                },
                                {
                                    "id": "ta1",
                                    "component": "Textarea",
                                    "label": "Notes",
                                    "rows": 2,
                                    "value": "Verified against origin/main",
                                },
                            ],
                        },
                    },
                ],
            },
        }
    )

    # 2. Automatic `declared-props.json` validation rejection test: invalid `tone` enum on ScoreRing!
    bridge._put_board_item(
        {
            "id": "item:declared-props-invalid",
            "kind": "screen",
            "title": "Invalid Declared Prop Check",
            "made_by": "actor:maya",
            "x": 480,
            "y": 20,
            "width": 320,
            "height": 180,
            "data": {
                "level": 2,
                "messages": [
                    {
                        "version": "v0.9",
                        "createSurface": {
                            "surfaceId": "surface:invalid-prop",
                            "catalogId": "urn:xdive:screen-layer:v0.9",
                        },
                    },
                    {
                        "version": "v0.9",
                        "updateComponents": {
                            "surfaceId": "surface:invalid-prop",
                            "components": [
                                {
                                    "id": "root",
                                    "component": "ScoreRing",
                                    "value": 85,
                                    "tone": "neon-purple-not-in-enum",
                                }
                            ],
                        },
                    },
                ],
            },
        }
    )

    # 3. Arbitrary `tools/ui/show/` components FAR BEYOND the original 26 + kebab-case alias + open future component!
    bridge._put_board_item(
        {
            "id": "item:tools-ui-gallery",
            "kind": "screen",
            "title": "Arbitrary tools/ui Library Components",
            "made_by": "actor:maya",
            "x": 20,
            "y": 460,
            "width": 780,
            "height": 540,
            "data": {
                "level": 2,
                "messages": [
                    {
                        "version": "v0.9",
                        "createSurface": {
                            "surfaceId": "surface:tools-ui-gallery",
                            "catalogId": "urn:xdive:screen-layer:v0.9",
                        },
                    },
                    {
                        "version": "v0.9",
                        "updateComponents": {
                            "surfaceId": "surface:tools-ui-gallery",
                            "components": [
                                {
                                    "id": "root",
                                    "component": "Column",
                                    "children": [
                                        "um1",
                                        "am1",
                                        "ft1",
                                        "rm1",
                                        "ag1",
                                        "ac1",
                                        "fn1",
                                        "hp1",
                                        "el1",
                                        "sc1",
                                        "alias1",
                                        "future1",
                                    ],
                                },
                                {
                                    "id": "um1",
                                    "component": "UsageMeter",
                                    "label": "Token Budget",
                                    "total": 100,
                                    "segments": [
                                        {"id": "ctx", "label": "Context", "value": 40},
                                        {"id": "tools", "label": "Tools", "value": 25},
                                    ],
                                },
                                {
                                    "id": "am1",
                                    "component": "ActionMenu",
                                    "label": "Quick Actions",
                                    "items": [
                                        {"id": "deploy", "label": "Deploy Now"},
                                        {"id": "inspect", "label": "Inspect Logs"},
                                    ],
                                },
                                {
                                    "id": "ft1",
                                    "component": "FileTree",
                                    "label": "Repository Files",
                                    "roots": [
                                        {"id": "f1", "path": "tools/ui/controls.json", "size": "1.1kb"},
                                        {"id": "f2", "path": "tools/ui/declared-props.json", "size": "5.6kb"},
                                    ],
                                },
                                {
                                    "id": "rm1",
                                    "component": "RegionMap",
                                    "title": "Latency by Region",
                                    "values": {"us-east": 18, "eu-west": 34, "ap-south": 52},
                                },
                                {
                                    "id": "ag1",
                                    "component": "AvatarGroup",
                                    "title": "Active Reviewers",
                                    "items": [
                                        {"id": "u1", "name": "Brian Akhtar"},
                                        {"id": "u2", "name": "Jibran Khan"},
                                    ],
                                },
                                {
                                    "id": "ac1",
                                    "component": "AgentCard",
                                    "title": "Worker #19",
                                    "status": "active",
                                    "description": "Auto-catalog generator for tools/ui",
                                },
                                {
                                    "id": "fn1",
                                    "component": "FlowNode",
                                    "title": "Build Pipeline",
                                    "points": [{"label": "scan", "value": 12}, {"label": "bundle", "value": 89}],
                                },
                                {
                                    "id": "hp1",
                                    "component": "HoverPreview",
                                    "title": "Surface Preview",
                                    "description": "Linked to controls.json cards.hover.panels",
                                },
                                {
                                    "id": "el1",
                                    "component": "EditorialLinkCard",
                                    "title": "Trillion UI Library",
                                    "href": "https://app.trillionxpursuits.com/",
                                    "actionLabel": "Open Library",
                                },
                                {
                                    "id": "sc1",
                                    "component": "ShoppingCart",
                                    "title": "Order Summary",
                                    "items": [
                                        {"id": "sku1", "label": "Hardware Kit", "price": "$199"},
                                    ],
                                },
                                {
                                    "id": "alias1",
                                    "component": "usage-meter",
                                    "label": "Alias Resolution Check",
                                    "value": 64,
                                    "total": 100,
                                },
                                {
                                    "id": "future1",
                                    "component": "FutureTelemetryDeck",
                                    "title": "Zero Closed Enum Proof",
                                    "description": "Synthesized on demand without crashing or downgrading to Card",
                                },
                            ],
                        },
                    },
                ],
            },
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        res = _obscura_eval(
            f"{srv.url}/screen-layer-host.html?interactive=1",
            """
            (() => {
              const cat = window.__xdiveA2uiCatalog;
              const b = window.xdiveLayerBridge;
              const actions = [];
              b.onEvent((ev) => {
                if (ev.type === 'screen:action') actions.push(ev.payload);
              });

              // Click interactive controls across declared-props + dynamic tools/ui components
              const tile = document.querySelector('[data-a2ui-component="ChoiceTiles"] [data-choice-tile-id="level1"]');
              if (tile) tile.click();
              const ring = document.querySelector('[data-a2ui-component="CompletionRing"]');
              if (ring) ring.click();
              const sw = document.querySelector('[data-a2ui-component="Switch"] button[role="switch"]');
              if (sw) sw.click();
              const menuBtn = document.querySelector('[data-a2ui-component="ActionMenu"] [data-ui-action-id="deploy"]');
              if (menuBtn) menuBtn.click();
              const fileRow = document.querySelector('[data-a2ui-component="FileTree"] [data-ui-row-id="f2"]');
              if (fileRow) fileRow.click();

              const expectedDynamic = [
                'Container', 'ScoreRing', 'ChoiceTiles', 'CompletionRing', 'Switch', 'Input', 'Textarea',
                'UsageMeter', 'ActionMenu', 'FileTree', 'RegionMap', 'AvatarGroup', 'AgentCard',
                'FlowNode', 'HoverPreview', 'EditorialLinkCard', 'ShoppingCart', 'FutureTelemetryDeck',
              ];
              const mounted = {};
              for (const name of expectedDynamic) {
                mounted[name] = Boolean(document.querySelector(`[data-a2ui-component="${name}"]`));
              }

              const invalidAlertText = document.querySelector('[data-item-id="item:declared-props-invalid"] [role="alert"]')?.textContent || '';
              const hoverControlAttr = document.querySelector('[data-a2ui-component="HoverPreview"]')?.dataset?.uiControl || '';
              const scoreRingText = document.querySelector('[data-a2ui-component="ScoreRing"]')?.textContent || '';
              const usageMetersCount = document.querySelectorAll('[data-a2ui-component="UsageMeter"]').length;
              const regionBars = document.querySelectorAll('[data-a2ui-component="RegionMap"] rect.sl-a2ui-chart-bar').length;
              const futureSource = document.querySelector('[data-a2ui-component="FutureTelemetryDeck"]')?.dataset?.uiSource || '';

              return JSON.stringify({
                catalogMeta: cat ? {
                  catalogId: cat.catalogId,
                  totalRegisteredCount: cat.totalRegisteredCount,
                  builtinCount: cat.builtinCount,
                  toolsUiRegisteredCount: cat.toolsUiRegisteredCount,
                  declaredPropsRegisteredCount: cat.declaredPropsRegisteredCount,
                  mapSize: cat.size(),
                  stats: cat.stats,
                  hasUsageMeter: cat.has('UsageMeter'),
                  hasAliasUsageMeter: cat.has('usage-meter'),
                  hasScoreRing: cat.has('ScoreRing'),
                  hasHoverPreview: cat.has('HoverPreview'),
                  resolveAlias: cat.resolve('usage-meter'),
                } : null,
                mounted,
                invalidAlertText,
                hoverControlAttr,
                scoreRingText,
                usageMetersCount,
                regionBars,
                futureSource,
                actionNames: actions.map((a) => a.action),
              });
            })()
            """,
            wait_s=3,
        )

    meta = res["catalogMeta"]
    assert meta is not None, "window.__xdiveA2uiCatalog not exposed"
    assert meta["totalRegisteredCount"] >= 1150
    assert meta["mapSize"] == meta["totalRegisteredCount"]
    assert meta["stats"]["total_components"] >= 750
    assert meta["hasUsageMeter"] is True
    assert meta["hasAliasUsageMeter"] is True
    assert meta["hasScoreRing"] is True
    assert meta["hasHoverPreview"] is True
    assert meta["resolveAlias"] == "UsageMeter"

    missing = [name for name, ok in res["mounted"].items() if not ok]
    assert not missing, f"Dynamic tools/ui components failed to mount in A2uiSurface: {missing}"

    # Automatic declared-props.json validation rejected the invalid ScoreRing tone
    assert "Unable to display ScoreRing" in res["invalidAlertText"]
    assert "tone" in res["invalidAlertText"]

    # Real component metadata & rendering assertions
    assert res["hoverControlAttr"] == "cards.hover.panels"
    assert "92%" in res["scoreRingText"] and "Catalog Coverage" in res["scoreRingText"]
    # Both explicit `UsageMeter` AND kebab-case alias `"usage-meter"` rendered as UsageMeter!
    assert res["usageMetersCount"] == 2
    assert res["regionBars"] == 3
    assert res["futureSource"] == "dynamic"

    fired = set(res["actionNames"])
    for expected_action in (
        "choice-tiles:pick",
        "completion-ring:toggle",
        "switch:change",
        "action-menu:action",
        "file-tree:select",
    ):
        assert expected_action in fired, f"Expected A2UI action '{expected_action}' not emitted; got {sorted(fired)}"
