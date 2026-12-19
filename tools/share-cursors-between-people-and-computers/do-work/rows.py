"""Cursor rows: one row per pointer, owned by an actor (a person or an AI: the same kind of actor).

A row says whose pointer it is, where it came from (source), which computer it is on, its mode (virtual overlay or
the real system pointer), where it is now (top-left screen points), its colour and label, whether it is pinched (a
click is pinching), its click count and which person's cursor holds it (a grab).

Rows live in one SQLite file: CURSOR_ROWS_FILE, else ~/.freefall/cursors.sqlite. Writers are the finger tracker
(fingers.py) and the AI act path; readers are the cli (read, target) and the sync (sync.py).
"""

from __future__ import annotations

import importlib.util
import os
import platform
import sqlite3
import time
import zlib
from pathlib import Path


def _load_rust_bridge():
    bridge_path = Path(__file__).resolve().parent / "_rust_bridge.py"
    if not bridge_path.is_file():
        return None
    spec = importlib.util.spec_from_file_location("xdive_space_layer_rust_bridge", bridge_path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_RUST_BRIDGE = _load_rust_bridge()

FILE_NAME = "cursors.sqlite"
# A row is live while its writer keeps updating it; older rows are not shown as where a pointer is.
LIVE_S = 1.5

SCHEMA = """
CREATE TABLE IF NOT EXISTS cursor_rows (
  id TEXT PRIMARY KEY,
  actor TEXT NOT NULL,
  actor_kind TEXT NOT NULL CHECK (actor_kind IN ('person', 'ai')),
  source TEXT NOT NULL,
  computer TEXT NOT NULL,
  mode TEXT NOT NULL CHECK (mode IN ('virtual', 'system')),
  x REAL,
  y REAL,
  colour TEXT NOT NULL,
  label TEXT NOT NULL,
  pinched INTEGER NOT NULL DEFAULT 0,
  clicks INTEGER NOT NULL DEFAULT 0,
  held_by TEXT,
  updated_at REAL NOT NULL
)
"""

COLUMNS = ["id", "actor", "actor_kind", "source", "computer", "mode", "x", "y", "colour", "label",
           "pinched", "clicks", "held_by"]
UPSERT = (
    f"INSERT INTO cursor_rows ({', '.join(COLUMNS)}, updated_at) VALUES ({', '.join('?' * (len(COLUMNS) + 1))}) "
    "ON CONFLICT(id) DO UPDATE SET "
    + ", ".join(f"{c}=excluded.{c}" for c in COLUMNS[1:])
    + ", updated_at=excluded.updated_at"
)

# One colour per pointer, the same on every computer: the key (actor and finger) picks it by a fixed hash.
PALETTE = ["#E8590C", "#1971C2", "#2F9E44", "#9C36B5", "#C2255C", "#0B7285", "#F08C00", "#5F3DC4"]


def default_path() -> Path:
    return Path(os.environ.get("CURSOR_ROWS_FILE") or Path.home() / ".freefall" / FILE_NAME)


def this_computer() -> str:
    return os.environ.get("CURSOR_COMPUTER") or platform.node() or "unknown-computer"


def colour_for(key: str) -> str:
    if _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        res = _RUST_BRIDGE.call_json(
            "space_layer_cursor_algebra_json",
            {
                "policy": _RUST_BRIDGE.load_policy(),
                "now": 0.0,
                "local_computer": "",
                "colour_key": str(key),
                "rows": [],
            },
        )
        if res is not None and res.get("ok") and isinstance(res.get("colour"), str) and res["colour"]:
            return res["colour"]
    return PALETTE[zlib.crc32(key.encode("utf-8")) % len(PALETTE)]


def ai_row(agent: str, x: float, y: float) -> dict:
    """The row of an AI's pointer at (x, y): one per AI, id `ai:<agent>`."""
    return {
        "id": f"ai:{agent}", "actor": agent, "actor_kind": "ai", "source": "ai",
        "computer": this_computer(), "mode": "virtual", "x": float(x), "y": float(y),
        "colour": colour_for(agent), "label": agent, "pinched": False, "clicks": 0, "held_by": None,
    }


def open_store(path: str | os.PathLike | None = None) -> sqlite3.Connection:
    path = Path(path) if path else default_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path, timeout=5)
    conn.row_factory = sqlite3.Row
    conn.execute(SCHEMA)
    return conn


