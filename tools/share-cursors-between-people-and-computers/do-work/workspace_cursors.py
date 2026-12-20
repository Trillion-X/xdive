"""V46-tl507: Workspace-wide live cursor hub across every surface kind (not only boards).

Reads supported workspace surface kinds (board, document, code_editor, browser, terminal,
timeline, screen_layer, file_grid), coordinate modes, stale TTL, and coalescing bounds from open
DATA in ``read-data/workspace-cursor-policy.json``. Treats every actor (person, agent, device)
uniformly under one schema, tracks monotonic delta sequence numbers, prunes stale cursors, and
supports JSON snapshot persistence for cross-surface workspace consumers.
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "workspace-cursor-policy.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class CursorSurfaceError(ValueError):
    """Raised fail-closed when a cursor update targets an invalid surface, actor kind, or coords."""

    def __init__(self, message: str, *, code: str) -> None:
        super().__init__(message)
        self.code = code


def load_workspace_cursor_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class LiveCursorRow:
    cursor_id: str
    workspace_id: str
    surface_id: str
    surface_kind: str
    actor_id: str
    actor_kind: str
    made_by: str
    x: float
    y: float
    coord_mode: str
    updated_at_ms: float
    seq: int
    label: str = ""
    anchor_ref: str = ""
    state: str = "active"

    def to_dict(self) -> dict[str, Any]:
        return {
            "cursor_id": self.cursor_id,
            "workspace_id": self.workspace_id,
            "surface_id": self.surface_id,
            "surface_kind": self.surface_kind,
            "actor_id": self.actor_id,
            "actor_kind": self.actor_kind,
            "made_by": self.made_by,
            "x": self.x,
            "y": self.y,
            "coord_mode": self.coord_mode,
            "updated_at_ms": self.updated_at_ms,
            "seq": self.seq,
            "label": self.label,
            "anchor_ref": self.anchor_ref,
            "state": self.state,
        }


class WorkspaceCursorHub:
    """General workspace-wide live cursor coordinator spanning all surface kinds."""

    def __init__(
        self,
        *,
        policy_path: str | os.PathLike[str] | None = None,
        state_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_workspace_cursor_policy(policy_path)
        self._surfaces_allowed = frozenset(self.policy["supported_surface_kinds"])
        self._actors_allowed = frozenset(self.policy["allowed_actor_kinds"])
        self._coord_modes: dict[str, dict[str, float]] = self.policy["coordinate_modes"]
        self._stale_ttl_ms = float(self.policy.get("stale_ttl_ms", 15000.0))
        self._coalesce_eps = float(self.policy.get("coalesce_epsilon", 0.0005))
        self._state_path = Path(state_path) if state_path is not None else None
        self._seq = 0
        self._rows: dict[tuple[str, str, str], LiveCursorRow] = {}
        self._delta_log: list[dict[str, Any]] = []
        if self._state_path is not None and self._state_path.is_file():
            self._load_state()

    def _load_state(self) -> None:
        assert self._state_path is not None
        payload = json.loads(self._state_path.read_text(encoding="utf-8"))
        self._seq = int(payload.get("seq", 0))
        for raw in payload.get("cursors", []):
            row = LiveCursorRow(**raw)
            self._rows[(row.workspace_id, row.surface_id, row.actor_id)] = row

    def save_state(self) -> None:
        if self._state_path is None:
            return
        self._state_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "seq": self._seq,
            "cursors": [r.to_dict() for r in self._rows.values()],
        }
        self._state_path.write_text(json.dumps(payload, indent=2, sort_keys=True), encoding="utf-8")

    def upsert_cursor(
        self,
        *,
        workspace_id: str,
        surface_id: str,
        surface_kind: str,
        actor_id: str,
        actor_kind: str,
        x: float,
        y: float,
        coord_mode: str = "normalized_0_1",
        now_ms: float = 0.0,
        label: str = "",
        anchor_ref: str = "",
        state: str = "active",
        made_by: str | None = None,
        persist: bool = False,
    ) -> tuple[LiveCursorRow, bool]:
        """Update or create an actor's cursor on any workspace surface; returns ``(row, changed)``."""
        if surface_kind not in self._surfaces_allowed:
            raise CursorSurfaceError(
                f"{self.policy['reason_codes']['unsupported_surface_kind']}: {surface_kind!r}",
                code="unsupported_surface_kind",
            )
        if actor_kind not in self._actors_allowed:
            raise CursorSurfaceError(
                f"{self.policy['reason_codes']['invalid_actor_kind']}: {actor_kind!r}",
                code="invalid_actor_kind",
            )
        if coord_mode not in self._coord_modes:
            raise CursorSurfaceError(
                f"{self.policy['reason_codes']['invalid_coordinate_mode']}: {coord_mode!r}",
                code="invalid_coordinate_mode",
            )
        bounds = self._coord_modes[coord_mode]
        fx = float(x)
        fy = float(y)
        if not (bounds["min_x"] <= fx <= bounds["max_x"] and bounds["min_y"] <= fy <= bounds["max_y"]):
            raise CursorSurfaceError(
                f"{self.policy['reason_codes']['coordinates_out_of_bounds']}: ({fx}, {fy})",
                code="coordinates_out_of_bounds",
            )

        key = (workspace_id, surface_id, actor_id)
        prev = self._rows.get(key)
        if (
            prev is not None
            and prev.surface_kind == surface_kind
            and prev.coord_mode == coord_mode
            and prev.anchor_ref == anchor_ref
            and prev.state == state
            and abs(prev.x - fx) < self._coalesce_eps
            and abs(prev.y - fy) < self._coalesce_eps
        ):
            refreshed = LiveCursorRow(
                cursor_id=prev.cursor_id,
                workspace_id=prev.workspace_id,
                surface_id=prev.surface_id,
                surface_kind=prev.surface_kind,
                actor_id=prev.actor_id,
                actor_kind=prev.actor_kind,
                made_by=prev.made_by,
                x=prev.x,
                y=prev.y,
                coord_mode=prev.coord_mode,
                updated_at_ms=now_ms,
                seq=prev.seq,
                label=prev.label,
                anchor_ref=prev.anchor_ref,
                state=prev.state,
            )
            self._rows[key] = refreshed
            return refreshed, False

        self._seq += 1
        row = LiveCursorRow(
            cursor_id=f"cur:{workspace_id}:{surface_id}:{actor_id}",
            workspace_id=workspace_id,
            surface_id=surface_id,
            surface_kind=surface_kind,
            actor_id=actor_id,
            actor_kind=actor_kind,
            made_by=made_by or actor_id,
            x=fx,
            y=fy,
            coord_mode=coord_mode,
            updated_at_ms=now_ms,
            seq=self._seq,
            label=label,
            anchor_ref=anchor_ref,
            state=state,
        )
        self._rows[key] = row
        self._delta_log.append({"op": "upsert", "seq": self._seq, "cursor": row.to_dict()})
        if persist:
            self.save_state()
        return row, True

    def prune_stale(self, *, now_ms: float) -> list[str]:
        """Remove cursors older than ``stale_ttl_ms`` and emit removal deltas."""
        removed: list[str] = []
        for key, row in list(self._rows.items()):
            if (now_ms - row.updated_at_ms) > self._stale_ttl_ms:
                del self._rows[key]
                self._seq += 1
                self._delta_log.append({"op": "remove", "seq": self._seq, "cursor_id": row.cursor_id})
                removed.append(row.cursor_id)
        return removed

    def list_workspace_cursors(
        self,
        *,
        workspace_id: str,
        surface_id: str | None = None,
        surface_kind: str | None = None,
        now_ms: float | None = None,
    ) -> list[dict[str, Any]]:
        """Query live cursors across the whole workspace or filtered to one surface/kind."""
        if now_ms is not None:
            self.prune_stale(now_ms=now_ms)
        out: list[dict[str, Any]] = []
        for row in self._rows.values():
            if row.workspace_id != workspace_id:
                continue
            if surface_id is not None and row.surface_id != surface_id:
                continue
            if surface_kind is not None and row.surface_kind != surface_kind:
                continue
            out.append(row.to_dict())
        out.sort(key=lambda r: (r["surface_id"], r["actor_id"]))
        return out

    def deltas_since(self, *, seq: int) -> dict[str, Any]:
        """Return monotonic cursor deltas strictly newer than ``seq``."""
        events = [d for d in self._delta_log if d["seq"] > seq]
        return {"head_seq": self._seq, "deltas": events}
