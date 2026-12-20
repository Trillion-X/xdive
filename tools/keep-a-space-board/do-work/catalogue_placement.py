"""V73 1d/1h: Generic bookmarked catalogue as a spatial placement source for ``keep-a-space-board``.

Supports any physical or spatial item category (furniture, lighting, equipment, decor) via open BUDAG DATA
in ``read-data/catalogue-placement.json``. Validates unit conversions, room bounds, 3D AABB collision,
and front/walkway clearances, and emits canonical board placement ops uniformly for human and AI actors.
"""

from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "catalogue-placement.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class PlacementFitError(ValueError):
    """Raised when a catalogue item cannot physically fit in the target room or collides with an existing item."""

    def __init__(self, reason_code: str, message: str, *, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.reason_code = reason_code
        self.details = details or {}


def load_catalogue_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


def to_meters(value: float, unit: str, *, policy: dict[str, Any] | None = None) -> float:
    cfg = policy if policy is not None else load_catalogue_policy()
    scale = cfg["unit_to_meters"].get(str(unit).casefold())
    if scale is None:
        raise ValueError(f"Unsupported length unit {unit!r}")
    return float(value) * float(scale)


@dataclass(frozen=True)
class RoomBounds:
    room_id: str
    width_m: float
    depth_m: float
    height_m: float


@dataclass(frozen=True)
class CatalogueBookmark:
    bookmark_id: str
    title: str
    category: str
    mount_surface: str
    width_m: float
    depth_m: float
    height_m: float
    source_url: str
    asset_uri: str
    asset_sha256: str
    tags: tuple[str, ...] = ()
    bookmarked_by: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "bookmark_id": self.bookmark_id,
            "title": self.title,
            "category": self.category,
            "mount_surface": self.mount_surface,
            "dimensions_m": {"width": self.width_m, "depth": self.depth_m, "height": self.height_m},
            "source_url": self.source_url,
            "asset_uri": self.asset_uri,
            "asset_sha256": self.asset_sha256,
            "tags": list(self.tags),
            "bookmarked_by": self.bookmarked_by,
        }


@dataclass(frozen=True)
class PlacedCatalogueItem:
    placement_id: str
    bookmark_id: str
    room_id: str
    placed_by: str
    x_m: float
    y_m: float
    z_m: float
    yaw_deg: float
    width_m: float
    depth_m: float
    height_m: float
    board_item_kind: str

    def aabb(self) -> tuple[float, float, float, float, float, float]:
        # Axis-aligned footprint for 0/90/180/270 yaw; general yaw uses rotated bounding box.
        rad = abs(self.yaw_deg % 180.0)
        if abs(rad - 90.0) < 1e-6:
            w, d = self.depth_m, self.width_m
        elif rad < 1e-6:
            w, d = self.width_m, self.depth_m
        else:
            import math
            c = abs(math.cos(math.radians(self.yaw_deg)))
            s = abs(math.sin(math.radians(self.yaw_deg)))
            w = self.width_m * c + self.depth_m * s
            d = self.width_m * s + self.depth_m * c
        return (self.x_m, self.y_m, self.z_m, self.x_m + w, self.y_m + d, self.z_m + self.height_m)

    def to_board_op(self, *, bookmark: CatalogueBookmark) -> dict[str, Any]:
        return {
            "op": "place_catalogue_item",
            "placement_id": self.placement_id,
            "kind": self.board_item_kind,
            "room_id": self.room_id,
            "made_by": self.placed_by,
            "bookmark_id": self.bookmark_id,
            "title": bookmark.title,
            "asset_uri": bookmark.asset_uri,
            "asset_sha256": bookmark.asset_sha256,
            "transform": {
                "position_m": [round(self.x_m, 4), round(self.y_m, 4), round(self.z_m, 4)],
                "yaw_deg": round(self.yaw_deg, 2),
                "dimensions_m": [round(self.width_m, 4), round(self.depth_m, 4), round(self.height_m, 4)],
            },
        }


