"""3-Tier Long-Horizon Memory Store (Hot Ring + Warm SQLite FTS5 + Cold public.seeds).

Replaces short hardcoded 5-minute / 8-turn / 30-minute memory cliffs with three clean tiers:
  - Tier 1 (Hot): Configurable rolling multimodal ring buffer capturing spoken/typed/AI turns
    and real compact screen-state summaries (frontmost app + window title + active URL/doc;
    never content-free "display 0 changed" noise).
  - Tier 2 (Warm): Local SQLite FTS5 index (`<data_dir>/memory-fts.sqlite`) incrementally
    indexing multi-day `<data_dir>/conversation/*.jsonl`, `<data_dir>/step-log.jsonl`, and
    compact screen summaries for <5 ms offline recall across hours and days with zero cloud calls.
  - Tier 3 (Cold): On-demand `recall_memory(query, since_hours=None, limit=10)` combining Warm
    FTS5 + Hot Ring + optional Postgres `public.seeds` recall (when enabled/available), with
    zero brittle regex trigger gating.
"""

from __future__ import annotations

import json
import os
import re
import sqlite3
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Sequence

DEFAULT_HOT_WINDOW_MS = 3_600_000  # 60 minutes (0 = event-cap only, no time cliff)
DEFAULT_HOT_MAX_EVENTS = 512
DEFAULT_HOT_MAX_BYTES = 2 * 1024 * 1024  # 2 MiB
DEFAULT_RECENT_TURNS = 24
DEFAULT_FTS_FILENAME = "memory-fts.sqlite"

_NOISE_SCREEN_RE = re.compile(r"^\s*display\s+\d+\s+changed\s*$", re.IGNORECASE)
_FTS_TOKEN_RE = re.compile(r"[A-Za-z0-9_]+")
_SEED_LINE_RE = re.compile(r"^-\s+([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*(.+)$")


def _default_clock_ms() -> int:
    return time.monotonic_ns() // 1_000_000


def _default_wall_now() -> float:
    return time.time()


def _iso_from_epoch(ts_epoch: float) -> str:
    return datetime.fromtimestamp(ts_epoch).astimezone().isoformat(timespec="milliseconds")


def parse_timestamp_epoch(raw: Any, *, fallback: float | None = None) -> float:
    """Parse an ISO-8601 timestamp (or epoch number) into Unix epoch seconds."""
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        return float(raw)
    if isinstance(raw, str):
        text = raw.strip()
        if text:
            if text.endswith("Z"):
                text = text[:-1] + "+00:00"
            try:
                dt = datetime.fromisoformat(text)
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=timezone.utc)
                return dt.timestamp()
            except ValueError:
                pass
    return float(fallback if fallback is not None else time.time())


def _clean_str(value: Any, *, limit: int = 240) -> str:
    if not isinstance(value, str):
        return ""
    collapsed = " ".join(value.split())
    if not collapsed:
        return ""
    if len(collapsed) > limit:
        return collapsed[: limit - 1].rstrip() + "…"
    return collapsed


def _extract_url_or_doc(ctx: dict[str, Any]) -> tuple[str, str]:
    """Extract active URL and/or document path/name from live_context or client state dicts."""
    url = ""
    doc = ""
    url_keys = ("active_url", "url", "page_url", "tab_url", "browser_url")
    doc_keys = ("active_doc", "document", "active_document", "file", "file_path", "doc", "cwd")

    sources: list[dict[str, Any]] = [ctx]
    for nested_key in ("state", "ax_focus", "meta"):
        nested = ctx.get(nested_key)
        if isinstance(nested, dict):
            sources.append(nested)
    windows = ctx.get("windows")
    if isinstance(windows, list):
        frontmost = str(ctx.get("frontmost_app") or "").casefold()
        for win in windows:
            if isinstance(win, dict):
                owner = str(win.get("owner") or win.get("app") or "").casefold()
                if not frontmost or owner == frontmost:
                    sources.append(win)
                    break

    for src in sources:
        if not url:
            for k in url_keys:
                cand = _clean_str(src.get(k), limit=200)
                if cand:
                    url = cand
                    break
        if not doc:
            for k in doc_keys:
                cand = _clean_str(src.get(k), limit=200)
                if cand:
                    doc = cand
                    break
        if url and doc:
            break
    return url, doc


