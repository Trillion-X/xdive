"""Every line the person says to an assistant, and every line spoken for an AI, is one row of the day's file.

A row is one JSON line of data_dir/conversation/<day>.jsonl (owner-only, this Mac only): `at` (local time with its
offset), `session` (the file's day), `speaker` ("person" or "ai"), `name` (the AI that said it, or the AI the
person's line went to; "" when none), `how` ("spoken"), `text`, and `audio` (the content identity of the line's
microphone samples, `1f:<hex>`, the owner's format in tools/content-identity; absent for lines spoken by an AI).

Downstream transcript readers consume these daily JSONL files, and the keeper keeps the person's
rows as public.seeds rows. The seed's dedup key (the same words from
two microphones give one seed) is made there, not here: this module only appends.
"""

from __future__ import annotations

import json
import os
from collections import deque
from datetime import datetime
from pathlib import Path

import blake3

# The name the planner's own `say` lines go by in voices.set and in these rows.
from .. import _runtime

PLANNER_NAME = _runtime.get("planner_name")


def audio_identity(pcm: bytes) -> str:
    """The content identity of exact microphone bytes: BLAKE3-256, written 1f:<hex> (tools/content-identity)."""
    return "1f:" + blake3.blake3(pcm).hexdigest()


class Conversation:
    def __init__(
        self,
        data_dir: str | Path,
        *,
        ring_size: int = 256,
        default_recent: int = 24,
        memory_store=None,
    ):
        self.folder = Path(data_dir).expanduser() / "conversation"
        self.ring_size = max(1, int(ring_size))
        self.default_recent = max(1, int(default_recent))
        self.memory_store = memory_store

    def configure(
        self,
        *,
        ring_size: int | None = None,
        default_recent: int | None = None,
        memory_store=None,
    ) -> None:
        if ring_size is not None:
            new_size = max(1, int(ring_size))
            self.ring_size = new_size
            existing = getattr(self, "_recent", None)
            if existing is not None and existing.maxlen != new_size:
                self._recent = deque(existing, maxlen=new_size)
        if default_recent is not None:
            self.default_recent = max(1, int(default_recent))
        if memory_store is not None:
            self.memory_store = memory_store

    def _ring(self) -> deque[dict[str, str]]:
        ring = getattr(self, "_recent", None)
        if ring is None:
            ring = deque(maxlen=max(1, int(getattr(self, "ring_size", 256))))
            self._recent = ring
        return ring

    def keep(self, speaker: str, name: str | None, text: str, how: str = "spoken", audio: str | None = None) -> None:
        """Append one row; a failed write is reported on stderr and never stops the turn."""
        now = datetime.now().astimezone()
        day = now.strftime("%Y-%m-%d")
        at_iso = now.isoformat(timespec="milliseconds")
        row = dict(
            at=at_iso,
            session=f"{_runtime.get('session_prefix')}-{day}",
            speaker=speaker,
            name=name or "",
            how=how,
            text=text,
        )
        if audio is not None:
            row["audio"] = audio
        self._ring().append({"speaker": speaker, "name": name or "", "text": text, "at": at_iso})
        try:
            self.folder.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd = os.open(self.folder / f"{day}.jsonl", os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")
        except OSError as exc:
            print(f"{_runtime.get('log_prefix')} conversation row not kept: {type(exc).__name__}", flush=True)
        store = getattr(self, "memory_store", None)
        if store is not None:
            try:
                store.observe_turn(speaker, name, text, how=how, at=at_iso, audio=audio)
            except Exception:
                pass

    def _seed_from_disk(self, want: int) -> None:
        """Lazily seed the in-memory ring from multi-day conversation/*.jsonl files (newest backwards)."""
        self._loaded_from_disk = True
        if not self.folder.is_dir():
            return
        try:
            day_files = sorted(self.folder.glob("*.jsonl"), reverse=True)
        except OSError:
            return
        collected: list[dict[str, str]] = []
        ring_cap = max(1, int(getattr(self, "ring_size", 256)))
        default_rec = max(1, int(getattr(self, "default_recent", 24)))
        target = min(ring_cap, max(want, default_rec))
        for path in day_files:
            if len(collected) >= target:
                break
            try:
                if not path.is_file():
                    continue
                with path.open("rb") as fh:
                    fh.seek(0, os.SEEK_END)
                    size = fh.tell()
                    read_bytes = min(size, 262_144)
                    fh.seek(max(0, size - read_bytes))
                    chunk = fh.read().decode("utf-8", errors="ignore")
                day_turns: list[dict[str, str]] = []
                for line in chunk.splitlines():
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(row, dict):
                        continue
                    text = str(row.get("text") or "").strip()
                    speaker = str(row.get("speaker") or "").strip()
                    if text and speaker in ("person", "ai"):
                        day_turns.append(
                            {
                                "speaker": speaker,
                                "name": str(row.get("name") or ""),
                                "text": text,
                                "at": str(row.get("at") or ""),
                            }
                        )
                if day_turns:
                    need = target - len(collected)
                    collected = day_turns[-need:] + collected
            except OSError:
                continue
        if collected:
            ring = self._ring()
            existing = list(ring)
            ring.clear()
            for item in collected:
                ring.append(item)
            for item in existing:
                ring.append(item)

    def recent(self, limit: int | None = None) -> list[dict[str, str]]:
        """Return up to `limit` most recent conversation turns across multi-day files (configurable default)."""
        default_rec = max(1, int(getattr(self, "default_recent", 24)))
        eff_limit = default_rec if limit is None else int(limit)
        if eff_limit <= 0:
            return []
        ring = self._ring()
        if not getattr(self, "_loaded_from_disk", False) and len(ring) < eff_limit:
            self._seed_from_disk(eff_limit)
        return list(ring)[-eff_limit:]
