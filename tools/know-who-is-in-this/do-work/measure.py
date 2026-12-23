"""The measuring the three know-who-is-in-this scripts share: a voice vector for a stretch of a recording and a face
vector for a face in a picture. One model for each job, chosen by measurement on real consented clips (Dec 3 2026, README):
the wespeaker ResNet34 voice model (256 numbers, through pyannote.audio, the pyannote/wespeaker-voxceleb-resnet34-LM weights)
and insightface's ArcFace w600k_r50 face model with its SCRFD detector (512 numbers, arcface.py). The speech-hearing
(Whisper chooser) stays audio-transcription's.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(1, str(__import__("pathlib").Path(__file__).resolve().parents[2] / "content-identity" / "read-data"))
from made_from import FFMPEG  # noqa: E402  the one way to run ffmpeg: it records what each file it writes was made from

WORK = os.environ.get(
    "MEDIA_COMPOSITION_WORK", os.path.join(os.path.dirname(__file__), "..", "..", "media-composition", "do-work")
)
RATE = 16000


def module(file: str, name: str, folder: str = WORK):
    spec = importlib.util.spec_from_file_location(name, os.path.join(folder, file))
    loaded = importlib.util.module_from_spec(spec)
    sys.modules[name] = loaded
    spec.loader.exec_module(loaded)
    return loaded


def audio_from(path: str, seconds: float, start: float = 0.0) -> np.ndarray:
    """Mono 16 kHz audio of a recording as int16 numbers, `seconds` long from `start`, decoded by ffmpeg."""
    ran = subprocess.run(
        [
            FFMPEG,
            "-v",
            "error",
            "-ss",
            str(start),
            "-t",
            str(seconds),
            "-i",
            path,
            "-ac",
            "1",
            "-ar",
            str(RATE),
            "-f",
            "s16le",
            "-",
        ],
        capture_output=True,
        check=True,
    )
    return np.frombuffer(ran.stdout, dtype="<i2")


def transcript_segments(path: str, seconds: int) -> list[dict]:
    """Hear the bounded recording through audio-transcription's existing Whisper chooser (see the README)."""
    folder = os.environ.get(
        "AUDIO_TRANSCRIPTION_WORK",
        os.path.join(os.path.dirname(__file__), "..", "..", "audio-transcription", "do-work"),
    )
    transcriber = module("whisper_here.py", "speaker_audio_transcription", folder)
    audio = audio_from(path, seconds)
    with tempfile.TemporaryDirectory(prefix="speaker-transcript-") as temporary:
        recording = os.path.join(temporary, "recording.wav")
        with wave.open(recording, "wb") as output:
            output.setnchannels(1)
            output.setsampwidth(2)
            output.setframerate(RATE)
            output.writeframes(audio.astype("<i2").tobytes())
        heard = transcriber.transcribe(recording, word_timestamps=True)
    if not isinstance(heard, dict) or not isinstance(heard.get("segments"), list):
        raise ValueError("The transcription engine did not return timed segments.")
    return heard["segments"]


_voice_model = None
MODEL_ROW = Path(__file__).resolve().parents[1] / "read-data" / "voice-model.json"
sys.path.insert(1, str(MODEL_ROW.parent))
from kaldi_fbank import fbank  # noqa: E402  the WeSpeaker input features, in numpy (the onnx runner)


def voice_model(path: str | None = None):
    """The voice model the data row names as `runner`, loaded once: ("onnx", session) reads the installed file at `path`
    (the brain checks its bytes first); ("torch", Inference) loads pyannote's copy through torch."""
    global _voice_model
    if _voice_model is None:
        row = json.loads(MODEL_ROW.read_text(encoding="utf-8"))
        if row["runner"] == "onnx":
            import onnxruntime as ort

            if not path:
                raise ValueError("The onnx voice model needs the path of its installed file.")
            _voice_model = ("onnx", ort.InferenceSession(path, providers=["CPUExecutionProvider"]))
        elif row["runner"] == "torch":
            from pyannote.audio import Inference, Model

            _voice_model = ("torch", Inference(Model.from_pretrained(row["rows"]["torch"]["repo"]), window="whole"))
        else:
            raise ValueError(f"Unknown voice model runner: {row['runner']}")
    return _voice_model


