"""Thin glue loading canonical step log from tools/keep-a-step-log."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from datetime import datetime
from pathlib import Path

from .. import tools_root
from .._budag import load_tool_file

STEP_LOG = "keep-a-step-log"
RUN_SQL = "run-sql-in-my-database"
RUN_SQL_SETTINGS = Path(os.path.expanduser("~/.config/run-sql-in-my-database/settings.json"))


def _program():
    return load_tool_file(STEP_LOG, "do-work/step_log.py", module_name="xdive_tool_step_log")


def _reader_words() -> list[str]:
    words = json.loads(RUN_SQL_SETTINGS.read_text(encoding="utf-8")).get("held_value_reader")
    if not isinstance(words, list) or not words:
        raise RuntimeError(f"{RUN_SQL_SETTINGS} names no held_value_reader")
    return [str(word) for word in words]


def _run_sql(database: str):
    helper = tools_root.root() / RUN_SQL / "do-work" / "with-the-held-password.py"

    def run(sql: str) -> str:
        held = subprocess.run(_reader_words() + ["read", f"{database}-connection"], capture_output=True, check=True)
        done = subprocess.run(
            [sys.executable, "-I", str(helper), "psql", f"service={database}", "-X", "-v", "ON_ERROR_STOP=1", "-At", "-c", sql],
            input=held.stdout.decode("utf-8"),
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )
        if done.returncode != 0:
            raise RuntimeError(done.stderr.strip()[:500] or f"psql exited {done.returncode}")
        return done.stdout

    return run


class _LocalFallbackStepLog:
    """Zero-dependency local JSONL step log used when Postgres / run-sql-in-my-database is unavailable."""

    def __init__(self, data_dir=None):
        base = Path(data_dir) if data_dir else (Path.home() / ".xdive")
        self._path = base / "step-log.jsonl"

    def _write(self, row: dict) -> None:
        try:
            self._path.parent.mkdir(parents=True, exist_ok=True)
            with self._path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(row, ensure_ascii=False, default=str) + "\n")
        except Exception:
            pass

    def keep(
        self,
        agent: str,
        step: str,
        point=None,
        outcome: str = "done",
        error: str = "",
        reason: str = "",
    ) -> None:
        now = datetime.now().astimezone()
        pt = None if point is None else [point[0], point[1]]
        self._write(
            {
                "at": now.isoformat(timespec="milliseconds"),
                "day": now.strftime("%Y-%m-%d"),
                "agent": str(agent),
                "step": str(step),
                "point": pt,
                "outcome": str(outcome),
                "error": str(error or ""),
                "reason": str(reason or ""),
            }
        )

    def read(self, day: str | None = None) -> list[dict]:
        """Every locally kept step row of `day` (default today, local), oldest first."""
        target_day = day or datetime.now().astimezone().strftime("%Y-%m-%d")
        if not self._path.is_file():
            return []
        rows: list[dict] = []
        try:
            lines = self._path.read_text(encoding="utf-8").splitlines()
        except Exception:
            return []
        for raw in lines:
            raw = raw.strip()
            if not raw:
                continue
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            if "step" in obj and "agent" in obj:
                row_day = obj.get("day") or (str(obj.get("at", ""))[:10] if obj.get("at") else target_day)
                if row_day != target_day:
                    continue
                rows.append(
                    {
                        "at": str(obj.get("at") or ""),
                        "agent": str(obj.get("agent") or ""),
                        "step": str(obj.get("step") or ""),
                        "point": obj.get("point"),
                        "outcome": str(obj.get("outcome") or "done"),
                        "error": str(obj.get("error") or ""),
                        "reason": str(obj.get("reason") or ""),
                    }
                )
            elif obj.get("kind") == "keep" and isinstance(obj.get("args"), list) and len(obj["args"]) >= 2:
                # Back-compat for earlier fallback rows written before canonical fields were emitted.
                args = obj["args"]
                kwargs = obj.get("kwargs") if isinstance(obj.get("kwargs"), dict) else {}
                rows.append(
                    {
                        "at": str(obj.get("at") or ""),
                        "agent": str(args[0]),
                        "step": str(args[1]),
                        "point": args[2] if len(args) > 2 else kwargs.get("point"),
                        "outcome": str(args[3] if len(args) > 3 else kwargs.get("outcome", "done")),
                        "error": str((args[4] if len(args) > 4 else kwargs.get("error", "")) or ""),
                        "reason": str((args[5] if len(args) > 5 else kwargs.get("reason", "")) or ""),
                    }
                )
        return rows

    def __getattr__(self, name: str):
        def _record(*args, **kwargs):
            self._write({"kind": name, "args": list(args), "kwargs": kwargs})
            return None

        return _record


class _ResilientStepLog:
    """Delegates to canonical Postgres StepLog and falls back cleanly to local JSONL on runtime failure."""

    def __init__(self, primary, fallback: _LocalFallbackStepLog):
        self._primary = primary
        self._fallback = fallback

    def keep(
        self,
        agent: str,
        step: str,
        point=None,
        outcome: str = "done",
        error: str = "",
        reason: str = "",
    ) -> None:
        try:
            self._primary.keep(agent, step, point, outcome, error, reason)
        except Exception:
            self._fallback.keep(agent, step, point, outcome, error, reason)

    def read(self, day: str | None = None) -> list[dict]:
        try:
            return self._primary.read(day)
        except Exception:
            return self._fallback.read(day)


def StepLog(data_dir=None):
    """A step log for xdive. Uses Postgres when configured and available, else local JSONL fallback."""
    fallback = _LocalFallbackStepLog(data_dir=data_dir)
    helper = tools_root.root() / RUN_SQL / "do-work" / "with-the-held-password.py"
    if not helper.exists() or not RUN_SQL_SETTINGS.exists():
        return fallback
    try:
        program = _program()
        data = program.load_data(tools_root.root() / STEP_LOG / "read-data" / "step-log.json")
        return _ResilientStepLog(program.StepLog(_run_sql(data["database"]), data), fallback)
    except Exception:
        return fallback
