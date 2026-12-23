"""Comprehensive tests for Screen Layer Realization Ledger Batch B:
- Attention-region algebra (`tools/addressed-marks/do-work/attention_regions.py` + Rust `libmarks_engine`)
- Spoken-drafting mark stream (`tools/addressed-marks/do-work/spoken_draft.py`)
- Open DATA gesture-steering table & camera/hand steering (`tools/share-cursors-between-people-and-computers/`)
"""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
ADDRESSED_MARKS_DIR = REPO_ROOT / "tools" / "addressed-marks"
SHARE_CURSORS_DIR = REPO_ROOT / "tools" / "share-cursors-between-people-and-computers"


def _load_mod(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


ATTN = _load_mod(ADDRESSED_MARKS_DIR / "do-work" / "attention_regions.py", "test_batch_b_attention_regions")
DRAFT = _load_mod(ADDRESSED_MARKS_DIR / "do-work" / "spoken_draft.py", "test_batch_b_spoken_draft")
STORE = _load_mod(ADDRESSED_MARKS_DIR / "do-work" / "marks_store.py", "test_batch_b_marks_store")
GESTURE = _load_mod(SHARE_CURSORS_DIR / "do-work" / "gesture_tracker.py", "test_batch_b_gesture_tracker")

# fingers.py imports sibling `rows`, so add share-cursors do-work temporarily while loading
_sc_dw = str(SHARE_CURSORS_DIR / "do-work")
if _sc_dw not in sys.path:
    sys.path.insert(0, _sc_dw)
FINGERS = _load_mod(SHARE_CURSORS_DIR / "do-work" / "fingers.py", "test_batch_b_fingers")


@dataclass
class _LM:
    x: float
    y: float
    z: float = 0.0


# ---------------------------------------------------------------- Hygiene & Native Rust Checks


def test_zero_brand_taint_and_zero_home_leak_in_batch_b_artifacts():
    generic_files = [
        ADDRESSED_MARKS_DIR / "read-data" / "attention-kinds.json",
        ADDRESSED_MARKS_DIR / "do-work" / "attention_regions.py",
        ADDRESSED_MARKS_DIR / "do-work" / "spoken_draft.py",
        ADDRESSED_MARKS_DIR / "do-work" / "_rust_bridge.py",
        ADDRESSED_MARKS_DIR / "do-work" / "rust" / "src" / "lib.rs",
        ADDRESSED_MARKS_DIR / "do-work" / "rust" / "src" / "main.rs",
        SHARE_CURSORS_DIR / "read-data" / "default-gestures.json",
        SHARE_CURSORS_DIR / "do-work" / "gesture_tracker.py",
        SHARE_CURSORS_DIR / "do-work" / "fingers.py",
    ]
    for p in generic_files:
        low = p.read_text(encoding="utf-8").lower()
        assert "xdive" not in low, f"brand taint 'xdive' found in {p}"
        assert "freefall" not in low, f"brand taint 'freefall' found in {p}"

    home = os.environ.get("HOME", "").encode("utf-8")
    assert home
    rel = ADDRESSED_MARKS_DIR / "do-work" / "rust" / "target" / "release"
    for fname in ("marks-engine", "libmarks_engine.dylib"):
        art = rel / fname
        assert art.is_file()
        assert home not in art.read_bytes(), f"HOME path leaked in {art}"
    install_id = (
        subprocess.check_output(["otool", "-D", str(rel / "libmarks_engine.dylib")], text=True).strip().splitlines()[-1]
    )
    assert install_id == "@rpath/libmarks_engine.dylib"


def test_rust_attention_region_parity_and_sub_millisecond_ffi():
    mark = {"x": 200, "y": 150, "r": 60}
    rust_res = ATTN.compute_mark_bbox(mark, kind="circle", surface_size=(1280, 800), use_rust=True)
    py_res = ATTN.compute_mark_bbox(mark, kind="circle", surface_size=(1280, 800), use_rust=False)
    assert rust_res["engine"] == "rust"
    assert py_res["engine"] == "python"
    assert rust_res["bbox"] == py_res["bbox"] == {"x": 140.0, "y": 90.0, "width": 120.0, "height": 120.0}
    assert rust_res["crop_box"] == py_res["crop_box"] == {"x": 128.0, "y": 78.0, "width": 144.0, "height": 144.0}
    assert rust_res["side_card_anchor"] == py_res["side_card_anchor"]

    # Sub-millisecond FFI p95 check over 400 calls
    samples_us = []
    for _ in range(400):
        t0 = time.perf_counter_ns()
        _ = ATTN.compute_mark_bbox(mark, kind="circle", surface_size=(1280, 800), use_rust=True)
        samples_us.append((time.perf_counter_ns() - t0) / 1000.0)
    samples_us.sort()
    p95 = samples_us[int(len(samples_us) * 0.95)]
    assert p95 < 1000.0, f"attention-region Rust FFI p95 {p95:.2f}us exceeded 1ms budget"


# ---------------------------------------------------------------- Attention Region Algebra (ledger:attention:*)


def test_ledger_attention_001_open_data_row_shape_and_custom_kind():
    reg = ATTN.AttentionKindRegistry.load_default()
    # Custom open DATA kind not in starter JSON is accepted openly (no closed enum!)
    row = ATTN.build_attention_row(
        actor="person:alice",
        kind="acoustic_beacon",
        region=ATTN.make_display_region({"x": 10, "y": 20, "width": 80, "height": 40}, display_id="display:1"),
        time="2026-12-20T10:00:00Z",
        target_actor="ai:explainer",
        registry=reg,
    )
    assert row["actor"] == "person:alice"
    assert row["kind"] == "acoustic_beacon"
    assert row["region"]["space"] == "display"
    assert row["time"] == "2026-12-20T10:00:00Z"
    assert row["target_actor"] == "ai:explainer"

    # Registering a new kind & custom binding purely as DATA works seamlessly
    reg.register_kind("double_tap_focus", {"padding_px": 22, "default_binding": "custom-summarize"})
    reg.register_binding("custom-summarize", {"action": "attention.summarize_snippet", "requires_crop": True})
    row2 = ATTN.build_attention_row(
        actor="person:alice",
        kind="double_tap_focus",
        region=ATTN.make_display_region({"x": 50, "y": 60, "width": 100, "height": 50}, display_id="display:1"),
        target_actor="ai:reader",
        registry=reg,
    )
    assert row2["binding"]["name"] == "custom-summarize"
    assert row2["binding"]["action"] == "attention.summarize_snippet"


def test_ledger_attention_002_circle_lasso_underline_crop_ocr_and_actor_bindings():
    ocr_tokens = [
        {"text": "Revenue", "x": 110, "y": 110, "width": 70, "height": 22, "confidence": 0.98},
        {"text": "grew", "x": 185, "y": 110, "width": 44, "height": 22, "confidence": 0.95},
        {"text": "42%", "x": 235, "y": 110, "width": 36, "height": 22, "confidence": 0.99},
        {"text": "Footer", "x": 900, "y": 740, "width": 60, "height": 20, "confidence": 0.90},
    ]

    # 1. Circle -> circle-to-explain
    circle_row = ATTN.attention_from_mark(
        {"id": "mark:c1", "shape": "circle", "x": 190, "y": 120, "r": 95},
        actor="person:jibran",
        target_actor="ai:sage",
        binding="circle-to-explain",
        ocr_tokens=ocr_tokens,
        question="Why did this jump?",
        surface={"space": "display", "display_id": "display:main", "display_width": 1440, "display_height": 900},
    )
    assert circle_row["kind"] == "circle"
    assert circle_row["binding"]["name"] == "circle-to-explain"
    assert circle_row["binding"]["action"] == "attention.explain_region"
    assert circle_row["target_actor"] == "ai:sage"
    assert circle_row["crop_box"] == {"x": 83.0, "y": 13.0, "width": 214.0, "height": 214.0}
    assert circle_row["ocr_anchor"]["text"] == "Revenue grew 42%"
    assert circle_row["ocr_anchor"]["token_count"] == 3
    assert circle_row["question"] == "Why did this jump?"
    assert circle_row["side_card_anchor"]["side"] == "right"

    # 2. Lasso -> lasso-to-context
    lasso_row = ATTN.attention_from_mark(
        {"points": [[100, 100], [280, 102], [278, 145], [102, 142]]},
        actor="person:jibran",
        kind="lasso",
        target_actor="ai:researcher",
        binding="lasso-to-context",
        ocr_tokens=ocr_tokens,
    )
    assert lasso_row["kind"] == "lasso"
    assert lasso_row["binding"]["name"] == "lasso-to-context"
    assert lasso_row["binding"]["action"] == "attention.attach_context"
    assert lasso_row["ocr_anchor"]["text"] == "Revenue grew 42%"

    # 3. Underline expands upward into text band + pin-mark-to-actor
    underline_row = ATTN.attention_from_mark(
        {"x1": 108, "y1": 135, "x2": 275, "y2": 136},
        actor="person:jibran",
        kind="underline",
        target_actor="ai:editor",
        binding="pin-mark-to-actor",
        ocr_tokens=ocr_tokens,
    )
    assert underline_row["kind"] == "underline"
    assert underline_row["region"]["box"]["y"] == 95.0  # 135 - 40px underline band
    assert underline_row["ocr_anchor"]["text"] == "Revenue grew 42%"
    assert underline_row["binding"]["name"] == "pin-mark-to-actor"
    assert underline_row["target_actor"] == "ai:editor"


def test_ledger_attention_003_and_004_and_struggle_from_cursors_and_gaze():
    # Point & hover derived from cursor rows for two separate actors
    cursor_samples = [
        {"id": "alice:R-index", "actor": "person:alice", "x": 300.0, "y": 240.0, "pinched": False, "updated_at": 10.0},
        {"id": "alice:R-index", "actor": "person:alice", "x": 304.0, "y": 242.0, "pinched": False, "updated_at": 10.35},
        {"id": "alice:R-index", "actor": "person:alice", "x": 302.0, "y": 241.0, "pinched": True, "updated_at": 10.75},
        {"id": "bob:R-index", "actor": "person:bob", "x": 800.0, "y": 500.0, "pinched": False, "updated_at": 10.75},
    ]
    rows = GESTURE.point_and_hover_from_cursors(cursor_samples)
    alice_kinds = {r["kind"] for r in rows if r["actor"] == "person:alice"}
    bob_kinds = {r["kind"] for r in rows if r["actor"] == "person:bob"}
    assert alice_kinds == {"point", "hover"}
    assert bob_kinds == {"point"}
    hover_row = next(r for r in rows if r["actor"] == "person:alice" and r["kind"] == "hover")
    assert hover_row["dwell_s"] >= 0.6

    # Calibrated gaze -> gaze attention row (`ledger:attention:004`)
    cal = GESTURE.AffineGazeCalibrator()
    # Uncalibrated gaze must fail closed
    with pytest.raises(ValueError, match="not calibrated"):
        GESTURE.gaze_to_attention_row("person:alice", (0.0, 0.0), calibrator=cal)

    # Synthetic clean affine pupil mapping: pupil = (t.x * 0.4 - 0.2, t.y * 0.3 - 0.15)
    samples = [
        GESTURE.Point(
            GESTURE.AffineGazeCalibrator.target(i).x * 0.4 - 0.2,
            GESTURE.AffineGazeCalibrator.target(i).y * 0.3 - 0.15,
        )
        for i in range(9)
    ]
    assert cal.fit(samples) is True
    gaze_row = GESTURE.gaze_to_attention_row(
        "person:alice",
        (0.0, 0.0),  # maps to center (0.5, 0.5)
        calibrator=cal,
        surface_size=(1920.0, 1080.0),
        display_id="display:studio",
        time=12.5,
    )
    assert gaze_row["actor"] == "person:alice"
    assert gaze_row["kind"] == "gaze"
    assert gaze_row["time"] == 12.5
    assert gaze_row["region"]["display_id"] == "display:studio"
    assert abs(gaze_row["normalized_gaze"]["x"] - 0.5) < 0.02
    assert abs(gaze_row["normalized_gaze"]["y"] - 0.5) < 0.02
    assert abs((gaze_row["region"]["box"]["x"] + gaze_row["region"]["box"]["width"] / 2) - 960.0) < 5.0

    # Struggle signal (back-and-forth + dwell from cursor rows)
    struggle_samples = [
        {"actor": "person:alice", "x": 400.0, "y": 300.0, "updated_at": 1.0},
        {"actor": "person:alice", "x": 440.0, "y": 302.0, "updated_at": 1.3},
        {"actor": "person:alice", "x": 398.0, "y": 301.0, "updated_at": 1.6},
        {"actor": "person:alice", "x": 445.0, "y": 304.0, "updated_at": 1.9},
        {"actor": "person:alice", "x": 402.0, "y": 300.0, "updated_at": 2.3},
    ]
    struggles = GESTURE.detect_struggle_from_cursors(struggle_samples)
    assert len(struggles) == 1
    assert struggles[0]["kind"] == "struggle"
    assert struggles[0]["metrics"]["direction_reversals"] >= 3
    assert struggles[0]["metrics"]["dwell_s"] >= 1.2
    assert struggles[0]["evaluated_by"] == "formula-engine"
    assert "dwell_s >=" in struggles[0]["formula"]

    # Deterministic fallback parity against formula-engine (positive & negative cases)
    fallback_pos = GESTURE.detect_struggle_from_cursors(struggle_samples, use_formula_engine=False)
    assert len(fallback_pos) == 1
    assert fallback_pos[0]["evaluated_by"] == "python-fallback"
    assert fallback_pos[0]["metrics"] == struggles[0]["metrics"]

    calm_samples = [
        {"actor": "person:alice", "x": 100.0, "y": 100.0, "updated_at": 1.0},
        {"actor": "person:alice", "x": 140.0, "y": 100.0, "updated_at": 1.5},
        {"actor": "person:alice", "x": 180.0, "y": 100.0, "updated_at": 2.0},
        {"actor": "person:alice", "x": 220.0, "y": 100.0, "updated_at": 2.5},
    ]
    assert GESTURE.detect_struggle_from_cursors(calm_samples, use_formula_engine=True) == []
    assert GESTURE.detect_struggle_from_cursors(calm_samples, use_formula_engine=False) == []


def test_ledger_attention_009_to_013_multisurface_regions():
    # 009: Multiple monitors -> coordinates per display
    displays = [
        {
            "display_id": "display:left",
            "origin_x": -1920,
            "origin_y": 0,
            "width": 1920,
            "height": 1080,
            "scale_factor": 2.0,
        },
        {
            "display_id": "display:main",
            "origin_x": 0,
            "origin_y": 0,
            "width": 2560,
            "height": 1440,
            "scale_factor": 2.0,
        },
    ]
    hit = ATTN.resolve_display_for_point(-400, 300, displays)
    assert hit is not None and hit["display_id"] == "display:left"
    assert (hit["local_x"], hit["local_y"]) == (1520.0, 300.0)
    disp_reg = ATTN.make_display_region(
        {"x": -400, "y": 300, "width": 100, "height": 80},
        display_id="display:left",
        origin_x=-1920,
        origin_y=0,
        display_width=1920,
        display_height=1080,
        coordinates_are_global=True,
    )
    assert disp_reg["box"] == {"x": 1520.0, "y": 300.0, "width": 100.0, "height": 80.0}
    assert disp_reg["global_box"] == {"x": -400.0, "y": 300.0, "width": 100.0, "height": 80.0}

    # 010: Moving & resizing window -> region follows its window
    win_reg = ATTN.make_window_region(
        {"x": 200, "y": 150, "width": 100, "height": 50},
        window_id="win:42",
        window_frame={"x": 100, "y": 100, "width": 800, "height": 600},
    )
    moved = ATTN.follow_window_move(win_reg, {"x": 500, "y": 220, "width": 800, "height": 600})
    assert moved["box"] == {"x": 600.0, "y": 270.0, "width": 100.0, "height": 50.0}
    resized = ATTN.follow_window_move(win_reg, {"x": 100, "y": 100, "width": 1600, "height": 1200})
    assert resized["box"] == {"x": 300.0, "y": 200.0, "width": 200.0, "height": 100.0}

    # 011: Video frames -> time + box
    vid_reg = ATTN.make_video_frame_region(
        {"x": 320, "y": 180, "width": 200, "height": 120},
        media_id="media:clip-9",
        time_ms=14250,
        fps=30.0,
    )
    assert vid_reg["space"] == "video_frame"
    assert vid_reg["time_ms"] == 14250.0
    assert vid_reg["frame_index"] == 428
    assert vid_reg["box"]["width"] == 200.0

    # 012: PDFs -> page + box
    pdf_reg = ATTN.make_pdf_page_region(
        {"x": 72, "y": 210, "width": 440, "height": 64},
        document_id="doc:contract-v3",
        page_number=7,
        page_width=612,
        page_height=792,
        text_span="Section 4.2 Indemnity",
    )
    assert pdf_reg["space"] == "pdf_page"
    assert pdf_reg["page_number"] == 7
    assert pdf_reg["text_span"] == "Section 4.2 Indemnity"

    # 013: Phone mirroring -> host mirror rect mapped onto phone logical surface (0° and 90° Rust/Py parity)
    phone_0_rust = ATTN.make_phone_surface_region(
        {"x": 150, "y": 200, "width": 100, "height": 200},
        device_id="phone:mirror-1",
        mirror_rect={"x": 100, "y": 100, "width": 400, "height": 800},
        phone_size=(390, 780),
        rotation_deg=0,
        use_rust=True,
    )
    phone_0_py = ATTN.make_phone_surface_region(
        {"x": 150, "y": 200, "width": 100, "height": 200},
        device_id="phone:mirror-1",
        mirror_rect={"x": 100, "y": 100, "width": 400, "height": 800},
        phone_size=(390, 780),
        rotation_deg=0,
        use_rust=False,
    )
    assert phone_0_rust["box"] == phone_0_py["box"] == {"x": 48.75, "y": 97.5, "width": 97.5, "height": 195.0}

    phone_90_rust = ATTN.make_phone_surface_region(
        {"x": 100, "y": 100, "width": 200, "height": 100},
        device_id="phone:mirror-1",
        mirror_rect={"x": 100, "y": 100, "width": 800, "height": 400},
        phone_size=(390, 780),
        rotation_deg=90,
        use_rust=True,
    )
    phone_90_py = ATTN.make_phone_surface_region(
        {"x": 100, "y": 100, "width": 200, "height": 100},
        device_id="phone:mirror-1",
        mirror_rect={"x": 100, "y": 100, "width": 800, "height": 400},
        phone_size=(390, 780),
        rotation_deg=90,
        use_rust=False,
    )
    assert phone_90_rust["box"] == phone_90_py["box"]
    assert phone_90_rust["rotation_deg"] == 90


def test_ledger_attention_014_concurrent_actors_never_merged(tmp_path: Path):
    ledger_file = tmp_path / "attention.jsonl"
    ledger = ATTN.AttentionRegionLedger(store_path=ledger_file)
    same_circle = {"shape": "circle", "x": 500, "y": 320, "r": 55}
    same_time = "2026-12-20T10:15:00.000Z"

    r1 = ledger.record_mark(same_circle, actor="person:alice", target_actor="ai:alpha", time=same_time)
    r2 = ledger.record_mark(same_circle, actor="person:bob", target_actor="ai:beta", time=same_time)

    assert r1["id"] != r2["id"]
    assert len(ledger.list_rows()) == 2
    assert len(ledger.list_rows(actor="person:alice")) == 1
    assert len(ledger.list_rows(actor="person:bob")) == 1
    assert ledger.actors() == ["person:alice", "person:bob"]

    # Reload from JSONL proves append-only durability & zero merging
    reloaded = ATTN.AttentionRegionLedger(store_path=ledger_file)
    assert len(reloaded.list_rows()) == 2
    assert {r["actor"] for r in reloaded.list_rows()} == {"person:alice", "person:bob"}


# ---------------------------------------------------------------- Spoken Drafting Mark Stream (ledger:talk:*)


def test_spoken_draft_stream_incremental_revise_undo_interrupt_and_circle(tmp_path: Path):
    store = STORE.AddressedMarksStore(tmp_path / "marks")
    stream = DRAFT.SpokenDraftStream(
        store=store,
        actor="person:jibran",
        layer_path="/workspace/draft-1",
        anchor=(120.0, 140.0),
    )

    # Incremental partial transcript -> single visible interim text mark (zero box, zero glow)
    p1 = stream.feed_partial("First line is", segment_id="seg-1")
    p2 = stream.feed_partial("First line is ready for review.", segment_id="seg-1")
    assert p1["ref"] != p2["ref"]
    mat_partial = stream.materialize()
    assert len(mat_partial["paths"]) == 1
    assert mat_partial["paths"][0]["text"]["content"] == "First line is ready for review."
    assert mat_partial["paths"][0]["text"]["box"] is False
    assert mat_partial["paths"][0]["style"]["glow"] is False

    # Commit line 0
    c0 = stream.commit()
    assert c0["line"]["index"] == 0
    assert stream.pending_partial() is None
    assert stream.committed_text() == "First line is ready for review."

    # Commit line 1 directly
    c1 = stream.commit(text="Second line states the exact metric: 0.4ms p95.")
    assert c1["line"]["index"] == 1
    assert len(stream.materialize()["paths"]) == 2

    # ledger:talk:009 — Speech interrupted mid-sentence leaves draft at exact last complete edit!
    stream.feed_partial("Third line starts talking about an incomplete thought and cuts", segment_id="seg-3")
    assert len(stream.materialize()["paths"]) == 3
    interrupted = stream.interrupt(reason="mic_cut_mid_sentence")
    assert interrupted["discarded_partial"].startswith("Third line starts")
    assert interrupted["preserved_lines"] == 2
    assert stream.pending_partial() is None
    assert stream.committed_text() == (
        "First line is ready for review.\nSecond line states the exact metric: 0.4ms p95."
    )
    mat_after_interrupt = stream.materialize()
    assert [p["text"]["content"] for p in mat_after_interrupt["paths"]] == [
        "First line is ready for review.",
        "Second line states the exact metric: 0.4ms p95.",
    ]

    # Revise line 1 in place + Undo restores exact prior committed edit
    rev = stream.revise(1, "Second line cites 0.35ms p95 latency.", actor="ai:editor")
    assert rev["previous_text"] == "Second line states the exact metric: 0.4ms p95."
    assert [p["text"]["content"] for p in stream.materialize()["paths"]] == [
        "First line is ready for review.",
        "Second line cites 0.35ms p95 latency.",
    ]

    undone = stream.undo(actor="person:jibran")
    assert undone["undone"] is True
    assert [p["text"]["content"] for p in stream.materialize()["paths"]] == [
        "First line is ready for review.",
        "Second line states the exact metric: 0.4ms p95.",
    ]

    # Reposition appends translate_by_ref
    moved = stream.reposition(30.0, 20.0)
    assert len(moved["moved_refs"]) == 2
    boxes = stream.line_boxes()
    assert boxes[0]["box"]["x"] == 150.0
    assert boxes[0]["box"]["y"] == 160.0

    # ledger:talk:008 — Circle line 1 of the draft -> canonical circle-to-explain attention row
    line1_box = boxes[1]["box"]
    circle_over_line1 = {
        "shape": "circle",
        "x": line1_box["x"] + line1_box["width"] / 2.0,
        "y": line1_box["y"] + line1_box["height"] / 2.0,
        "r": max(line1_box["width"] / 2.0, 24.0),
    }
    ledger = ATTN.AttentionRegionLedger()
    attn_row = stream.circle_draft_region(
        circle_over_line1,
        actor="person:jibran",
        target_actor="ai:editor",
        question="Tighten this metric claim",
        ledger=ledger,
    )
    assert attn_row["kind"] == "draft_circle"
    assert attn_row["binding"]["name"] == "circle-to-explain"
    assert attn_row["target_actor"] == "ai:editor"
    assert "0.4ms p95" in attn_row["ocr_anchor"]["text"]
    assert attn_row["context_anchor"]["draft_id"] == stream.draft_id
    assert len(ledger.list_rows()) == 1


# ---------------------------------------------------------------- Open DATA Gesture Steering & Game Control (ledger:game:*)


def test_open_data_gesture_steering_table_modes_profiles_and_custom_gestures():
    table = GESTURE.GestureBindingTable.load_default()
    assert {"canvas", "decision", "viewport_3d"}.issubset(set(table.list_modes()))

    # Verify pinch/point/wave/two_finger_scroll/fist_stop across modes
    assert table.resolve("pinch", mode="canvas")["action"] == "canvas.pan"
    assert table.resolve("two_finger_scroll", mode="canvas")["action"] == "canvas.zoom"
    assert table.resolve("wave", mode="decision")["action"] == "decision.approve"
    assert table.resolve("fist_stop", mode="decision")["action"] == "decision.dismiss"
    assert table.resolve("plate_steer", mode="viewport_3d")["action"] == "viewport_3d.steer"
    assert table.resolve("fist_stop", mode="viewport_3d")["action"] == "viewport_3d.stop"

    # Arbitrary caller-defined mode & gesture (zero closed enums, zero hardcoded app names)
    table.register_mode(
        "microscope_rig", {"snap_fingers": {"action": "stage.capture_z_stack", "params": {"slices": 12}}}
    )
    dispatched: list[dict] = []
    ev = table.dispatch_gesture(
        "snap_fingers",
        mode="microscope_rig",
        payload={"magnification": "40x"},
        fixture_only=True,
        target_sink=dispatched.append,
    )
    assert ev is not None and ev["action"] == "stage.capture_z_stack"
    assert len(dispatched) == 1 and dispatched[0]["payload"]["magnification"] == "40x"

    # Profile override beats mode & default; None disables fail-closed
    table.register_profile("actor:custom", {"wave": "custom.high_five", "fist_stop": None})
    assert table.resolve("wave", profile_id="actor:custom", mode="decision")["action"] == "custom.high_five"
    assert table.resolve("fist_stop", profile_id="actor:custom", mode="decision") is None


def test_ledger_game_003_004_007_009_011_plate_angle_steering_live_tweak_hand_loss_and_latency():
    # 003: Plate / wheel angle from two hand landmarks (both gesture_tracker & fingers.py)
    assert GESTURE.compute_wheel_angle_deg((0.2, 0.5), (0.8, 0.5)) == 0.0
    ang_cw = GESTURE.compute_wheel_angle_deg((0.2, 0.4), (0.8, 0.6))
    assert ang_cw > 15.0

    # Two-hand landmarks in fingers.py (21 landmarks per hand; wrist=0, middle_mcp=9)
    left_hand = [_LM(0.75, 0.40) for _ in range(21)]  # mirrored x -> 0.25 (screen-left)
    right_hand = [_LM(0.25, 0.60) for _ in range(21)]  # mirrored x -> 0.75 (screen-right, lower -> CW)
    plate_deg = FINGERS.hand_plate_angle_deg([left_hand, right_hand], aspect=1.0)
    assert plate_deg is not None and plate_deg > 18.0
    assert FINGERS.hand_plate_angle_deg([]) is None

    # 004: SteeringController maps frame angle -> fixture steering sink
    ctrl = GESTURE.SteeringController(mode="viewport_3d", fixture_only=True)
    sink_events: list[dict] = []
    # Calibrate slightly tilted neutral plate (5 deg)
    ctrl.calibrate_zero((0.2, 0.5), (0.8, 0.5525))

    # Within dead zone -> 0 steer
    ev0 = ctrl.step_frame(
        now_ms=100.0, angle_deg=ctrl.zero_offset_deg + 1.5, frame_latency_ms=12.0, target_sink=sink_events.append
    )
    assert ev0["active"] is True and ev0["send_input"] is True and ev0["steer"] == 0.0

    # Turn right 30 deg -> positive steer delivered ONLY to fixture sink
    ev1 = ctrl.step_frame(
        now_ms=133.0, angle_deg=ctrl.zero_offset_deg + 30.0, frame_latency_ms=15.0, target_sink=sink_events.append
    )
    assert ev1["send_input"] is True and ev1["steer"] > 0.0
    assert ev1["action"] == "viewport_3d.steer"
    assert ev1["over_steer_guarded"] is False

    # 007: Tweak live controls (sensitivity + dead zone) while driving
    ctrl.tweak(sensitivity=1.8, dead_zone_deg=1.0, smoothing=0.8)
    ev2 = ctrl.step_frame(
        now_ms=166.0, angle_deg=ctrl.zero_offset_deg + 30.0, frame_latency_ms=15.0, target_sink=sink_events.append
    )
    assert ev2["steer"] > ev1["steer"]

    # 011: Latency above control budget -> over-steer guard engages & caps jump
    before_steer = ctrl.steer
    ev_over_budget = ctrl.step_frame(
        now_ms=200.0,
        angle_deg=ctrl.zero_offset_deg - 45.0,  # sharp opposite yank while delayed
        frame_latency_ms=120.0,  # > 80ms budget
        target_sink=sink_events.append,
    )
    assert ev_over_budget["over_steer_guarded"] is True
    assert ev_over_budget["guard_reason"] == "latency_above_budget"
    # Slew cap prevents wild flip across zero on a single delayed frame
    assert abs(ev_over_budget["steer"] - before_steer) <= (ctrl.max_steer_rate_per_s * 0.034 * 0.5) + 0.01

    # Severely stale frame (> 2x control budget) withholds input completely
    count_before_stale = len(sink_events)
    ev_stale = ctrl.step_frame(
        now_ms=250.0,
        angle_deg=ctrl.zero_offset_deg - 45.0,
        frame_latency_ms=220.0,
        target_sink=sink_events.append,
    )
    assert ev_stale["over_steer_guarded"] is True
    assert ev_stale["guard_reason"] == "latency_severely_above_budget"
    assert ev_stale["send_input"] is False
    assert len(sink_events) == count_before_stale

    # 009: Hand or plate leaves frame -> car stops immediately and sends NO input
    count_before_loss = len(sink_events)
    ev_lost = ctrl.step_frame(now_ms=300.0, hand_present=False, target_sink=sink_events.append)
    assert ev_lost["active"] is False
    assert ev_lost["steer"] == 0.0
    assert ev_lost["send_input"] is False
    assert ev_lost["stopped_reason"] == "hand_out_of_frame"
    assert len(sink_events) == count_before_loss

    # Fist-stop immediately zeroes steer and dispatches viewport_3d.stop
    ev_fist = ctrl.step_frame(now_ms=340.0, gesture="fist_stop", target_sink=sink_events.append)
    assert ev_fist["active"] is False and ev_fist["steer"] == 0.0
    assert ev_fist["action"] == "viewport_3d.stop"


def test_ledger_game_006_fixture_only_fence_refuses_global_input(monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    # 1. Direct assert_fixture_only refuses system / global HID modes & actions
    with pytest.raises(GESTURE.GlobalInputRefusedError):
        GESTURE.assert_fixture_only("system", fixture_only=True)
    with pytest.raises(GESTURE.GlobalInputRefusedError):
        GESTURE.assert_fixture_only("fixture", fixture_only=True, global_hid=True)
    with pytest.raises(GESTURE.GlobalInputRefusedError):
        GESTURE.assert_fixture_only("fixture", fixture_only=True, action="system.global_mouse_move")

    # 2. GestureBindingTable.dispatch_gesture refuses global input action when fixture_only=True
    table = GESTURE.GestureBindingTable.load_default()
    table.register_mode("bad_mode", {"pinch": "system.global_click"})
    with pytest.raises(GESTURE.GlobalInputRefusedError):
        table.dispatch_gesture("pinch", mode="bad_mode", fixture_only=True)

    # 3. SteeringController refuses target_mode="system"
    ctrl = GESTURE.SteeringController(mode="viewport_3d", fixture_only=True)
    with pytest.raises(GESTURE.GlobalInputRefusedError):
        ctrl.step_frame(now_ms=10.0, angle_deg=15.0, target_mode="system")

    # 4. fingers.py _post_system & FingerTracker hard-fence Quartz CGEventPost
    with pytest.raises(FINGERS.GlobalInputRefusedError):
        FINGERS._post_system("move", 100.0, 200.0, fixture_only=True)

    monkeypatch.setenv("CURSOR_FIXTURE_ONLY", "1")
    with pytest.raises(FINGERS.GlobalInputRefusedError):
        FINGERS._post_system("down", 100.0, 200.0)
    with pytest.raises(FINGERS.GlobalInputRefusedError):
        FINGERS.FingerTracker("tester", "system", None, str(tmp_path / "c.sqlite"))
