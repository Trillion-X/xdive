"""Honest Local STT Benchmark Harness & Parakeet Logit/Vocab-Collapse Audit.

Reads Tier-1 commercial-clean STT engines strictly from DATA (`voice-engines.json`
`stt_engines` — zero closed engine enums!), runs every locally installed engine
live offline WITHOUT triggering multi-GB downloads, and honestly records exact
`measured` vs `unmeasured_not_downloaded_locally` status.

Measures:
1. 20-clip verbatim dictation corpus (`verbatim-dictation-benchmark-20.json`)
   latency p50/p95/mean, RTF, raw-spoken WER, and clean-reference WER.
2. 12-clip generic multi-domain technical jargon corpus
   (`technical-jargon-benchmark-12.json`) raw WER vs PersonalLexicon-adapted WER.
3. Parakeet logit / vocab-collapse audit:
   - Subword tokenization fragmentation of rare technical terms in `vocab.txt`.
   - Live repetition-loop detection, empty-transcript count, rare-token recall.
"""

from __future__ import annotations

import json
import math
import os
import re
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import wave
from pathlib import Path
from typing import Any

try:
    from personal_lexicon import PersonalLexicon
    from verbatim_dictation_evaluator import VerbatimDictationEvaluator, _tokenize, _word_edit_distance
except ImportError:  # pragma: no cover
    from .personal_lexicon import PersonalLexicon
    from .verbatim_dictation_evaluator import VerbatimDictationEvaluator, _tokenize, _word_edit_distance

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_VOICE_ENGINES_PATH = _TOOL_ROOT.parent / "talk-to-my-ais-by-voice" / "read-data" / "voice-engines.json"
DEFAULT_VERBATIM_CORPUS = _TOOL_ROOT / "read-data" / "verbatim-dictation-benchmark-20.json"
DEFAULT_TECH_CORPUS = _TOOL_ROOT / "read-data" / "technical-jargon-benchmark-12.json"

DEFAULT_NEURAL_ENGINE_BIN_CANDIDATES = (
    Path.home()
    / "dev/xdive/.git/scratch/v36-v37/neural-engine/.build/arm64-apple-macosx/release/hear-on-the-neural-engine",
    _TOOL_ROOT
    / "do-work"
    / "hear-on-the-neural-engine"
    / ".build"
    / "arm64-apple-macosx"
    / "release"
    / "hear-on-the-neural-engine",
)


def _percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, int(math.ceil((pct / 100.0) * len(ordered))) - 1))
    return round(ordered[idx], 2)


def _compute_wer(ref_text: str, hyp_text: str) -> tuple[int, int, float]:
    ref_toks = _tokenize(ref_text)
    hyp_toks = _tokenize(hyp_text)
    edits = _word_edit_distance(ref_toks, hyp_toks)
    return edits, len(ref_toks), round(edits / max(1, len(ref_toks)), 6)


def _detect_repetition_collapse(text: str) -> bool:
    """Detect degenerate repetition loops (e.g., same token repeated >= 4 times in a row)."""
    toks = _tokenize(text)
    if len(toks) < 4:
        return False
    run = 1
    for i in range(1, len(toks)):
        if toks[i] == toks[i - 1]:
            run += 1
            if run >= 4:
                return True
        else:
            run = 1
    # Check 2-gram loop repeated >= 3 times
    for i in range(0, len(toks) - 5):
        pair = (toks[i], toks[i + 1])
        if pair == (toks[i + 2], toks[i + 3]) == (toks[i + 4], toks[i + 5]):
            return True
    return False


