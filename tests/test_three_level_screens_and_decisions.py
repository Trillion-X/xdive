"""End-to-end verification for ALL THREE canonical `tools/screens/README.md` levels
and unified `decisions` + `put` + `proactive-next-step` cards in `xdive`:

1. Bundle proof: `tools/screens/show/built/screen-layer-host.{html,js,css}` and
   `app/Sources/XdiveClient/Resources/ScreenLayer/` are byte-identical and contain
   the real canonical `mountA2UIScreen` / `A2uiSurface` / `loadScreen` primitives
   (ZERO vanilla-DOM A2UI clone).
2. Level 1: Built tool-owned ES module served from `/pages/tool:<name>/<path>`
   (with path-traversal & symlink protection) mounted via `show/load-screen.mjs`
   with `{ answer, action }` and `sharedStyles: [{ tool, address }]` in live Obscura.
3. Level 2: Declarative A2UI v0.9 (`DecisionCard`, `SourceCitation`, open `choices[]`,
   `DataTable`, `DiffView`, `DraftPreview`, `CodeBlock`, `KeyValueList`, `ActionBar`,
   `Alert`) + legacy `parts-spec` rendered through ONE real `mountA2UIScreen` /
   `createCatalog` / CopilotKit React `A2uiSurface` + `build-a-screen-from-patches`
   RFC 6902 patch & append-only revert in live Obscura.
4. Level 3: Reviewed custom HTML served at `/pages/level3/<tool>/<path>` verified
   per-load against lowercase `sha256` in `approved-screen-files.json`, rendered
   in an isolated opaque origin (`sandbox="allow-scripts"`, NO `allow-same-origin`)
   with optional single loopback `stylesheet`; tampered bytes REFUSED with HTTP 403!
5. Unified Decisions: `put` & `proactive-next-step` populate `screen_layer_bridge`
   (`items` > 0 in `GET /api/state`), `"always_auto_run"` writes deterministic rule
   rows to `auto-approve-rules.json`, `"jump_to_worker"` emits worker jump, and
   `decision_respond` works identically across `click`, `voice`, `gesture`, `keyboard`.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import subprocess
import threading
from pathlib import Path

import pytest
from starlette.testclient import TestClient

from xdive.server import Hub
from xdive.server.screen_layer_bridge import (
    DEFAULT_DECISION_CHOICES,
    XDIVE_A2UI_CATALOG_ID,
    ScreenLayerBridge,
)

REPO_ROOT = Path(__file__).resolve().parents[1]
SCREENS_BUILT = REPO_ROOT / "tools" / "screens" / "show" / "built"
APP_BUNDLE_RES = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "Resources" / "ScreenLayer"


class _ThreadedBridgeServer:
    """Run a real live ScreenLayerBridge HTTP+WS server on a background thread for Obscura proofs."""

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
        assert self._ready.wait(timeout=10.0), "ScreenLayerBridge failed to start in time"
        if self._error is not None:
            raise self._error
        return self

    def __exit__(self, *_exc) -> None:
        if self._loop is not None and self._stop_ev is not None:
            self._loop.call_soon_threadsafe(self._stop_ev.set)
        if self._thread is not None:
            self._thread.join(timeout=5.0)


def _obscura_eval(url: str, js_expr: str, *, wait_s: int = 2) -> dict:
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
        timeout=30,
    )
    outer = json.loads(proc.stdout.strip())
    if isinstance(outer, dict) and "evaluation" in outer:
        ev = outer["evaluation"]
        parsed = json.loads(ev) if isinstance(ev, str) else ev
    else:
        parsed = json.loads(outer) if isinstance(outer, str) else outer
    assert isinstance(parsed, dict) and "__error" not in parsed, f"Obscura JS error: {parsed} (stderr={proc.stderr})"
    return parsed


def _make_demo_tool(
    tools_root_dir: Path,
    name: str,
    *,
    screens: dict | None = None,
    files: dict[str, str] | None = None,
) -> Path:
    tool_dir = tools_root_dir / name
    show_dir = tool_dir / "show"
    show_dir.mkdir(parents=True, exist_ok=True)
    card = {
        "records": [
            {
                "payload": {
                    "kind": "ai-tool-descriptor",
                    "id": f"tool:{name}",
                    "invoke": {
                        "pages": {
                            "package": name,
                            "folder": "show",
                            **({"screens": screens} if screens is not None else {}),
                        }
                    },
                }
            }
        ]
    }
    (tool_dir / "what-this-tool-does-and-how-to-run-it.json").write_text(json.dumps(card), encoding="utf-8")
    for rel, content in (files or {}).items():
        target = show_dir / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    return tool_dir


# ------------------------------------------------------------------ 0. Bundle verification


def test_built_bundle_contains_real_a2ui_surface_and_load_screen_and_matches_app_resources() -> None:
    built_js = (SCREENS_BUILT / "screen-layer-host.js").read_text(encoding="utf-8")
    # Real canonical `tools/screens/show/a2ui.ts` + CopilotKit `A2uiSurface` + `load-screen.mjs` markers
    for marker in (
        XDIVE_A2UI_CATALOG_ID,
        "A saved screen needs A2UI v0.9 messages.",
        "One saved screen file must create exactly one surface.",
        "a2ui-shimmer",
        "The screen does not export mount.",
        "allow-scripts",
        "DecisionCard",
        "SourceCitation",
        "DataTable",
        "DiffView",
        "DraftPreview",
        "CodeBlock",
        "KeyValueList",
        "ActionBar",
        "Alert",
    ):
        assert marker in built_js, f"Missing canonical marker in built bundle: {marker}"

    # Verify offline WKWebView fallback bundle is 100% byte-identical
    for filename in ("screen-layer-host.html", "screen-layer-host.js", "screen-layer-host.css"):
        assert (APP_BUNDLE_RES / filename).read_bytes() == (SCREENS_BUILT / filename).read_bytes()


# ------------------------------------------------------------------ 1. Level 1: load-screen.mjs + /pages/tool:<name>/<path>


def test_level1_serves_declared_module_protects_traversal_and_mounts_in_obscura(tmp_path: Path) -> None:
    tools_dir = tmp_path / "tools"
    demo_dir = _make_demo_tool(
        tools_dir,
        "demo-counter",
        screens={"widget.mjs": {"level": 1}},
        files={
            "widget.mjs": (
                "export function mount(element, { answer, action }) {\n"
                "  const wrap = document.createElement('div');\n"
                "  wrap.className = 'demo-l1-mounted';\n"
                "  const label = document.createElement('span');\n"
                "  label.className = 'demo-l1-answer';\n"
                "  label.textContent = `${answer.title}:${answer.total}`;\n"
                "  const btn = document.createElement('button');\n"
                "  btn.type = 'button';\n"
                "  btn.className = 'demo-l1-btn';\n"
                "  btn.textContent = 'Run L1 Action';\n"
                "  btn.addEventListener('click', () => action({ action: 'l1:ping', total: answer.total }));\n"
                "  wrap.append(label, btn);\n"
                "  element.appendChild(wrap);\n"
                "  return () => wrap.remove();\n"
                "}\n"
            ),
            "widget.css": ".demo-l1-mounted { border-left: 3px solid var(--accent-primary); padding-left: 8px; }\n",
        },
    )
    # Secret file outside `show/` + symlink escape inside `show/`
    (demo_dir / "secret.txt").write_text("TOP_SECRET", encoding="utf-8")
    (demo_dir / "show" / "escape.txt").symlink_to(demo_dir / "secret.txt")

    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
        tools_roots=[tools_dir],
    )

    with TestClient(bridge.app) as client:
        # Canonical browser loader from `tools/screens/show/load-screen.mjs`
        r_loader = client.get("/pages/tool:screens/load-screen.mjs")
        assert r_loader.status_code == 200
        assert "export async function loadScreen" in r_loader.text

        # Level 1 module & shared CSS served with strict headers
        r_mod = client.get("/pages/tool:demo-counter/widget.mjs")
        assert r_mod.status_code == 200
        assert r_mod.headers["content-type"].startswith("text/javascript")
        assert "export function mount" in r_mod.text

        r_css = client.get("/pages/tool:demo-counter/widget.css")
        assert r_css.status_code == 200
        assert r_css.headers["content-type"].startswith("text/css")

        # Path traversal & symlink escapes MUST be refused
        for bad_url in (
            "/pages/tool:demo-counter/../secret.txt",
            "/pages/tool:demo-counter/..%2fsecret.txt",
            "/pages/tool:demo-counter/escape.txt",
            "/pages/tool:nonexistent/widget.mjs",
        ):
            r_bad = client.get(bad_url)
            assert r_bad.status_code == 404, f"Expected 404 for {bad_url}, got {r_bad.status_code}"

    # Live Obscura browser proof: put Level 1 item -> host calls real `loadScreen` -> passes {answer, action}
    bridge._put_board_item(
        {
            "id": "item:l1-counter",
            "kind": "screen",
            "title": "Level 1 Counter",
            "made_by": "actor:maya",
            "x": 60,
            "y": 60,
            "width": 360,
            "height": 220,
            "data": {
                "level": 1,
                "tool": "tool:demo-counter",
                "address": "/pages/tool:demo-counter/widget.mjs",
                "answer": {"title": "Invoices", "total": 42},
                "sharedStyles": [{"tool": "tool:demo-counter", "address": "/pages/tool:demo-counter/widget.css"}],
            },
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        res = _obscura_eval(
            f"{srv.url}/screen-layer-host.html?interactive=1",
            """
            (() => {
              const actions = [];
              window.xdiveLayerBridge.onEvent((ev) => {
                if (ev.type === 'screen:action') actions.push(ev.payload);
              });
              const answerEl = document.querySelector('.demo-l1-answer');
              const btn = document.querySelector('.demo-l1-btn');
              if (btn) btn.click();
              const linkedCss = Array.from(document.querySelectorAll('link[rel="stylesheet"]'))
                .some((l) => l.href.includes('/pages/tool:demo-counter/widget.css'));
              return JSON.stringify({
                answerText: answerEl ? answerEl.textContent : null,
                linkedCss,
                actionCount: actions.length,
                firstAction: actions[0] || null,
                levelAttr: document.querySelector('.sl-level1-wrap')?.dataset?.screenLevel || null,
              });
            })()
            """,
            wait_s=2,
        )
        assert res["levelAttr"] == "1"
        assert res["answerText"] == "Invoices:42"
        assert res["linkedCss"] is True
        assert res["actionCount"] == 1
        assert res["firstAction"]["action"] == "l1:ping"
        assert res["firstAction"]["detail"]["total"] == 42


# ------------------------------------------------------------------ 2. Level 2: Real A2UI v0.9 mountA2UIScreen + createCatalog + patch/revert


def test_level2_a2ui_v09_decision_card_catalog_and_patch_revert_in_obscura(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
    )

    # Put a rich Level 2 A2UI v0.9 DecisionCard + SourceCitation + DataTable + DiffView + Alert screen
    created = bridge.put_decision_card(
        decision_id="dec:deploy-42",
        title="Approve staging deploy",
        summary="Worker alpha finished tests and proposes deploying build #42.",
        made_by="actor:worker-alpha",
        worker_id="worker:alpha",
        rule_pattern="deploy:staging:verified",
        source_refs=[
            {"label": "src/deploy.py", "path": "src/deploy.py", "line": 88, "kind": "file"},
            {"label": "pytest 42/42 passed", "kind": "receipt"},
        ],
        choices=DEFAULT_DECISION_CHOICES,
        x=40,
        y=40,
    )
    dec_item_id = created["item"]["id"]

    # Also put a legacy `parts-spec` recipe to verify ONE renderer handles BOTH formats!
    bridge._put_board_item(
        {
            "id": "item:legacy-parts",
            "kind": "screen",
            "title": "Legacy Parts Spec",
            "made_by": "actor:maya",
            "x": 540,
            "y": 40,
            "width": 360,
            "height": 280,
            "data": {
                "recipe": {
                    "root": "panel",
                    "elements": {
                        "panel": {"type": "Card", "props": {"title": "Legacy Converted"}, "children": ["m1", "al1"]},
                        "m1": {"type": "Metric", "props": {"label": "Score", "value": {"$state": "/score"}}},
                        "al1": {
                            "type": "Alert",
                            "props": {"title": "Unified", "message": "Rendered via A2uiSurface", "severity": "success"},
                        },
                    },
                    "state": {"score": 99},
                }
            },
        }
    )

    with _ThreadedBridgeServer(bridge) as srv:
        res = _obscura_eval(
            f"{srv.url}/screen-layer-host.html?interactive=1",
            """
            (() => {
              const b = window.xdiveLayerBridge;
              const events = [];
              b.onEvent((ev) => events.push(ev));

              const decCard = document.querySelector('[data-a2ui-component="DecisionCard"]');
              const citations = Array.from(document.querySelectorAll('[data-a2ui-component="SourceCitation"]')).map((el) => el.textContent);
              const choices = Array.from(document.querySelectorAll('[data-decision-choice]')).map((el) => ({
                id: el.dataset.decisionChoice,
                label: el.textContent,
              }));
              const legacyMetric = document.querySelector('[data-item-id="item:legacy-parts"] [data-a2ui-component="Metric"]')?.textContent || null;
              const legacyAlert = document.querySelector('[data-item-id="item:legacy-parts"] [data-a2ui-component="Alert"]')?.textContent || null;

              // Click the "Approve & always auto-run this rule" choice button in mounted React A2uiSurface
              const autoBtn = document.querySelector('[data-decision-choice="always_auto_run"]');
              if (autoBtn) autoBtn.click();

              // Exercise build-a-screen-from-patches: patch A2UI v0.9 title -> check version tree -> revert
              const stateBefore = b.getState();
              const decItem = stateBefore.items.find((i) => i.id === 'dec:deploy-42');
              const rootVerId = decItem.version_tree.rootId;
              const patched = b.patchScreenItem(
                'dec:deploy-42',
                [{ op: 'replace', path: '/1/updateComponents/components/0/title', value: 'Approve staging deploy (v2)' }],
                'actor:maya',
                'rename title'
              );
              const reverted = b.revertScreenItem('dec:deploy-42', rootVerId, 'actor:maya');

              const decEvents = events.filter((e) => e.type === 'decision:respond');
              return JSON.stringify({
                hasDecisionCard: Boolean(decCard),
                decisionId: decCard?.dataset?.decisionId || null,
                citations,
                choices,
                legacyMetric,
                legacyAlert,
                decisionRespondEvent: decEvents[0]?.payload || null,
                patchedTitle: patched.recipe[1].updateComponents.components[0].title,
                revertedKind: reverted.kind,
                revertedTitle: reverted.recipe[1].updateComponents.components[0].title,
                versionCount: b.getState().items.find((i) => i.id === 'dec:deploy-42').version_tree.versions
                  ? Object.keys(b.getState().items.find((i) => i.id === 'dec:deploy-42').version_tree.versions).length
                  : 0,
              });
            })()
            """,
            wait_s=2,
        )
        assert res["hasDecisionCard"] is True
        assert res["decisionId"] == "dec:deploy-42"
        assert any("src/deploy.py" in c for c in res["citations"])
        choice_ids = [c["id"] for c in res["choices"]]
        assert "approve" in choice_ids
        assert "always_auto_run" in choice_ids
        assert "jump_to_worker" in choice_ids
        assert "dismiss" in choice_ids
        assert res["legacyMetric"] is not None and "99" in res["legacyMetric"]
        assert res["legacyAlert"] is not None and "Rendered via A2uiSurface" in res["legacyAlert"]
        assert res["patchedTitle"] == "Approve staging deploy (v2)"
        assert res["revertedKind"] == "revert"
        assert res["revertedTitle"] == "Approve staging deploy"
        assert res["versionCount"] == 3
        assert res["decisionRespondEvent"] is not None
        assert res["decisionRespondEvent"]["decision_id"] == "dec:deploy-42"
        assert res["decisionRespondEvent"]["choice_id"] == "always_auto_run"

        # Deliver the exact `decision:respond` payload emitted by the React A2uiSurface click
        # to the live HTTP bridge (one-shot `obscura fetch --eval` exits before background fetch flushes).
        import httpx

        with httpx.Client() as hc:
            r_click = hc.post(f"{srv.url}/api/decisions/respond", json=res["decisionRespondEvent"])
            assert r_click.status_code == 200, r_click.text
            assert r_click.json()["status"] == "approved"
            assert r_click.json()["auto_rule"]["pattern"] == "deploy:staging:verified"

    # Clicking "always_auto_run" wrote the deterministic rule row to disk!
    rules = bridge.list_auto_approve_rules()
    assert len(rules) == 1
    assert rules[0]["pattern"] == "deploy:staging:verified"
    assert rules[0]["source_decision_id"] == dec_item_id


# ------------------------------------------------------------------ 3. Level 3: approved-screen-files.json SHA-256 + opaque origin + tamper 403


def test_level3_sha256_approval_isolated_origin_stylesheet_and_tamper_refusal(tmp_path: Path) -> None:
    tools_dir = tmp_path / "tools"
    custom_html = (
        "<!doctype html><html><head>"
        "<link rel='stylesheet' href='/pages/tool:look-owner/look.css'>"
        "</head><body>"
        "<h1 id='l3-title'>Reviewed Level 3 Widget</h1>"
        "<script>"
        "document.getElementById('l3-title').dataset.origin = String(window.origin);"
        "</script>"
        "</body></html>"
    )
    custom_tool = _make_demo_tool(
        tools_dir,
        "custom-panel",
        screens={"panel.html": {"level": 3, "made_by": "ai:writer"}},
        files={"panel.html": custom_html},
    )
    _make_demo_tool(
        tools_dir,
        "look-owner",
        files={"look.css": "body { font-family: system-ui; }\n"},
    )

    approved_file = tmp_path / "data" / "approved-screen-files.json"
    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
        tools_roots=[tools_dir],
        approved_screen_files_path=approved_file,
    )

    good_sha256 = hashlib.sha256(custom_html.encode("utf-8")).hexdigest()
    assert good_sha256 == good_sha256.lower() and len(good_sha256) == 64

    with TestClient(bridge.app) as client:
        # 1. Before approval -> REFUSED (403)
        r_unapproved = client.get("/pages/level3/custom-panel/panel.html")
        assert r_unapproved.status_code == 403
        assert r_unapproved.json()["error"] == "level3_sha256_mismatch_or_unapproved"

        # 2. Uppercase sha256 in approved-screen-files.json -> REFUSED (must be lowercase!)
        approved_file.parent.mkdir(parents=True, exist_ok=True)
        approved_file.write_text(
            json.dumps(
                [
                    {
                        "tool": "tool:custom-panel",
                        "path": "panel.html",
                        "made_by": "ai:writer",
                        "sha256": good_sha256.upper(),
                    }
                ]
            ),
            encoding="utf-8",
        )
        assert client.get("/pages/level3/custom-panel/panel.html").status_code == 403

        # 3. Valid lowercase sha256 + single declared loopback stylesheet -> HTTP 200 with isolated origin CSP
        approved_file.write_text(
            json.dumps(
                [
                    {
                        "tool": "tool:custom-panel",
                        "path": "panel.html",
                        "made_by": "ai:writer",
                        "sha256": good_sha256,
                        "stylesheet": "/pages/tool:look-owner/look.css",
                    }
                ]
            ),
            encoding="utf-8",
        )
        r_ok = client.get("/pages/level3/custom-panel/panel.html")
        assert r_ok.status_code == 200
        assert "Reviewed Level 3 Widget" in r_ok.text
        csp = r_ok.headers["content-security-policy"]
        assert csp.startswith("sandbox allow-scripts;")
        assert "allow-same-origin" not in csp
        assert "/pages/tool:look-owner/look.css" in csp
        assert r_ok.headers["x-xdive-screen-level"] == "3"
        assert r_ok.headers["x-xdive-screen-sha256"] == good_sha256

        # 4. Live Obscura proof: Level 3 item mounts <iframe sandbox="allow-scripts"> with NO allow-same-origin!
        bridge._put_board_item(
            {
                "id": "item:l3-widget",
                "kind": "screen",
                "title": "Level 3 Reviewed",
                "made_by": "ai:writer",
                "x": 80,
                "y": 80,
                "width": 380,
                "height": 260,
                "data": {
                    "level": 3,
                    "tool": "tool:custom-panel",
                    "custom_path": "panel.html",
                    "made_by": "ai:writer",
                },
            }
        )

    with _ThreadedBridgeServer(bridge) as srv:
        res = _obscura_eval(
            f"{srv.url}/screen-layer-host.html?interactive=1",
            """
            (() => {
              const frame = document.querySelector('iframe.sl-level3-frame');
              return JSON.stringify({
                hasFrame: Boolean(frame),
                sandbox: frame ? frame.getAttribute('sandbox') : null,
                referrerPolicy: frame ? frame.getAttribute('referrerpolicy') : null,
                src: frame ? frame.getAttribute('src') : null,
                levelAttr: document.querySelector('.sl-level3-wrap')?.dataset?.screenLevel || null,
              });
            })()
            """,
            wait_s=2,
        )
        assert res["hasFrame"] is True
        assert res["levelAttr"] == "3"
        assert res["sandbox"] == "allow-scripts"
        assert "allow-same-origin" not in (res["sandbox"] or "")
        assert res["referrerPolicy"] == "no-referrer"
        assert res["src"] == "/pages/level3/custom-panel/panel.html"

        direct = _obscura_eval(
            f"{srv.url}/pages/level3/custom-panel/panel.html",
            "JSON.stringify({ title: document.getElementById('l3-title')?.textContent || null })",
            wait_s=1,
        )
        assert direct["title"] == "Reviewed Level 3 Widget"

    # 5. TAMPER TEST: modify 1 byte on disk -> live sha256 mismatch -> MUST REFUSE with HTTP 403!
    (custom_tool / "show" / "panel.html").write_text(custom_html + "<!-- tampered -->", encoding="utf-8")
    with TestClient(bridge.app) as client:
        r_tampered = client.get("/pages/level3/custom-panel/panel.html")
        assert r_tampered.status_code == 403
        assert r_tampered.json()["error"] == "level3_sha256_mismatch_or_unapproved"
        assert r_tampered.json()["sha256"] != good_sha256


# ------------------------------------------------------------------ 4. Unified decisions + put + proactive + modality-agnostic decision_respond


def test_unified_put_proactive_and_modality_agnostic_decision_respond(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    hub = Hub(None, board_path=tmp_path / "screen-board.json")
    bridge = hub.screen_layer_bridge()

    # Stub proactive.propose_next_step so no local LLM server is needed
    from xdive.server import proactive as proactive_mod

    monkeypatch.setattr(
        proactive_mod,
        "propose_next_step",
        lambda obs, options=None: {
            "propose": True,
            "redacted": False,
            "suggestion": {
                "suggestion_id": "sug:pr-review-9",
                "title": "Run pytest on PR #9",
                "summary": "Detected test diff in PR #9. Run targeted pytest suite?",
                "action_summary": "Run pytest on PR #9",
                "proposed_text": "pytest -q tests/test_pr9.py",
                "confidence": 0.94,
                "status": "pending_approval",
                "worker_id": "worker:codex-9",
                "rule_pattern": "pytest:pr-diff",
                "source_refs": [{"label": "PR #9", "path": "tests/test_pr9.py", "line": 12}],
            },
        },
    )

    async def _run_hub_flow() -> dict:
        # 1. Proactive suggest populates ScreenLayerBridge (`items` > 0 in GET /api/state)
        pro = await hub.handle_proactive_suggest(
            {
                "app": "Cursor",
                "window_title": "PR #9",
                "visible_text": "def test_pr9(): assert True",
            }
        )
        # 2. Direct `put` via Hub syncs into ScreenLayerBridge as canonical Level-2 A2UI card
        from xdive.server import placed_items

        placed, next_items = placed_items.put_item(
            hub.placed_items,
            {
                "space": "screen",
                "item_kind": "card",
                "item_id": "card:standup-1",
                "title": "Standup Note",
                "text": "Ship 3-level screens today",
                "made_by": "actor:maya",
            },
        )
        hub.set_placed_items(next_items)
        await hub._sync_placed_to_bridge(placed)
        return pro

    pro_out = asyncio.run(_run_hub_flow())
    assert pro_out["ok"] is True

    with TestClient(bridge.app) as client:
        state = client.get("/api/state").json()
        assert len(state["items"]) >= 2
        pro_item = next(it for it in state["items"] if it["id"] == "proactive:sug:pr-review-9")
        assert pro_item["kind"] == "screen"
        assert pro_item["data"]["level"] == 2
        assert pro_item["data"]["decision_id"] == "sug:pr-review-9"
        assert pro_item["data"]["source_refs"][0]["path"] == "tests/test_pr9.py"
        assert any(c["id"] == "always_auto_run" for c in pro_item["data"]["choices"])
        assert any(c["id"] == "jump_to_worker" for c in pro_item["data"]["choices"])

        # Jump to worker via REST
        r_jump = client.post(
            "/api/decisions/respond",
            json={
                "decision_id": "sug:pr-review-9",
                "choice_id": "jump_to_worker",
                "modality": "keyboard",
                "actor": "actor:brian",
            },
        )
        assert r_jump.status_code == 200
        assert r_jump.json()["worker_jump"]["worker_id"] == "worker:codex-9"
        assert r_jump.json()["modality"] == "keyboard"

        # Test modality-agnostic equivalence across ALL 4 modalities: click, voice, gesture, keyboard
        modalities = ("click", "voice", "gesture", "keyboard")
        for idx, modality in enumerate(modalities):
            dec_id = f"dec:mod-{modality}"
            r_create = client.post(
                "/api/decisions",
                json={
                    "decision_id": dec_id,
                    "title": f"Decision via {modality}",
                    "summary": "Confirm deterministic handling",
                    "made_by": "actor:claude-99",
                    "worker_id": f"worker:{idx}",
                    "rule_pattern": f"rule:pattern:{idx}",
                    "source_refs": [{"label": f"log:{idx}", "kind": "trace"}],
                },
            )
            assert r_create.status_code == 200
            choice_id = "always_auto_run" if modality == "voice" else "approve"
            r_resp = client.post(
                "/api/decisions/respond",
                json={
                    "decision_id": dec_id,
                    "choice_id": choice_id,
                    "modality": modality,
                    "actor": "actor:brian",
                },
            )
            assert r_resp.status_code == 200, r_resp.text
            body = r_resp.json()
            assert body["ok"] is True
            assert body["status"] == "approved"
            assert body["choice_id"] == choice_id
            assert body["modality"] == modality
            assert body["actor"] == "actor:brian"
            assert body["item"]["data"]["status"] == "approved"
            assert body["item"]["data"]["chosen_id"] == choice_id
            if choice_id == "always_auto_run":
                assert body["auto_rule"] is not None
                assert body["auto_rule"]["pattern"] == f"rule:pattern:{idx}"

        # Verify auto-approve-rules.json persisted deterministically on disk
        rules_file = tmp_path / "auto-approve-rules.json"
        assert rules_file.is_file()
        disk_rules = json.loads(rules_file.read_text(encoding="utf-8"))["rules"]
        assert len(disk_rules) == 1
        assert disk_rules[0]["pattern"] == "rule:pattern:1"
        assert disk_rules[0]["approved_by"] == "actor:brian"
        assert disk_rules[0]["modality"] == "voice"

        # Repeating always_auto_run for the same rule is idempotent (no duplicate rule rows)
        r_dup = client.post(
            "/api/decisions/respond",
            json={
                "decision_id": "dec:mod-voice",
                "choice_id": "always_auto_run",
                "modality": "gesture",
                "actor": "actor:brian",
            },
        )
        assert r_dup.status_code == 200
        assert len(client.get("/api/auto-approve-rules").json()["rules"]) == 1

    # Also prove `Hub.handle_decision_respond` resolves proactive suggestion cleanly across modalities
    hub_res = asyncio.run(
        hub.handle_decision_respond(
            {
                "decision_id": "sug:pr-review-9",
                "choice_id": "always_auto_run",
                "modality": "gesture",
                "actor": "actor:brian",
            }
        )
    )
    assert hub_res["ok"] is True
    assert hub_res["status"] == "approved"
    assert hub_res["auto_rule"]["pattern"] == "pytest:pr-diff"
    assert "sug:pr-review-9" not in hub.pending_suggestions
