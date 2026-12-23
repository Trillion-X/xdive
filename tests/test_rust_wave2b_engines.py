"""End-to-end tests for Rust Wave 2B native arm64 engines:
1. `frame-diff-engine` (tools/capture-the-screen/do-work/rust)
2. `step-log-engine` (tools/keep-a-step-log/do-work/rust)
3. `space-layer-engine` (tools/share-cursors-between-people-and-computers/do-work/rust)
"""

from __future__ import annotations

import json
import os
import subprocess
from importlib.resources import files
from pathlib import Path

from PIL import Image, ImageDraw

from xdive import capture_policy, tools_root
from xdive._budag import load_tool_file
from xdive.room import step_log as room_step_log
from xdive.server import space_layers
from xdive.types import DisplayGeometry


def test_brain_tools_declares_all_wave2b_rust_binaries_and_dylibs():
    manifest = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))["tools"]

    assert "do-work/rust/target/release/frame-diff-engine" in manifest["capture-the-screen"]["files"]
    assert "do-work/rust/target/release/libframe_diff_engine.dylib" in manifest["capture-the-screen"]["files"]

    assert "do-work/rust/target/release/step-log-engine" in manifest["keep-a-step-log"]["files"]
    assert "do-work/rust/target/release/libstep_log_engine.dylib" in manifest["keep-a-step-log"]["files"]
    assert "read-data/presence-policy.json" in manifest["keep-a-step-log"]["files"]

    assert (
        "do-work/rust/target/release/space-layer-engine"
        in manifest["share-cursors-between-people-and-computers"]["files"]
    )
    assert (
        "do-work/rust/target/release/libspace_layer_engine.dylib"
        in manifest["share-cursors-between-people-and-computers"]["files"]
    )
    assert "read-data/space-layer-policy.json" in manifest["share-cursors-between-people-and-computers"]["files"]


def test_zero_home_path_leaks_in_all_wave2b_release_artifacts():
    home = os.environ.get("HOME", "").encode("utf-8")
    assert home
    root = tools_root.root()
    artifacts = [
        root / "capture-the-screen" / "do-work" / "rust" / "target" / "release" / "frame-diff-engine",
        root / "capture-the-screen" / "do-work" / "rust" / "target" / "release" / "libframe_diff_engine.dylib",
        root / "keep-a-step-log" / "do-work" / "rust" / "target" / "release" / "step-log-engine",
        root / "keep-a-step-log" / "do-work" / "rust" / "target" / "release" / "libstep_log_engine.dylib",
        root
        / "share-cursors-between-people-and-computers"
        / "do-work"
        / "rust"
        / "target"
        / "release"
        / "space-layer-engine",
        root
        / "share-cursors-between-people-and-computers"
        / "do-work"
        / "rust"
        / "target"
        / "release"
        / "libspace_layer_engine.dylib",
    ]
    for path in artifacts:
        assert path.is_file(), f"missing release artifact: {path}"
        assert home not in path.read_bytes(), f"HOME path leaked in {path}"


def test_frame_diff_engine_live_dylib_diff_dhash_coords_and_bench():
    rb = capture_policy.ring_buffer_module()
    assert rb._rust_bridge.is_loaded() is True

    # Localized badge detection + dHash64
    prev = Image.new("L", (96, 60), 24)
    curr = prev.copy()
    ImageDraw.Draw(curr).rectangle([48, 30, 51, 33], fill=240)
    m = capture_policy.measure_change(prev, curr)
    assert m.changed is True
    assert m.changed_pixels == 16
    assert m.changed_box is not None
    assert m.changed_box.as_tuple() == (500.0, 500.0, 541.67, 566.67)
    assert m.dhash >= 0

    same = capture_policy.measure_change(curr, curr)
    assert same.changed is False
    assert same.dhash_hamming == 0

    # Coordinate round-trip via Rust
    mapper = capture_policy.make_coordinate_mapper()
    disp = DisplayGeometry(
        display_id=2, x=-1920.0, y=100.0, width_pt=1920.0, height_pt=1200.0, scale=2.0, is_main=False
    )
    assert mapper.to_display_points(375.0, 625.0, disp) == (-1200.0, 850.0)

    # Real CLI bench < 1 ms p95
    bin_path = (
        tools_root.root() / "capture-the-screen" / "do-work" / "rust" / "target" / "release" / "frame-diff-engine"
    )
    out = json.loads(subprocess.check_output([str(bin_path), "bench"], text=True))
    assert out["ok"] is True
    assert out["frame_diff_p95_us"] < 1000.0
    assert out["coords_p95_us"] < 1000.0


