"""Thin glue loading canonical room comments from tools/serve-a-page-on-this-computer-with-a-token."""

from __future__ import annotations

from pathlib import Path

from .._budag import load_tool_file
from ..server.conversation import PLANNER_NAME, Conversation

_mod = load_tool_file(
    "serve-a-page-on-this-computer-with-a-token",
    "do-work/room_comments.py",
    module_name="xdive_canonical_room_comments",
    add_parent_to_path=True,
)

MAX_COMMENT = _mod.MAX_COMMENT
read_comments = _mod.read_comments
write_comment_seed = _mod.write_comment_seed
read_comment_seeds = _mod.read_comment_seeds


def keep_comment(
    data_dir: str | Path,
    text: str,
    *,
    step_at: str | None = None,
    point=None,
    seed_db_path: str | Path | None = None,
    seed_sink=None,
):
    return _mod.keep_comment(
        data_dir,
        text,
        keep_fn=lambda dd, words, recipient: Conversation(dd).keep("person", recipient, words, how="comment"),
        recipient=PLANNER_NAME,
        step_at=step_at,
        point=point,
        seed_db_path=seed_db_path,
        seed_sink=seed_sink,
    )
