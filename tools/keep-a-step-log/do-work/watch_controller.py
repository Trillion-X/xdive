"""Live job progress watcher backed by sequenced JSONL events and spoken progress switch."""

from __future__ import annotations

import asyncio
import re
import time
from collections.abc import Awaitable, Callable
from pathlib import Path

_URL_RE = re.compile(r"https?://(?:www\.)?([^/\s]+)[^\s]*", re.IGNORECASE)


def _clean_for_speech(text: str, *, max_chars: int = 80) -> str:
    """Make a task title or status line safe to read aloud: never spell out raw URLs or long prompts."""
    cleaned = _URL_RE.sub(r"\1", text or "")
    cleaned = " ".join(cleaned.split()).strip()
    if len(cleaned) > max_chars:
        cut = cleaned[:max_chars]
        for sep in (". ", "! ", "? ", "; ", ", "):
            idx = cut.rfind(sep)
            if idx >= 24:
                cut = cut[:idx]
                break
        cleaned = cut.rstrip(" ,;:-")
    return cleaned

if __package__:
    from . import progress_switch as progress
    from .event_store import Store
else:
    import sys
    _HERE = str(Path(__file__).resolve().parent)
    if _HERE not in sys.path:
        sys.path.insert(0, _HERE)
    import progress_switch as progress
    from event_store import Store

SILENT_AFTER_S = 60.0
TICK_S = 5.0
FAILED_WORDS = ("failed", "refused", "did not", "could not", "error", "timed out", "not run")

Emit = Callable[..., Awaitable[None]]


class Watch:
    def __init__(
        self,
        data_dir: str | Path,
        say: Callable[[str], object] | None = None,
        *,
        link_builder: Callable[[Store, Path, str], str] | None = None,
    ):
        self.data_dir = Path(data_dir).expanduser()
        self.store = Store(self.data_dir)
        self.say = say
        self._link_builder = link_builder
        self._jobs: dict[str, dict] = {}
        self._ticker: asyncio.Task | None = None

    def _speak(self, line: str) -> None:
        if self.say is not None and progress.is_on(self.data_dir):
            spoken = _clean_for_speech(line, max_chars=140)
            if spoken:
                self.say(spoken)

    def link(self, job: str) -> str:
        if self._link_builder is not None:
            return self._link_builder(self.store, self.data_dir, job)
        return f"/watch/{job}"

    async def task(self, data: dict, emit: Emit) -> None:
        """Record real job lifecycle events from a task update."""
        job = str(data["task_id"])
        title = data.get("title", "")
        state = data.get("state", "")
        origin = str(data.get("origin") or "")
        spoken_title = _clean_for_speech(title, max_chars=72)
        notes = [str(n) for n in (data.get("notes") or [])]
        st = self._jobs.get(job)
        if st is None:
            past = self.store.read(job=job)
            st = self._jobs[job] = {
                "notes": [e["text"] for e in past if e["kind"] in ("check", "failed")],
                "started": any(e["kind"] == "started" for e in past),
                "finished": any(e["kind"] == "finished" for e in past),
                "said_for": None,
                "last_mono": time.monotonic(),
            }
            await emit("watch.link", task_id=data["task_id"], url=self.link(job))
        if state == "active" and not st["started"]:
            st["started"] = True
            self.store.add(job, "started", title)
            st["last_mono"] = time.monotonic()
            if origin != "model":
                self._speak(f"Started: {spoken_title}.")
        prev = st["notes"]
        new = notes[len(prev) :] if notes[: len(prev)] == prev else [n for n in notes if n not in prev]
        for note in new:
            failed = any(w in note.lower() for w in FAILED_WORDS)
            self.store.add(job, "failed" if failed else "check", note, ok=not failed)
            st["last_mono"] = time.monotonic()
            if failed and origin != "model":
                self._speak(note)
        st["notes"] = prev + new
        if state in ("done", "stopped") and not st["finished"]:
            st["finished"] = True
            outcome = "stopped" if state == "stopped" else "finished"
            self.store.add(job, "finished", f"{outcome}: {title}")
            st["last_mono"] = time.monotonic()
            if origin != "model":
                self._speak(f"{outcome.capitalize()}: {spoken_title}.")
        if self._ticker is None:
            self._ticker = asyncio.get_running_loop().create_task(self._sweep())

    def heard(self, text: str) -> bool:
        """Record heard words; return True when the line toggled the progress switch."""
        line = text.strip()
        if not line:
            return False
        self.store.add("", "words", line)
        on = progress.switch_in(line)
        if on is None:
            return False
        progress.set_on(self.data_dir, on, line)
        if on:
            self._speak("Progress on.")
        return True

    async def _sweep(self) -> None:
        while True:
            await asyncio.sleep(TICK_S)
            self.silent_check(time.monotonic())

    def silent_check(self, now: float | None = None) -> None:
        clock = time.monotonic() if now is None else now
        for job, st in self._jobs.items():
            if not st["started"] or st["finished"]:
                continue
            real = [e for e in self.store.read(job=job) if e["kind"] != "silence"]
            if not real:
                continue
            last = real[-1]
            last_mono = self.store.mono_for(last["seq"])
            if last_mono is None:
                last_mono = st.get("last_mono")
            if last_mono is None or clock - last_mono < SILENT_AFTER_S or st["said_for"] == last["seq"]:
                continue
            st["said_for"] = last["seq"]
            self.store.add(job, "silence", f"No new event for {int(SILENT_AFTER_S)} s. Last real event: {last['text']}")
            self._speak(f"No new event for a minute. Last event: {last['text']}")
