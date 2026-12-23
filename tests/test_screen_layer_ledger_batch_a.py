"""End-to-end Obscura + pytest proof for Screen Layer Realization Ledger Batch A:

Verifies all 26 newly implemented rich interactive item kinds registered strictly
through the canonical React `createCatalog` / `A2uiSurface` / `mountA2UIScreen`
pipeline (`tools/screens/show/screen-layer-host/a2ui-catalog.tsx`) + pure DATA
descriptors (`tools/keep-a-space-board/read-data/item-kinds.json`) + `renderers.ts`,
styled 100% with `screen-look` CSS tokens (ZERO raw hex/rgba literals, ZERO
shadow vanilla-DOM renderers).
"""

from __future__ import annotations

import asyncio
import json
import re
import subprocess
import sys
import threading
from pathlib import Path

from xdive.server.screen_layer_bridge import ScreenLayerBridge

REPO_ROOT = Path(__file__).resolve().parents[1]
SCREENS_SRC = REPO_ROOT / "tools" / "screens" / "show" / "screen-layer-host"
SCREENS_BUILT = REPO_ROOT / "tools" / "screens" / "show" / "built"
APP_BUNDLE_RES = REPO_ROOT / "app" / "Sources" / "XdiveClient" / "Resources" / "ScreenLayer"
ITEM_KINDS_JSON = REPO_ROOT / "tools" / "keep-a-space-board" / "read-data" / "item-kinds.json"

sys.path.insert(0, str(REPO_ROOT / "tools" / "keep-a-space-board" / "do-work"))
from board_store import SpaceBoardStore  # noqa: E402

# Exact 1-to-1 mapping: (item kind, React A2UI component name, ledger_id)
BATCH_A_KINDS: list[tuple[str, str, str]] = [
    ("video-embed", "VideoEmbed", "ledger:item:003"),
    ("social-post", "SocialPostCard", "ledger:item:004"),
    ("web-frame", "WebFrame", "ledger:item:005"),
    ("audio-waveform", "AudioWaveform", "ledger:item:009"),
    ("voice-line", "VoiceLineBubble", "ledger:item:010"),
    ("file-preview", "FilePreview", "ledger:item:011"),
    ("file-byte-slice", "FileByteSlice", "ledger:item:012"),
    ("runnable-code", "RunnableCode", "ledger:item:013"),
    ("terminal-tail", "TerminalTail", "ledger:item:014"),
    ("chart", "DataChart", "ledger:item:015"),
    ("editable-table", "EditableTable", "ledger:item:016"),
    ("pin-map", "PinMap", "ledger:item:017"),
    ("svg-editor", "SvgEditor", "ledger:item:020"),
    ("sticky-note", "StickyNote", "ledger:item:023"),
    ("timer", "TimerCard", "ledger:item:024"),
    ("live-counter", "LiveCounter", "ledger:item:025"),
    ("calendar-slice", "CalendarSlice", "ledger:item:026"),
    ("calendar-task", "CalendarTaskCard", "ledger:item:027"),
    ("workflow-run", "WorkflowRunCard", "ledger:item:028"),
    ("diff-card", "DiffCard", "ledger:item:029"),
    ("image-compare", "ImageCompareSlider", "ledger:item:030"),
    ("search-result", "SearchResultCard", "ledger:item:035"),
    ("qr-handoff", "QrHandoffCard", "ledger:item:036"),
    ("equation", "EquationCard", "ledger:item:039"),
    ("live-query", "LiveQueryCard", "ledger:item:098"),
    ("tool-action", "ToolActionButton", "ledger:item:099"),
]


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


