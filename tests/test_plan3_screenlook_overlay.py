"""The drawing page wears the Screen Look:
- no Tailwind indigo and no dark-blue slate
- its colours come from tools/screen-look: dark, light, setTheme, and a look of its own for one layer
- the page in tools/screens/show/built and its copies in the app and in the page a friend opens are the same bytes

What a person does with it is tested in tools/screens/test/drawing-on-your-screen.test.mjs.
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
FRIENDS_PAGE = REPO_ROOT / "tools" / "share-live-screens-and-surfaces" / "show"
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

# GitHub's machines don't have the obscura browser; a Mac that has it runs this.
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

    # The app's copy and the one in the page a friend opens are the same bytes.
    for folder, kinds in ((APP_BUNDLE_RES, ("css", "js", "html")), (FRIENDS_PAGE, ("css", "js"))):
        for kind in kinds:
            name = f"screen-layer-host.{kind}"
            assert (folder / name).read_bytes() == (SCREENS_BUILT / name).read_bytes(), (
                f"{folder / name} is old: run tools/screens/do-work/build-screen-layer-host.mjs"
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
