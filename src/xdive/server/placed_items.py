"""Thin glue delegating canonical screen-layer `placed_items` algebra to native arm64 Rust (`libturn_router.dylib`)."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

from .. import tools_root
from .._budag import ensure_voice_turn

ensure_voice_turn()
from voice_turn import _rust_bridge  # noqa: E402

_DATA_REL = Path("drive-the-screen/read-data/put-item.json")
_CFG_CACHE: tuple[str, float, dict[str, Any]] | None = None


def _load_config() -> dict[str, Any] | None:
    global _CFG_CACHE
    bundled = tools_root.root() / _DATA_REL
    reg = Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry")) / "tools" / _DATA_REL
    target = bundled if bundled.is_file() else (reg if reg.is_file() else None)
    if target is None:
        return None
    try:
        mtime = target.stat().st_mtime
        if _CFG_CACHE and _CFG_CACHE[0] == str(target) and _CFG_CACHE[1] == mtime:
            return _CFG_CACHE[2]
        data = json.loads(target.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            _CFG_CACHE = (str(target), mtime, data)
            return data
    except (OSError, ValueError):
        pass
    return None


def _op(op: str, items: list[dict], arg: dict | None = None) -> dict[str, Any]:
    out = _rust_bridge.placed_items_op(op, items, arg or {}, config=_load_config())
    if not out.get("ok"):
        raise ValueError(out.get("error") or "put-item refused")
    return out


def put_item(items: list[dict], req: dict) -> tuple[dict, list[dict]]:
    out = _op("put", items, req)
    return out["placed"], out["items"]


def clear_items(items: list[dict], filt: dict) -> tuple[int, list[dict]]:
    out = _op("clear", items, filt)
    return int(out["removed"]), out["items"]


def list_items(items: list[dict], filt: dict) -> list[dict]:
    return _op("list", items, filt)["items"]


def filter_by_actors(items: list[dict], actor_ids: list[str] | None, *, include_unassigned: bool = False) -> list[dict]:
    return _op("filter_by_actors", items, {"actor_ids": actor_ids or [], "include_unassigned": include_unassigned})["items"]


def export_board(items: list[dict], meta: dict | None = None) -> dict:
    return _op("export_board", items, meta or {})["board"]


def restore_board(record: dict) -> list[dict]:
    return _op("restore_board", [], record)["items"]


def is_ephemeral_or_tour_item(item: dict) -> bool:
    return bool(isinstance(item, dict) and _op("is_ephemeral_or_tour", [], item)["ephemeral"])


def prune_ephemeral_and_tour_items(items: list[dict]) -> list[dict]:
    return _op("prune_ephemeral", items, {})["items"]


def default_board_path() -> Path:
    return Path.home() / ".xdive" / "screen-board.json"


def save_board_file(path: Path, items: list[dict], meta: dict | None = None) -> dict:
    board = export_board(prune_ephemeral_and_tour_items(items), meta or {"board_id": "xdive-screen-board", "made_by": "xdive"})
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(board, indent=2), encoding="utf-8")
    os.replace(tmp, path)
    return board


def load_board_file(path: Path) -> list[dict]:
    if not path.exists():
        return []
    restored = restore_board(json.loads(path.read_text(encoding="utf-8")))
    cleaned = prune_ephemeral_and_tour_items(restored)
    if len(cleaned) != len(restored):
        try:
            save_board_file(path, cleaned)
        except Exception:
            pass
    return cleaned
