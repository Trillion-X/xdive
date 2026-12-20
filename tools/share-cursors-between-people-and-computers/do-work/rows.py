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
  actor_kind TEXT NOT NULL CHECK (length(trim(actor_kind)) > 0),
  source TEXT NOT NULL,
  computer TEXT NOT NULL,
  mode TEXT NOT NULL CHECK (length(trim(mode)) > 0),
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

# Default palette; infinite_palette in space-layer-policy.json extends beyond these deterministically.
PALETTE = ["#E8590C", "#1971C2", "#2F9E44", "#9C36B5", "#C2255C", "#0B7285", "#F08C00", "#5F3DC4"]


def _migrate_open_actor_kinds_if_needed(conn: sqlite3.Connection) -> None:
    """Upgrade legacy SQLite files that had a closed CHECK(actor_kind IN ('person', 'ai')) constraint."""
    row = conn.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='cursor_rows'").fetchone()
    if row is None or not row[0]:
        return
    ddl = str(row[0])
    if "IN ('person', 'ai')" not in ddl and "IN ('virtual', 'system')" not in ddl:
        return
    with conn:
        conn.execute("ALTER TABLE cursor_rows RENAME TO cursor_rows_legacy_v50")
        conn.execute(SCHEMA)
        cols = ", ".join(COLUMNS) + ", updated_at"
        conn.execute(f"INSERT INTO cursor_rows ({cols}) SELECT {cols} FROM cursor_rows_legacy_v50")
        conn.execute("DROP TABLE cursor_rows_legacy_v50")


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


def actor_row(
    actor: str,
    actor_kind: str,
    x: float,
    y: float,
    *,
    cursor_id: str | None = None,
    source: str | None = None,
    computer: str | None = None,
    mode: str = "virtual",
    label: str | None = None,
    colour: str | None = None,
    pinched: bool = False,
    clicks: int = 0,
    held_by: str | None = None,
) -> dict:
    """Generic cursor row for any actor (person, ai, script, raccoon, finger, device)."""
    cid = cursor_id or f"{actor_kind}:{actor}"
    return {
        "id": cid,
        "actor": actor,
        "actor_kind": actor_kind,
        "source": source or actor_kind,
        "computer": computer or this_computer(),
        "mode": mode,
        "x": float(x),
        "y": float(y),
        "colour": colour or colour_for(cid),
        "label": label if label is not None else actor,
        "pinched": bool(pinched),
        "clicks": int(clicks),
        "held_by": held_by,
    }


def ai_row(agent: str, x: float, y: float) -> dict:
    """The row of an AI's pointer at (x, y): one per AI, id `ai:<agent>`."""
    return actor_row(agent, "ai", x, y, cursor_id=f"ai:{agent}", source="ai", colour=colour_for(agent), label=agent)


def open_store(path: str | os.PathLike | None = None) -> sqlite3.Connection:
    path = Path(path) if path else default_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path, timeout=5)
    conn.row_factory = sqlite3.Row
    conn.execute(SCHEMA)
    _migrate_open_actor_kinds_if_needed(conn)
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


def evaluate_algebra(
    conn: sqlite3.Connection,
    *,
    now: float | None = None,
    local_computer: str | None = None,
    policy: dict | None = None,
) -> dict:
    """Evaluate infinite-cursor algebra over every row in `conn` via native Rust `space_layer_cursor_algebra_json`
    (with pure-Python parity fallback)."""
    now_ts = float(now if now is not None else time.time())
    local_comp = local_computer if local_computer is not None else this_computer()
    raw_rows = [dict(r) for r in conn.execute("SELECT * FROM cursor_rows ORDER BY actor, id")]
    algebra_rows = [
        {
            "id": str(r["id"]),
            "actor": str(r["actor"]),
            "actor_kind": str(r["actor_kind"]),
            "computer": str(r["computer"]),
            "x": r["x"],
            "y": r["y"],
            "held_by": r["held_by"],
            "updated_at": float(r["updated_at"]),
        }
        for r in raw_rows
    ]
    if _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        pol = policy if policy is not None else _RUST_BRIDGE.load_policy()
        res = _RUST_BRIDGE.call_json(
            "space_layer_cursor_algebra_json",
            {
                "policy": pol,
                "now": now_ts,
                "local_computer": local_comp,
                "rows": algebra_rows,
            },
        )
        if res is not None and res.get("ok"):
            return res

    # Pure-Python parity fallback
    live_ids: list[str] = []
    stale_ids: list[str] = []
    actor_counts: dict[str, int] = {}
    computer_counts: dict[str, int] = {}
    held_by_map: dict[str, str] = {}
    newest_local_by_kind: dict[str, tuple[float, str]] = {}
    resolved_colours: dict[str, str] = {}
    person_holds = False
    for r in algebra_rows:
        age_s = round(now_ts - r["updated_at"], 3)
        if age_s <= LIVE_S:
            live_ids.append(r["id"])
            actor_counts[r["actor"]] = actor_counts.get(r["actor"], 0) + 1
            computer_counts[r["computer"]] = computer_counts.get(r["computer"], 0) + 1
            resolved_colours[r["id"]] = colour_for(r["id"])
            if r["held_by"]:
                held_by_map[r["id"]] = str(r["held_by"])
                if r["actor_kind"] == "ai":
                    person_holds = True
            if r["x"] is not None and r["computer"] == local_comp:
                prev = newest_local_by_kind.get(r["actor_kind"])
                if prev is None or r["updated_at"] > prev[0]:
                    newest_local_by_kind[r["actor_kind"]] = (r["updated_at"], r["id"])
        else:
            stale_ids.append(r["id"])
    by_kind = {k: v[1] for k, v in newest_local_by_kind.items()}
    return {
        "ok": True,
        "live_ids": live_ids,
        "stale_ids": stale_ids,
        "live_count": len(live_ids),
        "stale_count": len(stale_ids),
        "person_holds_ai": person_holds,
        "newest_local_person_id": by_kind.get("person"),
        "actor_counts": actor_counts,
        "computer_counts": computer_counts,
        "held_by_map": held_by_map,
        "newest_local_by_kind": by_kind,
        "resolved_colours": resolved_colours,
    }


def to_overlay_ops(conn: sqlite3.Connection, *, live_only: bool = True, as_batch: bool = False) -> list[dict]:
    """Convert shared cursor rows into `agent-cursor` JSONL ops (carrying unique `id`, `agent`, `x`, `y`, `colour`)."""
    alg = evaluate_algebra(conn)
    resolved = alg.get("resolved_colours") or {}
    current = read(conn, live_only=live_only)
    items: list[dict] = []
    for r in current:
        if r.get("x") is None or r.get("y") is None:
            continue
        text = "pinch" if r.get("pinched") else (f"held by {r['held_by']}" if r.get("held_by") else "")
        items.append(
            {
                "op": "point",
                "id": r["id"],
                "agent": r["label"] or r["actor"],
                "x": float(r["x"]),
                "y": float(r["y"]),
                "colour": resolved.get(r["id"]) or r["colour"],
                "text": text,
                "groups": [r["actor"], r["actor_kind"], r["computer"]],
            }
        )
    if as_batch:
        return [{"op": "batch", "rows": items}]
    return items
