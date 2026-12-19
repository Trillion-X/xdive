"""Sequenced JSONL event log for live job progress and heard words.

Each event is a real observed fact with a monotonically increasing sequence number
so pages can poll "everything after seq N" deterministically without clock skew.
"""

from __future__ import annotations

import json
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

FILE_NAME = "events.jsonl"
KEEP_IN_MEMORY = 5000


class Store:
    def __init__(self, data_dir: str | Path):
        folder = Path(data_dir).expanduser() / "watch"
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.path = folder / FILE_NAME
        self._lock = threading.Lock()
        self._events: list[dict] = []
        self._mono_by_seq: dict[int, float] = {}
        self._seq = 0
        if self.path.exists():
            for line in self.path.read_text(encoding="utf-8").splitlines():
                if not line.strip():
                    continue
                event = json.loads(line)
                self._seq = max(self._seq, event["seq"])
                self._events.append(event)
            del self._events[:-KEEP_IN_MEMORY]

    def add(self, job: str, kind: str, text: str, *, ok: bool | None = None) -> dict:
        """Append one real event. `job` is the task id ("" for words heard on the line)."""
        with self._lock:
            self._seq += 1
            mono_now = time.monotonic()
            event = {
                "seq": self._seq,
                "ts": mono_now,
                "at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                "job": job,
                "kind": kind,
                "text": text[:400],
            }
            if ok is not None:
                event["ok"] = ok
            with self.path.open("a", encoding="utf-8") as f:
                f.write(json.dumps(event, ensure_ascii=False) + "\n")
            self._events.append(event)
            self._mono_by_seq[self._seq] = mono_now
            del self._events[:-KEEP_IN_MEMORY]
            return event

    def mono_for(self, seq: int) -> float | None:
        """Return monotonic timestamp for an in-session event sequence, or None if loaded from disk."""
        with self._lock:
            return self._mono_by_seq.get(seq)

    def read(self, job: str | None = None, after: int = 0) -> list[dict]:
        """Events after sequence `after`, for one job or all jobs when None."""
        with self._lock:
            return [e for e in self._events if e["seq"] > after and (job is None or e["job"] == job)]

    def words_since(self, seq: int) -> list[dict]:
        """Words heard (job "") after sequence `seq`, in order."""
        return self.read(job="", after=seq)

    def last_seq(self) -> int:
        with self._lock:
            return self._seq
