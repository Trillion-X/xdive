#!/usr/bin/env python3
"""OpenAI-compatible local TTS server for naklecha/caramel-2 (Apache-2.0, Apple Silicon MLX).

Exposes on 127.0.0.1 only:
  GET  /health
  GET  /v1/voices         (alias: GET /v1/audio/voices)
  POST /v1/audio/speech   { model?, input, voice?, tone?, style?, speed?, steps?, best_of?, seed?,
                            sample_rate?, response_format?: "wav" | "pcm" }
  POST /v1/audio/say      { input | text, voice?, tone?, style?, language?, speed?, volume?, fade_out_ms? }
  POST /v1/audio/stop     { fade_out_ms?: 55 }

External local model server (separate from the zero-Python xdive.app bundle).
"""

from __future__ import annotations

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path
from typing import Any, Deque, Dict, List, Optional, Tuple

import numpy as np
from fastapi import FastAPI, HTTPException, Response
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field
from scipy import signal
import uvicorn

REQUIRED_FILES = (
    "caramel.py",
    "config.json",
    "tokenizer.json",
    "model.safetensors",
    "vocoder.safetensors",
    "voices.safetensors",
)
DEFAULT_HF_REPO = "naklecha/caramel-2"
DEFAULT_OUTPUT_SAMPLE_RATE = 24000
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 8183
MIN_SPEED = 0.25
MAX_SPEED = 4.0
MAX_TEXT_LENGTH = 4000
DEFAULT_FADE_OUT_MS = 55
CATALOG_PATH = Path(__file__).resolve().parent.parent / "talk-to-my-ais-by-voice" / "read-data" / "tts-engines.json"


