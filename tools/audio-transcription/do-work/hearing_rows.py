"""Hearing rows: an ordered list of speech-to-text runners, tried in the row's order.

Moved from Freefall (src/freefall/audio/hearing_row.py and src/freefall/audio/neural_engine.py, Freefall commit a777be8).
Two runners:
- `neural-engine`: a local server that answers POST /v1/audio/transcriptions with {"text": ...}, such as
  do-work/hear-on-the-neural-engine (FluidAudio, Apple Neural Engine). `EngineServer` starts that binary as its own
  child when the port does not answer, waits until it listens, and starts it again when it has exited.
- `parakeet-mlx`: parakeet_mlx in this process, the model read from the Hugging Face cache (HF_HUB_OFFLINE=1). The
  weights load once, at the first call; MLX arrays belong to the thread that made them, so the caller runs `hear`
  on one thread (Freefall runs it on its single hearing worker).

The caller names the rows (a list of dicts with runner, model, revision, and for neural-engine url, wait_ms, serve:
{binary, args}). `Rows.hear` answers the words of the first row that answers and the row's index; a row that cannot
run gives its reason, and when no row answers the reasons are joined into one `RowError`.
"""

from __future__ import annotations

import atexit
import io
import os
import socket
import subprocess
import time
import wave
from pathlib import Path
from urllib.parse import urlsplit

import numpy as np

RATE = 16_000
RUNNERS = ("parakeet-mlx", "neural-engine")
START_WAIT_S = 20.0
SETTLE_S = 1.5  # a child that cannot bind the port exits within this time; a listener seen before then is not ours
PROBE_S = 0.3
os.environ.setdefault("HF_HUB_OFFLINE", "1")

_children: list[subprocess.Popen] = []


def _stop_children() -> None:
    for proc in _children:
        if proc.poll() is None:
            proc.terminate()


atexit.register(_stop_children)


class RowError(RuntimeError):
    """A row cannot answer. The message says why."""


def validate(rows: list[dict]) -> list[dict]:
    """The rows, checked: each has a runner, a model and a revision; a neural-engine row has url and serve."""
    if not isinstance(rows, list) or not rows:
        raise RowError("no hearing rows")
    for h in rows:
        if not isinstance(h, dict) or h.get("runner") not in RUNNERS or not h.get("model") or not h.get("revision"):
            raise RowError("a hearing row has no runner, model and revision")
        if h["runner"] == "neural-engine" and (not h.get("url") or not isinstance(h.get("serve"), dict)):
            raise RowError("a neural-engine row needs url and serve")
    return rows


def listening(host: str, port: int) -> bool:
    try:
        with socket.create_connection((host, port), timeout=PROBE_S):
            return True
    except OSError:
        return False


class EngineServer:
    """One hearing server kept running for one neural-engine row. `ensure` returns when the child listens."""

    def __init__(self, url: str, binary: Path, args: list[str]):
        parts = urlsplit(url)
        self.host = parts.hostname or "127.0.0.1"
        self.port = parts.port or 80
        self.binary = Path(binary)
        self.args = [str(a) for a in args]
        self.proc: subprocess.Popen | None = None

    def ensure(self) -> None:
        if self.proc is not None and self.proc.poll() is None and listening(self.host, self.port):
            return
        if self.proc is None or self.proc.poll() is not None:
            if not self.binary.is_file():
                raise RowError(f"the neural-engine server binary is not here: {self.binary}")
            self.proc = subprocess.Popen([str(self.binary), *self.args], stdout=subprocess.DEVNULL)
            _children.append(self.proc)
            started = time.monotonic()
        deadline = time.monotonic() + START_WAIT_S
        up_since = None
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RowError(
                    f"the neural-engine server exited at start (code {self.proc.returncode}); "
                    f"{self.host}:{self.port} may be taken by another process"
                )
            if listening(self.host, self.port) and time.monotonic() - started >= SETTLE_S:
                up_since = up_since or time.monotonic()
                if time.monotonic() - up_since >= 0.5:
                    return
            else:
                up_since = None
            time.sleep(0.2)
        raise RowError(
            f"the neural-engine server did not listen on {self.host}:{self.port} within {START_WAIT_S:.0f} s"
        )