def test_item_kinds_registry_css_tokens_and_bundle_parity(tmp_path: Path) -> None:
    registry = json.loads(ITEM_KINDS_JSON.read_text(encoding="utf-8"))
    by_kind = {row["kind"]: row for row in registry["kinds"]}

    assert len(BATCH_A_KINDS) == 26
    store = SpaceBoardStore(tmp_path / "board")
    for kind, component, ledger_id in BATCH_A_KINDS:
        assert kind in by_kind, f"Missing item kind in item-kinds.json: {kind}"
        row = by_kind[kind]
        assert row["renderer_owner"] == "screens"
        assert row["renderer"] == "a2ui-screen"
        assert row["a2ui_component"] == component
        assert row["ledger_id"] == ledger_id
        assert row["supports_improve"] is True

        placed = store.put(kind=kind, title=f"Demo {component}", made_by="actor:maya", data={})
        assert placed["renderer_owner"] == "screens"
        assert placed["renderer"] == "a2ui-screen"

    # Unknown kind still falls back to link-card with zero hardcoded switches
    unknown = store.put(kind="unknown-batch-a-test-kind", made_by="actor:maya", data={})
    assert unknown["renderer_owner"] == "link-card"
    assert unknown["renderer"] == "link-card"

    # Strict 0 raw hex/rgba token discipline in CSS & TSX catalog
    src_css = (SCREENS_SRC / "screen-layer-host.css").read_text(encoding="utf-8")
    assert not re.search(r"#[0-9a-fA-F]{3,8}\b", src_css), "Raw hex literal found in screen-layer-host.css"
    assert not re.search(r"\brgba?\(", src_css), "Raw rgb/rgba literal found in screen-layer-host.css"

    src_tsx = (SCREENS_SRC / "a2ui-catalog.tsx").read_text(encoding="utf-8")
    assert not re.search(r"#[0-9a-fA-F]{6}\b", src_tsx), "Raw 6-digit hex color found in a2ui-catalog.tsx"
    assert not re.search(r"\brgba?\(", src_tsx), "Raw rgb/rgba literal found in a2ui-catalog.tsx"

    # Built bundle contains every single new component name and matches app Resources byte-for-byte
    built_js = (SCREENS_BUILT / "screen-layer-host.js").read_text(encoding="utf-8")
    for _, component, _ in BATCH_A_KINDS:
        assert component in built_js, f"Missing built component marker: {component}"

    for filename in ("screen-layer-host.html", "screen-layer-host.js", "screen-layer-host.css"):
        assert (APP_BUNDLE_RES / filename).read_bytes() == (SCREENS_BUILT / filename).read_bytes()


