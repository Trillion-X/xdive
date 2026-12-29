"""V30 Python runtime & SQLite readback store for line routing, self-reference guard,
3-hop AI-to-AI cap, and spoken correction workflow trigger (`workflow:make-a-correction-hold-everywhere`).

Reads the single source of truth DATA file ``harness/line-routing.json`` so Python and
Node (``harness/line-routing.mjs``) enforce identical rules with zero duplicated constants.
"""

from __future__ import annotations

import json
import re
import sqlite3
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

_TOOL_ROOT = Path(__file__).resolve().parents[1]
LINE_ROUTING_DATA_PATH = _TOOL_ROOT / "harness" / "line-routing.json"
_WORD_RE = re.compile(r"[\w-]+", re.UNICODE)

DEFAULT_LINE_ROUTING_DATA: dict[str, Any] = {
    "person_by": "person",
    "answer_by": "ai",
    "max_hops": 3,
    "correction_workflow": "workflow:make-a-correction-hold-everywhere",
    "seed_table": "seeds",
    "seed_correction_field": "correction_run_id",
    "correction_cues": [],
}


def load_line_routing_data(path: Path | None = None) -> dict[str, Any]:
    target = path or LINE_ROUTING_DATA_PATH
    if target.is_file():
        loaded = json.loads(target.read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            return {**DEFAULT_LINE_ROUTING_DATA, **loaded}
    return dict(DEFAULT_LINE_ROUTING_DATA)


def is_line_from_person(row: dict[str, Any] | None, data: dict[str, Any] | None = None) -> bool:
    cfg = data or load_line_routing_data()
    return isinstance(row, dict) and row.get("by") == cfg["person_by"]


def is_answer_row(row: dict[str, Any] | None, data: dict[str, Any] | None = None) -> bool:
    cfg = data or load_line_routing_data()
    return isinstance(row, dict) and row.get("by") == cfg["answer_by"]


def ai_names_to_wake(
    row: dict[str, Any] | None,
    ai_names: list[str] | tuple[str, ...] = (),
    data: dict[str, Any] | None = None,
) -> list[str]:
    """Answer rows wake zero AIs (self-reference guard); person lines wake named AIs."""
    cfg = data or load_line_routing_data()
    if is_answer_row(row, cfg):
        return []
    text = str((row or {}).get("text") or "").lower()
    said = set(_WORD_RE.findall(text))
    return [name for name in ai_names if str(name).lower() in said]


def may_relay(hop: int, max_hops: int | None = None, data: dict[str, Any] | None = None) -> dict[str, Any]:
    cfg = data or load_line_routing_data()
    cap = int(cfg["max_hops"] if max_hops is None else max_hops)
    if isinstance(hop, int) and not isinstance(hop, bool) and 0 <= hop < cap:
        return {"allowed": True, "hop": hop}
    return {"allowed": False, "hop": hop, "stopped_at": cap, "why": "the cause chain reached max_hops"}


def run_chain_to_cap(
    relay: Callable[[int], Any],
    max_hops: int | None = None,
    data: dict[str, Any] | None = None,
) -> dict[str, Any]:
    cfg = data or load_line_routing_data()
    cap = int(cfg["max_hops"] if max_hops is None else max_hops)
    hop = 0
    made: list[Any] = []
    while True:
        verdict = may_relay(hop, cap, cfg)
        if not verdict["allowed"]:
            return {"relays": len(made), "made": made, "refused": verdict}
        made.append(relay(hop))
        hop += 1


def answer_row_of(cause: dict[str, Any], text: str, data: dict[str, Any] | None = None) -> dict[str, Any]:
    cfg = data or load_line_routing_data()
    return {
        "by": cfg["answer_by"],
        "cause_id": cause.get("cause_id"),
        "hop": int(cause.get("hop", 0)) + 1,
        "text": str(text),
    }


def is_spoken_correction(row: dict[str, Any] | None, data: dict[str, Any] | None = None) -> bool:
    """True only for a person row (never an AI answer) matching explicit flag or configured cues."""
    cfg = data or load_line_routing_data()
    if not is_line_from_person(row, cfg):
        return False
    assert row is not None
    if row.get("is_correction") is True:
        return True
    lowered = str(row.get("text") or "").strip().lower()
    if not lowered:
        return False
    cues = cfg.get("correction_cues") or []
    return any(str(cue).strip().lower() in lowered for cue in cues if str(cue).strip())


class LineRoutingStore:
    """SQLite store keeping `cause_rows` and `seeds` (with `correction_run_id` beside each seed)."""

    def __init__(self, db_path: str | Path) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.conn = sqlite3.connect(str(self.db_path))
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS cause_rows (
              id TEXT PRIMARY KEY,
              cause_id TEXT NOT NULL,
              by TEXT NOT NULL,
              hop INTEGER NOT NULL,
              from_actor TEXT,
              to_actor TEXT,
              text TEXT NOT NULL,
              allowed INTEGER NOT NULL,
              refusal_why TEXT,
              created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS seeds (
              id TEXT PRIMARY KEY,
              by TEXT NOT NULL,
              speaker TEXT NOT NULL,
              exact_words TEXT NOT NULL,
              cause_id TEXT NOT NULL,
              hop INTEGER NOT NULL,
              workflow_id TEXT NOT NULL,
              correction_run_id TEXT NOT NULL,
              created_at TEXT NOT NULL
            );
            """
        )
        self.conn.commit()

    def close(self) -> None:
        self.conn.close()

    def record_cause_row(
        self,
        *,
        cause_id: str,
        by: str,
        hop: int,
        text: str,
        from_actor: str = "",
        to_actor: str = "",
        allowed: bool = True,
        refusal_why: str | None = None,
    ) -> dict[str, Any]:
        row_id = f"cause-row:{uuid.uuid4()}"
        now = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
        self.conn.execute(
            """
            INSERT INTO cause_rows (id, cause_id, by, hop, from_actor, to_actor, text, allowed, refusal_why, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (row_id, cause_id, by, hop, from_actor, to_actor, text, 1 if allowed else 0, refusal_why, now),
        )
        self.conn.commit()
        return self.read_cause_row(row_id)

    def read_cause_row(self, row_id: str) -> dict[str, Any]:
        cur = self.conn.execute("SELECT * FROM cause_rows WHERE id = ?", (row_id,))
        r = cur.fetchone()
        assert r is not None
        out = dict(r)
        out["allowed"] = bool(out["allowed"])
        return out

    def read_chain(self, cause_id: str) -> list[dict[str, Any]]:
        cur = self.conn.execute(
            "SELECT * FROM cause_rows WHERE cause_id = ? ORDER BY hop ASC, created_at ASC",
            (cause_id,),
        )
        rows = []
        for r in cur.fetchall():
            d = dict(r)
            d["allowed"] = bool(d["allowed"])
            rows.append(d)
        return rows

    def write_seed(self, seed: dict[str, Any]) -> dict[str, Any]:
        self.conn.execute(
            """
            INSERT OR REPLACE INTO seeds
              (id, by, speaker, exact_words, cause_id, hop, workflow_id, correction_run_id, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                seed["id"],
                seed["by"],
                seed["speaker"],
                seed["exact_words"],
                seed["cause_id"],
                int(seed["hop"]),
                seed["workflow_id"],
                seed["correction_run_id"],
                seed["created_at"],
            ),
        )
        self.conn.commit()
        return self.read_seed(seed["id"])

    def read_seed(self, seed_id: str) -> dict[str, Any] | None:
        cur = self.conn.execute("SELECT * FROM seeds WHERE id = ?", (seed_id,))
        r = cur.fetchone()
        return dict(r) if r is not None else None


def record_seed_and_start_correction(
    row: dict[str, Any] | None,
    *,
    start_workflow: Callable[[dict[str, Any]], str | dict[str, Any]] | None = None,
    store: LineRoutingStore | None = None,
    data: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Start `workflow:make-a-correction-hold-everywhere` for a spoken person correction
    and persist `correction_run_id` right beside the `seeds` row."""
    cfg = data or load_line_routing_data()
    if not is_line_from_person(row, cfg):
        return {
            "started": False,
            "reason": "answer_row_refused_by_self_reference_guard" if is_answer_row(row, cfg) else "not_from_person",
            "workflow": None,
            "correction_run_id": None,
            "seed": None,
        }
    assert row is not None
    if not is_spoken_correction(row, cfg):
        return {
            "started": False,
            "reason": "not_a_spoken_correction",
            "workflow": None,
            "correction_run_id": None,
            "seed": None,
        }

    workflow = str(cfg.get("correction_workflow") or "workflow:make-a-correction-hold-everywhere")
    seed_id = str(row.get("seed_id") or f"seed:{uuid.uuid4()}")
    cause_id = str(row.get("cause_id") or row.get("handoff_id") or f"cause:{uuid.uuid4()}")
    hop = int(row.get("hop", 0))
    speaker = str(row.get("speaker") or row.get("person") or "person")
    exact_words = str(row.get("text") or "")
    created_at = datetime.now(timezone.utc).isoformat(timespec="milliseconds")

    if start_workflow is not None:
        started = start_workflow(
            {
                "workflow": workflow,
                "seed_id": seed_id,
                "cause_id": cause_id,
                "hop": hop,
                "speaker": speaker,
                "exact_words": exact_words,
                "started_at": created_at,
            }
        )
        run_id = started if isinstance(started, str) else str(started.get("run_id") or started.get("id"))
    else:
        run_id = f"run:{workflow}:{uuid.uuid4()}"

    field = str(cfg.get("seed_correction_field") or "correction_run_id")
    seed = {
        "id": seed_id,
        "by": cfg["person_by"],
        "speaker": speaker,
        "exact_words": exact_words,
        "cause_id": cause_id,
        "hop": hop,
        "workflow_id": workflow,
        field: run_id,
        "created_at": created_at,
    }
    if store is not None:
        seed = store.write_seed(seed)
    return {
        "started": True,
        "reason": "started",
        "workflow": workflow,
        "correction_run_id": run_id,
        "seed": seed,
        "cause": {"cause_id": cause_id, "hop": hop},
    }
