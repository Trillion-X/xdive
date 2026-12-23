"""V80-5 Universal Bézier & Customizable Actor Cursor tests.

Verifies:
1. Brand leak elimination: default actor name is "xdive" (never "Freefall") across Swift tool,
   Python glue, conversation planner, and macOS app state.
2. Reusable DATA preset collection (`tools/agent-cursor/read-data/cursor-collection.json`) covering
   solids, linear/angular/radial gradients, animated chromatic prism, Liquid Glass, sculpted shapes,
   SF Symbols, glyphs, and custom normalized polygon/cubic-bezier paths.
3. Python `AgentCursor` protocol helpers for `move`, `point`, `say`, `style`, `group`, `visibility`
   (including N×N actors/groups/time-windowed `until` and mode validation), and `hide`.
4. Live Swift helper execution (`tools/agent-cursor/build/agent-cursor`) proving clean JSONL decoding
   and zero-stderr execution across Bézier moves, custom skins, groups, and visibility transitions.
"""

from __future__ import annotations

import asyncio
import json
import subprocess
import time
from pathlib import Path

import pytest

from xdive.act.agent_cursor import (
    DEFAULT_AGENT,
    DEFAULT_BINARY,
    DEFAULT_COLLECTION,
    VISIBILITY_MODES,
    AgentCursor,
    load_cursor_collection,
)
from xdive.server.conversation import PLANNER_NAME

REPO = Path(__file__).resolve().parents[1]
TOOL_DIR = REPO / "tools" / "agent-cursor"


class RecordingCursor(AgentCursor):
    """Captures outgoing JSONL messages without spawning the macOS overlay."""

    def __init__(self):
        super().__init__(binary="/nonexistent")
        self.messages: list[dict] = []

    def _send(self, message: dict) -> None:
        self.messages.append(message)


def test_brand_defaults_are_xdive_not_freefall():
    assert DEFAULT_AGENT == "xdive"
    assert PLANNER_NAME == "xdive"

    app_state = (REPO / "app" / "Sources" / "XdiveApp" / "AppState.swift").read_text(encoding="utf-8")
    assert 'static let ownAgentName = "xdive"' in app_state

    main_swift = (TOOL_DIR / "Sources" / "main.swift").read_text(encoding="utf-8")
    assert 'let defaultActorName = "xdive"' in main_swift

    # Ensure zero "Freefall" leaks anywhere in tools/agent-cursor (LICENSE-OpenSkydive preserved).
    assert (TOOL_DIR / "LICENSE-OpenSkydive").exists()
    for p in TOOL_DIR.rglob("*"):
        if p.is_file() and "build" not in p.parts and "__pycache__" not in p.parts:
            text = p.read_text(encoding="utf-8")
            assert "freefall" not in text.lower(), f"Brand leak 'Freefall' found in {p}"


def test_cursor_collection_data_has_rich_presets():
    assert DEFAULT_COLLECTION.exists()
    data = load_cursor_collection()
    assert data["version"] == 1
    assert data["defaultPreset"] == "xdive-indigo"

    presets = AgentCursor.list_presets()
    assert len(presets) >= 20

    # Verify all shape kinds are represented in the DATA collection
    shapes = {spec.get("shape") for spec in presets.values()}
    assert {"pointer", "chevron", "ring", "orb", "spark", "symbol", "glyph", "path"}.issubset(shapes)

    # Verify fill varieties: solid hex, linear, angular (animated chromatic prism), radial, glass
    fill_types = set()
    has_animated_prism = False
    for _name, spec in presets.items():
        fill = spec.get("fill")
        if isinstance(fill, str):
            assert fill.startswith("#") or fill == "glass"
            fill_types.add("solid" if fill.startswith("#") else "glass")
        elif isinstance(fill, dict):
            ftype = fill.get("type")
            fill_types.add(ftype)
            if ftype == "angular" and fill.get("animated") is True:
                has_animated_prism = True
    assert {"solid", "linear", "angular", "radial", "glass"}.issubset(fill_types)
    assert has_animated_prism

    # Verify custom normalized path presets (both command-list `path` and polygon `points`)
    assert "origami-dart" in presets and "path" in presets["origami-dart"]
    assert "diamond-kite" in presets and "points" in presets["diamond-kite"]
    assert "bezier-comet" in presets and any(seg.get("cmd") == "C" for seg in presets["bezier-comet"]["path"])

    # Verify SF Symbol & glyph presets (including raccoon actor!)
    assert presets["sf-wand"]["shape"] == "symbol" and presets["sf-wand"]["symbolName"] == "wand.and.stars"
    assert presets["raccoon"]["shape"] == "glyph" and presets["raccoon"]["glyph"] == "🦝"


