"""V75-A: Content quality gates (true-peak, safe-area, contact-sheet, critic) regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import json
import math
import struct
import sys
import time
import wave
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "content_quality_gates.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75a_content_quality_gates", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


cqg = _load_mod()


def _write_sine_wav(
    path: Path, *, amplitude: float, freq_hz: float = 440.0, sr: int = 16000, duration_s: float = 0.25
) -> None:
    n = int(sr * duration_s)
    pcm = bytearray()
    for i in range(n):
        val = amplitude * math.sin(2.0 * math.pi * freq_hz * (i / float(sr)))
        s16 = max(-32768, min(32767, int(round(val * 32767.0))))
        pcm.extend(struct.pack("<h", s16))
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(bytes(pcm))


def test_v75a_all_four_content_gates_and_provenance(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    # 1. True-Peak WAV gate: clean (-6 dBFS peak) passes; hot clipping (-0.1 dBFS / inter-sample peak > -1 dBTP) fails
    clean_wav = tmp_path / "clean.wav"
    hot_wav = tmp_path / "hot.wav"
    _write_sine_wav(clean_wav, amplitude=0.5)
    _write_sine_wav(hot_wav, amplitude=0.99, freq_hz=3700.0)

    tp_clean = cqg.evaluate_wav_true_peak(clean_wav)
    assert tp_clean["passed"] is True
    assert tp_clean["true_peak_dbtp"] < -1.0

    tp_hot = cqg.evaluate_wav_true_peak(hot_wav)
    assert tp_hot["passed"] is False
    assert any(d.startswith("true_peak_exceeded:") for d in tp_hot["defects"])

    # 2. Safe-area gate: centered caption inside letterbox bar passes; left-shifted caption fails
    good_overlays = [
        {"id": "cap-1", "kind": "caption", "x": 0.15, "y": 0.89, "w": 0.70, "h": 0.08, "centered": True},
        {"id": "title-1", "kind": "title", "x": 0.12, "y": 0.15, "w": 0.76, "h": 0.12},
    ]
    sa_good = cqg.evaluate_safe_area(
        good_overlays,
        aspect_ratio="9:16",
        letterbox_bars={"top_bar_bottom": 0.12, "bottom_bar_top": 0.88},
    )
    assert sa_good["passed"] is True

    shifted_overlays = [
        {"id": "cap-left", "kind": "caption", "x": 0.02, "y": 0.45, "w": 0.50, "h": 0.08, "centered": True},
    ]
    sa_bad = cqg.evaluate_safe_area(shifted_overlays, aspect_ratio="9:16")
    assert sa_bad["passed"] is False
    assert any("caption_shifted_off_center" in d for d in sa_bad["defects"])
    assert any("out_of_safe_area" in d for d in sa_bad["defects"])

    # 3. Contact-sheet gate: diverse frames pass + write .made-from.json SHA-256 provenance; frozen/black fail
    good_frames = [
        {"at_s": 0.0, "mean_luma": 0.35},
        {"at_s": 1.0, "mean_luma": 0.48},
        {"at_s": 2.0, "mean_luma": 0.41},
        {"at_s": 3.0, "mean_luma": 0.56},
        {"at_s": 4.0, "mean_luma": 0.32},
    ]
    manifest_out = tmp_path / "sheet.json"
    cs_good = cqg.evaluate_contact_sheet(good_frames, source_id="clip:demo-01", manifest_out=manifest_out)
    assert cs_good["passed"] is True
    assert manifest_out.is_file()
    prov_path = Path(cs_good["provenance_path"])
    assert prov_path.is_file()
    prov_doc = json.loads(prov_path.read_text(encoding="utf-8"))
    assert len(prov_doc["output_sha256"]) == 64

    frozen_frames = [{"at_s": float(i), "mean_luma": 0.01} for i in range(5)]
    cs_bad = cqg.evaluate_contact_sheet(frozen_frames, source_id="clip:bad-01")
    assert cs_bad["passed"] is False
    assert any("black_frame_ratio_exceeded" in d for d in cs_bad["defects"])
    assert any("frozen_frame_ratio_exceeded" in d for d in cs_bad["defects"])

    # 4. Critic gate aggregates all 3 subgates + rubric axes fail-closed
    rubric_ok = {
        "hook_clarity": 0.92,
        "pacing_retention": 0.88,
        "caption_legibility": 0.95,
        "audio_cleanliness": 0.90,
    }
    critic_pass = cqg.run_content_critic_gate(
        true_peak_result=tp_clean,
        safe_area_result=sa_good,
        contact_sheet_result=cs_good,
        rubric_scores=rubric_ok,
    )
    assert critic_pass["passed"] is True
    assert critic_pass["mean_rubric_score"] >= 0.8

    critic_fail = cqg.run_content_critic_gate(
        true_peak_result=tp_hot,
        safe_area_result=sa_bad,
        contact_sheet_result=cs_bad,
        rubric_scores=rubric_ok,
    )
    assert critic_fail["passed"] is False
    assert "gate_failed:true_peak" in critic_fail["blocking_defects"]
    assert "gate_failed:safe_area" in critic_fail["blocking_defects"]
    assert "gate_failed:contact_sheet" in critic_fail["blocking_defects"]


def test_v75a_sub_1ms_benchmark() -> None:
    frame_samples = [0.45 * math.sin(2.0 * math.pi * 440.0 * (i / 16000.0)) for i in range(160)]  # 10ms audio frame
    overlays = [{"id": "cap-1", "kind": "caption", "x": 0.15, "y": 0.65, "w": 0.70, "h": 0.08, "centered": True}]
    frames = [{"at_s": float(i), "mean_luma": 0.30 + 0.05 * i} for i in range(8)]
    rubric = {"hook_clarity": 0.9, "pacing_retention": 0.9, "caption_legibility": 0.9, "audio_cleanliness": 0.9}

    for _ in range(20):
        tp = cqg.evaluate_true_peak_samples(frame_samples)
        sa = cqg.evaluate_safe_area(overlays)
        cs = cqg.evaluate_contact_sheet(frames, source_id="bench")
        cqg.run_content_critic_gate(
            true_peak_result=tp, safe_area_result=sa, contact_sheet_result=cs, rubric_scores=rubric
        )

    times_ms: list[float] = []
    for _ in range(500):
        t0 = time.perf_counter()
        tp = cqg.evaluate_true_peak_samples(frame_samples)
        sa = cqg.evaluate_safe_area(overlays)
        cs = cqg.evaluate_contact_sheet(frames, source_id="bench")
        verdict = cqg.run_content_critic_gate(
            true_peak_result=tp, safe_area_result=sa, contact_sheet_result=cs, rubric_scores=rubric
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert verdict["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V75-A benchmark] 500 full 4-gate iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
