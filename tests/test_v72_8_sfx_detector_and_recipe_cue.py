"""V72-8 S2-Bonk SFX hearing row beside turn gate, edit-recipe SFX cues with .made-from.json provenance,
real synthesized WAV clip with hand marks, and sub-1 ms per-frame benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import json
import math
import struct
import sys
import wave
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "decide-when-a-person-finished-talking" / "do-work" / "sfx_detector.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_sfx_detector", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


sfx = _load_mod()


def _write_labelled_sfx_wav(path: Path, *, sr: int = 16000, duration_s: float = 3.0) -> list[dict]:
    """Synthesize a clean 3.0 s 16 kHz mono WAV with 3 distinct hand-marked SFX bursts."""
    n_total = int(sr * duration_s)
    buf = [0.002 * math.sin(2.0 * math.pi * 60.0 * i / sr) for i in range(n_total)]

    hand_marks = [
        {"at_ms": 500.0, "sfx_kind": "bonk", "freq_hz": 750.0},  # ZCR ~ 0.094 -> bonk
        {"at_ms": 1400.0, "sfx_kind": "clap", "freq_hz": 2600.0},  # ZCR ~ 0.325 -> clap
        {"at_ms": 2300.0, "sfx_kind": "chime", "freq_hz": 5200.0},  # ZCR ~ 0.650 -> chime
    ]
    burst_len = int(0.08 * sr)
    for mark in hand_marks:
        start = int((mark["at_ms"] / 1000.0) * sr)
        freq = mark["freq_hz"]
        for k in range(burst_len):
            if start + k >= n_total:
                break
            env = math.exp(-k / (0.02 * sr))
            buf[start + k] += 0.75 * env * math.sin(2.0 * math.pi * freq * k / sr)

    pcm = b"".join(struct.pack("<h", max(-32767, min(32767, int(v * 32767.0)))) for v in buf)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm)
    return [{"at_ms": m["at_ms"], "sfx_kind": m["sfx_kind"]} for m in hand_marks]


def test_v72_8_sfx_hearing_row_recipe_cue_and_hand_mark_benchmark(tmp_path) -> None:
    policy = sfx.load_sfx_policy()
    assert policy["model_route"]["optional_neural_candidate"]["license"] == "Apache-2.0"
    assert policy["model_route"]["active_backend"] == "deterministic_dsp_cpu"

    # Zero vendor/device names in sfx_detector.py
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("superwhisper", "airpods", "iphone", "nvidia", "cuda"):
        assert banned not in src

    wav_path = tmp_path / "hand-marked-sfx.wav"
    hand_marks = _write_labelled_sfx_wav(wav_path)

    events, frame_latencies_ms = sfx.detect_sfx_in_wav(wav_path)
    score = sfx.score_against_hand_marks(events, hand_marks)
    print(f"\n[V72-8 SFX hand-mark score] {json.dumps(score)}")
    assert score["hand_marks"] == 3
    assert score["detected"] == 3
    assert score["matched"] == 3
    assert score["kind_matched"] == 3
    assert score["precision"] == 1.0
    assert score["recall"] == 1.0
    assert score["max_error_ms"] <= policy["audio"]["hand_mark_tolerance_ms"]

    # Verify edit-recipe SFX cue + automatic .made-from.json provenance
    recipe_path = tmp_path / "edit-recipe-sfx.json"
    recipe = sfx.build_edit_recipe_sfx_cues(events, source_wav=wav_path, recipe_path=recipe_path)
    assert recipe["cue_count"] == 3
    assert [c["sfx_kind"] for c in recipe["cues"]] == ["bonk", "clap", "chime"]
    prov_path = Path(f"{recipe_path}.made-from.json")
    assert prov_path.is_file()
    prov = json.loads(prov_path.read_text(encoding="utf-8"))
    assert prov["inputs"][0]["sha256"] == recipe["source_sha256"]

    # Sub-1 ms per-frame latency benchmark
    frame_latencies_ms.sort()
    p50 = frame_latencies_ms[len(frame_latencies_ms) // 2]
    p99 = frame_latencies_ms[int(len(frame_latencies_ms) * 0.99)]
    mx = frame_latencies_ms[-1]
    print(f"[BENCH V72-8 SFX frame ({len(frame_latencies_ms)} frames)] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 <= 1.0
    assert p99 <= 1.0