def test_python_cursor_protocol_ops_and_validation():
    cur = RecordingCursor()

    # Basic move stays compact & backward compatible
    cur.move("xdive", 120, 240, "click button")
    assert cur.messages[-1] == {
        "op": "point",
        "agent": "xdive",
        "x": 120.0,
        "y": 240.0,
        "text": "click button",
    }

    # Move with Bézier/skin/group/persist options
    cur.move(
        "Neon",
        640.5,
        310.25,
        "gliding",
        preset="chromatic-prism",
        skin={"scale": 1.3, "trailStyle": "ribbon", "showLabel": True},
        groups=["builders", "team-a"],
        persist=True,
        idle_timeout=10.0,
        duration=0.35,
    )
    assert cur.messages[-1] == {
        "op": "point",
        "agent": "Neon",
        "x": 640.5,
        "y": 310.25,
        "text": "gliding",
        "preset": "chromatic-prism",
        "skin": {"scale": 1.3, "trailStyle": "ribbon", "showLabel": True},
        "groups": ["builders", "team-a"],
        "persist": True,
        "idleTimeout": 10.0,
        "duration": 0.35,
    }

    # Style op with custom normalized path & Liquid Glass
    custom_skin = {
        "shape": "path",
        "points": [[0.1, 0.1], [0.9, 0.3], [0.55, 0.55], [0.35, 0.9]],
        "fill": {"type": "glass", "colors": ["#E0F2FE", "#C4B5FD"], "animated": True},
        "glowColor": "#818CF8",
        "glowIntensity": 1.4,
        "scale": 1.2,
    }
    cur.style("Alec", preset="liquid-glass", skin=custom_skin, groups=["reviewers"], persist=True)
    assert cur.messages[-1] == {
        "op": "style",
        "agent": "Alec",
        "preset": "liquid-glass",
        "skin": custom_skin,
        "groups": ["reviewers"],
        "persist": True,
    }

    # Group op
    cur.group("Neon", ["builders", "team-a"])
    assert cur.messages[-1] == {"op": "group", "agent": "Neon", "groups": ["builders", "team-a"]}

    # N×N visibility ops
    deadline = 1800000000.5
    for mode in sorted(VISIBILITY_MODES):
        cur.visibility(mode, actors=["Neon", "Alec"], groups=["team-a"], until=deadline)
        assert cur.messages[-1] == {
            "op": "visibility",
            "mode": mode,
            "actors": ["Neon", "Alec"],
            "groups": ["team-a"],
            "until": deadline,
        }

    # Invalid visibility mode raises ValueError
    with pytest.raises(ValueError, match="invalid visibility mode"):
        cur.visibility("bogus")

    # Say and default hide use xdive
    cur.say("Neon", "typing")
    assert cur.messages[-1] == {"op": "text", "agent": "Neon", "text": "typing"}

    cur.hide()
    assert cur.messages[-1] == {"op": "hide", "agent": "xdive"}


def test_async_point_forwards_options_and_writes_cursor_row(monkeypatch):
    cur = RecordingCursor()
    written: list[tuple] = []

    class DummyConn:
        def close(self):
            pass

    monkeypatch.setattr("xdive.act.agent_cursor.cursor_rows.open_store", lambda: DummyConn())
    monkeypatch.setattr(
        "xdive.act.agent_cursor.cursor_rows.put",
        lambda conn, row: written.append(row),
    )

    asyncio.run(
        cur.point(
            "Neon",
            200,
            300,
            "click",
            preset="aurora",
            groups=["builders"],
            persist=True,
            duration=0.06,
        )
    )
    assert len(written) == 1
    assert cur.messages[-1]["op"] == "point"
    assert cur.messages[-1]["preset"] == "aurora"
    assert cur.messages[-1]["groups"] == ["builders"]
    assert cur.messages[-1]["persist"] is True


