"""Audio sources yielding mono PCM16 chunks: WAV files (real-time paced or
fast) and the live microphone (optional `voice` extra)."""

from __future__ import annotations

import array
import asyncio
import ctypes
import os
import subprocess
import sys
import wave
from pathlib import Path

from . import _runtime
from typing import AsyncIterator

CHUNK_MS = 30

_RUST_DIR = Path(__file__).resolve().parents[1] / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_DSP_LIB = None
_RUST_DSP_BIN = _RUST_DIR / ("live-audio-dsp.exe" if sys.platform == "win32" else "live-audio-dsp")


def _load_rust_dsp():
    """Load the native Rust `live_audio_dsp` cdylib once (zero-fork ctypes FFI)."""
    global _RUST_DSP_LIB
    if _RUST_DSP_LIB is not None:
        return _RUST_DSP_LIB if _RUST_DSP_LIB is not False else None
    lib_path = _RUST_DIR / f"{_LIB_PREFIX}live_audio_dsp.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_DSP_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        lib.live_audio_resample_pcm16.argtypes = [
            ctypes.POINTER(ctypes.c_int16),
            ctypes.c_size_t,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_int16),
            ctypes.c_size_t,
        ]
        lib.live_audio_resample_pcm16.restype = ctypes.c_size_t
        lib.live_audio_precondition_f32.argtypes = [
            ctypes.POINTER(ctypes.c_float),
            ctypes.c_size_t,
            ctypes.c_uint32,
            ctypes.c_float,
            ctypes.c_float,
            ctypes.c_float,
            ctypes.c_float,
            ctypes.c_float,
            ctypes.POINTER(ctypes.c_float),
        ]
        lib.live_audio_precondition_f32.restype = ctypes.c_size_t
        _RUST_DSP_LIB = lib
        return lib
    except OSError:
        _RUST_DSP_LIB = False
        return None


def read_wav(path: str | Path) -> tuple[bytes, int]:
    """Return (mono PCM16LE bytes, sample_rate). Reject incomplete frames before transcription."""
    with wave.open(str(path), "rb") as w:
        if w.getsampwidth() != 2:
            raise ValueError("only 16-bit PCM WAV is supported")
        rate = w.getframerate()
        ch = w.getnchannels()
        frames = w.getnframes()
        data = w.readframes(frames)
        if len(data) != frames * ch * 2:
            raise ValueError("truncated PCM WAV: audio ends before the declared frame count")
        # getnframes() rounds down. A further read stays inside the WAV data chunk.
        if w.readframes(1):
            raise ValueError("truncated PCM WAV: incomplete final frame")
    if ch == 1:
        return data, rate
    samples = array.array("h")
    samples.frombytes(data)
    mono = array.array("h", (sum(samples[i : i + ch]) // ch for i in range(0, len(samples), ch)))
    return mono.tobytes(), rate


def write_wav(path: str | Path, pcm: bytes, rate: int) -> None:
    if rate <= 0:
        raise ValueError("WAV sample rate must be positive")
    if len(pcm) % 2:
        raise ValueError("PCM16 audio must contain whole samples")
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)


def resample(pcm: bytes, src: int, dst: int) -> bytes:
    """Anti-aliased polyphase windowed-sinc resampling of mono PCM16 via native Rust `live-audio-dsp`."""
    if len(pcm) % 2:
        raise ValueError("PCM16 audio must contain whole samples")
    if src <= 0 or dst <= 0:
        raise ValueError("sample rates must be positive")
    if src == dst or not pcm:
        return pcm
    in_len = len(pcm) // 2
    out_len = (in_len * dst) // src
    if out_len == 0:
        return b""
    lib = _load_rust_dsp()
    if lib is not None:
        in_buf = (ctypes.c_int16 * in_len).from_buffer_copy(pcm)
        out_buf = (ctypes.c_int16 * out_len)()
        written = lib.live_audio_resample_pcm16(in_buf, in_len, int(src), int(dst), out_buf, out_len)
        return bytes(memoryview(out_buf)[:written])
    if _RUST_DSP_BIN.is_file():
        ran = subprocess.run(
            [str(_RUST_DSP_BIN), "resample", "--src", str(int(src)), "--dst", str(int(dst))],
            input=pcm,
            capture_output=True,
            check=True,
        )
        return ran.stdout
    raise RuntimeError(f"native Rust live-audio-dsp not built at {_RUST_DIR}; run cargo build --release")


async def wav_chunks(
    path: str | Path, realtime: bool = True, chunk_ms: int = CHUNK_MS
) -> AsyncIterator[tuple[bytes, int]]:
    # PowerShell can pass ~ through to --voice-file. Keep explicit ./~/ paths literal.
    source = Path(path).expanduser() if str(path).startswith(("~/", "~" + os.sep)) else path
    try:
        pcm, rate = read_wav(source)
    except OSError as exc:
        # Keep the user's spelling in errors so a profile name cannot break redirected output.
        if exc.filename == str(source):
            exc.filename = str(path)
        raise
    step = rate * chunk_ms // 1000 * 2
    for i in range(0, len(pcm), step):
        if realtime:
            await asyncio.sleep(chunk_ms / 1000)
        yield pcm[i : i + step], rate


async def mic_chunks(rate: int = 16000, chunk_ms: int = CHUNK_MS) -> AsyncIterator[tuple[bytes, int]]:
    """Live microphone via sounddevice."""
    try:
        import sounddevice as sd
    except ImportError as exc:  # pragma: no cover - optional
        raise RuntimeError(f"live mic needs the voice extra: {_runtime.get('voice_extra_hint')}") from exc
    loop = asyncio.get_running_loop()
    q: asyncio.Queue[bytes] = asyncio.Queue()

    def cb(indata, frames, t, status):  # pragma: no cover - needs hardware
        loop.call_soon_threadsafe(q.put_nowait, bytes(indata))

    blocksize = rate * chunk_ms // 1000
    with sd.RawInputStream(samplerate=rate, channels=1, dtype="int16", blocksize=blocksize, callback=cb):
        while True:
            yield await q.get(), rate
