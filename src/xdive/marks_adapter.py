"""Thin xdive adapter binding canonical `tools/addressed-marks` (`marks_store.py` + Rust-backed `marks_grammar.py`)."""

from __future__ import annotations

import importlib
from typing import Any

from ._budag import load_tool_file

_grammar_mod = load_tool_file(
    "addressed-marks",
    "do-work/marks_grammar.py",
    module_name="xdive_canonical_marks_grammar",
)

AddressedMarksStore = _grammar_mod.AddressedMarksStore
LEGACY_TOOL_ALIASES = _grammar_mod.LEGACY_TOOL_ALIASES
legacy_mark_to_operation = _grammar_mod.legacy_mark_to_operation
load_starting_marks = _grammar_mod.load_starting_marks
map_points_for_tool = _grammar_mod.map_points_for_tool

DRAW_VERBS = _grammar_mod.DRAW_VERBS
ELEMENT_DRAW_VERBS = _grammar_mod.ELEMENT_DRAW_VERBS
ALL_DRAW_VERBS = _grammar_mod.ALL_DRAW_VERBS
DRAW_ALIASES = _grammar_mod.DRAW_ALIASES
EVENT_KINDS = _grammar_mod.EVENT_KINDS
DrawBudget = _grammar_mod.DrawBudget
format_line = _grammar_mod.format_line
is_legacy = _grammar_mod.is_legacy
feedback_line = _grammar_mod.feedback_line


def _rejected(raw: str, reason: str, index: int) -> Any:
    return importlib.import_module("voice_turn.commands").Rejected(raw=raw, reason=reason, index=index)


def parse(
    verb: str,
    verb_word: str,
    rest: str,
    raw: str,
    index: int,
    in_bounds: Any,
    dims: tuple[int | None, int | None],
    elements: Any,
    Command: Any,
) -> Any:
    return _grammar_mod.parse(
        verb, verb_word, rest, raw, index, in_bounds, dims, elements, Command, rejected_factory=_rejected
    )


def to_frame(cmd: Any, width: int, height: int) -> Any:
    return _grammar_mod.to_frame(cmd, width, height, rejected_factory=_rejected)


def command_to_operation(
    cmd: Any,
    *,
    made_by: str = "actor:xdive",
    layer_path: str = "/workspace/default",
    target: dict[str, Any] | None = None,
    tools: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    return _grammar_mod.command_to_operation(
        cmd, made_by=made_by, layer_path=layer_path, target=target, tools=tools
    )