def test_step_log_engine_live_dylib_ndjson_events_presence_and_bench(tmp_path: Path):
    prog = room_step_log._program()
    assert prog._RUST_BRIDGE is not None and prog._RUST_BRIDGE.is_loaded() is True

    # Local fallback step log append + read + legacy back-compat
    sl = prog.LocalFallbackStepLog(data_dir=tmp_path)
    sl.keep("Neon", "click 100 200", point=(100, 200), outcome="done", reason="save")
    rows = sl.read()
    assert len(rows) == 1
    assert rows[0]["agent"] == "Neon"
    assert rows[0]["point"] == [100, 200]
    assert prog.lit("o'hara\x00") == "'o''hara'"

    # Sequenced event store backed by Rust
    ev_mod = load_tool_file("keep-a-step-log", "do-work/event_store.py", module_name="xdive_test_event_store")
    assert ev_mod._RUST_BRIDGE is not None and ev_mod._RUST_BRIDGE.is_loaded() is True
    st = ev_mod.Store(tmp_path)
    ev1 = st.add("job-1", "step", "started", ok=True)
    ev2 = st.add("", "heard", "hey neon")
    assert (ev1["seq"], ev2["seq"]) == (1, 2)
    reloaded = ev_mod.Store(tmp_path)
    assert reloaded.last_seq() == 2
    assert len(reloaded.words_since(1)) == 1

    # DATA-driven presence reducer: merge, preserve metadata, strip mcp_<hex>, derive on_call, evict stale
    red = prog.reduce_presence(
        existing=[
            {"id": "present:neon", "name": "Neon", "voice": "af_nova", "updated_at": 900.0},
            {"id": "session:stale", "name": "StaleBot", "updated_at": 500.0},
        ],
        incoming=[
            {"id": "present:neon", "name": "Neon", "working_on": "wave2b", "updated_at": 995.0},
            {"id": "client:anon", "name": "mcp_deadbeef99", "source": "socket", "updated_at": 999.0},
        ],
        now=1000.0,
    )
    assert red["ok"] is True
    assert red["evicted_ids"] == ["session:stale"]
    assert red["active_count"] == 1
    assert red["on_call_count"] == 1
    assert red["actors"][0]["voice"] == "af_nova"
    assert red["actors"][0]["working_on"] == "wave2b"

    # Real CLI bench < 1 ms p95
    bin_path = tools_root.root() / "keep-a-step-log" / "do-work" / "rust" / "target" / "release" / "step-log-engine"
    out = json.loads(subprocess.check_output([str(bin_path), "bench"], text=True))
    assert out["ok"] is True
    assert out["presence_p95_us"] < 1000.0
    assert out["ndjson_append_p95_us"] < 1000.0
    assert out["ndjson_read500_p95_us"] < 1000.0


def test_space_layer_engine_live_dylib_acl_filter_blake3_cursor_and_bench():
    sl_mod = space_layers.space_layer_module()
    assert sl_mod._RUST_BRIDGE is not None and sl_mod._RUST_BRIDGE.is_loaded() is True

    # BLAKE3 raw identity parity
    ident = sl_mod.identity_of(b"xdive-wave2b")
    assert ident.startswith("1f:") and len(ident) == 67

    # Fail-closed ACL + lens filter through Rust
    store = space_layers.new_store()
    store.grant({"space_id": "s1", "actor_id": "alice", "role": "owner", "state": "member"})
    store.grant({"space_id": "s1", "actor_id": "viewer", "role": "readonly", "state": "member"})
    store.publish(
        {
            "item_id": "cur-1",
            "space_id": "s1",
            "layer_id": "layer:alice",
            "actor_id": "alice",
            "actor_kind": "person",
            "made_by": "alice",
            "kind": "cursor",
            "payload": {"x": 500, "y": 500},
        },
        requester_actor_id="alice",
    )
    visible = store.read_space("s1", requester_actor_id="viewer")
    assert len(visible) == 1 and visible[0].item_id == "cur-1"

    # Real CLI bench < 1 ms p95
    bin_path = (
        tools_root.root()
        / "share-cursors-between-people-and-computers"
        / "do-work"
        / "rust"
        / "target"
        / "release"
        / "space-layer-engine"
    )
    out = json.loads(subprocess.check_output([str(bin_path), "bench"], text=True))
    assert out["ok"] is True
    assert out["filter1000_p95_us"] < 1000.0
    assert out["blake3_64k_p95_us"] < 1000.0
    assert out["cursor50_p95_us"] < 1000.0
