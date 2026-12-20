"""Store and read daily live-edit room comments (JSONL conversation rows + V44 agent-readable seeds rows)."""

from __future__ import annotations

import json
import os
import sqlite3
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

MAX_COMMENT = 2000


def _ensure_seeds_db(db_path: Path) -> sqlite3.Connection:
    db_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    conn = sqlite3.connect(str(db_path))
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS seeds (
            id TEXT PRIMARY KEY,
            words TEXT NOT NULL,
            his_words TEXT NOT NULL,
            at TEXT NOT NULL,
            came_from TEXT NOT NULL
        )
        """
    )
    conn.commit()
    return conn


def write_comment_seed(
    data_dir: str | Path,
    words: str,
    *,
    at: str | None = None,
    recipient: str = "assistant",
    step_at: str | None = None,
    point: list[float] | tuple[float, float] | None = None,
    seed_db_path: str | Path | None = None,
    seed_sink: Callable[[dict[str, Any]], Any] | None = None,
) -> dict[str, Any]:
    """V44: Persist a live-edit room comment as a structured `seeds` row (`how='comment'`) for agents to read."""
    now_iso = at or datetime.now().astimezone().isoformat(timespec="milliseconds")
    seed_id = f"seed:comment:{uuid.uuid4().hex[:12]}"
    came_from: dict[str, Any] = {
        "how": "comment",
        "source": "live_edit_room",
        "to": recipient,
    }
    if step_at is not None:
        came_from["step_at"] = str(step_at)
    if point is not None:
        came_from["point"] = [point[0], point[1]]

    seed_row = {
        "id": seed_id,
        "words": words,
        "his_words": words,
        "at": now_iso,
        "came_from": came_from,
    }

    db_file = Path(seed_db_path) if seed_db_path is not None else (Path(data_dir).expanduser() / "seeds.sqlite3")
    conn = _ensure_seeds_db(db_file)
    try:
        conn.execute(
            "INSERT INTO seeds (id, words, his_words, at, came_from) VALUES (?, ?, ?, ?, ?)",
            (seed_id, words, words, now_iso, json.dumps(came_from, ensure_ascii=False)),
        )
        conn.commit()
    finally:
        conn.close()

    if seed_sink is not None:
        seed_sink(seed_row)
    return seed_row


def read_comment_seeds(
    data_dir: str | Path,
    *,
    limit: int = 20,
    seed_db_path: str | Path | None = None,
) -> list[dict[str, Any]]:
    """Read newest-first `seeds` rows whose `came_from.how == 'comment'`."""
    db_file = Path(seed_db_path) if seed_db_path is not None else (Path(data_dir).expanduser() / "seeds.sqlite3")
    if not db_file.is_file():
        return []
    conn = _ensure_seeds_db(db_file)
    try:
        cur = conn.execute(
            "SELECT id, words, his_words, at, came_from FROM seeds ORDER BY at DESC LIMIT ?",
            (int(limit),),
        )
        rows: list[dict[str, Any]] = []
        for sid, words, his_words, at, raw_cf in cur.fetchall():
            cf = json.loads(raw_cf) if isinstance(raw_cf, str) else {}
            if cf.get("how") == "comment":
                rows.append({"id": sid, "words": words, "his_words": his_words, "at": at, "came_from": cf})
        return rows
    finally:
        conn.close()


def _append_comment_row(data_dir: str | Path, words: str, recipient: str = "assistant") -> str:
    now = datetime.now().astimezone()
    now_iso = now.isoformat(timespec="milliseconds")
    folder = Path(data_dir).expanduser() / "conversation"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = folder / f"{now.strftime('%Y-%m-%d')}.jsonl"
    row = {
        "at": now_iso,
        "who": "person",
        "to": recipient,
        "text": words,
        "how": "comment",
    }
    fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    return now_iso


def keep_comment(
    data_dir: str | Path,
    text: str,
    *,
    keep_fn: Callable[..., None] | None = None,
    recipient: str = "assistant",
    step_at: str | None = None,
    point: list[float] | tuple[float, float] | None = None,
    seed_db_path: str | Path | None = None,
    seed_sink: Callable[[dict[str, Any]], Any] | None = None,
) -> dict[str, Any]:
    words = text.strip()
    if not words:
        raise ValueError("a comment needs words")
    if len(words) > MAX_COMMENT:
        raise ValueError(f"a comment is at most {MAX_COMMENT} characters; this one is {len(words)}")
    if keep_fn is not None:
        try:
            keep_fn(data_dir, words, recipient)
        except TypeError:
            keep_fn(data_dir, words)
        now_iso = datetime.now().astimezone().isoformat(timespec="milliseconds")
    else:
        now_iso = _append_comment_row(data_dir, words, recipient=recipient)

    return write_comment_seed(
        data_dir,
        words,
        at=now_iso,
        recipient=recipient,
        step_at=step_at,
        point=point,
        seed_db_path=seed_db_path,
        seed_sink=seed_sink,
    )


def read_comments(data_dir: str | Path, day: str | None = None) -> list[dict]:
    """Return comment rows of `day` (default today), oldest first."""
    day = day or datetime.now().astimezone().strftime("%Y-%m-%d")
    path = Path(data_dir).expanduser() / "conversation" / f"{day}.jsonl"
    if not path.exists():
        return []
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    return [row for row in rows if row.get("how") == "comment"]