def put_many(conn: sqlite3.Connection, rows: list[dict]) -> None:
    """Insert or replace cursor rows in one transaction. Each row holds the COLUMNS; updated_at is stamped here."""
    now = time.time()
    data = []
    for row in rows:
        values = [row.get(c) for c in COLUMNS]
        values[COLUMNS.index("pinched")] = int(bool(row.get("pinched")))
        values[COLUMNS.index("clicks")] = int(row.get("clicks") or 0)
        data.append(values + [now])
    with conn:
        conn.executemany(UPSERT, data)


def put(conn: sqlite3.Connection, row: dict) -> None:
    put_many(conn, [row])


def move_held(conn: sqlite3.Connection, ai_id: str, x: float, y: float, holder: str | None) -> None:
    """Set where a held AI cursor is, and which person's cursor holds it (None releases it)."""
    with conn:
        conn.execute(
            "UPDATE cursor_rows SET x=?, y=?, held_by=?, updated_at=? WHERE id=?",
            (x, y, holder, time.time(), ai_id),
        )


def read(conn: sqlite3.Connection, actor: str | None = None, live_only: bool = False) -> list[dict]:
    """Every cursor row (of one actor when `actor` is given), with age_s and live. `live_only` keeps rows whose
    writer is still updating them."""
    sql = "SELECT * FROM cursor_rows"
    args: list = []
    if actor is not None:
        sql += " WHERE actor = ?"
        args.append(actor)
    sql += " ORDER BY actor, id"
    now = time.time()
    out = []
    for r in conn.execute(sql, args):
        d = dict(r)
        d["pinched"] = bool(d["pinched"])
        d["age_s"] = round(now - d.pop("updated_at"), 3)
        d["live"] = d["age_s"] <= LIVE_S
        if live_only and not d["live"]:
            continue
        out.append(d)
    return out


def newest_person_row(conn: sqlite3.Connection) -> dict | None:
    """The person's newest live cursor row: where "my cursor" or "where I'm pointing" is for an AI act.
    None when no person cursor is live (the act must then refuse, not guess a point)."""
    # Only this computer's own rows: a remote row's point is in another computer's screen coordinates, so an act
    # here must never aim at it.
    row = conn.execute(
        "SELECT * FROM cursor_rows WHERE actor_kind='person' AND x IS NOT NULL AND updated_at >= ? AND computer = ? "
        "ORDER BY updated_at DESC LIMIT 1",
        (time.time() - LIVE_S, this_computer()),
    ).fetchone()
    if row is None:
        return None
    d = dict(row)
    d["pinched"] = bool(d["pinched"])
    d["age_s"] = round(time.time() - d.pop("updated_at"), 3)
    d["live"] = True
    return d


def person_holds_ai(conn: sqlite3.Connection) -> bool:
    """True while a live person's cursor holds an AI cursor (the person's input wins: an AI act refuses)."""
    row = conn.execute(
        "SELECT 1 FROM cursor_rows WHERE actor_kind='ai' AND held_by IS NOT NULL AND updated_at >= ? LIMIT 1",
        (time.time() - LIVE_S,),
    ).fetchone()
    return row is not None


def person_holds_ai_at(path: str | os.PathLike | None = None) -> bool:
    """person_holds_ai on the default store; False when no store exists yet (nothing has been drawn)."""
    path = Path(path) if path else default_path()
    if not path.exists():
        return False
    conn = open_store(path)
    try:
        return person_holds_ai(conn)
    finally:
        conn.close()
