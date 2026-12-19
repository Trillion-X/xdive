"""The step history of an act room: one row per act run on this computer, kept in the person's own database table,
with native Rust (`libstep_log_engine`) local NDJSON fallback, SQL literal escaping, and DATA-driven presence reducer.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Any

DATA = Path(__file__).resolve().parent.parent / "read-data" / "step-log.json"
PRESENCE_DATA = Path(__file__).resolve().parent.parent / "read-data" / "presence-policy.json"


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


_RUST_BRIDGE = _load_bridge()


def load_data(path: Path = DATA) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def load_presence_policy(path: Path = PRESENCE_DATA) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def psql_runner(reader: Path, helper: Path, database: str):
    """A runner that reads the database's held password through the reader and runs one SQL string through psql."""

    def run(sql: str) -> str:
        held = subprocess.run(["sh", str(reader), "read", f"{database}-connection"], capture_output=True, check=True)
        done = subprocess.run(
            ["python3", "-I", str(helper), "psql", f"service={database}", "-X", "-v", "ON_ERROR_STOP=1", "-At", "-c", sql],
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


def lit(value) -> str:
    """One SQL literal. Strings are quoted with doubled single quotes; NUL characters are dropped."""
    if _RUST_BRIDGE is not None:
        res = _RUST_BRIDGE.call_json("step_log_sql_lit_json", {"value": value})
        if res is not None and isinstance(res.get("literal"), str):
            return res["literal"]
    if value is None:
        return "NULL"
    if isinstance(value, (int, float)):
        return repr(float(value)) if isinstance(value, float) else str(value)
    return "'" + str(value).replace("\x00", "").replace("'", "''") + "'"


def reduce_presence(
    existing: list[dict[str, Any]],
    incoming: list[dict[str, Any]],
    *,
    now: float,
    policy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Merge, dedupe, filter anonymous MCP handles, derive on_call, and evict stale actors."""
    cfg = policy if policy is not None else load_presence_policy()
    if _RUST_BRIDGE is not None:
        res = _RUST_BRIDGE.call_json(
            "step_log_reduce_presence_json",
            {
                "now": float(now),
                "policy": cfg,
                "existing": list(existing),
                "incoming": list(incoming),
            },
        )
        if res is not None and res.get("ok"):
            return res
    raise RuntimeError("step-log-engine native library unavailable for reduce_presence")


class LocalFallbackStepLog:
    """Canonical local NDJSON step log backed by native Rust `libstep_log_engine`."""

    def __init__(self, data_dir=None, data: dict | None = None):
        cfg = (data or load_data()).get("local_log") or {}
        base = Path(data_dir) if data_dir else (Path.home() / ".xdive")
        self._filename = str(cfg.get("filename") or "step-log.jsonl")
        self._default_outcome = str(cfg.get("default_outcome") or "done")
        self._path = base / self._filename

    def _write(self, row: dict) -> None:
        if _RUST_BRIDGE is not None:
            res = _RUST_BRIDGE.call_json("step_log_append_json", {"path": str(self._path), "row": row})
            if res is not None and res.get("ok"):
                return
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
        outcome: str | None = None,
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
                "outcome": str(self._default_outcome if outcome is None else outcome),
                "error": str(error or ""),
                "reason": str(reason or ""),
            }
        )

    def read(self, day: str | None = None) -> list[dict]:
        """Every locally kept step row of `day` (default today, local), oldest first."""
        target_day = day or datetime.now().astimezone().strftime("%Y-%m-%d")
        if _RUST_BRIDGE is not None:
            res = _RUST_BRIDGE.call_json(
                "step_log_read_day_json",
                {
                    "path": str(self._path),
                    "day": target_day,
                    "default_outcome": self._default_outcome,
                },
            )
            if res is not None and res.get("ok") and isinstance(res.get("rows"), list):
                return res["rows"]
        if not self._path.is_file():
            return []
        rows: list[dict] = []
        for raw in self._path.read_text(encoding="utf-8").splitlines():
            raw = raw.strip()
            if not raw:
                continue
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            if not isinstance(obj, dict) or "step" not in obj or "agent" not in obj:
                continue
            row_day = obj.get("day") or (str(obj.get("at", ""))[:10] if obj.get("at") else target_day)
            if row_day != target_day:
                continue
            rows.append(
                {
                    "at": str(obj.get("at") or ""),
                    "agent": str(obj.get("agent") or ""),
                    "step": str(obj.get("step") or ""),
                    "point": obj.get("point"),
                    "outcome": str(obj.get("outcome") or self._default_outcome),
                    "error": str(obj.get("error") or ""),
                    "reason": str(obj.get("reason") or ""),
                }
            )
        return rows

    def __getattr__(self, name: str):
        def _record(*args, **kwargs):
            self._write({"kind": name, "args": list(args), "kwargs": kwargs})
            return None

        return _record


class ResilientStepLog:
    """Delegates to canonical Postgres StepLog and falls back cleanly to LocalFallbackStepLog on runtime failure."""

    def __init__(self, primary, fallback: LocalFallbackStepLog):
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


class StepLog:
    def __init__(self, run_sql, data: dict | None = None):
        data = data or load_data()
        self.run_sql = run_sql
        self.table = data["table"]

    def keep(self, agent: str, step: str, point, outcome: str, error: str = "", reason: str = "") -> None:
        now = datetime.now().astimezone()
        x, y = (None, None) if point is None else (point[0], point[1])
        sql = (
            f"INSERT INTO {self.table} (at, day, agent, step, point_x, point_y, outcome, error, reason) VALUES ("
            f"{lit(now.isoformat(timespec='milliseconds'))}, {lit(now.strftime('%Y-%m-%d'))}, {lit(agent)}, {lit(step)}, "
            f"{lit(x)}, {lit(y)}, {lit(outcome)}, {lit(error or '')}, {lit(reason or '')})"
        )
        self.run_sql(sql)

    def read(self, day: str | None = None) -> list[dict]:
        """Every step row of `day` (default today, local), oldest first."""
        day = day or datetime.now().astimezone().strftime("%Y-%m-%d")
        text = self.run_sql(
            "SELECT coalesce(json_agg(r ORDER BY r.at), '[]'::json) FROM (SELECT at, agent, step, "
            "CASE WHEN point_x IS NULL THEN NULL ELSE json_build_array(point_x, point_y) END AS point, "
            f"outcome, error, reason FROM {self.table} WHERE day = {lit(day)}) r"
        )
        rows = json.loads(text.strip() or "[]")
        for row in rows:
            row["at"] = row["at"] if isinstance(row["at"], str) else str(row["at"])
        return rows