def _boxes_overlap(
    a: tuple[float, float, float, float, float, float],
    b: tuple[float, float, float, float, float, float],
    eps: float,
) -> bool:
    return (
        (a[0] + eps < b[3] and a[3] - eps > b[0])
        and (a[1] + eps < b[4] and a[4] - eps > b[1])
        and (a[2] + eps < b[5] and a[5] - eps > b[2])
    )


class CataloguePlacementStore:
    """Bookmark store + physical fit & collision validator + space-board placement op emitter."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy: dict[str, Any] | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_catalogue_policy()
        self._store_path = Path(store_path) if store_path is not None else None
        self._mounts = set(self.cfg["mount_surfaces"])
        self._eps = float(self.cfg.get("collision_epsilon_m", 0.001))
        self.bookmarks: dict[str, CatalogueBookmark] = {}
        self.placements: dict[str, PlacedCatalogueItem] = {}
        if self._store_path is not None and self._store_path.is_file():
            self._load()

    def _save(self) -> None:
        if self._store_path is None:
            return
        self._store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "bookmarks": [b.to_dict() for b in self.bookmarks.values()],
            "placements": [
                {
                    "placement_id": p.placement_id,
                    "bookmark_id": p.bookmark_id,
                    "room_id": p.room_id,
                    "placed_by": p.placed_by,
                    "x_m": p.x_m,
                    "y_m": p.y_m,
                    "z_m": p.z_m,
                    "yaw_deg": p.yaw_deg,
                    "width_m": p.width_m,
                    "depth_m": p.depth_m,
                    "height_m": p.height_m,
                    "board_item_kind": p.board_item_kind,
                }
                for p in self.placements.values()
            ],
        }
        self._store_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")

    def _load(self) -> None:
        assert self._store_path is not None
        raw = json.loads(self._store_path.read_text(encoding="utf-8"))
        for b in raw.get("bookmarks", []):
            dim = b["dimensions_m"]
            bm = CatalogueBookmark(
                bookmark_id=b["bookmark_id"],
                title=b["title"],
                category=b["category"],
                mount_surface=b["mount_surface"],
                width_m=float(dim["width"]),
                depth_m=float(dim["depth"]),
                height_m=float(dim["height"]),
                source_url=b["source_url"],
                asset_uri=b["asset_uri"],
                asset_sha256=b["asset_sha256"],
                tags=tuple(b.get("tags", [])),
                bookmarked_by=b.get("bookmarked_by", ""),
            )
            self.bookmarks[bm.bookmark_id] = bm
        for p in raw.get("placements", []):
            pl = PlacedCatalogueItem(**p)
            self.placements[pl.placement_id] = pl

    def add_bookmark(
        self,
        *,
        title: str,
        category: str,
        mount_surface: str,
        width: float,
        depth: float,
        height: float,
        unit: str = "cm",
        source_url: str,
        asset_uri: str,
        asset_sha256: str,
        bookmarked_by: str,
        tags: list[str] | tuple[str, ...] = (),
        bookmark_id: str | None = None,
    ) -> CatalogueBookmark:
        if mount_surface not in self._mounts:
            raise ValueError(f"Unsupported mount_surface {mount_surface!r}; expected one of {sorted(self._mounts)}")
        w_m = to_meters(width, unit, policy=self.cfg)
        d_m = to_meters(depth, unit, policy=self.cfg)
        h_m = to_meters(height, unit, policy=self.cfg)
        if w_m <= 0 or d_m <= 0 or h_m <= 0:
            raise ValueError("Catalogue item dimensions must be strictly positive")
        bid = bookmark_id or (
            "cat:" + hashlib.sha256(f"{title}|{source_url}|{asset_sha256}".encode("utf-8")).hexdigest()[:12]
        )
        bm = CatalogueBookmark(
            bookmark_id=bid,
            title=str(title),
            category=str(category),
            mount_surface=str(mount_surface),
            width_m=round(w_m, 4),
            depth_m=round(d_m, 4),
            height_m=round(h_m, 4),
            source_url=str(source_url),
            asset_uri=str(asset_uri),
            asset_sha256=str(asset_sha256),
            tags=tuple(str(t) for t in tags),
            bookmarked_by=str(bookmarked_by),
        )
        self.bookmarks[bid] = bm
        self._save()
        return bm

    def check_fit(
        self,
        *,
        bookmark_id: str,
        room: RoomBounds,
        x_m: float,
        y_m: float,
        z_m: float = 0.0,
        yaw_deg: float = 0.0,
        require_front_clearance: bool = True,
    ) -> dict[str, Any]:
        bm = self.bookmarks.get(bookmark_id)
        if bm is None:
            raise KeyError(f"Unknown bookmark_id {bookmark_id!r}")
        if bm.mount_surface == "floor" and abs(z_m) > self._eps:
            raise PlacementFitError("floor_mount_required", "Floor-mounted items must be placed at z=0.0m")

        cand = PlacedCatalogueItem(
            placement_id="preview",
            bookmark_id=bm.bookmark_id,
            room_id=room.room_id,
            placed_by="",
            x_m=float(x_m),
            y_m=float(y_m),
            z_m=float(z_m),
            yaw_deg=float(yaw_deg),
            width_m=bm.width_m,
            depth_m=bm.depth_m,
            height_m=bm.height_m,
            board_item_kind=str(self.cfg["board_item_kind"]),
        )
        x0, y0, z0, x1, y1, z1 = cand.aabb()
        if x0 < -self._eps or y0 < -self._eps or z0 < -self._eps or x1 > room.width_m + self._eps or y1 > room.depth_m + self._eps or z1 > room.height_m + self._eps:
            raise PlacementFitError(
                "out_of_room_bounds",
                f"Item AABB {(x0, y0, z0, x1, y1, z1)} exceeds room {room.room_id} ({room.width_m}x{room.depth_m}x{room.height_m}m)",
            )

        if require_front_clearance:
            clr = self.cfg["default_clearances_m"].get(bm.category, {"front": 0.3})
            front_m = float(clr.get("front", 0.3))
            if (room.depth_m - y1) + self._eps < front_m and y0 + self._eps < front_m:
                raise PlacementFitError(
                    "insufficient_front_clearance",
                    f"Category {bm.category!r} requires at least {front_m}m front clearance",
                )

        for existing in self.placements.values():
            if existing.room_id != room.room_id:
                continue
            if _boxes_overlap((x0, y0, z0, x1, y1, z1), existing.aabb(), self._eps):
                raise PlacementFitError(
                    "collision_with_existing_item",
                    f"Placement collides with existing item {existing.placement_id}",
                    details={"colliding_placement_id": existing.placement_id},
                )

        return {"fits": True, "aabb": [round(v, 4) for v in (x0, y0, z0, x1, y1, z1)]}

    def place_item(
        self,
        *,
        bookmark_id: str,
        room: RoomBounds,
        placed_by: str,
        x_m: float,
        y_m: float,
        z_m: float = 0.0,
        yaw_deg: float = 0.0,
        require_front_clearance: bool = True,
        placement_id: str | None = None,
    ) -> dict[str, Any]:
        self.check_fit(
            bookmark_id=bookmark_id,
            room=room,
            x_m=x_m,
            y_m=y_m,
            z_m=z_m,
            yaw_deg=yaw_deg,
            require_front_clearance=require_front_clearance,
        )
        bm = self.bookmarks[bookmark_id]
        pid = placement_id or f"place:{room.room_id}:{len(self.placements) + 1}"
        item = PlacedCatalogueItem(
            placement_id=pid,
            bookmark_id=bm.bookmark_id,
            room_id=room.room_id,
            placed_by=str(placed_by),
            x_m=float(x_m),
            y_m=float(y_m),
            z_m=float(z_m),
            yaw_deg=float(yaw_deg),
            width_m=bm.width_m,
            depth_m=bm.depth_m,
            height_m=bm.height_m,
            board_item_kind=str(self.cfg["board_item_kind"]),
        )
        self.placements[pid] = item
        self._save()
        return item.to_board_op(bookmark=bm)