def format_screen_summary(ctx: dict[str, Any] | None) -> str:
    """Build a real compact screen-state summary from live_context() or frame metadata.

    Captures frontmost app + window title + active URL/doc. Returns empty string when no
    substantive screen context is present (NEVER content-free 'display 0 changed').
    """
    if not isinstance(ctx, dict):
        return ""

    app = _clean_str(ctx.get("frontmost_app") or ctx.get("app"), limit=80)
    title = _clean_str(ctx.get("window_title") or ctx.get("title"), limit=160)

    if not title:
        ax_focus = ctx.get("ax_focus")
        if isinstance(ax_focus, dict):
            title = _clean_str(ax_focus.get("title") or ax_focus.get("window_title"), limit=160)

    if not app or not title:
        windows = ctx.get("windows")
        if isinstance(windows, list):
            for win in windows:
                if not isinstance(win, dict):
                    continue
                w_owner = _clean_str(win.get("owner") or win.get("app"), limit=80)
                w_title = _clean_str(win.get("title") or win.get("name"), limit=160)
                if app and w_owner and w_owner.casefold() != app.casefold():
                    continue
                if not app and w_owner:
                    app = w_owner
                if not title and w_title:
                    title = w_title
                if app and title:
                    break
            if not title:
                for win in windows:
                    if isinstance(win, dict):
                        w_title = _clean_str(win.get("title") or win.get("name"), limit=160)
                        if w_title:
                            title = w_title
                            if not app:
                                app = _clean_str(win.get("owner") or win.get("app"), limit=80)
                            break

    url, doc = _extract_url_or_doc(ctx)
    if _NOISE_SCREEN_RE.match(title):
        title = ""

    parts: list[str] = []
    if app:
        parts.append(f"App: {app}")
    if title:
        parts.append(f"Window: {title}")
    if url:
        parts.append(f"URL: {url}")
    if doc and doc != title and doc != url:
        parts.append(f"Doc: {doc}")

    summary = " | ".join(parts)
    if not summary or _NOISE_SCREEN_RE.match(summary):
        return ""
    return summary


def _parse_bool_env(name: str) -> bool | None:
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return None
    lowered = raw.strip().lower()
    if lowered in ("1", "true", "yes", "on"):
        return True
    if lowered in ("0", "false", "no", "off"):
        return False
    return None


def _build_fts_queries(raw_query: str) -> list[str]:
    """Convert an arbitrary user query into safe FTS5 MATCH expressions (strict AND, then OR fallback)."""
    text = str(raw_query or "").strip()
    if not text or text == "*":
        return []

    # Preserve explicitly quoted phrases while tokenizing unquoted words safely.
    phrases = [m.strip() for m in re.findall(r'"([^"]+)"', text) if m.strip()]
    remainder = re.sub(r'"[^"]+"', " ", text)
    tokens = _FTS_TOKEN_RE.findall(remainder)

    terms: list[str] = []
    for ph in phrases:
        clean_ph = " ".join(_FTS_TOKEN_RE.findall(ph))
        if clean_ph:
            terms.append(f'"{clean_ph}"')
    seen: set[str] = set()
    for tok in tokens:
        low = tok.lower()
        if low in seen:
            continue
        seen.add(low)
        terms.append(f'"{tok}"')

    if not terms:
        return []
    if len(terms) == 1:
        return [terms[0]]
    return [" AND ".join(terms), " OR ".join(terms)]


@dataclass(frozen=True)
class HotMemoryEvent:
    """One timestamped multimodal event in Tier 1 (Hot Ring)."""

    seq: int
    ts_epoch: float
    at: str
    monotonic_ms: int
    source: str
    speaker: str
    actor: str
    text: str
    meta: dict[str, Any] = field(default_factory=dict)

    def approx_bytes(self) -> int:
        return 96 + len(self.at) + len(self.source) + len(self.speaker) + len(self.actor) + len(self.text)

    def to_dict(self) -> dict[str, Any]:
        return {
            "seq": self.seq,
            "ts_epoch": self.ts_epoch,
            "at": self.at,
            "monotonic_ms": self.monotonic_ms,
            "source": self.source,
            "speaker": self.speaker,
            "actor": self.actor,
            "text": self.text,
            "tier": "hot",
            "meta": dict(self.meta),
        }