def post_neural_engine(url: str, samples: np.ndarray, wait_ms: int) -> str:
    """One line as a 16 kHz mono WAV to the server. A server with no speech in the clip answers no words."""
    import httpx

    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes((np.clip(samples, -1.0, 1.0) * 32767).astype(np.int16).tobytes())
    try:
        got = httpx.post(url, files={"file": ("line.wav", buf.getvalue(), "audio/wav")}, timeout=wait_ms / 1000)
        if got.status_code == 500 and got.json().get("error") == "invalidAudioData":
            return ""
        got.raise_for_status()
        return got.json()["text"].strip()
    except (httpx.HTTPError, KeyError, ValueError) as exc:
        raise RowError(f"the neural-engine hearing server did not answer ({type(exc).__name__})") from exc


def cache_dir(model: str) -> Path:
    hub = Path(
        os.environ.get("HF_HUB_CACHE")
        or Path(os.environ.get("HF_HOME") or Path.home() / ".cache" / "huggingface") / "hub"
    )
    return hub / f"models--{model.replace('/', '--')}"


def problem(h: dict) -> str | None:
    """Why an in-process row cannot run here, or None. A server row is checked when it is used."""
    if h["runner"] == "neural-engine":
        return None
    root = cache_dir(h["model"])
    try:
        if (root / "refs" / "main").read_text(encoding="utf-8").strip() != h["revision"]:
            return f"the cached {h['model']} is not revision {h['revision']}"
    except OSError:
        return f"{h['model']} is not in the Hugging Face cache at {root}"
    for name, spec in (h.get("files") or {}).items():
        path = root / "snapshots" / h["revision"] / name
        if not path.is_file() or path.stat().st_size != spec["bytes"]:
            return f"{name} is missing or not {spec['bytes']} bytes under {path.parent}"
    return None


_parakeet: dict = {}


def hear_parakeet_mlx(h: dict, samples: np.ndarray) -> str:
    """parakeet_mlx for one row, loaded once per model and warmed on the first call."""
    if h["model"] not in _parakeet:
        try:
            import mlx.core as mx
            from parakeet_mlx import from_pretrained
            from parakeet_mlx.audio import get_logmel
        except ImportError as exc:
            raise RowError("parakeet-mlx is not installed") from exc
        model = from_pretrained(h["model"])
        _parakeet[h["model"]] = (model, mx, get_logmel)
        model.generate(get_logmel(mx.array(np.zeros(RATE, dtype=np.float32)), model.preprocessor_config))
    model, mx, get_logmel = _parakeet[h["model"]]
    # Parakeet finds the language itself.
    return model.generate(get_logmel(mx.array(samples), model.preprocessor_config))[0].text.strip()


class Rows:
    """The ordered hearing rows. `binary_root` is the folder the rows' serve.binary paths are under."""

    def __init__(self, rows: list[dict], binary_root: Path):
        self.rows = validate(rows)
        self.binary_root = Path(binary_root)
        self.reasons: list[str | None] = [problem(h) for h in self.rows]
        self.servers: dict[int, EngineServer] = {}
        self.answered_by: int | None = None

    def label(self, index: int) -> str:
        h = self.rows[index]
        return f"row {index + 1} ({h['runner']}: {h['model']})"

    def _server(self, index: int) -> EngineServer:
        if index not in self.servers:
            h = self.rows[index]
            self.servers[index] = EngineServer(
                h["url"], self.binary_root / h["serve"]["binary"], h["serve"].get("args", [])
            )
        return self.servers[index]

    def hear(self, samples: np.ndarray) -> str:
        """The words of the first row that answers; that row's index is left in `answered_by`."""
        reasons: list[str] = []
        for index, h in enumerate(self.rows):
            if self.reasons[index]:
                reasons.append(f"{self.label(index)}: {self.reasons[index]}")
                continue
            try:
                if h["runner"] == "neural-engine":
                    self._server(index).ensure()
                    text = post_neural_engine(h["url"], samples, h.get("wait_ms", 5000))
                else:
                    text = hear_parakeet_mlx(h, samples)
            except RowError as exc:
                reasons.append(f"{self.label(index)}: {exc}")
                continue
            self.answered_by = index
            return text
        raise RowError("no hearing row answered: " + "; ".join(reasons))
