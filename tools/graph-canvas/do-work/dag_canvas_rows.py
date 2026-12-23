"""V72-5a MCP DAG canvas as rows + entity locks in the live edit room.

Every node, edge, and entity lock is stored as an auditable SQLite row. Every actor (human, AI, script) uses the exact
same schema and lock rules (no separate AI branch). All allowed kinds, lock modes, TTLs, and refusals live as open
BUDAG DATA in ``read-data/dag-canvas-rows.json``.
"""

from __future__ import annotations

import json
import os
import sqlite3
import time
from collections import deque
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_SCHEMA_PATH = _TOOL_ROOT / "read-data" / "dag-canvas-rows.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_canvas_schema(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_SCHEMA_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


class DagCycleError(ValueError):
    """Raised when an edge would introduce a cycle into the DAG canvas."""


class EntityLockConflictError(PermissionError):
    """Raised when an actor attempts to lock or mutate an entity locked by another actor."""


class DagCanvasRowStore:
    """SQLite-backed DAG canvas row store with cycle detection and lease-based entity locks."""

    def __init__(
        self,
        db_path: str | os.PathLike[str] = ":memory:",
        *,
        policy: dict[str, Any] | None = None,
        clock: Any | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_canvas_schema()
        self._clock = clock if clock is not None else time.monotonic
        self._node_kinds = set(self.cfg["node_kinds"])
        self._edge_kinds = set(self.cfg["edge_kinds"])
        self._lock_modes = set(self.cfg["lock_modes"])
        self._refusals = dict(self.cfg["refusals"])
        self._conn = sqlite3.connect(str(db_path))
        self._conn.row_factory = sqlite3.Row
        self._init_schema()

    def _init_schema(self) -> None:
        self._conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS canvas_nodes (
                id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                made_by TEXT NOT NULL,
                x REAL NOT NULL DEFAULT 0.0,
                y REAL NOT NULL DEFAULT 0.0,
                payload_json TEXT NOT NULL DEFAULT '{}',
                revision INTEGER NOT NULL DEFAULT 1,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS canvas_edges (
                id TEXT PRIMARY KEY,
                room_id TEXT NOT NULL,
                src_id TEXT NOT NULL,
                dst_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                made_by TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE(room_id, src_id, dst_id, kind)
            );
            CREATE TABLE IF NOT EXISTS entity_locks (
                entity_id TEXT NOT NULL,
                holder_actor TEXT NOT NULL,
                mode TEXT NOT NULL,
                acquired_at REAL NOT NULL,
                expires_at REAL NOT NULL,
                PRIMARY KEY (entity_id, holder_actor)
            );
            CREATE INDEX IF NOT EXISTS idx_canvas_nodes_room ON canvas_nodes(room_id);
            CREATE INDEX IF NOT EXISTS idx_canvas_edges_room ON canvas_edges(room_id);
            """
        )
        self._conn.commit()

    def close(self) -> None:
        self._conn.close()

    def _now(self) -> float:
        return float(self._clock())

    def _prune_expired_locks(self, now: float) -> None:
        self._conn.execute("DELETE FROM entity_locks WHERE expires_at <= ?", (now,))

    def _assert_can_write(self, entity_id: str, actor: str, now: float) -> None:
        self._prune_expired_locks(now)
        rows = self._conn.execute(
            "SELECT holder_actor, mode FROM entity_locks WHERE entity_id = ?",
            (entity_id,),
        ).fetchall()
        for r in rows:
            if r["holder_actor"] != actor:
                raise EntityLockConflictError(self._refusals["lock_conflict"])

    def acquire_lock(
        self,
        entity_id: str,
        actor: str,
        *,
        mode: str = "exclusive",
        ttl_s: float | None = None,
    ) -> dict[str, Any]:
        if mode not in self._lock_modes:
            raise ValueError(self._refusals["unknown_lock_mode"])
        now = self._now()
        ttl = float(self.cfg["default_lock_ttl_s"] if ttl_s is None else ttl_s)
        ttl = max(0.001, min(ttl, float(self.cfg["max_lock_ttl_s"])))
        self._prune_expired_locks(now)

        existing = self._conn.execute(
            "SELECT holder_actor, mode FROM entity_locks WHERE entity_id = ?",
            (entity_id,),
        ).fetchall()
        for r in existing:
            if r["holder_actor"] == actor:
                continue
            if mode == "exclusive" or r["mode"] == "exclusive":
                raise EntityLockConflictError(self._refusals["lock_conflict"])

        expires_at = now + ttl
        self._conn.execute(
            """
            INSERT INTO entity_locks(entity_id, holder_actor, mode, acquired_at, expires_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(entity_id, holder_actor) DO UPDATE SET
                mode = excluded.mode,
                acquired_at = excluded.acquired_at,
                expires_at = excluded.expires_at
            """,
            (entity_id, actor, mode, now, expires_at),
        )
        self._conn.commit()
        return {
            "entity_id": entity_id,
            "holder_actor": actor,
            "mode": mode,
            "acquired_at": now,
            "expires_at": expires_at,
        }

    def release_lock(self, entity_id: str, actor: str) -> bool:
        cur = self._conn.execute(
            "DELETE FROM entity_locks WHERE entity_id = ? AND holder_actor = ?",
            (entity_id, actor),
        )
        self._conn.commit()
        return cur.rowcount > 0

    def active_locks(self, entity_id: str | None = None) -> list[dict[str, Any]]:
        now = self._now()
        self._prune_expired_locks(now)
        if entity_id is not None:
            rows = self._conn.execute(
                "SELECT entity_id, holder_actor, mode, acquired_at, expires_at FROM entity_locks WHERE entity_id = ? ORDER BY acquired_at",
                (entity_id,),
            ).fetchall()
        else:
            rows = self._conn.execute(
                "SELECT entity_id, holder_actor, mode, acquired_at, expires_at FROM entity_locks ORDER BY entity_id, acquired_at"
            ).fetchall()
        return [dict(r) for r in rows]

    def upsert_node(
        self,
        *,
        node_id: str,
        room_id: str,
        kind: str,
        title: str,
        made_by: str,
        x: float = 0.0,
        y: float = 0.0,
        payload: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        if kind not in self._node_kinds:
            raise ValueError(self._refusals["unknown_node_kind"])
        now = self._now()
        self._assert_can_write(node_id, made_by, now)
        payload_json = json.dumps(payload or {}, ensure_ascii=False)
        existing = self._conn.execute("SELECT revision FROM canvas_nodes WHERE id = ?", (node_id,)).fetchone()
        rev = int(existing["revision"]) + 1 if existing is not None else 1
        self._conn.execute(
            """
            INSERT INTO canvas_nodes(id, room_id, kind, title, made_by, x, y, payload_json, revision, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                room_id = excluded.room_id,
                kind = excluded.kind,
                title = excluded.title,
                made_by = excluded.made_by,
                x = excluded.x,
                y = excluded.y,
                payload_json = excluded.payload_json,
                revision = excluded.revision,
                updated_at = excluded.updated_at
            """,
            (node_id, room_id, kind, title, made_by, float(x), float(y), payload_json, rev, now),
        )
        self._conn.commit()
        return self.get_node(node_id)

    def get_node(self, node_id: str) -> dict[str, Any] | None:
        r = self._conn.execute("SELECT * FROM canvas_nodes WHERE id = ?", (node_id,)).fetchone()
        if r is None:
            return None
        d = dict(r)
        d["payload"] = json.loads(d.pop("payload_json"))
        return d

    def _creates_cycle(self, room_id: str, src_id: str, dst_id: str) -> bool:
        if src_id == dst_id:
            return True
        adj: dict[str, list[str]] = {}
        for r in self._conn.execute("SELECT src_id, dst_id FROM canvas_edges WHERE room_id = ?", (room_id,)).fetchall():
            adj.setdefault(r["src_id"], []).append(r["dst_id"])
        # Can dst_id reach src_id?
        seen = {dst_id}
        q = deque([dst_id])
        while q:
            cur = q.popleft()
            for nxt in adj.get(cur, ()):
                if nxt == src_id:
                    return True
                if nxt not in seen:
                    seen.add(nxt)
                    q.append(nxt)
        return False

    def add_edge(
        self,
        *,
        edge_id: str,
        room_id: str,
        src_id: str,
        dst_id: str,
        kind: str,
        made_by: str,
    ) -> dict[str, Any]:
        if kind not in self._edge_kinds:
            raise ValueError(self._refusals["unknown_edge_kind"])
        now = self._now()
        self._assert_can_write(src_id, made_by, now)
        self._assert_can_write(dst_id, made_by, now)
        if self.cfg.get("forbid_cycles", True) and self._creates_cycle(room_id, src_id, dst_id):
            raise DagCycleError(self._refusals["cycle_detected"])
        self._conn.execute(
            """
            INSERT INTO canvas_edges(id, room_id, src_id, dst_id, kind, made_by, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (edge_id, room_id, src_id, dst_id, kind, made_by, now),
        )
        self._conn.commit()
        return {
            "id": edge_id,
            "room_id": room_id,
            "src_id": src_id,
            "dst_id": dst_id,
            "kind": kind,
            "made_by": made_by,
            "created_at": now,
        }

    def topological_order(self, room_id: str) -> list[str]:
        nodes = [
            r["id"]
            for r in self._conn.execute(
                "SELECT id FROM canvas_nodes WHERE room_id = ? ORDER BY id", (room_id,)
            ).fetchall()
        ]
        indeg: dict[str, int] = {n: 0 for n in nodes}
        adj: dict[str, list[str]] = {n: [] for n in nodes}
        for r in self._conn.execute("SELECT src_id, dst_id FROM canvas_edges WHERE room_id = ?", (room_id,)).fetchall():
            if r["src_id"] in adj and r["dst_id"] in indeg:
                adj[r["src_id"]].append(r["dst_id"])
                indeg[r["dst_id"]] += 1
        q = deque(sorted(n for n, d in indeg.items() if d == 0))
        order: list[str] = []
        while q:
            cur = q.popleft()
            order.append(cur)
            for nxt in sorted(adj[cur]):
                indeg[nxt] -= 1
                if indeg[nxt] == 0:
                    q.append(nxt)
        return order

    def room_snapshot(self, room_id: str) -> dict[str, Any]:
        nodes = [
            self.get_node(r["id"])
            for r in self._conn.execute(
                "SELECT id FROM canvas_nodes WHERE room_id = ? ORDER BY id", (room_id,)
            ).fetchall()
        ]
        edges = [
            dict(r)
            for r in self._conn.execute(
                "SELECT * FROM canvas_edges WHERE room_id = ? ORDER BY created_at, id", (room_id,)
            ).fetchall()
        ]
        node_ids = {n["id"] for n in nodes if n is not None}
        locks = [lk for lk in self.active_locks() if lk["entity_id"] in node_ids]
        return {
            "room_id": room_id,
            "nodes": nodes,
            "edges": edges,
            "locks": locks,
            "topological_order": self.topological_order(room_id),
        }

    def apply_mcp_op(self, op: dict[str, Any]) -> dict[str, Any]:
        """Generic MCP canvas op dispatcher backed directly by rows (no hidden canvas state)."""
        kind = str(op.get("op", ""))
        if kind == "upsert_node":
            return {
                "ok": True,
                "node": self.upsert_node(
                    node_id=op["node_id"],
                    room_id=op["room_id"],
                    kind=op["kind"],
                    title=op["title"],
                    made_by=op["made_by"],
                    x=float(op.get("x", 0.0)),
                    y=float(op.get("y", 0.0)),
                    payload=op.get("payload"),
                ),
            }
        if kind == "add_edge":
            return {
                "ok": True,
                "edge": self.add_edge(
                    edge_id=op["edge_id"],
                    room_id=op["room_id"],
                    src_id=op["src_id"],
                    dst_id=op["dst_id"],
                    kind=op["kind"],
                    made_by=op["made_by"],
                ),
            }
        if kind == "acquire_lock":
            return {
                "ok": True,
                "lock": self.acquire_lock(
                    entity_id=op["entity_id"],
                    actor=op["actor"],
                    mode=str(op.get("mode", "exclusive")),
                    ttl_s=op.get("ttl_s"),
                ),
            }
        if kind == "release_lock":
            return {"ok": True, "released": self.release_lock(op["entity_id"], op["actor"])}
        if kind == "snapshot":
            return {"ok": True, "snapshot": self.room_snapshot(op["room_id"])}
        raise ValueError(f"Unknown MCP canvas op: {kind!r}")
