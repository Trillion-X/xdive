"""Thin L101 glue delegating all PAI 1.5 proactive suggestion, approval, and put-request logic to native Rust `xdive-daemon`."""

from __future__ import annotations

import os
from pathlib import Path

from .. import tools_root
from .._budag import rust_daemon_op

_REL = Path("proactive-next-step/do-work/proactive-next-step.mjs")


def module_path() -> Path:
    for base in (tools_root.root(), Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry")) / "tools"):
        cand = base / _REL
        if cand.exists():
            return cand
    raise FileNotFoundError(f"canonical proactive-next-step module not found for {_REL}")


def _read_data_dir() -> str | None:
    try:
        return str(module_path().resolve().parents[1] / "read-data")
    except FileNotFoundError:
        return None


def propose_next_step(observation: dict, options: dict | None = None) -> dict:
    return dict(rust_daemon_op("proactive_propose_next_step", observation=observation, options=options or {}, read_data_dir=_read_data_dir())["result"])


def decide_suggestion(suggestion: dict, verdict: str, actor: str = "person") -> dict:
    return dict(rust_daemon_op("proactive_decide_suggestion", suggestion=suggestion, verdict=verdict, actor=actor)["result"])


def build_suggestion_put_request(suggestion: dict, made_by: str = "ai:proactive") -> dict:
    return dict(rust_daemon_op("proactive_build_put_request", suggestion=suggestion, made_by=made_by)["result"])
