"""Thin L101 glue delegating actor row normalization, seat voice overlay, protocol shaping,
and fixture loading to native arm64 Rust `xdive-daemon` (`crates/xdive-daemon/src/actors.rs`).
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

from . import tools_root
from ._budag import rust_daemon_op

SETTINGS = Path(__file__).with_name("actors.json")
Runner = Callable[..., Any]


def load_settings(path: Path = SETTINGS) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def read_producer(settings: dict | None = None, runner: Runner = subprocess.run) -> list[dict]:
    """The producer's rows, as its program writes them (JSON). Raises on a non-zero exit."""
    s = settings or load_settings()
    program = (tools_root.root() / s["producer"]["path"]).resolve()
    with tempfile.TemporaryDirectory() as scratch:
        rows_file = Path(scratch) / "rows.json"
        done = runner(
            ["python3", "-I", "-B", str(program), "--out", str(rows_file)],
            capture_output=True,
            text=True,
            timeout=s["producer"]["timeout_seconds"],
            check=False,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        if done.returncode != 0:
            raise RuntimeError(f"producer exited {done.returncode}: {done.stderr.strip()[:500]}")
        return json.loads(rows_file.read_text(encoding="utf-8"))


def _local_time(stamp: str | None) -> str | None:
    if not stamp:
        return None
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone().strftime("%b %d, %I:%M %p %Z")


def actor_rows(producer_rows: list[dict], settings: dict | None = None, seat_of=None) -> list[dict]:
    """Normalize producer rows with seat voice/name overlay via Rust `xdive-daemon`."""
    s = settings or load_settings()
    seats_by_session: dict[str, dict] = {}
    formatted_times: dict[str, str] = {}
    for row in producer_rows:
        if not isinstance(row, dict):
            continue
        sid = row.get("session_id")
        if seat_of and sid and sid not in seats_by_session:
            seat = seat_of(sid)
            if isinstance(seat, dict):
                seats_by_session[sid] = seat
        stamp = row.get("last_active_at")
        if isinstance(stamp, str) and stamp and stamp not in formatted_times:
            formatted = _local_time(stamp)
            if formatted is not None:
                formatted_times[stamp] = formatted
    return list(
        rust_daemon_op(
            "actors_normalize_rows",
            producer_rows=producer_rows,
            settings=s,
            seats_by_session=seats_by_session,
            formatted_times=formatted_times,
        )["rows"]
    )


def read_brain_rows(settings: dict | None = None, runner: Runner = subprocess.run, seat_of=None) -> list[dict]:
    """Read fixture actor rows (`XDIVE_ACTORS_FILE`) or live producer rows via Rust `xdive-daemon`."""
    path = os.environ.get("XDIVE_ACTORS_FILE")
    if path:
        return list(rust_daemon_op("actors_read_fixture", path=path)["rows"])
    return actor_rows(read_producer(settings, runner), settings, seat_of)


def shape_rows(rows: list[dict]) -> list[dict]:
    """Shape actor rows into protocol Actor records via Rust `xdive-daemon`."""
    return list(rust_daemon_op("actors_shape_rows", rows=rows)["actors"])


def to_actor_shape(producer_rows: list[dict], settings: dict | None = None, seat_of=None) -> list[dict]:
    return shape_rows(actor_rows(producer_rows, settings, seat_of))