class HotMemoryRing:
    """Tier 1: Configurable rolling multimodal memory window (zero hardcoded 5-min cliff)."""

    def __init__(
        self,
        *,
        window_ms: int = DEFAULT_HOT_WINDOW_MS,
        max_events: int = DEFAULT_HOT_MAX_EVENTS,
        max_bytes: int = DEFAULT_HOT_MAX_BYTES,
        clock_ms: Callable[[], int] = _default_clock_ms,
        wall_now: Callable[[], float] = _default_wall_now,
    ) -> None:
        self.window_ms = max(0, int(window_ms))
        self.max_events = max(1, int(max_events))
        self.max_bytes = max(4096, int(max_bytes))
        self.clock_ms = clock_ms
        self.wall_now = wall_now
        self._events: deque[HotMemoryEvent] = deque()
        self._seq = 0
        self._last_ms: int | None = None
        self._total_bytes = 0
        self._last_screen_summary = ""

    def _now_ms(self) -> int:
        raw = int(self.clock_ms())
        if self._last_ms is not None and raw < self._last_ms:
            return self._last_ms
        self._last_ms = raw
        return raw

    def record(
        self,
        *,
        source: str,
        speaker: str,
        actor: str,
        text: str,
        at: str | None = None,
        ts_epoch: float | None = None,
        monotonic_ms: int | None = None,
        meta: dict[str, Any] | None = None,
    ) -> HotMemoryEvent | None:
        clean_text = str(text or "").strip()
        if not clean_text:
            return None
        clean_source = str(source or "voice").strip() or "voice"
        if clean_source == "screen" and _NOISE_SCREEN_RE.match(clean_text):
            return None
        if clean_source == "screen" and clean_text == self._last_screen_summary:
            return None

        now_epoch = parse_timestamp_epoch(at, fallback=self.wall_now()) if ts_epoch is None else float(ts_epoch)
        iso_at = str(at).strip() if isinstance(at, str) and at.strip() else _iso_from_epoch(now_epoch)
        now_mono = self._now_ms() if monotonic_ms is None else max(int(monotonic_ms), self._last_ms or 0)
        self._last_ms = now_mono
        self._seq += 1

        ev = HotMemoryEvent(
            seq=self._seq,
            ts_epoch=now_epoch,
            at=iso_at,
            monotonic_ms=now_mono,
            source=clean_source,
            speaker=str(speaker or "").strip() or "person",
            actor=str(actor or "").strip(),
            text=clean_text,
            meta=dict(meta or {}),
        )
        self._events.append(ev)
        self._total_bytes += ev.approx_bytes()
        if clean_source == "screen":
            self._last_screen_summary = clean_text

        while len(self._events) > self.max_events:
            evicted = self._events.popleft()
            self._total_bytes = max(0, self._total_bytes - evicted.approx_bytes())
        while self._total_bytes > self.max_bytes and len(self._events) > 1:
            evicted = self._events.popleft()
            self._total_bytes = max(0, self._total_bytes - evicted.approx_bytes())
        return ev

    def recent(
        self,
        *,
        limit: int | None = None,
        window_ms: int | None = None,
        sources: Sequence[str] | None = None,
    ) -> list[HotMemoryEvent]:
        now_ms = self._now_ms()
        eff_window = self.window_ms if window_ms is None else max(0, int(window_ms))
        src_set = {str(s).strip() for s in sources if str(s).strip()} if sources else None

        out: list[HotMemoryEvent] = []
        for ev in self._events:
            if eff_window > 0 and max(0, now_ms - ev.monotonic_ms) > eff_window:
                continue
            if src_set is not None and ev.source not in src_set:
                continue
            out.append(ev)
        if limit is not None and limit >= 0 and len(out) > limit:
            out = out[-limit:]
        return out

    def stats(self) -> dict[str, Any]:
        return {
            "size": len(self._events),
            "max_events": self.max_events,
            "window_ms": self.window_ms,
            "bytes": self._total_bytes,
            "max_bytes": self.max_bytes,
            "last_seq": self._seq,
        }


