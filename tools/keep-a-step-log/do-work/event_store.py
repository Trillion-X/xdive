"""Sequenced JSONL event log for live job progress and heard words.

Backed by native Rust `libstep_log_engine` for single-syscall O_APPEND writes and bounded
ring-buffer streaming loads, with DATA defaults read from `read-data/step-log.json`.
"""

from __future__ import annotations

import importlib.util
import json
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

_DATA_PATH = Path(__file__).resolve().parent.parent / "read-data" / "step-log.json"


def _load_event_cfg() -> dict:
    try:
        raw = json.loads(_DATA_PATH.read_text(encoding="utf-8"))
        return dict(raw.get("event_store") or {})
    except Exception:
        return {}


def _load_bridge():
    bridge_path = Path(__file__).resolve().parent / "_rust_bridge.py"
    if not bridge_path.is_file():
        return None
    spec = importlib.util.spec_from_file_location("xdive_step_log_rust_bridge", bridge_path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_CFG = _load_event_cfg()
_RUST_BRIDGE = _load_bridge()
FILE_NAME = str(_CFG.get("filename") or "events.jsonl")
KEEP_IN_MEMORY = int(_CFG.get("keep_in_memory") or 5000)
MAX_TEXT_CHARS = int(_CFG.get("max_text_chars") or 400)
SUBDIR = str(_CFG.get("subdir") or "watch")


class Store:
    def __init__(self, data_dir: str | Path):
        folder = Path(data_dir).expanduser() / SUBDIR
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.path = folder / FILE_NAME
        self._lock = threading.Lock()
        self._events: list[dict] = []
        self._mono_by_seq: dict[int, float] = {}
        self._seq = 0
        if self.path.exists():
            loaded = (
                _RUST_BRIDGE.call_json(
                    "step_log_event_load_json",
                    {"path": str(self.path), "keep_in_memory": KEEP_IN_MEMORY},
                )
                if _RUST_BRIDGE is not None
                else None
            )
            if loaded is not None and loaded.get("ok"):
                self._seq = int(loaded.get("max_seq") or 0)
                self._events = list(loaded.get("events") or [])
            else:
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
            at_iso = datetime.now(timezone.utc).isoformat(timespec="seconds")
            rust_res = (
                _RUST_BRIDGE.call_json(
                    "step_log_event_append_json",
                    {
                        "path": str(self.path),
                        "seq": self._seq,
                        "ts": mono_now,
                        "at": at_iso,
                        "job": job,
                        "kind": kind,
                        "text": text,
                        "ok": ok,
                        "max_text_chars": MAX_TEXT_CHARS,
                    },
                )
                if _RUST_BRIDGE is not None
                else None
            )
            if rust_res is not None and rust_res.get("ok") and isinstance(rust_res.get("event"), dict):
                event = rust_res["event"]
            else:
                event = {
                    "seq": self._seq,
                    "ts": mono_now,
                    "at": at_iso,
                    "job": job,
                    "kind": kind,
                    "text": text[:MAX_TEXT_CHARS],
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
