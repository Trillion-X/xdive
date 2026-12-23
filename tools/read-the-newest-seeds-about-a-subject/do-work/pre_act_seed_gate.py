"""V46-tl770: Universal harness-independent PreActSeedGate ensuring EVERY actor reads newest seeds from every chat
before acting — even when shell hooks are off.

Reuses ``read-data/seed_citations.py`` for subject matching, newest-first citation checks, and standing-decision
precedence. All policy rules and refusal messages live in open BUDAG DATA ``read-data/pre-act-seed-gate.json``.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_GATE_POLICY = _TOOL_ROOT / "read-data" / "pre-act-seed-gate.json"
_CITATIONS_PATH = _TOOL_ROOT / "read-data" / "seed_citations.py"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def _load_citations():
    spec = importlib.util.spec_from_file_location("xdive_seed_citations_v46", _CITATIONS_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


seed_citations = _load_citations()


def load_pre_act_seed_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_GATE_POLICY
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class SeedsNotReadError(PermissionError):
    """Raised when an actor attempts to act without an up-to-date SEEDS-READ receipt."""


@dataclass(frozen=True)
class SeedReadReceipt:
    actor_id: str
    subject: str
    read_seed_ids: list[str]
    sources_covered: list[str]
    read_at_mono: float
    statement: str = ""

    def to_citation_line(self, prefix: str = "SEEDS-READ:") -> str:
        payload = {
            "subject": self.subject,
            "read_seed_ids": self.read_seed_ids,
            "statement": self.statement,
        }
        return f"{prefix} {json.dumps(payload, ensure_ascii=False)}"


class SharedSeedsStore:
    """Lightweight SQLite store holding seeds from every chat surface (voice, desktop, web, mobile, room comments)."""

    def __init__(self, db_path: str | os.PathLike[str] = ":memory:") -> None:
        self._conn = sqlite3.connect(str(db_path))
        self._conn.row_factory = sqlite3.Row
        self._conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS seeds (
                id TEXT PRIMARY KEY,
                words TEXT NOT NULL,
                his_words TEXT NOT NULL DEFAULT '',
                at TEXT NOT NULL,
                source TEXT NOT NULL,
                came_from_json TEXT NOT NULL DEFAULT '{}'
            );
            CREATE INDEX IF NOT EXISTS idx_seeds_at ON seeds(at DESC);
            """
        )
        self._conn.commit()

    def close(self) -> None:
        self._conn.close()

    def put_seed(
        self,
        *,
        seed_id: str,
        words: str,
        at: str,
        source: str,
        his_words: str = "",
        came_from: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        cf = dict(came_from or {})
        cf.setdefault("source", source)
        self._conn.execute(
            """
            INSERT OR REPLACE INTO seeds(id, words, his_words, at, source, came_from_json)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (seed_id, words, his_words or words, at, source, json.dumps(cf, ensure_ascii=False)),
        )
        self._conn.commit()
        return {
            "id": seed_id,
            "words": words,
            "his_words": his_words or words,
            "at": at,
            "source": source,
            "came_from": cf,
        }

    def all_rows(self) -> list[dict[str, Any]]:
        rows = self._conn.execute("SELECT id, words, his_words, at, source, came_from_json FROM seeds").fetchall()
        out = []
        for r in rows:
            out.append(
                {
                    "id": r["id"],
                    "words": r["words"],
                    "his_words": r["his_words"],
                    "at": r["at"],
                    "source": r["source"],
                    "came_from": json.loads(r["came_from_json"]),
                }
            )
        return out


class PreActSeedGate:
    """Enforces reading newest seeds across all chats before ANY actor acts (hooks-independent)."""

    def __init__(
        self,
        store: SharedSeedsStore,
        *,
        policy: dict[str, Any] | None = None,
        clock: Any | None = None,
    ) -> None:
        self.store = store
        self.cfg = policy if policy is not None else load_pre_act_seed_policy()
        self._clock = clock if clock is not None else time.monotonic
        self._refusals = dict(self.cfg["refusals"])
        self._cached_rows: list[dict[str, Any]] | None = None
        self._cache_version = 0
        self._store_version = 0

    def notify_seed_written(self) -> None:
        """Invalidate cached rows when a new seed lands (decide-once on write, never rescan SQLite on every read)."""
        self._store_version += 1

    def _rows_now(self) -> list[dict[str, Any]]:
        if self._cached_rows is None or self._cache_version != self._store_version:
            self._cached_rows = self.store.all_rows()
            self._cache_version = self._store_version
        return self._cached_rows

    def read_for_actor(self, actor_id: str, subject: str, *, statement: str = "") -> SeedReadReceipt:
        rows = seed_citations.subject_rows(self._rows_now(), subject)
        ids = [r["id"] for r in rows]
        sources = sorted({str(r.get("source") or (r.get("came_from") or {}).get("source") or "unknown") for r in rows})
        return SeedReadReceipt(
            actor_id=str(actor_id),
            subject=subject,
            read_seed_ids=ids,
            sources_covered=sources,
            read_at_mono=float(self._clock()),
            statement=statement,
        )

    def verify_before_act(
        self,
        *,
        actor_id: str,
        subject: str,
        receipt: SeedReadReceipt | None,
    ) -> dict[str, Any]:
        """Verify receipt covers the newest seeds across every chat before permitting the action."""
        if not self.cfg.get("require_seeds_read_before_act", True):
            return {"allowed": True, "actor_id": actor_id, "subject": subject, "reasons": []}

        if receipt is None:
            raise SeedsNotReadError(self._refusals["missing_receipt"])

        now = float(self._clock())
        max_age = float(self.cfg.get("max_receipt_age_s", 120.0))
        if (now - receipt.read_at_mono) > max_age:
            raise SeedsNotReadError(self._refusals["expired_receipt"])

        subject_now = seed_citations.subject_rows(self._rows_now(), subject)
        if not subject_now:
            # No seeds exist for this subject yet; explicit empty read receipt is valid.
            return {
                "allowed": True,
                "actor_id": actor_id,
                "subject": subject,
                "newest_seed_id": None,
                "sources_covered": receipt.sources_covered,
                "reasons": [],
            }

        answer = {
            "subject": receipt.subject,
            "read_seed_ids": receipt.read_seed_ids,
            "statement": receipt.statement,
        }
        passes, reasons = seed_citations.check_state_answer(answer, subject_now)
        if not passes:
            newest = subject_now[0]["id"]
            if not receipt.read_seed_ids or receipt.read_seed_ids[0] != newest:
                raise SeedsNotReadError(f"{self._refusals['stale_receipt']} (newest={newest}; reasons={reasons})")
            raise SeedsNotReadError(f"{self._refusals['invalid_citation']} (reasons={reasons})")

        return {
            "allowed": True,
            "actor_id": actor_id,
            "subject": subject,
            "newest_seed_id": subject_now[0]["id"],
            "sources_covered": receipt.sources_covered,
            "citation_line": receipt.to_citation_line(str(self.cfg.get("citation_prefix", "SEEDS-READ:"))),
            "reasons": [],
        }

    def run_gated_action(
        self,
        *,
        actor_id: str,
        subject: str,
        receipt: SeedReadReceipt | None,
        action_fn,
    ) -> dict[str, Any]:
        verdict = self.verify_before_act(actor_id=actor_id, subject=subject, receipt=receipt)
        result = action_fn()
        return {"verdict": verdict, "result": result}