class WarmFTSIndex:
    """Tier 2: Local SQLite FTS5 index incrementally tracking conversation/*.jsonl, step-log.jsonl & screen summaries."""

    def __init__(
        self,
        data_dir: str | Path,
        *,
        db_path: str | Path | None = None,
        wall_now: Callable[[], float] = _default_wall_now,
    ) -> None:
        self.data_dir = Path(data_dir).expanduser()
        self.db_path = Path(db_path).expanduser() if db_path else (self.data_dir / DEFAULT_FTS_FILENAME)
        self.wall_now = wall_now
        self._lock = threading.RLock()
        self._conn: sqlite3.Connection | None = None

    def _connect(self) -> sqlite3.Connection:
        if self._conn is not None:
            return self._conn
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(self.db_path), timeout=5.0, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA temp_store=MEMORY")
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS memory_docs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                doc_key TEXT UNIQUE,
                ts_epoch REAL NOT NULL,
                at TEXT NOT NULL,
                source TEXT NOT NULL,
                speaker TEXT NOT NULL,
                actor TEXT NOT NULL,
                text TEXT NOT NULL,
                meta_json TEXT NOT NULL DEFAULT '{}'
            );
            CREATE INDEX IF NOT EXISTS idx_memory_docs_ts ON memory_docs(ts_epoch DESC);
            CREATE INDEX IF NOT EXISTS idx_memory_docs_source ON memory_docs(source, ts_epoch DESC);

            CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
                text,
                speaker,
                actor,
                source,
                content='memory_docs',
                content_rowid='id',
                tokenize='porter unicode61'
            );

            CREATE TRIGGER IF NOT EXISTS memory_docs_ai AFTER INSERT ON memory_docs BEGIN
                INSERT INTO memory_fts(rowid, text, speaker, actor, source)
                VALUES (new.id, new.text, new.speaker, new.actor, new.source);
            END;
            CREATE TRIGGER IF NOT EXISTS memory_docs_ad AFTER DELETE ON memory_docs BEGIN
                INSERT INTO memory_fts(memory_fts, rowid, text, speaker, actor, source)
                VALUES ('delete', old.id, old.text, old.speaker, old.actor, old.source);
            END;
            CREATE TRIGGER IF NOT EXISTS memory_docs_au AFTER UPDATE ON memory_docs BEGIN
                INSERT INTO memory_fts(memory_fts, rowid, text, speaker, actor, source)
                VALUES ('delete', old.id, old.text, old.speaker, old.actor, old.source);
                INSERT INTO memory_fts(rowid, text, speaker, actor, source)
                VALUES (new.id, new.text, new.speaker, new.actor, new.source);
            END;

            CREATE TABLE IF NOT EXISTS ingest_state (
                path TEXT PRIMARY KEY,
                offset_bytes INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                size_bytes INTEGER NOT NULL
            );
            """
        )
        conn.commit()
        self._conn = conn
        return conn

    def close(self) -> None:
        with self._lock:
            if self._conn is not None:
                try:
                    self._conn.close()
                finally:
                    self._conn = None

    def index_event(
        self,
        *,
        doc_key: str,
        ts_epoch: float,
        at: str,
        source: str,
        speaker: str,
        actor: str,
        text: str,
        meta: dict[str, Any] | None = None,
    ) -> bool:
        clean_text = str(text or "").strip()
        if not clean_text:
            return False
        if source == "screen" and _NOISE_SCREEN_RE.match(clean_text):
            return False
        with self._lock:
            conn = self._connect()
            cur = conn.execute(
                """
                INSERT OR IGNORE INTO memory_docs(doc_key, ts_epoch, at, source, speaker, actor, text, meta_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    doc_key,
                    float(ts_epoch),
                    str(at),
                    str(source or "voice"),
                    str(speaker or ""),
                    str(actor or ""),
                    clean_text,
                    json.dumps(meta or {}, ensure_ascii=False),
                ),
            )
            conn.commit()
            return cur.rowcount > 0

    def _source_files(self) -> list[tuple[str, Path]]:
        files: list[tuple[str, Path]] = []
        conv_dir = self.data_dir / "conversation"
        if conv_dir.is_dir():
            for p in sorted(conv_dir.glob("*.jsonl")):
                if p.is_file():
                    files.append(("conversation", p))
        step_log = self.data_dir / "step-log.jsonl"
        if step_log.is_file():
            files.append(("step", step_log))
        return files

    def sync(self) -> dict[str, int]:
        """Incrementally ingest new bytes from multi-day conversation/*.jsonl and step-log.jsonl."""
        files_checked = 0
        rows_indexed = 0
        with self._lock:
            conn = self._connect()
            state_rows = {
                row["path"]: (int(row["offset_bytes"]), int(row["mtime_ns"]), int(row["size_bytes"]))
                for row in conn.execute("SELECT path, offset_bytes, mtime_ns, size_bytes FROM ingest_state")
            }
            pending_docs: list[tuple[str, float, str, str, str, str, str, str]] = []
            updated_states: list[tuple[str, int, int, int]] = []

            for kind, path in self._source_files():
                files_checked += 1
                try:
                    st = path.stat()
                except OSError:
                    continue
                key = str(path)
                prev = state_rows.get(key)
                if prev is not None and prev[1] == st.st_mtime_ns and prev[2] == st.st_size:
                    continue

                offset = prev[0] if prev is not None else 0
                if st.st_size < offset:
                    offset = 0  # file was rotated or truncated

                try:
                    with path.open("rb") as fh:
                        fh.seek(offset)
                        raw = fh.read()
                except OSError:
                    continue

                if not raw:
                    updated_states.append((key, offset, st.st_mtime_ns, st.st_size))
                    continue

                last_nl = raw.rfind(b"\n")
                if last_nl == -1:
                    # Partial line without trailing newline: consume anyway if EOF is static,
                    # otherwise keep offset at start of partial line until newline lands.
                    if st.st_size == offset + len(raw) and raw.strip().endswith(b"}"):
                        chunk = raw
                        new_offset = offset + len(raw)
                    else:
                        continue
                else:
                    chunk = raw[: last_nl + 1]
                    new_offset = offset + len(chunk)

                cursor = offset
                for line_bytes in chunk.splitlines(keepends=True):
                    line_offset = cursor
                    cursor += len(line_bytes)
                    line = line_bytes.decode("utf-8", errors="replace").strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(obj, dict):
                        continue

                    doc = self._row_to_doc(kind, path.name, line_offset, obj, fallback_ts=st.st_mtime)
                    if doc is not None:
                        pending_docs.append(doc)

                updated_states.append((key, new_offset, st.st_mtime_ns, st.st_size))

            if pending_docs:
                cur = conn.executemany(
                    """
                    INSERT OR IGNORE INTO memory_docs(doc_key, ts_epoch, at, source, speaker, actor, text, meta_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    pending_docs,
                )
                rows_indexed = cur.rowcount if cur.rowcount is not None and cur.rowcount >= 0 else len(pending_docs)
            if updated_states:
                conn.executemany(
                    """
                    INSERT INTO ingest_state(path, offset_bytes, mtime_ns, size_bytes)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET
                        offset_bytes=excluded.offset_bytes,
                        mtime_ns=excluded.mtime_ns,
                        size_bytes=excluded.size_bytes
                    """,
                    updated_states,
                )
            if pending_docs or updated_states:
                conn.commit()
        return {"files_checked": files_checked, "rows_indexed": rows_indexed}

    @staticmethod
    def _row_to_doc(
        kind: str,
        filename: str,
        line_offset: int,
        obj: dict[str, Any],
        *,
        fallback_ts: float,
    ) -> tuple[str, float, str, str, str, str, str, str] | None:
        if kind == "conversation":
            text = str(obj.get("text") or "").strip()
            if not text:
                return None
            speaker = str(obj.get("speaker") or "person").strip()
            actor = str(obj.get("name") or "").strip()
            how = str(obj.get("how") or "spoken").strip()
            raw_at = obj.get("at")
            ts_epoch = parse_timestamp_epoch(raw_at, fallback=fallback_ts)
            at_str = str(raw_at).strip() if isinstance(raw_at, str) and raw_at.strip() else _iso_from_epoch(ts_epoch)
            # Deduplicate with live observe_turn inserts via deterministic content+timestamp key when possible.
            doc_key = f"turn:{at_str}:{speaker}:{actor}:{hash(text)}"
            meta = {"file": filename, "offset": line_offset, "how": how, "session": obj.get("session") or ""}
            if obj.get("audio"):
                meta["audio"] = obj["audio"]
            return (doc_key, ts_epoch, at_str, how or "conversation", speaker, actor, text, json.dumps(meta, ensure_ascii=False))

        # step-log.jsonl row
        step = str(obj.get("step") or "").strip()
        agent = str(obj.get("agent") or "").strip()
        outcome = str(obj.get("outcome") or "").strip()
        reason = str(obj.get("reason") or "").strip()
        error = str(obj.get("error") or "").strip()
        parts = [p for p in (step, f"outcome={outcome}" if outcome else "", reason, error) if p]
        if not parts:
            return None
        text = " | ".join(parts)
        raw_at = obj.get("at")
        ts_epoch = parse_timestamp_epoch(raw_at, fallback=fallback_ts)
        at_str = str(raw_at).strip() if isinstance(raw_at, str) and raw_at.strip() else _iso_from_epoch(ts_epoch)
        doc_key = f"step:{filename}:{line_offset}"
        meta = {"file": filename, "offset": line_offset, "outcome": outcome, "point": obj.get("point")}
        return (doc_key, ts_epoch, at_str, "step", "ai", agent, text, json.dumps(meta, ensure_ascii=False))

    def search(
        self,
        query: str,
        *,
        since_hours: float | None = None,
        sources: Sequence[str] | None = None,
        limit: int = 10,
        auto_sync: bool = True,
    ) -> list[dict[str, Any]]:
        if auto_sync:
            self.sync()
        lim = max(1, min(int(limit or 10), 200))
        now = float(self.wall_now())
        min_ts = (now - float(since_hours) * 3600.0) if since_hours is not None else None
        src_list = [str(s).strip() for s in (sources or ()) if str(s).strip()]

        where_clauses: list[str] = []
        base_params: list[Any] = []
        if min_ts is not None:
            where_clauses.append("d.ts_epoch >= ?")
            base_params.append(min_ts)
        if src_list:
            placeholders = ",".join("?" for _ in src_list)
            where_clauses.append(f"d.source IN ({placeholders})")
            base_params.extend(src_list)
        extra_where = (" AND " + " AND ".join(where_clauses)) if where_clauses else ""

        fts_queries = _build_fts_queries(query)
        rows: list[sqlite3.Row] = []

        with self._lock:
            conn = self._connect()
            if not fts_queries:
                sql = f"""
                    SELECT d.id, d.ts_epoch, d.at, d.source, d.speaker, d.actor, d.text, d.meta_json, 0.0 AS score
                    FROM memory_docs d
                    WHERE 1=1 {extra_where}
                    ORDER BY d.ts_epoch DESC, d.id DESC
                    LIMIT ?
                """
                rows = list(conn.execute(sql, (*base_params, lim)))
            else:
                for expr in fts_queries:
                    sql = f"""
                        SELECT d.id, d.ts_epoch, d.at, d.source, d.speaker, d.actor, d.text, d.meta_json,
                               bm25(memory_fts) AS score
                        FROM memory_fts
                        JOIN memory_docs d ON d.id = memory_fts.rowid
                        WHERE memory_fts MATCH ? {extra_where}
                        ORDER BY score ASC, d.ts_epoch DESC
                        LIMIT ?
                    """
                    try:
                        rows = list(conn.execute(sql, (expr, *base_params, lim)))
                    except sqlite3.OperationalError:
                        rows = []
                    if rows:
                        break

        out: list[dict[str, Any]] = []
        for r in rows:
            ts = float(r["ts_epoch"])
            try:
                meta = json.loads(r["meta_json"] or "{}")
            except ValueError:
                meta = {}
            out.append(
                {
                    "id": f"warm:{r['id']}",
                    "at": r["at"],
                    "ts_epoch": ts,
                    "age_s": round(max(0.0, now - ts), 1),
                    "source": r["source"],
                    "speaker": r["speaker"],
                    "actor": r["actor"],
                    "text": r["text"],
                    "tier": "warm",
                    "score": round(float(r["score"]), 4),
                    "meta": meta,
                }
            )
        return out

    def count(self) -> int:
        with self._lock:
            conn = self._connect()
            row = conn.execute("SELECT COUNT(*) AS c FROM memory_docs").fetchone()
            return int(row["c"]) if row else 0


def _default_cold_seeds_reader(query: str, *, limit: int = 10) -> list[dict[str, Any]]:
    """Optional Tier 3 Cold reader querying public.seeds via xdive.server.wake.seeds_block when available."""
    try:
        from xdive.server import wake as _wake  # type: ignore[import-not-found]
    except Exception:
        return []
    block = _wake.seeds_block(query, limit=limit, include_read_instruction=False)
    if not isinstance(block, str) or "could not be read" in block.lower():
        return []
    hits: list[dict[str, Any]] = []
    for raw_line in block.splitlines():
        m = _SEED_LINE_RE.match(raw_line.strip())
        if not m:
            continue
        seed_id, when_str, body = m.group(1).strip(), m.group(2).strip(), m.group(3).strip()
        hits.append(
            {
                "id": f"seed:{seed_id}",
                "at": when_str,
                "ts_epoch": parse_timestamp_epoch(when_str, fallback=0.0),
                "source": "public.seeds",
                "speaker": "person",
                "actor": "",
                "text": body,
                "tier": "cold",
                "meta": {"seed_id": seed_id},
            }
        )
    return hits


class MemoryStore:
    """Unified 3-Tier Long-Horizon Memory (Hot Ring + Warm SQLite FTS5 + Cold public.seeds)."""

    def __init__(
        self,
        data_dir: str | Path,
        *,
        cfg: Any = None,
        hot_window_ms: int | None = None,
        hot_max_events: int | None = None,
        recent_turns: int | None = None,
        fts_path: str | Path | None = None,
        cold_seeds_enabled: bool | None = None,
        cold_reader: Callable[..., Sequence[dict[str, Any]]] | None = None,
        clock_ms: Callable[[], int] = _default_clock_ms,
        wall_now: Callable[[], float] = _default_wall_now,
    ) -> None:
        self.data_dir = Path(data_dir).expanduser()
        self.cfg = cfg
        self.wall_now = wall_now

        eff_window = (
            hot_window_ms
            if hot_window_ms is not None
            else int(getattr(cfg, "memory_hot_window_ms", DEFAULT_HOT_WINDOW_MS) if cfg is not None else DEFAULT_HOT_WINDOW_MS)
        )
        eff_max = (
            hot_max_events
            if hot_max_events is not None
            else int(getattr(cfg, "memory_hot_max_events", DEFAULT_HOT_MAX_EVENTS) if cfg is not None else DEFAULT_HOT_MAX_EVENTS)
        )
        self.default_recent_turns = max(
            1,
            int(
                recent_turns
                if recent_turns is not None
                else (getattr(cfg, "memory_recent_turns", DEFAULT_RECENT_TURNS) if cfg is not None else DEFAULT_RECENT_TURNS)
            ),
        )
        cfg_fts = str(getattr(cfg, "memory_fts_path", "") or "").strip() if cfg is not None else ""
        eff_fts = fts_path if fts_path is not None else (cfg_fts or None)

        self.hot = HotMemoryRing(
            window_ms=eff_window,
            max_events=eff_max,
            clock_ms=clock_ms,
            wall_now=wall_now,
        )
        self.warm = WarmFTSIndex(self.data_dir, db_path=eff_fts, wall_now=wall_now)
        self._cold_seeds_override = cold_seeds_enabled
        self._cold_reader = cold_reader

    def cold_enabled(self, *, include_cold: bool | None = None) -> bool:
        if include_cold is not None:
            return bool(include_cold)
        if self._cold_seeds_override is not None:
            return bool(self._cold_seeds_override)
        env_flag = _parse_bool_env("XDIVE_MEMORY_COLD_SEEDS")
        if env_flag is not None:
            return env_flag
        if self.cfg is not None:
            if bool(getattr(self.cfg, "memory_cold_seeds", False)):
                return True
            if bool(getattr(self.cfg, "wake_seeds", False)):
                return True
        return False

    def observe_turn(
        self,
        speaker: str,
        name: str | None,
        text: str,
        *,
        how: str = "spoken",
        at: str | None = None,
        ts_epoch: float | None = None,
        audio: str | None = None,
    ) -> HotMemoryEvent | None:
        """Record a spoken/typed/AI turn into Tier 1 Hot Ring and Tier 2 Warm FTS5 immediately."""
        clean_text = str(text or "").strip()
        if not clean_text:
            return None
        actor = str(name or "").strip()
        meta: dict[str, Any] = {"how": how}
        if audio:
            meta["audio"] = audio
        ev = self.hot.record(
            source=how or "spoken",
            speaker=speaker,
            actor=actor,
            text=clean_text,
            at=at,
            ts_epoch=ts_epoch,
            meta=meta,
        )
        if ev is not None:
            doc_key = f"turn:{ev.at}:{ev.speaker}:{ev.actor}:{hash(ev.text)}"
            try:
                self.warm.index_event(
                    doc_key=doc_key,
                    ts_epoch=ev.ts_epoch,
                    at=ev.at,
                    source=ev.source,
                    speaker=ev.speaker,
                    actor=ev.actor,
                    text=ev.text,
                    meta=meta,
                )
            except sqlite3.Error:
                pass
        return ev

    def observe_screen(
        self,
        ctx: dict[str, Any],
        *,
        payload_ref: str | None = None,
        at: str | None = None,
        ts_epoch: float | None = None,
    ) -> str | None:
        """Record a real compact screen-state summary into Hot Ring + Warm FTS5 (never 'display 0 changed')."""
        summary = format_screen_summary(ctx)
        if not summary:
            return None
        meta: dict[str, Any] = {}
        if payload_ref:
            meta["payload_ref"] = payload_ref
        for key in ("frontmost_app", "window_title", "active_url", "active_doc"):
            if ctx.get(key):
                meta[key] = ctx[key]
        ev = self.hot.record(
            source="screen",
            speaker="screen",
            actor=str(ctx.get("frontmost_app") or "").strip(),
            text=summary,
            at=at,
            ts_epoch=ts_epoch,
            meta=meta,
        )
        if ev is not None:
            doc_key = f"screen:{ev.at}:{hash(ev.text)}"
            try:
                self.warm.index_event(
                    doc_key=doc_key,
                    ts_epoch=ev.ts_epoch,
                    at=ev.at,
                    source="screen",
                    speaker="screen",
                    actor=ev.actor,
                    text=ev.text,
                    meta=meta,
                )
            except sqlite3.Error:
                pass
            return summary
        return None

    def recall_memory(
        self,
        query: str,
        *,
        since_hours: float | None = None,
        limit: int = 10,
        include_cold: bool | None = None,
        sources: Sequence[str] | None = None,
    ) -> dict[str, Any]:
        """Search Tier 2 Warm FTS5 + Tier 1 Hot Ring + optional Tier 3 Cold public.seeds (zero regex gating)."""
        t0 = time.perf_counter()
        lim = max(1, min(int(limit or 10), 200))
        now = float(self.wall_now())
        min_ts = (now - float(since_hours) * 3600.0) if since_hours is not None else None
        tiers_searched = ["hot", "warm"]

        warm_hits = self.warm.search(
            query,
            since_hours=since_hours,
            sources=sources,
            limit=lim,
            auto_sync=True,
        )

        # Merge any in-memory-only Hot Ring events (e.g. if SQLite failed or before flush).
        seen_sigs: set[tuple[str, str]] = {(str(h.get("at") or ""), str(h.get("text") or "")) for h in warm_hits}
        hits: list[dict[str, Any]] = list(warm_hits)
        query_tokens = [tok.lower() for tok in _FTS_TOKEN_RE.findall(str(query or ""))]

        for ev in reversed(self.hot.recent(sources=sources)):
            if min_ts is not None and ev.ts_epoch < min_ts:
                continue
            sig = (ev.at, ev.text)
            if sig in seen_sigs:
                continue
            hay = f"{ev.text} {ev.actor} {ev.speaker} {ev.source}".lower()
            if query_tokens and not any(tok in hay for tok in query_tokens):
                continue
            seen_sigs.add(sig)
            hits.append(
                {
                    "id": f"hot:{ev.seq}",
                    "at": ev.at,
                    "ts_epoch": ev.ts_epoch,
                    "age_s": round(max(0.0, now - ev.ts_epoch), 1),
                    "source": ev.source,
                    "speaker": ev.speaker,
                    "actor": ev.actor,
                    "text": ev.text,
                    "tier": "hot",
                    "score": 0.0,
                    "meta": dict(ev.meta),
                }
            )

        cold_status = "disabled"
        use_cold = self.cold_enabled(include_cold=include_cold)
        if use_cold and str(query or "").strip() and str(query).strip() != "*":
            tiers_searched.append("cold")
            reader = self._cold_reader if self._cold_reader is not None else _default_cold_seeds_reader
            try:
                cold_rows = list(reader(query, limit=lim))
                cold_status = "ok"
                for row in cold_rows:
                    if not isinstance(row, dict):
                        continue
                    text = str(row.get("text") or row.get("words") or "").strip()
                    if not text:
                        continue
                    at_str = str(row.get("at") or "").strip()
                    ts_epoch = parse_timestamp_epoch(row.get("ts_epoch") or at_str, fallback=0.0)
                    if min_ts is not None and ts_epoch > 0.0 and ts_epoch < min_ts:
                        continue
                    sig = (at_str, text)
                    if sig in seen_sigs:
                        continue
                    seen_sigs.add(sig)
                    hits.append(
                        {
                            "id": str(row.get("id") or f"cold:{len(hits)}"),
                            "at": at_str,
                            "ts_epoch": ts_epoch,
                            "age_s": round(max(0.0, now - ts_epoch), 1) if ts_epoch > 0.0 else None,
                            "source": str(row.get("source") or "public.seeds"),
                            "speaker": str(row.get("speaker") or "person"),
                            "actor": str(row.get("actor") or ""),
                            "text": text,
                            "tier": "cold",
                            "score": float(row.get("score") or 0.0),
                            "meta": dict(row.get("meta") or {}),
                        }
                    )
            except Exception as exc:
                cold_status = f"unavailable:{type(exc).__name__}"

        hits = hits[:lim]
        elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 3)
        return {
            "ok": True,
            "query": str(query or ""),
            "since_hours": since_hours,
            "limit": lim,
            "count": len(hits),
            "elapsed_ms": elapsed_ms,
            "tiers_searched": tiers_searched,
            "cold_status": cold_status,
            "hits": hits,
        }

    def close(self) -> None:
        self.warm.close()
