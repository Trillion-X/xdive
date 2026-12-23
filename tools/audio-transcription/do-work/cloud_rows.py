"""Cloud speech-to-text rows: one runner per provider, the key passed in by the caller.

Moved from Freefall (src/freefall/audio/stt.py at a777be8: OpenAITranscription, GeminiTranscription,
DeepSeekTranscription, pcm_to_wav). Runners:
- `openai-transcription`: POST {base_url}/audio/transcriptions, multipart. Serves OpenAI, Groq and any
  OpenAI-compatible endpoint; the row names the model and whether the endpoint takes a key (`keyless`).
- `gemini-transcription`: POST {base_url}/models/{model}:generateContent with the WAV inline and a prompt.
- `deepseek-transcription`: POST {base_url}/v1/tools/asr; no model field; refuses audio longer than `max_seconds`
  before upload.

The caller passes the key (read from the vault by name, never from a file or a command line), the language as an
ISO code the endpoint takes, and for Gemini the prompt text. This module reads no key file and no config.
`transcribe` answers the words, or raises CloudRowError with the reason, and a row with no key raises
`CloudRowError` before any request.
"""

from __future__ import annotations

import base64
import io
import time
import wave

import httpx

RUNNERS = ("openai-transcription", "gemini-transcription", "deepseek-transcription")
TIMEOUT_S = 30.0


class CloudRowError(RuntimeError):
    """A cloud row cannot answer. The message says why; it never contains the key."""


def pcm_to_wav(pcm: bytes, rate: int) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)
    return buf.getvalue()


def pcm_seconds(pcm: bytes, rate: int) -> float:
    return len(pcm) / 2 / rate


def _safe_error_text(body: bytes, limit: int) -> str:
    return body.decode("utf-8", "replace")[:limit].replace("\n", " ")


def validate(row: dict) -> dict:
    if not isinstance(row, dict) or row.get("runner") not in RUNNERS or not row.get("base_url"):
        raise CloudRowError("a cloud row needs a runner it names and a base_url")
    if row["runner"] != "deepseek-transcription" and not row.get("model"):
        raise CloudRowError(f"{row['runner']} needs a model")
    return row


def _post(url: str, *, headers: dict, timeout: float = TIMEOUT_S, **kw) -> httpx.Response:
    try:
        with httpx.Client(timeout=httpx.Timeout(timeout)) as client:
            return client.post(url, headers=headers, **kw)
    except httpx.HTTPError as exc:
        raise CloudRowError(f"the speech endpoint did not answer ({type(exc).__name__})") from exc


def _check(resp: httpx.Response) -> dict:
    if resp.status_code >= 400:
        raise CloudRowError(f"STT HTTP {resp.status_code}: {_safe_error_text(resp.content, 200)}")
    return resp.json()


def transcribe(
    row: dict, pcm: bytes, rate: int, *, key: str | None = None, language: str = "", prompt: str = ""
) -> str:
    """The words of one utterance (16-bit mono PCM at `rate`) from the row's provider, stripped. Raises
    CloudRowError with the reason when the row cannot answer (see `timed` for the wall time)."""
    row = validate(row)
    runner = row["runner"]
    if runner != "openai-transcription" and not key:
        raise CloudRowError(f"no API key for {runner}")
    if runner == "deepseek-transcription":
        limit = float(row.get("max_seconds", 120.0))
        seconds = pcm_seconds(pcm, rate)
        if seconds > limit:
            raise CloudRowError(f"the audio is {seconds:.1f} s, over the {limit:.0f} s this endpoint takes")
        resp = _post(
            f"{row['base_url']}/v1/tools/asr",
            headers={"authorization": f"Bearer {key}"},
            files={"file": ("audio.wav", pcm_to_wav(pcm, rate), "audio/wav")},
        )
        return (_check(resp).get("text") or "").strip()
    if runner == "gemini-transcription":
        audio_b64 = base64.b64encode(pcm_to_wav(pcm, rate)).decode("ascii")
        payload = {
            "contents": [
                {
                    "role": "user",
                    "parts": [
                        {"inline_data": {"mime_type": "audio/wav", "data": audio_b64}},
                        {"text": prompt},
                    ],
                }
            ],
            "generationConfig": {"temperature": 0.0, "maxOutputTokens": 256},
        }
        resp = _post(
            f"{row['base_url']}/models/{row['model']}:generateContent",
            headers={"x-goog-api-key": key, "content-type": "application/json"},
            json=payload,
        )
        parts = [
            part.get("text", "")
            for cand in _check(resp).get("candidates", [])
            for part in cand.get("content", {}).get("parts", [])
            if part.get("text") and not part.get("thought")
        ]
        return "".join(parts).strip()
    # openai-transcription
    data = {"model": row["model"], "response_format": "json"}
    if language:
        data["language"] = language
    headers = {"authorization": f"Bearer {key}"} if key else {}
    if not key and not row.get("keyless"):
        raise CloudRowError(f"no API key for {row['model']} at {row['base_url']}")
    resp = _post(
        f"{row['base_url']}/audio/transcriptions",
        headers=headers,
        data=data,
        files={"file": ("audio.wav", pcm_to_wav(pcm, rate), "audio/wav")},
    )
    return (_check(resp).get("text") or "").strip()


def timed(row: dict, pcm: bytes, rate: int, **kw) -> tuple[str, float]:
    """`transcribe` with the wall time in milliseconds."""
    t0 = time.perf_counter()
    text = transcribe(row, pcm, rate, **kw)
    return text, (time.perf_counter() - t0) * 1000
