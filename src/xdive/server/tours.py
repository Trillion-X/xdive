"""Thin L101 glue delegating guided-tours stepping, advance checks, trigger lookup, and DATA loading to Rust `xdive-daemon`."""

from __future__ import annotations

import os
from importlib.resources import files
from pathlib import Path

from .. import tools_root
from .._budag import rust_daemon_op

_REL = Path("guided-tours/do-work/tours.mjs")


def script_path() -> Path:
    bundled = tools_root.root() / _REL
    if bundled.exists():
        return bundled
    reg = Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry"))
    candidate = reg / "tools" / _REL
    if candidate.exists():
        return candidate
    raise FileNotFoundError(f"canonical guided-tours script not found at {bundled} or {candidate}")


def load_tours() -> list[dict]:
    override = os.environ.get("XDIVE_TOURS_FILE")
    path = Path(override) if override else Path(str(files("xdive").joinpath("tours.json")))
    return list(rust_daemon_op("tours_load_file", path=str(path))["tours"])


def get_tour(tour_id: str | None = None) -> dict:
    return dict(rust_daemon_op("tours_get", tours=load_tours(), tour_id=tour_id)["tour"])


def matches_voice_phrase(text: str) -> str | None:
    """Return a tour id if spoken text asks to open/replay a tour."""
    return rust_daemon_op("tours_match_voice_phrase", tours=load_tours(), text=text or "").get("tour_id")


def step_tour(tour: dict, action: str, cursor: dict | None = None, *, answer=None, step_id: str | None = None) -> dict:
    return dict(
        rust_daemon_op("tours_step", tour=tour, action=action, cursor=cursor, answer=answer, step_id=step_id)["result"]
    )


def may_advance(condition: dict, signals: dict) -> bool:
    return bool(rust_daemon_op("tours_may_advance", condition=condition, signals=signals)["may_advance"])


def find_tour(event: dict, consumed_keys: list[str] | None = None) -> dict:
    return dict(rust_daemon_op("tours_find", tours=load_tours(), event=event, consumed_keys=consumed_keys or [])["result"])
