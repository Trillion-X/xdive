"""V46-tl500: LiveEditPlaybackEngine regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "live_edit_playback_engine.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_live_edit_playback", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


lep = _load_mod()


def test_v46_tl500_live_playback_streams_from_recipe_and_blocks_preview_exports() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "youtube",
        "iphone",
        "premiere",
    ):
        assert banned not in src

    eng = lep.LiveEditPlaybackEngine("piece-live-001", fps=30.0)
    r1 = eng.apply_live_edit(
        parent_version=0,
        operation="add",
        clip={
            "clip_id": "a-roll-01",
            "source_file_id": "file:orig-001",
            "original_content_hash": "blake3:aa11bb22cc33",
            "byte_range": {"start_byte": 0, "end_byte": 4_194_304},
            "source_in_sec": 1.5,
            "timeline_start_sec": 0.0,
            "timeline_end_sec": 12.0,
            "layer": 0,
        },
        actor={"actor_id": "actor:editor", "actor_kind": "person"},
    )
    assert r1["version"] == 1

    r2 = eng.apply_live_edit(
        parent_version=1,
        operation="add",
        clip={
            "clip_id": "b-roll-02",
            "source_file_id": "file:broll-002",
            "made_from_ref": "run:edit-step-901",
            "byte_range": {"start_byte": 1024, "end_byte": 2_097_152},
            "source_in_sec": 0.25,
            "timeline_start_sec": 3.0,
            "timeline_end_sec": 7.0,
            "layer": 1,
            "effects": ["crossfade"],
        },
        actor={"actor_id": "actor:assistant", "actor_kind": "ai"},
    )
    assert r2["version"] == 2

    # Live frame resolves both layers directly from byte-range sources with zero export/540p
    frame = eng.resolve_live_frame(4.5, playback_mode="live_recipe_stream")
    assert frame["head_version"] == 2
    assert frame["exported_preview_used"] is False
    assert frame["proxy_540p_used"] is False
    assert frame["frame_index"] == 135
    assert [layer["clip_id"] for layer in frame["active_layers"]] == ["a-roll-01", "b-roll-02"]
    assert frame["active_layers"][0]["source_time_sec"] == pytest.approx(6.0)
    assert frame["active_layers"][1]["source_time_sec"] == pytest.approx(1.75)

    # Exported preview and 540p proxy render both fail closed
    with pytest.raises(lep.LivePlaybackViolationError) as exc_exp:
        eng.resolve_live_frame(4.5, export_preview=True)
    assert exc_exp.value.code == "exported_preview_blocked"

    with pytest.raises(lep.LivePlaybackViolationError) as exc_540:
        eng.resolve_live_frame(4.5, playback_mode="proxy_540p")
    assert exc_540.value.code == "proxy_540p_blocked"

    with pytest.raises(lep.LivePlaybackViolationError) as exc_540h:
        eng.resolve_live_frame(4.5, proxy_height_px=540)
    assert exc_540h.value.code == "proxy_540p_blocked"

    # Non-fast-forward edit fails closed
    with pytest.raises(lep.LivePlaybackViolationError) as exc_ff:
        eng.apply_live_edit(
            parent_version=1,
            operation="remove",
            clip={"clip_id": "b-roll-02"},
        )
    assert exc_ff.value.code == "non_fast_forward_edit"

    # Clip lacking byte-range streaming metadata fails closed
    with pytest.raises(lep.LivePlaybackViolationError) as exc_br:
        eng.apply_live_edit(
            parent_version=2,
            operation="add",
            clip={
                "clip_id": "bad-clip",
                "source_file_id": "file:orig-003",
                "original_content_hash": "blake3:deadbeef",
                "timeline_start_sec": 7.0,
                "timeline_end_sec": 9.0,
            },
        )
    assert exc_br.value.code == "missing_byte_range"


def test_v46_tl500_live_playback_sub_1ms_benchmark() -> None:
    eng = lep.LiveEditPlaybackEngine("piece-bench-001", fps=60.0)
    for i in range(40):
        eng.apply_live_edit(
            parent_version=i,
            operation="add",
            clip={
                "clip_id": f"clip-{i:02d}",
                "source_file_id": f"file:orig-{i:02d}",
                "original_content_hash": f"blake3:hash-{i:02d}",
                "byte_range": {"start_byte": i * 1024, "end_byte": (i + 1) * 65536},
                "source_in_sec": 0.0,
                "timeline_start_sec": float(i * 2),
                "timeline_end_sec": float(i * 2 + 2.5),
                "layer": i % 2,
            },
        )

    for j in range(100):
        eng.resolve_live_frame((j % 80) * 1.0)

    samples_ms: list[float] = []
    for j in range(1000):
        playhead = (j % 80) + 0.25
        t0 = time.perf_counter()
        frame = eng.resolve_live_frame(playhead)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert frame["exported_preview_used"] is False
        assert frame["proxy_540p_used"] is False
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl500 live_edit_playback 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