def embed(samples: np.ndarray, path: str | None = None):
    """The 256-number voice print of float32 samples (16 kHz), unit length, or None when under one second."""
    if len(samples) < RATE:
        return None
    runner, model = voice_model(path)
    if runner == "onnx":
        vector = np.asarray(model.run(None, {"feats": fbank(samples).astype(np.float32)[None]})[0][0], dtype=np.float64)
    else:
        import torch

        vector = np.asarray(
            model({"waveform": torch.from_numpy(samples.astype(np.float32))[None], "sample_rate": RATE}),
            dtype=np.float64,
        )
    return vector / np.linalg.norm(vector)


def voice_vectors(
    path: str, spans: list[dict], seconds: int, model_path: str | None = None
) -> list[list[float] | None]:
    """One 256-number vector per span (None when the span is under a second), from the recording at `path`."""
    audio = audio_from(path, seconds)
    out = []
    for span in spans:
        piece = audio[int(float(span["start"]) * RATE) : int(float(span["end"]) * RATE)]
        vector = embed(piece.astype(np.float32) / 32768.0, model_path) if len(piece) else None
        out.append(None if vector is None else vector.tolist())
    return out


def speech_windows(audio: np.ndarray, window: float = 4.0, loud: float = 0.01) -> list[tuple[int, int]]:
    """Windows of `window` seconds that hold speech, found by their loudness (a recording of one person talking)."""
    size = int(window * RATE)
    return [
        (i, i + size)
        for i in range(0, len(audio) - size + 1, size)
        if float(np.sqrt(np.mean((audio[i : i + size].astype(np.float32) / 32768.0) ** 2))) >= loud
    ]


def speech_vectors(path: str, seconds: int, model_path: str | None = None) -> list[list[float]]:
    """One vector per window of speech in a recording that holds one person talking, for enrolling that voice."""
    audio = audio_from(path, seconds)
    vectors = (
        embed(audio[first:last].astype(np.float32) / 32768.0, model_path) for first, last in speech_windows(audio)
    )
    return [vector.tolist() for vector in vectors if vector is not None]


def face_finder(models: dict | None = None):
    """The detector and recognizer, loaded once: finder.find(rgb) and finder.print_of(rgb, face)."""
    return module("arcface.py", "know_who_arcface", os.path.dirname(os.path.abspath(__file__))).Faces(models)


def picture(path: str) -> np.ndarray:
    return np.asarray(Image.open(path).convert("RGB"))


def video_pictures(path: str, every_seconds: float):
    """(second, RGB picture) every `every_seconds` of a video, read with ffmpeg."""
    shown = (
        subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-show_entries",
                "stream=width,height",
                "-of",
                "csv=p=0",
                path,
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        .stdout.strip()
        .split(",")
    )
    width, height = int(shown[0]), int(shown[1])
    size = width * height * 3
    reader = subprocess.Popen(
        [
            FFMPEG,
            "-v",
            "error",
            "-i",
            path,
            "-vf",
            f"fps=1/{every_seconds}",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-",
        ],
        stdout=subprocess.PIPE,
    )
    at = 0
    while True:
        raw = reader.stdout.read(size)
        if len(raw) < size:
            break
        yield at * every_seconds, np.frombuffer(raw, dtype=np.uint8).reshape(height, width, 3)
        at += 1
    reader.wait()


def is_picture(path: str) -> bool:
    return os.path.splitext(path)[1].lower() in {
        ".jpg",
        ".jpeg",
        ".png",
        ".heic",
        ".webp",
        ".gif",
        ".bmp",
        ".tif",
        ".tiff",
    }