def test_live_swift_helper_bezier_skins_and_nxn_visibility():
    if not DEFAULT_BINARY.exists():
        pytest.skip(f"agent-cursor binary not built at {DEFAULT_BINARY}")

    proc = subprocess.Popen(
        [str(DEFAULT_BINARY)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    try:
        assert proc.stdout.readline().strip() == "ready"
        now = time.time()
        payloads = [
            # Default actor ("xdive") with persist=True
            {"op": "point", "x": 280, "y": 220, "text": "xdive start", "persist": True},
            {"op": "point", "x": 620, "y": 360, "text": "xdive Bézier arc", "duration": 0.12},
            # Chromatic prism + builders group
            {
                "op": "style",
                "agent": "Neon",
                "preset": "chromatic-prism",
                "groups": ["builders"],
                "skin": {"scale": 1.3},
            },
            {"op": "point", "agent": "Neon", "x": 420, "y": 280, "text": "neon hop 1", "duration": 0.10},
            {"op": "point", "agent": "Neon", "x": 760, "y": 440, "text": "neon hop 2", "duration": 0.10},
            # Custom normalized cubic-bezier path + Liquid Glass + scale clamping boundary test (out-of-range clamped safely)
            {
                "op": "style",
                "agent": "Alec",
                "preset": "liquid-glass",
                "skin": {
                    "shape": "path",
                    "path": [
                        {"cmd": "M", "x": 0.1, "y": 0.1},
                        {"cmd": "C", "c1x": 0.6, "c1y": 0.1, "c2x": 0.9, "c2y": 0.4, "x": 0.85, "y": 0.6},
                        {"cmd": "L", "x": 0.4, "y": 0.9},
                        {"cmd": "Z"},
                    ],
                    "trailStyle": "ribbon",
                    "scale": 9.9,
                    "showLabel": False,
                },
            },
            {"op": "group", "agent": "Alec", "groups": ["reviewers"]},
            {"op": "point", "agent": "Alec", "x": 500, "y": 400, "text": "glass path"},
            # SF Symbol & emoji glyph actors
            {"op": "point", "agent": "Sparky", "x": 340, "y": 480, "preset": "sf-wand", "text": "wand"},
            {"op": "point", "agent": "Bandit", "x": 480, "y": 480, "preset": "raccoon", "text": "raccoon"},
            # N×N visibility: only builders for 120ms, silently update hidden Alec, then verify reveal
            {"op": "visibility", "mode": "only", "groups": ["builders"], "until": now + 0.12},
            {"op": "point", "agent": "Alec", "x": 820, "y": 510, "text": "silent live move while hidden"},
            {"op": "visibility", "mode": "hide", "actors": ["Neon"]},
            {"op": "visibility", "mode": "show", "actors": ["Neon"]},
            {"op": "visibility", "mode": "none"},
            {"op": "visibility", "mode": "all"},
            {"op": "text", "agent": "xdive", "text": "settled"},
            {"op": "hide", "agent": "xdive"},
            {"op": "hide", "agent": "Neon"},
            {"op": "hide", "agent": "Alec"},
            {"op": "hide", "agent": "Sparky"},
            {"op": "hide", "agent": "Bandit"},
        ]
        for msg in payloads:
            proc.stdin.write(json.dumps(msg) + "\n")
            proc.stdin.flush()
            time.sleep(0.015)

        time.sleep(0.18)
        proc.stdin.close()
        rc = proc.wait(timeout=5)
        stderr = proc.stderr.read()
        assert rc == 0, f"agent-cursor exited with {rc}: {stderr}"
        assert stderr == "", f"unexpected stderr from agent-cursor: {stderr!r}"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
