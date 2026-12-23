"""Thin glue loading canonical SQLite task store from tools/run-work-later-or-on-a-repeat."""

from __future__ import annotations

from .._budag import load_tool_file

_mod = load_tool_file(
    "run-work-later-or-on-a-repeat",
    "do-work/python/task_store.py",
    module_name="xdive_canonical_task_store",
    voice_turn_cache_key="task_store",
)
SCHEMA = _mod.SCHEMA
Task = _mod.Task
TaskStore = _mod.TaskStore
__all__ = ["SCHEMA", "Task", "TaskStore"]
