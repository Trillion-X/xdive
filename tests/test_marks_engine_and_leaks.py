"""End-to-end tests for Rust `marks-engine` (10th native arm64 crate), generic
`tools/addressed-marks` + `tools/agent-cursor` extractions, and 0-HOME-leak hygiene
across all 10 Rust crates.
"""

from __future__ import annotations

import json
import os
import subprocess
import time
from dataclasses import dataclass
from importlib.resources import files

from xdive import marks_adapter, tools_root


@dataclass
class _Cmd:
    verb: str
    args: dict
    raw: str
    index: int = 0
    source: str | None = None


class _FakeElements:
    table_id = "tbl-1"

    def get(self, num: int):
        return {"id": num, "label": "Save"} if num == 7 else None


def test_brain_tools_declares_marks_engine_and_agent_cursor():
    manifest = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))["tools"]
    am = manifest["addressed-marks"]["files"]
    assert "do-work/_rust_bridge.py" in am
    assert "do-work/marks_grammar.py" in am
    assert "do-work/rust/target/release/marks-engine" in am
    assert "do-work/rust/target/release/libmarks_engine.dylib" in am

    ac = manifest["agent-cursor"]["files"]
    assert "do-work/agent_cursor.py" in ac
    assert "read-data/cursor-collection.json" in ac


def test_zero_home_leaks_and_rpath_across_all_10_rust_crates():
    home = os.environ.get("HOME", "").encode("utf-8")
    assert home
    root = tools_root.root()
    crates = [
        ("actor-rows-from-ai-sessions", "actor-discovery", "libactor_discovery.dylib"),
        ("addressed-marks", "marks-engine", "libmarks_engine.dylib"),
        ("capture-and-play-live-audio", "live-audio-dsp", "liblive_audio_dsp.dylib"),
        ("capture-the-screen", "frame-diff-engine", "libframe_diff_engine.dylib"),
        ("check-an-action-before-an-ai-takes-it", "action-gate", "libaction_gate.dylib"),
        ("give-each-ai-a-name-and-voice", "seat-assigner", "libseat_assigner.dylib"),
        ("keep-a-step-log", "step-log-engine", "libstep_log_engine.dylib"),
        ("know-who-is-in-this", "speaker-attribution", "libspeaker_attribution.dylib"),
        ("share-cursors-between-people-and-computers", "space-layer-engine", "libspace_layer_engine.dylib"),
        ("talk-to-my-ais-by-voice", "turn-router", "libturn_router.dylib"),
    ]
    for tool_name, bin_name, lib_name in crates:
        rel_dir = root / tool_name / "do-work" / "rust" / "target" / "release"
        for fname in (bin_name, lib_name):
            artifact = rel_dir / fname
            assert artifact.is_file(), f"missing release artifact: {artifact}"
            assert home not in artifact.read_bytes(), f"HOME path leaked in {artifact}"
        dylib = rel_dir / lib_name
        install_id = subprocess.check_output(["otool", "-D", str(dylib)], text=True).strip().splitlines()[-1]
        assert install_id == f"@rpath/{lib_name}", f"bad install_name for {dylib}: {install_id}"


def test_generic_tools_have_zero_brand_taint():
    root = tools_root.root()
    paths = [
        root / "addressed-marks" / "do-work" / "_rust_bridge.py",
        root / "addressed-marks" / "do-work" / "marks_grammar.py",
        root / "addressed-marks" / "do-work" / "rust" / "src" / "lib.rs",
        root / "addressed-marks" / "do-work" / "rust" / "src" / "main.rs",
        root / "agent-cursor" / "do-work" / "agent_cursor.py",
    ]
    for p in paths:
        low = p.read_text(encoding="utf-8").lower()
        assert "xdive" not in low, f"brand taint 'xdive' in generic tool {p}"
        assert "freefall" not in low, f"brand taint 'freefall' in generic tool {p}"


