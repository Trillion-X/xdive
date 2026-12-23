"""Thin glue loading canonical step log (backed by native Rust step-log-engine) from tools/keep-a-step-log."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

from .. import tools_root
from .._budag import load_tool_file, rust_daemon_op

STEP_LOG = "keep-a-step-log"
RUN_SQL = "run-sql-in-my-database"
RUN_SQL_SETTINGS = Path(os.path.expanduser("~/.config/run-sql-in-my-database/settings.json"))


def _program():
    return load_tool_file(STEP_LOG, "do-work/step_log.py", module_name="xdive_tool_step_log")


def _reader_words() -> list[str]:
    try:
        return list(rust_daemon_op("cli_read_step_log_reader_words", path=str(RUN_SQL_SETTINGS))["words"])
    except ValueError as exc:
        raise RuntimeError(str(exc)) from None


def _run_sql(database: str):
    helper = tools_root.root() / RUN_SQL / "do-work" / "with-the-held-password.py"

    def run(sql: str) -> str:
        held = subprocess.run(_reader_words() + ["read", f"{database}-connection"], capture_output=True, check=True)
        done = subprocess.run(
            [
                sys.executable,
                "-I",
                "-B",
                str(helper),
                "psql",
                f"service={database}",
                "-X",
                "-v",
                "ON_ERROR_STOP=1",
                "-At",
                "-c",
                sql,
            ],
            input=held.stdout.decode("utf-8"),
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        if done.returncode != 0:
            raise RuntimeError(done.stderr.strip()[:500] or f"psql exited {done.returncode}")
        return done.stdout

    return run


def StepLog(data_dir=None):
    """A step log for xdive. Delegates 100% to canonical tools/keep-a-step-log."""
    program = _program()
    data = program.load_data(tools_root.root() / STEP_LOG / "read-data" / "step-log.json")
    fallback = program.LocalFallbackStepLog(data_dir=data_dir, data=data)
    helper = tools_root.root() / RUN_SQL / "do-work" / "with-the-held-password.py"
    if not helper.exists() or not RUN_SQL_SETTINGS.exists():
        return fallback
    try:
        return program.ResilientStepLog(program.StepLog(_run_sql(data["database"]), data), fallback)
    except Exception:
        return fallback