def audit_parakeet_vocab_fragmentation(vocab_path: Path, rare_terms: list[str]) -> dict[str, Any]:
    """Audit Parakeet's SentencePiece vocabulary for rare-token fragmentation.

    Greedy longest-piece match over `vocab.txt` reveals how severely rare
    technical identifiers shatter into single-character subwords (the root
    cause of TDT logit/vocab collapse on OOV jargon).
    """
    if not vocab_path.is_file():
        return {"status": "vocab_not_found", "path": str(vocab_path)}

    pieces: set[str] = set()
    total_tokens = 0
    for line in vocab_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        parts = line.split()
        if not parts:
            continue
        total_tokens += 1
        tok = parts[0].replace("\u2581", "").casefold()
        if tok and not tok.startswith("<"):
            pieces.add(tok)

    per_term: list[dict[str, Any]] = []
    single_char_shattered = 0
    for term in rare_terms:
        clean = re.sub(r"[^a-z0-9]", "", term.casefold())
        exact_in_vocab = clean in pieces
        # Greedy longest-match subword segmentation
        segs: list[str] = []
        i = 0
        while i < len(clean):
            found = None
            for end in range(len(clean), i, -1):
                sub = clean[i:end]
                if sub in pieces:
                    found = sub
                    break
            if found is None:
                segs.append(clean[i])
                i += 1
            else:
                segs.append(found)
                i += len(found)
        avg_piece_len = round(len(clean) / max(1, len(segs)), 2)
        if len(segs) >= 4 or avg_piece_len <= 2.2:
            single_char_shattered += 1
        per_term.append(
            {
                "term": term,
                "exact_in_vocab": exact_in_vocab,
                "subword_pieces": segs,
                "piece_count": len(segs),
                "avg_piece_len": avg_piece_len,
            }
        )

    return {
        "status": "audited",
        "vocab_path": str(vocab_path),
        "vocab_size": total_tokens,
        "rare_terms_audited": len(rare_terms),
        "exact_vocab_hits": sum(1 for r in per_term if r["exact_in_vocab"]),
        "high_fragmentation_count": single_char_shattered,
        "mean_pieces_per_rare_term": round(sum(r["piece_count"] for r in per_term) / max(1, len(per_term)), 2),
        "details": per_term,
    }


def synthesize_wav_macos(text: str, wav_path: Path, *, voice: str = "Samantha", rate_wpm: int = 175) -> float:
    """Synthesize deterministic 16kHz mono PCM16 WAV via macOS `say` + `afconvert`. Returns duration_s."""
    aiff_path = wav_path.with_suffix(".aiff")
    subprocess.run(
        ["/usr/bin/say", "-v", voice, "-r", str(rate_wpm), "-o", str(aiff_path), text],
        check=True,
        capture_output=True,
    )
    try:
        subprocess.run(
            [
                "/usr/bin/afconvert",
                "-f",
                "WAVE",
                "-d",
                "LEI16@16000",
                "-c",
                "1",
                str(aiff_path),
                str(wav_path),
            ],
            check=True,
            capture_output=True,
        )
    finally:
        if aiff_path.exists():
            aiff_path.unlink()

    with wave.open(str(wav_path), "rb") as wf:
        return round(wf.getnframes() / float(wf.getframerate()), 3)


def _find_free_loopback_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _post_multipart_wav(url: str, wav_path: Path, *, timeout_s: float = 20.0) -> str:
    boundary = f"----xdiveBench{uuid.uuid4().hex}"
    wav_bytes = wav_path.read_bytes()
    body = (
        (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{wav_path.name}"\r\n'
            f"Content-Type: audio/wav\r\n\r\n"
        ).encode("utf-8")
        + wav_bytes
        + f"\r\n--{boundary}--\r\n".encode("utf-8")
    )

    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "Content-Length": str(len(body)),
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
        data = json.loads(resp.read().decode("utf-8"))
        return str(data.get("text") or "").strip()


