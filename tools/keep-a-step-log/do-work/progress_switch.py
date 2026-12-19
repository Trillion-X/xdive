"""Progress speech switch persisted as one row (`watch/progress.json`).

Defaults to on when no row exists. Recognizes exact spoken toggle phrases with optional
"please" or "now" suffix so unrelated sentences mentioning "progress" never flip the switch.
"""

from __future__ import annotations

import json
import re
from datetime import datetime, timezone
from pathlib import Path

ROW_NAME = "progress.json"
OFF_PHRASES = ("stop progress", "turn progress off")
ON_PHRASES = ("progress on", "start progress", "turn progress on")


def _row(data_dir: str | Path) -> Path:
    return Path(data_dir).expanduser() / "watch" / ROW_NAME


def is_on(data_dir: str | Path) -> bool:
    row = _row(data_dir)
    if not row.exists():
        return True
    return bool(json.loads(row.read_text(encoding="utf-8")).get("progress", True))


def set_on(data_dir: str | Path, on: bool, words: str) -> None:
    row = _row(data_dir)
    row.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    row.write_text(
        json.dumps(
            {"progress": on, "set_at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "by": words[:200]},
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )


def _normal(text: str) -> str:
    return " ".join(re.sub(r"[^a-z ]", " ", text.lower()).split())


def switch_in(text: str) -> bool | None:
    """True for 'progress on', False for 'stop progress', None for any other words."""
    words = _normal(text)
    for tail in ("", " please", " now"):
        if any(words == p + tail for p in OFF_PHRASES):
            return False
        if any(words == p + tail for p in ON_PHRASES):
            return True
    return None
