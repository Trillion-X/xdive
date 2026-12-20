"""Thin L101 glue delegating modality-agnostic dispatch-or-spawn & actor surface filtering to Rust `xdive-daemon`."""

from __future__ import annotations

import os
from pathlib import Path

from .. import tools_root
from .._budag import rust_daemon_op

_REL = Path("keep-and-wake-ai-sessions-on-this-computer/harness/dispatch-or-spawn.mjs")


def module_path() -> Path:
    bundled = tools_root.root() / _REL
    if bundled.exists():
        return bundled
    reg = Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry"))
    candidate = reg / "tools" / _REL
    if candidate.exists():
        return candidate
    raise FileNotFoundError(f"canonical dispatch-or-spawn module not found at {bundled} or {candidate}")


def decide_dispatch(trigger: dict, sessions: list[dict], options: dict | None = None) -> dict:
    try:
        cfg_dir = str(module_path().parent)
    except FileNotFoundError:
        cfg_dir = None
    return dict(
        rust_daemon_op(
            "flow_decide_dispatch",
            trigger=trigger,
            sessions=list(sessions or []),
            options=options or {},
            config_dir=cfg_dir,
            env_max_parallel=os.environ.get("XDIVE_MAX_PARALLEL_SPAWNS", ""),
        )["plan"]
    )


def filter_actor_surfaces(surfaces: list[dict], filt: dict | None = None) -> list[dict]:
    return list(rust_daemon_op("flow_filter_actor_surfaces", surfaces=list(surfaces or []), filter=filt or {})["surfaces"])
