"""Thin xdive adapter binding canonical `tools/agent-cursor/do-work/agent_cursor.py`."""

from __future__ import annotations

import os
from typing import Any

from .._budag import load_tool_file
from ..cursors import rows as cursor_rows

_tool_mod = load_tool_file(
    "agent-cursor",
    "do-work/agent_cursor.py",
    module_name="xdive_canonical_agent_cursor",
)

DEFAULT_BINARY = _tool_mod.DEFAULT_BINARY
DEFAULT_COLLECTION = _tool_mod.DEFAULT_COLLECTION
TRAVEL_S = _tool_mod.TRAVEL_S
VISIBILITY_MODES = _tool_mod.VISIBILITY_MODES
DEFAULT_AGENT = "xdive"
load_cursor_collection = _tool_mod.load_cursor_collection


def _write_cursor_row(agent: str, x: float, y: float) -> None:
    conn = cursor_rows.open_store()
    try:
        cursor_rows.put(conn, cursor_rows.ai_row(agent, x, y))
    finally:
        conn.close()


class AgentCursor(_tool_mod.AgentCursor):
    def __init__(self, binary: str | os.PathLike | None = None):
        super().__init__(
            binary=binary,
            env_var="XDIVE_AGENT_CURSOR",
            default_agent=DEFAULT_AGENT,
            row_writer=_write_cursor_row,
        )

    def style(self, agent: str = DEFAULT_AGENT, **kwargs: Any) -> None:
        super().style(agent=agent, **kwargs)

    def hide(self, agent: str = DEFAULT_AGENT) -> None:
        super().hide(agent=agent)