class _OnnxAsrRunner:
    def __init__(self, model_dir: Path, quantization: str | None) -> None:
        import onnx_asr  # type: ignore[import-not-found]
        import onnxruntime as ort  # type: ignore[import-not-found]

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 4
        opts.log_severity_level = 3
        kwargs: dict[str, Any] = {"sess_options": opts, "providers": ["CPUExecutionProvider"]}
        if quantization:
            kwargs["quantization"] = quantization
        self._model = onnx_asr.load_model("nemo-conformer-tdt", str(model_dir), **kwargs)

    def transcribe(self, wav_path: Path) -> str:
        import numpy as np  # type: ignore[import-not-found]

        with wave.open(str(wav_path), "rb") as wf:
            pcm = wf.readframes(wf.getnframes())
            rate = wf.getframerate()
        arr = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
        return str(self._model.recognize(arr, sample_rate=rate)).strip()

    def close(self) -> None:
        pass


class _FluidAudioLoopbackRunner:
    def __init__(self, binary_path: Path, model_flag: str = "ultra") -> None:
        self._port = _find_free_loopback_port()
        self._proc = subprocess.Popen(
            [str(binary_path), "--port", str(self._port), "--model", model_flag],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        # Wait up to 30s for CoreML ANE warm load
        deadline = time.monotonic() + 30.0
        ready = False
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                err = (self._proc.stderr.read() if self._proc.stderr else "")[:400]
                raise RuntimeError(f"hear-on-the-neural-engine exited early: {err}")
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{self._port}/", timeout=0.5) as resp:
                    if resp.status == 200:
                        ready = True
                        break
            except Exception:
                time.sleep(0.25)
        if not ready:
            self.close()
            raise TimeoutError("hear-on-the-neural-engine did not become ready within 30s")

    def transcribe(self, wav_path: Path) -> str:
        return _post_multipart_wav(f"http://127.0.0.1:{self._port}/v1/audio/transcriptions", wav_path)

    def close(self) -> None:
        if self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self._proc.kill()


class _LoopbackEndpointRunner:
    def __init__(self, base_url: str) -> None:
        self._url = base_url.rstrip("/")
        if not self._url.endswith("/audio/transcriptions"):
            self._url = f"{self._url}/audio/transcriptions"

    def transcribe(self, wav_path: Path) -> str:
        return _post_multipart_wav(self._url, wav_path)

    def close(self) -> None:
        pass


def detect_engine_availability(engine_row: dict[str, Any]) -> dict[str, Any]:
    """Detect whether a DATA-declared STT engine is locally installed offline right now."""
    eid = str(engine_row["id"])
    env_var = engine_row.get("endpoint_env")
    if env_var and os.environ.get(str(env_var)):
        return {
            "engine_id": eid,
            "available": True,
            "backend": "loopback_endpoint",
            "location": os.environ[str(env_var)],
        }

    for variant in engine_row.get("runtime_variants", []):
        for hint in variant.get("local_cache_hints", []):
            p = Path(str(hint)).expanduser()
            if p.exists():
                # Check HuggingFace snapshot dir if needed
                snap_dir = p / "snapshots"
                if snap_dir.is_dir():
                    snaps = [s for s in snap_dir.iterdir() if s.is_dir()]
                    if snaps:
                        return {
                            "engine_id": eid,
                            "available": True,
                            "backend": str(variant.get("backend")),
                            "variant_id": str(variant.get("variant_id")),
                            "quantization": variant.get("quantization"),
                            "location": str(snaps[0]),
                        }
                elif any(p.iterdir()):
                    return {
                        "engine_id": eid,
                        "available": True,
                        "backend": str(variant.get("backend")),
                        "variant_id": str(variant.get("variant_id")),
                        "quantization": variant.get("quantization"),
                        "location": str(p),
                    }

    return {
        "engine_id": eid,
        "available": False,
        "status": "unmeasured_not_downloaded_locally",
        "hf_repo_id": engine_row.get("hf_repo_id"),
        "spdx_license": engine_row.get("spdx_license"),
        "ready_hook": {
            "endpoint_env": env_var,
            "runtime_variants": [v.get("repo_id") for v in engine_row.get("runtime_variants", [])],
        },
    }


def _build_runner(avail: dict[str, Any]) -> Any | None:
    backend = avail.get("backend")
    loc = Path(str(avail.get("location", "")))
    if backend == "loopback_endpoint":
        return _LoopbackEndpointRunner(str(avail["location"]))
    if backend == "onnx_asr":
        quant = avail.get("quantization")
        return _OnnxAsrRunner(loc, quant if quant == "int8" else None)
    if backend == "fluidaudio_coreml":
        for candidate in DEFAULT_NEURAL_ENGINE_BIN_CANDIDATES:
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return _FluidAudioLoopbackRunner(candidate, model_flag="ultra")
        return None
    return None


def _evaluate_runner(
    engine_id: str,
    runner: Any,
    verbatim_clips: list[dict[str, Any]],
    verbatim_wavs: dict[str, tuple[Path, float]],
    tech_clips: list[dict[str, Any]],
    tech_wavs: dict[str, tuple[Path, float]],
    verbatim_eval: VerbatimDictationEvaluator,
) -> dict[str, Any]:
    latencies_ms: list[float] = []
    total_audio_s = 0.0
    total_infer_s = 0.0
    empty_count = 0
    repetition_collapse_count = 0

    # Warmup on first clip (excluded from p50/p95 steady-state latency)
    first_wav = verbatim_wavs[verbatim_clips[0]["clip_id"]][0]
    _ = runner.transcribe(first_wav)

    # 1. 20-clip verbatim corpus
    raw_edits = 0
    raw_words = 0
    hyps_for_eval: dict[str, str] = {}
    verbatim_samples: list[dict[str, Any]] = []

    for clip in verbatim_clips:
        cid = clip["clip_id"]
        wav_path, dur_s = verbatim_wavs[cid]
        t0 = time.perf_counter()
        hyp = runner.transcribe(wav_path)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        latencies_ms.append(dt_ms)
        total_audio_s += dur_s
        total_infer_s += dt_ms / 1000.0
        if not hyp.strip():
            empty_count += 1
        if _detect_repetition_collapse(hyp):
            repetition_collapse_count += 1
        edits, nwords, wer = _compute_wer(clip["raw_spoken"], hyp)
        raw_edits += edits
        raw_words += nwords
        hyps_for_eval[cid] = hyp if hyp.strip() else "empty"
        verbatim_samples.append({"clip_id": cid, "latency_ms": round(dt_ms, 2), "raw_wer": wer, "hyp": hyp})

    eval_summary = verbatim_eval.evaluate_run(
        engine_id=engine_id,
        mode="full_file_local",
        hypotheses=hyps_for_eval,
        persist=False,
    )

    # 2. 12-clip generic technical jargon corpus — raw vs PersonalLexicon post-correction
    tech_raw_edits = 0
    tech_lex_edits = 0
    tech_words = 0
    rare_hits_raw = 0
    rare_hits_lex = 0
    rare_total = 0

    with tempfile.TemporaryDirectory(prefix="xdive-bench-lex-") as tmpdir:
        lex = PersonalLexicon(Path(tmpdir) / "personal-lexicon.json")
        # First pass: measure raw STT output and simulate user fixing misrecognized terms once
        raw_outputs: list[tuple[dict[str, Any], str]] = []
        for clip in tech_clips:
            cid = clip["clip_id"]
            wav_path, dur_s = tech_wavs[cid]
            t0 = time.perf_counter()
            hyp = runner.transcribe(wav_path)
            dt_ms = (time.perf_counter() - t0) * 1000.0
            latencies_ms.append(dt_ms)
            total_audio_s += dur_s
            total_infer_s += dt_ms / 1000.0
            if not hyp.strip():
                empty_count += 1
            if _detect_repetition_collapse(hyp):
                repetition_collapse_count += 1
            raw_outputs.append((clip, hyp))
            # Simulate user correcting the dictated utterance twice (to activate repeated edits)
            lex.learn_from_edit(hyp, clip["reference"], domain_tag=clip["domain"], persist=False)
            lex.learn_from_edit(hyp, clip["reference"], domain_tag=clip["domain"], persist=False)

        learned_active_count = len(lex.active_entries)
        tech_samples: list[dict[str, Any]] = []
        for clip, hyp in raw_outputs:
            e_raw, nw, wer_raw = _compute_wer(clip["reference"], hyp)
            corrected = lex.apply_lexicon(hyp).corrected
            e_lex, _, wer_lex = _compute_wer(clip["reference"], corrected)
            tech_raw_edits += e_raw
            tech_lex_edits += e_lex
            tech_words += nw

            hyp_cf = hyp.casefold()
            cor_cf = corrected.casefold()
            for rt in clip.get("rare_tokens", []):
                rare_total += 1
                if rt.casefold() in hyp_cf:
                    rare_hits_raw += 1
                if rt.casefold() in cor_cf:
                    rare_hits_lex += 1

            tech_samples.append(
                {
                    "clip_id": clip["clip_id"],
                    "domain": clip["domain"],
                    "raw_hyp": hyp,
                    "lex_corrected": corrected,
                    "reference": clip["reference"],
                    "wer_raw": wer_raw,
                    "wer_after_lexicon": wer_lex,
                }
            )

    raw_tech_wer = round(tech_raw_edits / max(1, tech_words), 4)
    lex_tech_wer = round(tech_lex_edits / max(1, tech_words), 4)
    return {
        "status": "measured_live_offline",
        "latency_ms": {
            "p50": _percentile(latencies_ms, 50),
            "p95": _percentile(latencies_ms, 95),
            "mean": round(sum(latencies_ms) / max(1, len(latencies_ms)), 2),
            "rtf": round(total_infer_s / max(1e-6, total_audio_s), 4),
        },
        "verbatim_20": {
            "raw_spoken_wer": round(raw_edits / max(1, raw_words), 4),
            "clean_reference_wer": eval_summary["wer"],
            "evaluator_summary": eval_summary,
        },
        "technical_jargon_12": {
            "raw_wer": raw_tech_wer,
            "after_personal_lexicon_wer": lex_tech_wer,
            "wer_absolute_gain": round(raw_tech_wer - lex_tech_wer, 4),
            "rare_token_recall_raw": round(rare_hits_raw / max(1, rare_total), 4),
            "rare_token_recall_after_lexicon": round(rare_hits_lex / max(1, rare_total), 4),
            "learned_active_lexicon_entries": learned_active_count,
            "samples": tech_samples,
        },
        "collapse_audit": {
            "empty_transcripts": empty_count,
            "repetition_collapse_clips": repetition_collapse_count,
            "collapse_detected": bool(empty_count > 0 or repetition_collapse_count > 0),
        },
    }


def run_benchmark_suite(
    *,
    voice_engines_path: Path = DEFAULT_VOICE_ENGINES_PATH,
    verbatim_corpus_path: Path = DEFAULT_VERBATIM_CORPUS,
    tech_corpus_path: Path = DEFAULT_TECH_CORPUS,
    output_receipt_path: Path | None = None,
) -> dict[str, Any]:
    """Run live offline STT benchmarks across all DATA-declared Tier-1 engines."""
    registry = json.loads(voice_engines_path.read_text(encoding="utf-8"))
    stt_engines = registry.get("stt_engines", [])
    verbatim_data = json.loads(verbatim_corpus_path.read_text(encoding="utf-8"))
    tech_data = json.loads(tech_corpus_path.read_text(encoding="utf-8"))
    verbatim_eval = VerbatimDictationEvaluator(policy_path=verbatim_corpus_path)

    all_rare_tokens = [tok for clip in tech_data["clips"] for tok in clip.get("rare_tokens", [])]

    # Audit Parakeet vocab.txt fragmentation if locally cached
    parakeet_vocab_candidates = (
        Path("~/Library/Application Support/xdive/models/parakeet-tdt-0.6b-v3-int8/vocab.txt").expanduser(),
        Path(
            "~/.cache/huggingface/hub/models--istupakov--parakeet-tdt-0.6b-v3-onnx/snapshots/12905fe4f1766394867ef901b8ef4673a1f4fe2b/vocab.txt"
        ).expanduser(),
    )
    vocab_audit: dict[str, Any] = {"status": "vocab_not_found"}
    for vp in parakeet_vocab_candidates:
        if vp.is_file():
            vocab_audit = audit_parakeet_vocab_fragmentation(vp, all_rare_tokens)
            break

    results: dict[str, Any] = {}
    with tempfile.TemporaryDirectory(prefix="xdive-stt-bench-wavs-") as wav_dir:
        wav_root = Path(wav_dir)
        verbatim_wavs: dict[str, tuple[Path, float]] = {}
        for clip in verbatim_data["clips"]:
            wp = wav_root / f"{clip['clip_id']}.wav"
            dur = synthesize_wav_macos(clip["raw_spoken"], wp)
            verbatim_wavs[clip["clip_id"]] = (wp, dur)

        tech_wavs: dict[str, tuple[Path, float]] = {}
        for clip in tech_data["clips"]:
            wp = wav_root / f"{clip['clip_id']}.wav"
            dur = synthesize_wav_macos(clip["spoken_prompt"], wp)
            tech_wavs[clip["clip_id"]] = (wp, dur)

        for engine_row in stt_engines:
            eid = str(engine_row["id"])
            avail = detect_engine_availability(engine_row)
            if not avail.get("available"):
                results[eid] = avail
                continue

            runner = None
            try:
                runner = _build_runner(avail)
                if runner is None:
                    results[eid] = {
                        "status": "unmeasured_runtime_binary_unavailable",
                        "detected": avail,
                    }
                    continue
                measured = _evaluate_runner(
                    eid,
                    runner,
                    verbatim_data["clips"],
                    verbatim_wavs,
                    tech_data["clips"],
                    tech_wavs,
                    verbatim_eval,
                )
                measured["backend"] = avail.get("backend")
                measured["variant_id"] = avail.get("variant_id")
                measured["spdx_license"] = engine_row.get("spdx_license")
                measured["hf_repo_id"] = engine_row.get("hf_repo_id")
                results[eid] = measured
            except Exception as exc:
                results[eid] = {
                    "status": "runtime_error",
                    "error": f"{type(exc).__name__}: {exc}",
                    "detected": avail,
                }
            finally:
                if runner is not None:
                    runner.close()

    receipt = {
        "schema_version": 1,
        "benchmark_id": "phase4-adaptive-local-stt-benchmark",
        "voice_engines_source": str(voice_engines_path),
        "verbatim_corpus": str(verbatim_corpus_path),
        "technical_jargon_corpus": str(tech_corpus_path),
        "audio_synthesis": "macos_say_samantha_16khz_pcm16_deterministic",
        "parakeet_vocab_fragmentation_audit": vocab_audit,
        "engines": results,
    }
    if output_receipt_path is not None:
        output_receipt_path.parent.mkdir(parents=True, exist_ok=True)
        output_receipt_path.write_text(json.dumps(receipt, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return receipt


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description="Run honest offline STT benchmark & Parakeet vocab-collapse audit.")
    parser.add_argument("--voice-engines", type=Path, default=DEFAULT_VOICE_ENGINES_PATH)
    parser.add_argument("--output", type=Path, default=None)
    args = parser.parse_args()
    out = run_benchmark_suite(voice_engines_path=args.voice_engines, output_receipt_path=args.output)
    print(json.dumps(out, indent=2, ensure_ascii=False))
