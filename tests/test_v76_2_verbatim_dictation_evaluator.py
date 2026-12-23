"""V76-2 20-clip verbatim dictation evaluator: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "audio-transcription" / "do-work" / "verbatim_dictation_evaluator.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v76_2_verbatim_dictation", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


vde = _load_mod()


def test_v76_2_verbatim_dictation_20_clips_and_parity(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "fluidaudio",
        "parakeet",
        "whisper",
        "deepgram",
        "assemblyai",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "dictation-eval.json"
    evaluator = vde.VerbatimDictationEvaluator(store_file)
    assert len(evaluator.clip_ids) == 20

    # Perfect clean hypotheses across all 20 clips -> 0.0 WER, 1.0 filler F1, 1.0 reversal accuracy
    perfect = {c["clip_id"]: c["clean_reference"] for c in evaluator.policy["clips"]}
    full_run = evaluator.evaluate_run(engine_id="local-hearing", mode="full_file", hypotheses=perfect)
    assert full_run["clip_count"] == 20
    assert full_run["wer"] == 0.0
    assert full_run["filler_precision"] == 1.0
    assert full_run["filler_recall"] == 1.0
    assert full_run["filler_f1"] == 1.0
    assert full_run["reversal_accuracy"] == 1.0

    # Raw spoken (no filler removal, no reversal handling) degrades WER and reversal accuracy
    raw_spoken = {c["clip_id"]: c["raw_spoken"] for c in evaluator.policy["clips"]}
    degraded = evaluator.evaluate_run(engine_id="raw-stream", mode="streaming", hypotheses=raw_spoken)
    assert degraded["wer"] > 0.3
    assert degraded["filler_recall"] == 0.0
    assert degraded["reversal_accuracy"] == 0.0

    # Streaming parity fails closed when streaming WER diverges beyond tolerance
    with pytest.raises(vde.DictationBenchmarkError) as exc_par:
        evaluator.verify_streaming_parity(streaming_wer=degraded["wer"], full_file_wer=full_run["wer"])
    assert exc_par.value.code == "streaming_parity_failed"

    # Close parity passes
    assert evaluator.verify_streaming_parity(streaming_wer=0.015, full_file_wer=0.0)["parity_passed"] is True

    # Empty hypothesis fails closed
    with pytest.raises(vde.DictationBenchmarkError) as exc_empty:
        evaluator.score_clip("dict-01", "   ")
    assert exc_empty.value.code == "empty_transcript"

    reloaded = vde.VerbatimDictationEvaluator(store_file)
    assert reloaded.digest == evaluator.digest


def test_v76_2_verbatim_dictation_sub_1ms_benchmark() -> None:
    evaluator = vde.VerbatimDictationEvaluator()
    perfect = {c["clip_id"]: c["clean_reference"] for c in evaluator.policy["clips"]}

    for _ in range(100):
        evaluator.score_clip("dict-20", perfect["dict-20"])

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = evaluator.score_clip("dict-20", perfect["dict-20"])
        par = evaluator.verify_streaming_parity(streaming_wer=res["wer"], full_file_wer=0.0)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["wer"] == 0.0 and par["parity_passed"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V76-2 verbatim_dictation_evaluator 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
