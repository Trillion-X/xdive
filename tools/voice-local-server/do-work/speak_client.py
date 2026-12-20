"""The HTTP side of speaking: what a caller asks the voice server (tools/voice-local-server/serve.mjs) to do.

say: POST /v1/audio/say, the line plays after the lines asked before it; stop: POST /v1/audio/stop;
hold: POST /v1/audio/hold (PR #40 V4.1 pause at current sample/sentence); resume: POST /v1/audio/resume;
speech_stream: POST /v1/audio/speech/stream (non-blocking PCM/WAV chunked stream for direct CoreAudio / mic-engine playback);
playback_status: GET /v1/audio/playback; voices: GET /v1/audio/voices;
speed_at: GET /v1/audio/speed; speed_set: POST /v1/audio/speed/set (the server writes the row).
Each caller names the server by its base URL. Nothing here keeps state: the caller's queue, hold and clock are its own.
"""

from __future__ import annotations

import json
import urllib.parse
import urllib.request
from collections.abc import AsyncIterator, Callable

import httpx


async def say(base_url: str, text: str, voice: str | None, on_headers: Callable[[], None] | None = None, timeout: float = 300) -> tuple[bool, str | None]:
    """(spoken, detail). `on_headers` runs once the server has answered its status (the sound is made and queued)."""
    body = {"input": text, **({"voice": voice} if voice else {})}
    async with httpx.AsyncClient(timeout=timeout) as client:
        async with client.stream("POST", f"{base_url}/audio/say", json=body) as r:
            if on_headers is not None:
                on_headers()
            if r.status_code == 200:
                return True, None
            return False, (await r.aread()).decode(errors="replace")[:200] or str(r.status_code)


async def hold(base_url: str, timeout: float = 5) -> dict:
    """Pause the line currently playing without dropping queued sentences (PR #40 V4.1)."""
    async with httpx.AsyncClient(timeout=timeout) as client:
        r = await client.post(f"{base_url}/audio/hold")
        r.raise_for_status()
        return r.json()


async def resume(base_url: str, timeout: float = 5) -> dict:
    """Resume a held line from where it paused (PR #40 V4.1)."""
    async with httpx.AsyncClient(timeout=timeout) as client:
        r = await client.post(f"{base_url}/audio/resume")
        r.raise_for_status()
        return r.json()


async def stop(base_url: str, timeout: float = 5) -> None:
    """Silences the line playing on the server; a server that does not answer is not an error."""
    async with httpx.AsyncClient(timeout=timeout) as client:
        await client.post(f"{base_url}/audio/stop")


async def speech_stream(
    base_url: str,
    text: str,
    voice: str | None = None,
    *,
    response_format: str = "pcm",
    on_headers: Callable[[dict[str, str]], None] | None = None,
    timeout: float = 300,
) -> AsyncIterator[bytes]:
    """Stream non-blocking audio chunks (`pcm` or `wav`) for direct CoreAudio / AVAudioEngine playback."""
    body = {"input": text, "response_format": response_format, **({"voice": voice} if voice else {})}
    async with httpx.AsyncClient(timeout=timeout) as client:
        async with client.stream("POST", f"{base_url}/audio/speech/stream", json=body) as r:
            r.raise_for_status()
            if on_headers is not None:
                on_headers(dict(r.headers))
            async for chunk in r.aiter_bytes():
                if chunk:
                    yield chunk


async def playback_status(base_url: str, timeout_s: float = 1.0) -> dict | None:
    """Current server playback backend, hold state, epoch generation, and CoreAudio output latency."""
    try:
        async with httpx.AsyncClient(timeout=timeout_s) as client:
            r = await client.get(f"{base_url}/audio/playback")
        return r.json() if r.status_code == 200 else None
    except (httpx.HTTPError, ValueError):
        return None


async def voices(base_url: str, timeout_s: float = 1.0) -> list[dict] | None:
    """The server's voices now ([{id, name, default, sex}]), or None when it does not answer with a list."""
    try:
        async with httpx.AsyncClient(timeout=timeout_s) as client:
            r = await client.get(f"{base_url}/audio/voices")
        rows = r.json().get("voices") if r.status_code == 200 else None
    except (httpx.HTTPError, ValueError, AttributeError):
        return None
    if not isinstance(rows, list):
        return None
    return [v for v in rows if isinstance(v, dict) and isinstance(v.get("id"), str)]


def speed_at(base_url: str, path: str) -> float:
    """The speed the server gives `path` now (its speedAt)."""
    query = urllib.parse.urlencode({"path": path})
    with urllib.request.urlopen(f"{base_url}/audio/speed?{query}", timeout=3) as response:
        return float(json.load(response)["speed"])


def speed_set(base_url: str, body: dict) -> dict:
    """Writes one speed row on the server and answers {path, speed, group} (the server's reading after the write)."""
    request = urllib.request.Request(f"{base_url}/audio/speed/set", data=json.dumps(body).encode(), headers={"content-type": "application/json"}, method="POST")
    with urllib.request.urlopen(request, timeout=5) as response:
        return json.load(response)