def test_all_26_ledger_batch_a_components_mount_and_interact_in_obscura(tmp_path: Path) -> None:
    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
    )

    sample_svg_data_uri = (
        "data:image/svg+xml;utf8,"
        "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64'><rect width='64' height='64' fill='gray'/></svg>"
    )

    payloads: list[tuple[str, str, dict]] = [
        (
            "video-embed",
            "YouTube Demo",
            {"url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "startSeconds": 15, "caption": "Inline embed"},
        ),
        (
            "social-post",
            "HN Launch Thread",
            {
                "platform": "hn",
                "author": "pg",
                "domain": "trillionxpursuits.com",
                "timestamp": "12m ago",
                "body": "Show HN: Canonical A2UI screen layer for people and AIs.",
                "url": "https://news.ycombinator.com/item?id=42001",
                "points": 142,
                "replies": 38,
                "tags": ["a2ui", "screens"],
            },
        ),
        (
            "web-frame",
            "Local Status Page",
            {"url": "/api/state", "height": 180},
        ),
        (
            "audio-waveform",
            "Standup Voice Clip",
            {"durationSeconds": 42, "peaks": [0.2, 0.5, 0.9, 0.4, 0.8, 0.6, 0.3, 0.7], "caption": "Recorded 9:00 AM"},
        ),
        (
            "voice-line",
            "Maya Voice Line",
            {
                "speaker": "actor:maya",
                "voiceLabel": "Warm studio",
                "durationSeconds": 12,
                "segments": [
                    {"start": 0, "end": 5, "text": "I placed the chart and diff beside the PR."},
                    {"start": 5, "end": 12, "text": "Ready for your thumbs up whenever you want."},
                ],
            },
        ),
        (
            "file-preview",
            "Quarterly Spec.pdf",
            {
                "filename": "Quarterly-Spec.pdf",
                "fileKind": "pdf",
                "sizeBytes": 245760,
                "pages": [
                    {"page": 1, "text": "Page 1: Executive summary and Q4 targets."},
                    {"page": 2, "text": "Page 2: Architecture milestones and receipts."},
                ],
            },
        ),
        (
            "file-byte-slice",
            "A-Roll Byte Slice",
            {
                "fileId": "file:aroll-001",
                "blake3": "9f86d081884c7d659a2feaa0c55ad015",
                "filename": "2026-12-20-aroll.mov",
                "byteStart": 4096,
                "byteEnd": 8192,
                "totalBytes": 65536,
                "excerpt": "ftypqt  moov mvhd ...",
            },
        ),
        (
            "runnable-code",
            "Latency Check",
            {
                "filename": "check_latency.py",
                "language": "python",
                "code": "print(1 + 1)",
                "stdout": "2\n",
                "exitCode": 0,
                "durationMs": 14,
                "status": "succeeded",
            },
        ),
        (
            "terminal-tail",
            "Pytest Runner",
            {
                "jobId": "job:pytest-42",
                "command": "pytest -q tests/",
                "status": "running",
                "lines": [
                    {"ts": "09:30:01", "level": "info", "text": "collecting 26 items"},
                    {"ts": "09:30:02", "level": "warn", "text": "slow fixture detected"},
                    {"ts": "09:30:03", "level": "error", "text": "assertion failed in mock"},
                ],
            },
        ),
        (
            "chart",
            "Daily Completed Tasks",
            {
                "subtitle": "SQL live rows",
                "chartType": "bar",
                "sql": "SELECT day, completed FROM metrics ORDER BY day;",
                "xKey": "day",
                "yKey": "completed",
                "unit": "tasks",
                "rows": [
                    {"day": "Mon", "completed": 12},
                    {"day": "Tue", "completed": 19},
                    {"day": "Wed", "completed": 26},
                    {"day": "Thu", "completed": 31},
                ],
            },
        ),
        (
            "editable-table",
            "Launch Checklist Table",
            {
                "caption": "Editable in place",
                "columns": [
                    {"key": "item", "label": "Item", "editable": True, "sortable": True},
                    {"key": "owner", "label": "Owner", "editable": True, "sortable": True},
                    {"key": "score", "label": "Score", "editable": True, "sortable": True},
                ],
                "rows": [
                    {"item": "Bundle sync", "owner": "maya", "score": 95},
                    {"item": "Obscura QA", "owner": "brian", "score": 100},
                ],
            },
        ),
        (
            "pin-map",
            "Studio Locations",
            {
                "regionLabel": "North America",
                "pins": [
                    {"id": "pin:chi", "label": "Chicago", "lat": 41.8781, "lng": -87.6298, "note": "HQ"},
                    {"id": "pin:sf", "label": "San Francisco", "lat": 37.7749, "lng": -122.4194, "note": "Lab"},
                ],
            },
        ),
        (
            "svg-editor",
            "Logo Vector",
            {
                "svg": (
                    "<svg viewBox='0 0 200 100' xmlns='http://www.w3.org/2000/svg'>"
                    "<script>window.__xss=1</script>"
                    "<rect x='10' y='10' width='80' height='80' fill='none' stroke='currentColor' stroke-width='2'/>"
                    "</svg>"
                )
            },
        ),
        (
            "sticky-note",
            "Voice Capture",
            {
                "text": "Remember to check latency against 1 ms rule.",
                "sourceMode": "spoken",
                "tone": "warning",
                "tags": ["speed"],
            },
        ),
        (
            "timer",
            "Sprint Focus",
            {"mode": "countdown", "durationSeconds": 300, "initialElapsedSeconds": 0, "autoStart": False},
        ),
        (
            "live-counter",
            "MRR Counter",
            {
                "label": "Monthly Recurring Revenue",
                "value": 48200,
                "format": "currency",
                "currency": "USD",
                "delta": "+14%",
                "target": 60000,
                "history": [32000, 36000, 41000, 44500, 48200],
            },
        ),
        (
            "calendar-slice",
            "Today's Blocks",
            {
                "dateLabel": "Sunday, Dec 20",
                "timezone": "CST",
                "events": [
                    {
                        "id": "ev:1",
                        "title": "Screen Layer Review",
                        "start": "10:00",
                        "end": "10:45",
                        "location": "Desk",
                        "tone": "info",
                    },
                    {
                        "id": "ev:2",
                        "title": "Ship xdive.app",
                        "start": "11:00",
                        "end": "11:30",
                        "actor": "actor:brian",
                        "tone": "success",
                    },
                ],
            },
        ),
        (
            "calendar-task",
            "Stage Screen Layer Batch A",
            {
                "taskId": "record:calendar-task:screen-layer:ledger-item-027",
                "status": "In progress",
                "priority": "P1",
                "assignee": "actor:maya",
                "due": "2026-12-20",
                "checklist": [
                    {"id": "s1", "label": "Register Zod schemas", "done": True},
                    {"id": "s2", "label": "Verify in Obscura", "done": False},
                ],
            },
        ),
        (
            "workflow-run",
            "Move Places After Landing",
            {
                "workflowName": "workflow:move-places-after-a-workshop-landing",
                "runId": "run:9001",
                "status": "running",
                "elapsedMs": 1420,
                "steps": [
                    {
                        "id": "st1",
                        "label": "Fetch origin/main",
                        "status": "done",
                        "durationMs": 310,
                        "detail": "HEAD is clean",
                    },
                    {
                        "id": "st2",
                        "label": "Verify readback",
                        "status": "running",
                        "durationMs": 820,
                        "detail": "Checking tools:list",
                    },
                ],
            },
        ),
        (
            "diff-card",
            "renderers.ts",
            {
                "filename": "renderers.ts",
                "before": "const mode = 'legacy';\nreturn renderOld();",
                "after": "const mode = 'canonical';\nreturn renderA2uiWidget();",
                "viewMode": "split",
            },
        ),
        (
            "image-compare",
            "Before / After Render",
            {
                "beforeSrc": sample_svg_data_uri,
                "afterSrc": sample_svg_data_uri,
                "beforeLabel": "Before",
                "afterLabel": "After",
                "initialPosition": 45,
            },
        ),
        (
            "search-result",
            "A2UI v0.9 Spec",
            {
                "query": "A2UI v0.9 catalog schema",
                "summary": "A2UI v0.9 binds reactive data paths to Zod-validated React components.",
                "results": [
                    {
                        "title": "A2UI Protocol Overview",
                        "url": "https://a2ui.org/docs/v0.9",
                        "domain": "a2ui.org",
                        "snippet": "Declarative surfaces created via createSurface and updateComponents.",
                    },
                    {
                        "title": "Screen Look Tokens",
                        "url": "https://app.trillionxpursuits.com/docs/screen-look",
                        "domain": "trillionxpursuits.com",
                        "snippet": "Zero hardcoded hex colors; warm charcoal and warm paper themes.",
                    },
                ],
            },
        ),
        (
            "qr-handoff",
            "Open Layer on iPhone",
            {
                "url": "https://app.trillionxpursuits.com/layer/demo-42",
                "itemRef": "item:demo-42",
                "caption": "Scan with Camera app",
            },
        ),
        (
            "equation",
            "Quadratic Formula",
            {
                "expression": r"x = \frac{-b \pm \sqrt{b^2 - 4 a c}}{2 a}",
                "caption": "Rendered natively with MathML",
            },
        ),
        (
            "live-query",
            "Open Ledger Tasks",
            {
                "database": "trillion_x_pursuits_for_who_runs_it",
                "query": "SELECT id, status FROM calendar_tasks LIMIT 2;",
                "refreshIntervalSeconds": 60,
                "lastRefreshedAt": "09:35:00 UTC",
                "columns": ["id", "status"],
                "rows": [
                    {"id": "ledger-item-015", "status": "Landed, not live"},
                    {"id": "ledger-item-029", "status": "Landed, not live"},
                ],
            },
        ),
        (
            "tool-action",
            "Rebuild Host Bundle",
            {
                "label": "Run Build",
                "toolName": "tool:screens:build-host",
                "description": "Compiles screen-layer-host bundle from source.",
                "params": [{"key": "target", "label": "Target", "value": "production"}],
                "lastOutput": "Built 554kb in 81ms",
            },
        ),
    ]

    assert len(payloads) == len(BATCH_A_KINDS)

    for idx, (kind, title, data) in enumerate(payloads):
        col = idx % 4
        row = idx // 4
        bridge._put_board_item(
            {
                "id": f"item:batch-a:{kind}",
                "kind": kind,
                "title": title,
                "made_by": "actor:maya",
                "x": 20 + col * 380,
                "y": 20 + row * 320,
                "width": 360,
                "height": 280,
                "data": data,
            }
        )

    expected_components = [comp for _, comp, _ in BATCH_A_KINDS]

    with _ThreadedBridgeServer(bridge) as srv:
        res = _obscura_eval(
            f"{srv.url}/screen-layer-host.html?interactive=1",
            f"""
            (() => {{
              const b = window.xdiveLayerBridge;
              const actions = [];
              b.onEvent((ev) => {{
                if (ev.type === 'screen:action') actions.push(ev.payload);
              }});

              const expected = {json.dumps(expected_components)};
              const found = {{}};
              for (const name of expected) {{
                const el = document.querySelector(`[data-a2ui-component="${{name}}"]`);
                found[name] = Boolean(el);
              }}

              const errorAlerts = Array.from(document.querySelectorAll('.sl-a2ui-alert.is-tone-error')).map((e) => e.textContent);
              const surfaceHosts = document.querySelectorAll('[data-testid="a2ui-surface-host"]').length;

              // DOM verification across all 26 mounted React A2uiSurface components
              const videoEl = document.querySelector('[data-a2ui-component="VideoEmbed"]');
              const videoEmbedSrc = videoEl?.dataset?.embedSrc || '';
              const webFrameSandbox = document.querySelector('[data-a2ui-component="WebFrame"] iframe')?.getAttribute('sandbox') || '';
              const waveBars = document.querySelectorAll('[data-a2ui-component="AudioWaveform"] rect.sl-a2ui-wave-bar').length;
              const voiceSegments = document.querySelectorAll('[data-a2ui-component="VoiceLineBubble"] .sl-a2ui-voiceline-seg').length;
              const filePageText = document.querySelector('[data-a2ui-component="FilePreview"] .sl-a2ui-pdf-page')?.textContent || '';
              const byteSliceText = document.querySelector('[data-a2ui-component="FileByteSlice"]')?.textContent || '';
              const runnableStdout = document.querySelector('[data-a2ui-component="RunnableCode"] .sl-a2ui-stdout')?.textContent || '';
              const termLineCount = document.querySelectorAll('[data-a2ui-component="TerminalTail"] .sl-a2ui-term-line').length;
              const chartBars = document.querySelectorAll('[data-a2ui-component="DataChart"] rect.sl-a2ui-chart-bar').length;
              const tableRows = document.querySelectorAll('[data-a2ui-component="EditableTable"] tbody tr').length;
              const mapPins = document.querySelectorAll('[data-a2ui-component="PinMap"] g.sl-a2ui-map-pin').length;
              const svgHasScript = Boolean(document.querySelector('[data-a2ui-component="SvgEditor"] script'));
              const svgRectCount = document.querySelectorAll('[data-a2ui-component="SvgEditor"] rect').length;
              const stickyVal = document.querySelector('[data-a2ui-component="StickyNote"] textarea')?.value || '';
              const stickyMode = document.querySelector('[data-a2ui-component="StickyNote"]')?.dataset?.sourceMode || '';
              const timerReadout = document.querySelector('[data-a2ui-component="TimerCard"] [data-testid="timer-readout"]')?.textContent || '';
              const counterText = document.querySelector('[data-a2ui-component="LiveCounter"] .sl-a2ui-counter-value')?.textContent || '';
              const calEvents = document.querySelectorAll('[data-a2ui-component="CalendarSlice"] .sl-a2ui-cal-event').length;
              const taskSteps = document.querySelectorAll('[data-a2ui-component="CalendarTaskCard"] [role="checkbox"]').length;
              const workflowSteps = document.querySelectorAll('[data-a2ui-component="WorkflowRunCard"] .sl-a2ui-run-step').length;
              const diffMode = document.querySelector('[data-a2ui-component="DiffCard"]')?.dataset?.diffMode || '';
              const compareSliderVal = document.querySelector('[data-a2ui-component="ImageCompareSlider"] input[type="range"]')?.value || '';
              const searchItems = document.querySelectorAll('[data-a2ui-component="SearchResultCard"] .sl-a2ui-search-item').length;
              const qrModules = document.querySelectorAll('[data-a2ui-component="QrHandoffCard"] rect.sl-a2ui-qr-fg').length;
              const mathHasFrac = Boolean(document.querySelector('[data-a2ui-component="EquationCard"] mfrac'));
              const mathHasSqrt = Boolean(document.querySelector('[data-a2ui-component="EquationCard"] msqrt'));
              const mathHasSup = Boolean(document.querySelector('[data-a2ui-component="EquationCard"] msup'));
              const liveQueryRows = document.querySelectorAll('[data-a2ui-component="LiveQueryCard"] tbody tr').length;

              // Trigger real interactive React handlers across components & capture canonical A2UI actions
              const clickBtn = (selector, textMatch) => {{
                const btns = Array.from(document.querySelectorAll(selector));
                const target = textMatch ? btns.find((b) => b.textContent.trim() === textMatch) : btns[0];
                if (target) target.click();
              }};

              clickBtn('[data-a2ui-component="VideoEmbed"] button', 'Open');
              clickBtn('[data-a2ui-component="SocialPostCard"] .sl-a2ui-social-actions button');
              clickBtn('[data-a2ui-component="AudioWaveform"] .sl-a2ui-play-btn');
              clickBtn('[data-a2ui-component="VoiceLineBubble"] .sl-a2ui-play-btn');
              clickBtn('[data-a2ui-component="FilePreview"] button', 'Open');
              clickBtn('[data-a2ui-component="FileByteSlice"] button', 'Next range');
              clickBtn('[data-a2ui-component="RunnableCode"] .sl-a2ui-btn', 'Run');
              clickBtn('[data-a2ui-component="TerminalTail"] button', 'Stop');
              clickBtn('[data-a2ui-component="EditableTable"] button', '+ Row');
              const secondPin = document.querySelectorAll('[data-a2ui-component="PinMap"] g.sl-a2ui-map-pin')[1];
              if (secondPin) secondPin.dispatchEvent(new MouseEvent('click', {{ bubbles: true }}));
              clickBtn('[data-a2ui-component="SvgEditor"] button', '+ Shape');
              clickBtn('[data-a2ui-component="StickyNote"] button', 'Pin');
              clickBtn('[data-a2ui-component="LiveCounter"] button', '+1');
              clickBtn('[data-a2ui-component="CalendarSlice"] .sl-a2ui-cal-event');
              const taskCheckbox = document.querySelectorAll('[data-a2ui-component="CalendarTaskCard"] [role="checkbox"]')[1];
              if (taskCheckbox) taskCheckbox.click();
              clickBtn('[data-a2ui-component="WorkflowRunCard"] button', 'Retry');
              clickBtn('[data-a2ui-component="DiffCard"] .sl-a2ui-btn', 'Accept diff');
              clickBtn('[data-a2ui-component="QrHandoffCard"] .sl-a2ui-btn', 'Copy link');
              clickBtn('[data-a2ui-component="LiveQueryCard"] button', 'Refresh');
              clickBtn('[data-a2ui-component="ToolActionButton"] .sl-a2ui-btn');

              return JSON.stringify({{
                found,
                surfaceHosts,
                errorAlerts,
                videoEmbedSrc,
                webFrameSandbox,
                waveBars,
                voiceSegments,
                filePageText,
                byteSliceText,
                runnableStdout,
                termLineCount,
                chartBars,
                tableRows,
                mapPins,
                svgHasScript,
                svgRectCount,
                stickyVal,
                stickyMode,
                timerReadout,
                counterText,
                calEvents,
                taskSteps,
                workflowSteps,
                diffMode,
                compareSliderVal,
                searchItems,
                qrModules,
                mathHasFrac,
                mathHasSqrt,
                mathHasSup,
                liveQueryRows,
                actionNames: actions.map((a) => a.action),
              }});
            }})()
            """,
            wait_s=3,
        )

    missing = [name for name, ok in res["found"].items() if not ok]
    assert not missing, f"Components failed to mount inside A2uiSurface: {missing}"
    assert res["surfaceHosts"] == len(BATCH_A_KINDS)
    assert res["errorAlerts"] == [], f"Unexpected A2UI error alerts: {res['errorAlerts']}"

    assert "youtube-nocookie.com/embed/dQw4w9WgXcQ?start=15" in res["videoEmbedSrc"]
    assert "allow-scripts" in res["webFrameSandbox"]
    assert res["waveBars"] == 8
    assert res["voiceSegments"] == 2
    assert "Page 1: Executive summary" in res["filePageText"]
    assert "Zero-copy range" in res["byteSliceText"] and "blake3:9f86d081884c" in res["byteSliceText"]
    assert res["runnableStdout"].strip() == "2"
    assert res["termLineCount"] == 3
    assert res["chartBars"] == 4
    assert res["tableRows"] == 2
    assert res["mapPins"] == 2
    assert res["svgHasScript"] is False
    assert res["svgRectCount"] == 1
    assert "1 ms rule" in res["stickyVal"] and res["stickyMode"] == "spoken"
    assert res["timerReadout"] == "05:00"
    assert "$48,200" in res["counterText"]
    assert res["calEvents"] == 2
    assert res["taskSteps"] == 2
    assert res["workflowSteps"] == 2
    assert res["diffMode"] == "split"
    assert res["compareSliderVal"] == "45"
    assert res["searchItems"] == 2
    assert res["qrModules"] > 80
    assert res["mathHasFrac"] is True
    assert res["mathHasSqrt"] is True
    assert res["mathHasSup"] is True
    assert res["liveQueryRows"] == 2

    fired = set(res["actionNames"])
    for expected_action in (
        "video-embed:open",
        "social:vote",
        "audio:play",
        "voice-line:play",
        "file:open",
        "files:read-range",
        "code:run",
        "terminal:stop",
        "table:add-row",
        "map:select-pin",
        "svg:update",
        "sticky-note:pin",
        "counter:adjust",
        "calendar:select-event",
        "calendar-task:toggle-step",
        "workflow-run:action",
        "diff:accept",
        "qr:copy",
        "live-query:refresh",
        "tool:run",
    ):
        assert expected_action in fired, f"Expected A2UI action '{expected_action}' not emitted; got {sorted(fired)}"


def test_direct_a2ui_v09_composition_and_patch_revert_for_batch_a_components(tmp_path: Path) -> None:
    """Prove new components compose directly inside native A2UI v0.9 `messages` and support patch/revert."""
    bridge = ScreenLayerBridge(
        data_dir=tmp_path / "data",
        port=0,
        url_file=tmp_path / "screen-layer-url",
    )

    bridge._put_board_item(
        {
            "id": "item:composed-batch-a",
            "kind": "screen",
            "title": "Composed Screen",
            "made_by": "actor:maya",
            "x": 40,
            "y": 40,
            "width": 520,
            "height": 480,
            "data": {
                "level": 2,
                "messages": [
                    {
                        "version": "v0.9",
                        "createSurface": {
                            "surfaceId": "surface:composed",
                            "catalogId": "urn:xdive:screen-layer:v0.9",
                        },
                    },
                    {
                        "version": "v0.9",
                        "updateComponents": {
                            "surfaceId": "surface:composed",
                            "components": [
                                {"id": "root", "component": "Column", "children": ["ch1", "eq1", "qr1"]},
                                {
                                    "id": "ch1",
                                    "component": "DataChart",
                                    "title": "Throughput",
                                    "chartType": "area",
                                    "points": [
                                        {"label": "A", "value": 10},
                                        {"label": "B", "value": 25},
                                    ],
                                },
                                {
                                    "id": "eq1",
                                    "component": "EquationCard",
                                    "title": "Energy",
                                    "expression": "E = m c^2",
                                },
                                {
                                    "id": "qr1",
                                    "component": "QrHandoffCard",
                                    "title": "Phone Link",
                                    "url": "https://app.trillionxpursuits.com/",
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
              const b = window.xdiveLayerBridge;
              const hasChart = Boolean(document.querySelector('[data-a2ui-component="DataChart"] path.sl-a2ui-chart-area'));
              const hasEq = Boolean(document.querySelector('[data-a2ui-component="EquationCard"] msup'));
              const hasQr = document.querySelectorAll('[data-a2ui-component="QrHandoffCard"] rect.sl-a2ui-qr-fg').length > 60;

              const item = b.getState().items.find((i) => i.id === 'item:composed-batch-a');
              const rootVer = item.version_tree.rootId;
              const patched = b.patchScreenItem(
                'item:composed-batch-a',
                [{ op: 'replace', path: '/1/updateComponents/components/1/title', value: 'Throughput (v2)' }],
                'actor:maya',
                'update chart title'
              );
              const reverted = b.revertScreenItem('item:composed-batch-a', rootVer, 'actor:maya');

              return JSON.stringify({
                hasChart,
                hasEq,
                hasQr,
                patchedTitle: patched.recipe[1].updateComponents.components[1].title,
                revertedTitle: reverted.recipe[1].updateComponents.components[1].title,
                revertedKind: reverted.kind,
              });
            })()
            """,
            wait_s=2,
        )

    assert res["hasChart"] is True
    assert res["hasEq"] is True
    assert res["hasQr"] is True
    assert res["patchedTitle"] == "Throughput (v2)"
    assert res["revertedTitle"] == "Throughput"
    assert res["revertedKind"] == "revert"