def resolve_weights_dir(explicit: Optional[str]) -> Path:
    """Find a complete local Caramel-2 snapshot without hardcoding a commit hash."""
    candidates: List[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    env_dir = os.environ.get("CARAMEL2_WEIGHTS_DIR")
    if env_dir:
        candidates.append(Path(env_dir).expanduser())

    hf_cache = Path(os.environ.get("HF_HUB_CACHE", Path.home() / ".cache" / "huggingface" / "hub"))
    snapshots_root = hf_cache / f"models--{DEFAULT_HF_REPO.replace('/', '--')}" / "snapshots"
    if snapshots_root.is_dir():
        for snap in sorted(snapshots_root.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
            if snap.is_dir():
                candidates.append(snap)

    for cand in candidates:
        if all((cand / name).exists() for name in REQUIRED_FILES):
            return cand

    missing_report = []
    for cand in candidates[:3]:
        missing = [name for name in REQUIRED_FILES if not (cand / name).exists()]
        missing_report.append(f"{cand}: missing {missing}")
    detail = "; ".join(missing_report) if missing_report else f"no snapshot found under {snapshots_root}"
    raise FileNotFoundError(f"Caramel-2 weights incomplete ({detail})")


def load_caramel_module(weights_dir: Path):
    """Import caramel.py directly from the model snapshot (no vendored copy)."""
    caramel_path = weights_dir / "caramel.py"
    spec = importlib.util.spec_from_file_location("caramel2_runtime", str(caramel_path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load module spec from {caramel_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules["caramel2_runtime"] = module
    spec.loader.exec_module(module)
    return module


def load_catalog_entry() -> Dict[str, Any]:
    """Read caramel-2 metadata from the Open-DATA tts-engines.json catalog when present."""
    try:
        data = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        for entry in data.get("engines", []):
            if entry.get("id") == "caramel-2":
                return entry
    except Exception:
        pass
    return {}


def clamp_speed(speed: float) -> float:
    return min(MAX_SPEED, max(MIN_SPEED, float(speed)))


def tempo_stages(factor: float) -> List[float]:
    stages: List[float] = []
    f = clamp_speed(factor)
    while f > 2.0:
        stages.append(2.0)
        f /= 2.0
    while f < 0.5:
        stages.append(0.5)
        f /= 0.5
    stages.append(f)
    return stages


def time_stretch_pitch_preserved(wav: np.ndarray, sr: int, speed: float) -> np.ndarray:
    """Apply ffmpeg atempo so pitch stays natural for speeds within [0.25, 4.0]."""
    speed = clamp_speed(speed)
    if abs(speed - 1.0) < 1e-3:
        return wav
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        for candidate in ("/opt/homebrew/bin/ffmpeg", str(Path.home() / ".local" / "bin" / "ffmpeg")):
            if Path(candidate).exists():
                ffmpeg = candidate
                break
    if not ffmpeg:
        raise RuntimeError("ffmpeg is required for speed != 1.0")
    filt = ",".join(f"atempo={s:.6f}" for s in tempo_stages(speed))
    in_bytes = np.asarray(wav, dtype="<f4").tobytes()
    proc = subprocess.run(
        [
            ffmpeg,
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "f32le",
            "-ar",
            str(sr),
            "-ac",
            "1",
            "-i",
            "-",
            "-filter:a",
            filt,
            "-f",
            "f32le",
            "-ar",
            str(sr),
            "-ac",
            "1",
            "-",
        ],
        input=in_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"ffmpeg atempo failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return np.frombuffer(proc.stdout, dtype="<f4").copy()


def resample_audio(wav: np.ndarray, src_sr: int, dst_sr: int) -> np.ndarray:
    if src_sr == dst_sr:
        return np.asarray(wav, dtype=np.float32)
    g = int(np.gcd(src_sr, dst_sr))
    up = dst_sr // g
    down = src_sr // g
    return signal.resample_poly(np.asarray(wav, dtype=np.float32), up, down).astype(np.float32)


def float_to_pcm16(wav: np.ndarray) -> bytes:
    clipped = np.clip(np.asarray(wav, dtype=np.float32), -1.0, 1.0)
    return (clipped * 32767.0).astype("<i2").tobytes()


def encode_wav_pcm16(pcm_bytes: bytes, sample_rate: int) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def apply_fade_out(wav: np.ndarray, sr: int, fade_out_ms: Optional[int]) -> np.ndarray:
    if not fade_out_ms or fade_out_ms <= 0 or sr <= 0:
        return wav
    arr = np.asarray(wav, dtype=np.float32).copy()
    fade_samples = min(len(arr), int(sr * (min(int(fade_out_ms), 2000) / 1000.0)))
    if fade_samples > 0:
        ramp = np.linspace(1.0, 0.0, fade_samples, dtype=np.float32)
        arr[-fade_samples:] *= ramp
    return arr


class PlaybackController:
    """Thread-safe FIFO macOS audio playback queue with instant barge-in cancellation."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._queue: Deque[Tuple[int, bytes, float]] = deque()
        self._generation = 0
        self._active_proc: Optional[subprocess.Popen[bytes]] = None
        self._active_path: Optional[str] = None
        self._closed = False
        self._worker = threading.Thread(target=self._run_loop, name="caramel2-playback", daemon=True)
        self._worker.start()

    @staticmethod
    def _find_player() -> Optional[str]:
        found = shutil.which("afplay")
        if found:
            return found
        fallback = Path("/usr/bin/afplay")
        return str(fallback) if fallback.exists() else None

    @staticmethod
    def _cleanup_file(path: Optional[str]) -> None:
        if not path:
            return
        try:
            os.unlink(path)
        except OSError:
            pass

    def enqueue(self, wav_bytes: bytes, volume: float = 1.0) -> Tuple[int, int]:
        vol = max(0.0, min(2.0, float(volume))) if np.isfinite(volume) else 1.0
        with self._cond:
            self._queue.append((self._generation, wav_bytes, vol))
            pos = len(self._queue)
            gen = self._generation
            self._cond.notify()
        return gen, pos

    def stop(self, fade_out_ms: int = DEFAULT_FADE_OUT_MS) -> Dict[str, Any]:
        fade_clamped = max(0, min(2000, int(fade_out_ms)))
        with self._cond:
            self._generation += 1
            dropped = len(self._queue)
            self._queue.clear()
            proc = self._active_proc
            path = self._active_path
            self._active_proc = None
            self._active_path = None
            gen = self._generation
            self._cond.notify_all()
        was_playing = False
        if proc is not None:
            if proc.poll() is None:
                was_playing = True
                try:
                    proc.terminate()
                    wait_s = max(0.02, min(0.25, fade_clamped / 1000.0)) if fade_clamped > 0 else 0.05
                    proc.wait(timeout=wait_s)
                except subprocess.TimeoutExpired:
                    try:
                        proc.kill()
                        proc.wait(timeout=0.5)
                    except Exception:
                        pass
                except Exception:
                    pass
        self._cleanup_file(path)
        return {
            "ok": True,
            "stopped": True,
            "fade_out_ms": fade_clamped,
            "was_playing": was_playing,
            "dropped": dropped,
            "generation": gen,
        }

    def _run_loop(self) -> None:
        while True:
            with self._cond:
                while not self._queue and not self._closed:
                    self._cond.wait()
                if self._closed:
                    return
                item_gen, wav_bytes, vol = self._queue.popleft()
                if item_gen != self._generation:
                    continue
            player = self._find_player()
            if not player:
                continue
            tmp_path: Optional[str] = None
            proc: Optional[subprocess.Popen[bytes]] = None
            try:
                with tempfile.NamedTemporaryFile(prefix="caramel2-", suffix=".wav", delete=False) as tf:
                    tf.write(wav_bytes)
                    tmp_path = tf.name
                with self._cond:
                    if item_gen != self._generation:
                        self._cleanup_file(tmp_path)
                        tmp_path = None
                        continue
                    proc = subprocess.Popen(
                        [player, "-v", f"{vol:.3f}", tmp_path],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    self._active_proc = proc
                    self._active_path = tmp_path
                proc.wait()
            except Exception:
                pass
            finally:
                with self._cond:
                    if self._active_proc is proc:
                        self._active_proc = None
                    if self._active_path == tmp_path:
                        self._active_path = None
                self._cleanup_file(tmp_path)


class SpeechRequest(BaseModel):
    model: Optional[str] = None
    input: str = Field(..., min_length=1, max_length=MAX_TEXT_LENGTH * 2)
    voice: Optional[str] = None
    tone: Optional[str] = None
    style: Optional[str] = None
    language: Optional[str] = None
    speed: float = 1.0
    steps: Optional[int] = None
    best_of: Optional[int] = None
    seed: int = 697
    schedule: str = "cosine125_180"
    sample_rate: Optional[int] = None
    response_format: str = "wav"


class SayRequest(BaseModel):
    model: Optional[str] = None
    input: Optional[str] = Field(default=None, max_length=MAX_TEXT_LENGTH * 2)
    text: Optional[str] = Field(default=None, max_length=MAX_TEXT_LENGTH * 2)
    voice: Optional[str] = None
    tone: Optional[str] = None
    style: Optional[str] = None
    language: Optional[str] = None
    speed: float = 1.0
    volume: float = 1.0
    fade_out_ms: Optional[int] = None
    steps: Optional[int] = None
    best_of: Optional[int] = None
    seed: int = 697
    schedule: str = "cosine125_180"
    sample_rate: Optional[int] = None


class StopRequest(BaseModel):
    fade_out_ms: int = DEFAULT_FADE_OUT_MS


class CaramelRuntime:
    def __init__(
        self, weights_dir: Path, default_steps: int, default_best_of: int, default_sample_rate: int, warmup: bool
    ):
        self.weights_dir = weights_dir
        self.default_steps = default_steps
        self.default_best_of = default_best_of
        self.default_sample_rate = default_sample_rate
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="caramel2-mlx")
        self.playback = PlaybackController()
        self.catalog = load_catalog_entry()

        def _init_on_mlx_thread():
            t0 = time.perf_counter()
            mod = load_caramel_module(weights_dir)
            engine = mod.CaramelEngine(weights_dir=weights_dir)
            return mod, engine, round(time.perf_counter() - t0, 3)

        self.mod, self.engine, self.load_seconds = self.executor.submit(_init_on_mlx_thread).result()
        self.native_sr = int(self.mod.SAMPLE_RATE)
        self.voices = list(self.engine.voices.keys())
        self.tones = list(self.mod.STYLES.keys())

        if warmup:
            self.synthesize(
                text="Ready.",
                voice=self.default_voice(),
                tone="normal",
                speed=1.0,
                steps=self.default_steps,
                best_of=1,
                seed=697,
                schedule="cosine125_180",
                target_sr=self.default_sample_rate,
                master=False,
            )

    def default_voice(self) -> str:
        preferred = self.catalog.get("default_voice")
        if preferred in self.voices:
            return preferred
        return self.voices[0]

    def voices_payload(self) -> Dict[str, Any]:
        default_v = self.default_voice()
        langs = self.catalog.get("languages") or ["en"]
        lang = langs[0] if langs else "en"
        return {
            "voices": [
                {
                    "id": v,
                    "name": v,
                    "engine": "caramel-2",
                    "language": lang,
                    "paid": False,
                    "default": v == default_v,
                }
                for v in self.voices
            ]
        }

    def synthesize(
        self,
        *,
        text: str,
        voice: str,
        tone: str,
        speed: float,
        steps: int,
        best_of: int,
        seed: int,
        schedule: str,
        target_sr: int,
        master: bool = True,
    ) -> tuple[np.ndarray, int, float]:
        t0 = time.perf_counter()

        def _run_on_mlx_thread():
            import mlx.core as mx

            raw_cands = self.engine._patches_batch(text, voice, seed, steps, tone, schedule, best_of)
            decoded = []
            for patches_mx, stopped in raw_cands:
                wav_c = self.engine.vocoder.decode(patches_mx)
                decoded.append((np.array(patches_mx.astype(mx.float32), dtype=np.float32), wav_c, stopped))
            best_idx = self.mod._score_candidates(decoded, self.engine.voices[voice]["vec"], self.native_sr)
            wav_best = decoded[best_idx][1]
            if master:
                wav_best = self.mod._master_audio(wav_best, self.native_sr)
            mx.clear_cache()
            return wav_best

        wav = self.executor.submit(_run_on_mlx_thread).result()

        if abs(speed - 1.0) >= 1e-3:
            wav = time_stretch_pitch_preserved(wav, self.native_sr, speed)
        wav_out = resample_audio(wav, self.native_sr, target_sr)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return wav_out, target_sr, elapsed_ms


def build_app(runtime: CaramelRuntime) -> FastAPI:
    app = FastAPI(title="Caramel-2 Local TTS Server", version="1.0.0")

    @app.get("/health")
    def health() -> Dict[str, Any]:
        return {
            "status": "ok",
            "engine": "caramel-2",
            "model": DEFAULT_HF_REPO,
            "loaded": True,
            "weights_dir": str(runtime.weights_dir),
            "load_seconds": runtime.load_seconds,
            "native_sample_rate_hz": runtime.native_sr,
            "default_sample_rate_hz": runtime.default_sample_rate,
            "voices": runtime.voices,
            "tones": runtime.tones,
            "default_steps": runtime.default_steps,
            "default_best_of": runtime.default_best_of,
        }

    @app.get("/v1/voices")
    @app.get("/v1/audio/voices")
    def list_voices() -> Dict[str, Any]:
        return runtime.voices_payload()

    def _validate_and_synthesize(
        *,
        text_raw: str,
        voice_raw: Optional[str],
        tone_raw: Optional[str],
        speed: float,
        steps_raw: Optional[int],
        best_of_raw: Optional[int],
        seed: int,
        schedule: str,
        sample_rate_raw: Optional[int],
    ) -> tuple[np.ndarray, int, float, str, str]:
        text = text_raw.strip()
        if not text:
            raise HTTPException(status_code=400, detail="`input` must contain non-empty text")
        if len(text) > MAX_TEXT_LENGTH:
            raise HTTPException(
                status_code=400,
                detail=f"`input` exceeds max length of {MAX_TEXT_LENGTH} characters (got {len(text)})",
            )

        voice = (voice_raw or runtime.default_voice()).strip()
        if voice not in runtime.voices:
            raise HTTPException(status_code=400, detail=f"unknown voice {voice!r}; available: {runtime.voices}")

        tone = (tone_raw or "normal").strip()
        if tone not in runtime.tones:
            raise HTTPException(status_code=400, detail=f"unknown tone {tone!r}; available: {runtime.tones}")

        if not np.isfinite(speed) or speed < MIN_SPEED or speed > MAX_SPEED:
            raise HTTPException(
                status_code=400,
                detail=f"`speed` must be between {MIN_SPEED} and {MAX_SPEED}, got {speed}",
            )

        steps = steps_raw if steps_raw is not None else runtime.default_steps
        if steps < 2 or steps > 64:
            raise HTTPException(status_code=400, detail="`steps` must be between 2 and 64")

        best_of = best_of_raw if best_of_raw is not None else runtime.default_best_of
        if best_of < 1 or best_of > 4:
            raise HTTPException(status_code=400, detail="`best_of` must be between 1 and 4")

        if schedule not in runtime.mod.SCHEDULES:
            raise HTTPException(status_code=400, detail=f"unknown schedule {schedule!r}")

        target_sr = sample_rate_raw if sample_rate_raw is not None else runtime.default_sample_rate
        if target_sr not in (16000, 22050, 24000, 48000):
            raise HTTPException(status_code=400, detail="`sample_rate` must be one of 16000, 22050, 24000, 48000")

        wav, sr, elapsed_ms = runtime.synthesize(
            text=text,
            voice=voice,
            tone=tone,
            speed=clamp_speed(speed),
            steps=int(steps),
            best_of=int(best_of),
            seed=int(seed),
            schedule=schedule,
            target_sr=int(target_sr),
            master=True,
        )
        return wav, sr, elapsed_ms, voice, tone

    @app.post("/v1/audio/speech")
    def audio_speech(req: SpeechRequest) -> Response:
        fmt = (req.response_format or "wav").lower().strip()
        if fmt not in ("wav", "pcm"):
            raise HTTPException(status_code=400, detail=f"unsupported response_format {fmt!r}; expected 'wav' or 'pcm'")

        try:
            wav, sr, elapsed_ms, voice, tone = _validate_and_synthesize(
                text_raw=req.input,
                voice_raw=req.voice,
                tone_raw=req.tone or req.style,
                speed=req.speed,
                steps_raw=req.steps,
                best_of_raw=req.best_of,
                seed=req.seed,
                schedule=req.schedule,
                sample_rate_raw=req.sample_rate,
            )
        except HTTPException:
            raise
        except Exception as exc:
            return JSONResponse(status_code=500, content={"error": str(exc)})

        pcm_bytes = float_to_pcm16(wav)
        duration_s = len(wav) / float(sr) if sr else 0.0
        headers = {
            "X-Engine": "caramel-2",
            "X-Voice": voice,
            "X-Tone": tone,
            "X-Sample-Rate": str(sr),
            "X-Duration-Seconds": f"{duration_s:.3f}",
            "X-Synth-Ms": f"{elapsed_ms:.1f}",
        }
        if fmt == "pcm":
            return Response(content=pcm_bytes, media_type="audio/pcm", headers=headers)
        wav_bytes = encode_wav_pcm16(pcm_bytes, sr)
        return Response(content=wav_bytes, media_type="audio/wav", headers=headers)

    @app.post("/v1/audio/say")
    def audio_say(req: SayRequest) -> JSONResponse:
        raw_text = req.input if req.input is not None else (req.text or "")
        if not np.isfinite(req.volume) or req.volume < 0.0 or req.volume > 2.0:
            raise HTTPException(status_code=400, detail=f"`volume` must be between 0.0 and 2.0, got {req.volume}")
        try:
            wav, sr, elapsed_ms, voice, tone = _validate_and_synthesize(
                text_raw=raw_text,
                voice_raw=req.voice,
                tone_raw=req.tone or req.style,
                speed=req.speed,
                steps_raw=req.steps,
                best_of_raw=req.best_of,
                seed=req.seed,
                schedule=req.schedule,
                sample_rate_raw=req.sample_rate,
            )
        except HTTPException:
            raise
        except Exception as exc:
            return JSONResponse(status_code=500, content={"error": str(exc)})

        wav_faded = apply_fade_out(wav, sr, req.fade_out_ms)
        pcm_bytes = float_to_pcm16(wav_faded)
        wav_bytes = encode_wav_pcm16(pcm_bytes, sr)
        gen, queue_pos = runtime.playback.enqueue(wav_bytes, volume=req.volume)
        duration_ms = round((len(wav_faded) / float(sr)) * 1000.0, 1) if sr else 0.0
        return JSONResponse(
            status_code=200,
            content={
                "ok": True,
                "engine": "caramel-2",
                "voice": voice,
                "tone": tone,
                "language": (req.language or runtime.catalog.get("default_language") or "en").strip() or "en",
                "duration_ms": duration_ms,
                "synth_ms": round(elapsed_ms, 1),
                "queue_position": queue_pos,
                "generation": gen,
            },
        )

    @app.post("/v1/audio/stop")
    def audio_stop(req: Optional[StopRequest] = None) -> JSONResponse:
        fade_ms = req.fade_out_ms if req is not None else DEFAULT_FADE_OUT_MS
        result = runtime.playback.stop(fade_out_ms=fade_ms)
        return JSONResponse(status_code=200, content=result)

    return app


def main() -> None:
    parser = argparse.ArgumentParser(description="OpenAI-compatible local TTS server for Caramel-2 (MLX).")
    parser.add_argument("--host", default=DEFAULT_HOST)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--weights-dir", default=None)
    parser.add_argument(
        "--steps", type=int, default=10, help="Default flow steps (10 balances speed and clarity; 16 is reference)."
    )
    parser.add_argument(
        "--best-of", type=int, default=1, choices=(1, 2, 3, 4), help="Default candidate count (1 for low latency)."
    )
    parser.add_argument(
        "--sample-rate", type=int, default=DEFAULT_OUTPUT_SAMPLE_RATE, choices=(16000, 22050, 24000, 48000)
    )
    parser.add_argument("--no-warmup", action="store_true")
    args = parser.parse_args()

    weights_dir = resolve_weights_dir(args.weights_dir)
    print(
        f"caramel2-server: loading from {weights_dir} (steps={args.steps}, best_of={args.best_of}, out_sr={args.sample_rate})",
        flush=True,
    )
    runtime = CaramelRuntime(
        weights_dir=weights_dir,
        default_steps=args.steps,
        default_best_of=args.best_of,
        default_sample_rate=args.sample_rate,
        warmup=not args.no_warmup,
    )
    print(
        f"caramel2-server: ready on http://{args.host}:{args.port} "
        f"(loaded in {runtime.load_seconds:.2f}s, voices={runtime.voices}, tones={runtime.tones})",
        flush=True,
    )
    app = build_app(runtime)
    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
