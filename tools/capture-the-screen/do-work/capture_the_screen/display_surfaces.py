"""V73 3a/3b/3c: Generic display surface registry for physical screens across rooms (projector,
desktop monitor, television, laptop, tablet, phone).

Reads all surface classes, task preferences, and default screen rows from open BUDAG DATA in
``read-data/display-surface-rows.json``. Computes PPI, physical dimensions, angular pixel density,
and deterministic best-surface routing with zero hardcoded vendor or device names.
"""

from __future__ import annotations

import json
import math
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_ROWS_PATH = _TOOL_ROOT / "read-data" / "display-surface-rows.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def load_display_surface_config(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_ROWS_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class DisplaySurfaceRow:
    surface_id: str
    surface_class: str
    label: str
    room: str
    host_computer_id: str
    diagonal_in: float
    width_px: int
    height_px: int
    refresh_hz: int
    viewing_distance_m: float
    transport: str
    wake_capable: bool = True
    online: bool = False

    @property
    def ppi(self) -> float:
        diag_px = math.hypot(self.width_px, self.height_px)
        return round(diag_px / max(self.diagonal_in, 0.1), 2)

    @property
    def physical_size_m(self) -> tuple[float, float]:
        diag_px = math.hypot(self.width_px, self.height_px)
        w_in = self.diagonal_in * (self.width_px / max(diag_px, 1.0))
        h_in = self.diagonal_in * (self.height_px / max(diag_px, 1.0))
        return (round(w_in * 0.0254, 4), round(h_in * 0.0254, 4))

    @property
    def pixels_per_degree(self) -> float:
        w_m, _ = self.physical_size_m
        horiz_fov_deg = math.degrees(2.0 * math.atan((w_m * 0.5) / max(self.viewing_distance_m, 0.1)))
        return round(self.width_px / max(horiz_fov_deg, 1e-3), 2)

    def to_dict(self) -> dict[str, Any]:
        w_m, h_m = self.physical_size_m
        return {
            "surface_id": self.surface_id,
            "surface_class": self.surface_class,
            "label": self.label,
            "room": self.room,
            "host_computer_id": self.host_computer_id,
            "diagonal_in": self.diagonal_in,
            "width_px": self.width_px,
            "height_px": self.height_px,
            "refresh_hz": self.refresh_hz,
            "viewing_distance_m": self.viewing_distance_m,
            "transport": self.transport,
            "wake_capable": self.wake_capable,
            "online": self.online,
            "ppi": self.ppi,
            "physical_width_m": w_m,
            "physical_height_m": h_m,
            "pixels_per_degree": self.pixels_per_degree,
        }


class DisplaySurfaceRegistry:
    """In-memory & JSON-persisted registry of display surface rows with deterministic task routing."""

    def __init__(
        self,
        *,
        config_path: str | os.PathLike[str] | None = None,
        state_path: str | os.PathLike[str] | None = None,
        load_defaults: bool = True,
    ) -> None:
        self.cfg = load_display_surface_config(config_path)
        self._classes = self.cfg["surface_classes"]
        self._state_path = Path(state_path) if state_path is not None else None
        self.surfaces: dict[str, DisplaySurfaceRow] = {}
        if load_defaults:
            for row in self.cfg.get("default_house_rows", []):
                self.upsert(DisplaySurfaceRow(**row), persist=False)
        if self._state_path is not None and self._state_path.is_file():
            for row in json.loads(self._state_path.read_text(encoding="utf-8")):
                self.upsert(
                    DisplaySurfaceRow(
                        surface_id=row["surface_id"],
                        surface_class=row["surface_class"],
                        label=row["label"],
                        room=row["room"],
                        host_computer_id=row["host_computer_id"],
                        diagonal_in=float(row["diagonal_in"]),
                        width_px=int(row["width_px"]),
                        height_px=int(row["height_px"]),
                        refresh_hz=int(row["refresh_hz"]),
                        viewing_distance_m=float(row["viewing_distance_m"]),
                        transport=row["transport"],
                        wake_capable=bool(row.get("wake_capable", True)),
                        online=bool(row.get("online", False)),
                    ),
                    persist=False,
                )

    def _persist(self) -> None:
        if self._state_path is None:
            return
        self._state_path.parent.mkdir(parents=True, exist_ok=True)
        self._state_path.write_text(
            json.dumps([s.to_dict() for s in self.surfaces.values()], indent=2),
            encoding="utf-8",
        )

    def upsert(self, row: DisplaySurfaceRow, *, persist: bool = True) -> DisplaySurfaceRow:
        if row.surface_class not in self._classes:
            raise ValueError(
                f"Unsupported surface_class {row.surface_class!r}; expected one of {sorted(self._classes)}"
            )
        if row.width_px <= 0 or row.height_px <= 0 or row.diagonal_in <= 0:
            raise ValueError("Display dimensions and resolution must be strictly positive")
        self.surfaces[row.surface_id] = row
        if persist:
            self._persist()
        return row

    def set_online(self, surface_id: str, online: bool) -> DisplaySurfaceRow:
        cur = self.surfaces[surface_id]
        updated = DisplaySurfaceRow(
            surface_id=cur.surface_id,
            surface_class=cur.surface_class,
            label=cur.label,
            room=cur.room,
            host_computer_id=cur.host_computer_id,
            diagonal_in=cur.diagonal_in,
            width_px=cur.width_px,
            height_px=cur.height_px,
            refresh_hz=cur.refresh_hz,
            viewing_distance_m=cur.viewing_distance_m,
            transport=cur.transport,
            wake_capable=cur.wake_capable,
            online=bool(online),
        )
        return self.upsert(updated)

    def list_by_room(self, room: str | None = None) -> list[DisplaySurfaceRow]:
        rows = list(self.surfaces.values())
        if room is not None:
            rows = [r for r in rows if r.room == room]
        return sorted(rows, key=lambda r: r.surface_id)

    def select_best_surface_for_task(
        self,
        task_kind: str,
        *,
        room: str | None = None,
        require_online: bool = True,
        allow_wake: bool = True,
    ) -> dict[str, Any]:
        prefs = self.cfg.get("task_preferences", {}).get(task_kind)
        if not prefs:
            raise ValueError(f"Unknown task_kind {task_kind!r}")
        rank_map = {cls: idx for idx, cls in enumerate(prefs)}

        candidates: list[tuple[int, int, int, str, DisplaySurfaceRow]] = []
        for s in self.surfaces.values():
            if room is not None and s.room != room:
                continue
            if require_online and not s.online and not (allow_wake and s.wake_capable):
                continue
            if s.surface_class not in rank_map:
                continue
            cls_rank = rank_map[s.surface_class]
            online_rank = 0 if s.online else 1
            res_rank = -(s.width_px * s.height_px)
            candidates.append((cls_rank, online_rank, res_rank, s.surface_id, s))

        if not candidates:
            return {"selected": None, "reason": "no_matching_surface", "needs_wake": False}

        candidates.sort(key=lambda t: (t[0], t[1], t[2], t[3]))
        best = candidates[0][4]
        cls_meta = self._classes[best.surface_class]
        return {
            "selected": best.to_dict(),
            "class_capabilities": cls_meta,
            "needs_wake": not best.online,
            "task_kind": task_kind,
        }