def test_marks_engine_live_dylib_parse_to_frame_format_and_op():
    bridge = marks_adapter._grammar_mod._RUST_BRIDGE
    assert bridge is not None and bridge.is_loaded() is True

    def bounds(x, y):
        return 0 <= x < 1000 and 0 <= y < 1000

    # Circle with label, @id, keep
    c = marks_adapter.parse(
        "circle",
        "circle",
        '500 500 100 "Target" @m1 keep',
        'circle 500 500 100 "Target" @m1 keep',
        0,
        bounds,
        (1000, 1000),
        None,
        _Cmd,
    )
    assert c.verb == "circle"
    assert (c.args["x"], c.args["y"], c.args["r"], c.args["label"], c.args["id"], c.args["keep"]) == (
        500,
        500,
        100,
        "Target",
        "m1",
        True,
    )

    framed = marks_adapter.to_frame(c, 1280, 800)
    assert (framed.args["x"], framed.args["y"], framed.args["r"]) == (640, 400, 104)
    assert framed.raw == 'circle 640 400 104 "Target" @m1 keep'

    # Alias rect -> box + clamping at edge
    b = marks_adapter.parse(
        "rect", "rect", "900 900 300 300", "rect 900 900 300 300", 1, bounds, (1000, 1000), None, _Cmd
    )
    assert b.verb == "box"
    bf = marks_adapter.to_frame(b, 1000, 1000)
    assert (bf.args["x"], bf.args["y"], bf.args["w"], bf.args["h"]) == (900, 900, 100, 100)

    # Prose vs clear @id
    assert (
        marks_adapter.parse(
            "clear", "Clear", "the search box", "Clear the search box", 0, bounds, (1000, 1000), None, _Cmd
        )
        is None
    )
    cl = marks_adapter.parse("clear", "clear", "@m1 @m2", "clear @m1 @m2", 0, bounds, (1000, 1000), None, _Cmd)
    assert cl.verb == "clear" and cl.args == {"ids": ["m1", "m2"]}

    # Element-anchored mark
    el = marks_adapter.parse("box", "box", '#7 "Save"', 'box #7 "Save"', 0, bounds, (1000, 1000), _FakeElements(), _Cmd)
    assert el.verb == "el_box" and el.args["el"] == 7 and el.args["table"] == "tbl-1"

    # Out of bounds rejected via custom bounds callable
    oob = marks_adapter.parse(
        "circle", "circle", "1500 500 20", "circle 1500 500 20", 0, bounds, (1000, 1000), None, _Cmd
    )
    assert type(oob).__name__ == "Rejected" and "outside screenshot" in oob.reason

    # Arrow collapse rejected on to_frame
    arr = marks_adapter.parse(
        "arrow", "arrow", "500 500 501 500", "arrow 500 500 501 500", 0, bounds, (1000, 1000), None, _Cmd
    )
    collapsed = marks_adapter.to_frame(arr, 100, 100)
    assert type(collapsed).__name__ == "Rejected" and "two different points" in collapsed.reason

    # command_to_operation normalizes pen deltas into canonical operation record
    op = marks_adapter.command_to_operation('pen 10 20 15 10 20 -5 "Trace"', made_by="actor:xdive")
    assert op["made_by"] == "actor:xdive"
    assert op["tool_ref"] == "tool:draw"
    assert op["body"]["style"]["glow"] is False
    pts = [p["values"] for p in op["body"]["coordinate_sets"][0]["points"]]
    assert pts == [[10.0, 20.0], [25.0, 30.0], [45.0, 25.0]]


def test_marks_engine_cli_and_ffi_benchmarks_sub_millisecond():
    bin_path = tools_root.root() / "addressed-marks" / "do-work" / "rust" / "target" / "release" / "marks-engine"
    bench = json.loads(subprocess.check_output([str(bin_path), "bench"], text=True))
    assert bench["ok"] is True
    assert bench["parse_p95_us"] < 1000.0
    assert bench["to_frame_p95_us"] < 1000.0
    assert bench["format_line_p95_us"] < 1000.0
    assert bench["normalize_op_p95_us"] < 1000.0

    # Measure Python->Rust ctypes FFI p95 latency over 500 iterations
    samples = []
    for _ in range(500):
        t0 = time.perf_counter_ns()
        c = marks_adapter.parse(
            "circle", "circle", '500 400 80 "Go" @g1', 'circle 500 400 80 "Go" @g1', 0, None, (1000, 1000), None, _Cmd
        )
        _ = marks_adapter.to_frame(c, 1280, 800)
        samples.append((time.perf_counter_ns() - t0) / 1000.0)
    samples.sort()
    ffi_p95_us = samples[int(len(samples) * 0.95)]
    assert ffi_p95_us < 1000.0
