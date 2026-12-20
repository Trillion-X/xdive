"""V73 3g: Cross-screen and camera-aware placement router across every screen and camera in a house.

Reads placement verbs, allowed actor/item kinds, and default camera rows from open DATA in
``read-data/cross-screen-placement.json`` and integrates directly with ``DisplaySurfaceRegistry``
from ``display_surfaces.py``. Allows any actor (person, agent, device) through identical grants to
place, move, mirror, hand off focus, or pin camera feeds onto any registered display surface with
exact physical pixel projection and JSON state reload.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

def _load_display_surfaces_module() -> Any:
    mod_name = "_capture_the_screen_display_surfaces"
    existing = sys.modules.get(mod_name)
    if existing is not None:
        return existing
    ds_path = Path(__file__).resolve().parent / "display_surfaces.py"
    spec = importlib.util.spec_from_file_location(mod_name, ds_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load display_surfaces from {ds_path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


_ds = _load_display_surfaces_module()
DisplaySurfaceRegistry = _ds.DisplaySurfaceRegistry
DisplaySurfaceRow = _ds.DisplaySurfaceRow

_TOOL_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "cross-screen-placement.json"
_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class PlacementRouteError(ValueError):
    """Raised fail-closed when a cross-screen placement or camera binding is invalid."""

    def __init__(self, message: str, *, code: str) -> None:
        super().__init__(message)
        self.code = code


def load_cross_screen_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _CACHE is not None and _CACHE[0] == target and _CACHE[1] == mtime:
        return _CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _CACHE = (target, mtime, data)
    return data


@dataclass(frozen=True)
class CameraSourceRow:
    camera_id: str
    label: str
    room: str
    host_computer_id: str
    source_kind: str
    online: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "camera_id": self.camera_id,
            "label": self.label,
            "room": self.room,
            "host_computer_id": self.host_computer_id,
            "source_kind": self.source_kind,
            "online": self.online,
        }


@dataclass(frozen=True)
class CrossScreenPlacement:
    placement_id: str
    item_id: str
    item_kind: str
    surface_id: str
    room: str
    actor_id: str
    actor_kind: str
    made_by: str
    norm_x: float
    norm_y: float
    norm_w: float
    norm_h: float
    pixel_x: int
    pixel_y: int
    pixel_w: int
    pixel_h: int
    camera_id: str | None = None
    requires_wake: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "placement_id": self.placement_id,
            "item_id": self.item_id,
            "item_kind": self.item_kind,
            "surface_id": self.surface_id,
            "room": self.room,
            "actor_id": self.actor_id,
            "actor_kind": self.actor_kind,
            "made_by": self.made_by,
            "norm_rect": [self.norm_x, self.norm_y, self.norm_w, self.norm_h],
            "pixel_rect": [self.pixel_x, self.pixel_y, self.pixel_w, self.pixel_h],
            "camera_id": self.camera_id,
            "requires_wake": self.requires_wake,
        }


class CrossScreenPlacementRouter:
    """Routes item placements, focus handoffs, and camera pins across every screen and camera."""

    def __init__(
        self,
        *,
        display_registry: DisplaySurfaceRegistry | None = None,
        policy_path: str | os.PathLike[str] | None = None,
        state_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_cross_screen_policy(policy_path)
        self.displays = display_registry if display_registry is not None else DisplaySurfaceRegistry()
        self._verbs = frozenset(self.policy["supported_verbs"])
        self._actors = frozenset(self.policy["allowed_actor_kinds"])
        self._items = frozenset(self.policy["allowed_item_kinds"])
        self._min_size = float(self.policy.get("min_normalized_size", 0.02))
        self._require_reachable = bool(self.policy.get("require_online_or_wake_capable", True))
        self._state_path = Path(state_path) if state_path is not None else None
        self.cameras: dict[str, CameraSourceRow] = {
            row["camera_id"]: CameraSourceRow(**row)
            for row in self.policy.get("default_camera_rows", [])
        }
        self.placements: dict[str, CrossScreenPlacement] = {}
        self.focused_surface_by_actor: dict[str, str] = {}
        if self._state_path is not None and self._state_path.is_file():
            self._load_state()

    def _load_state(self) -> None:
        assert self._state_path is not None
        doc = json.loads(self._state_path.read_text(encoding="utf-8"))
        for raw in doc.get("cameras", []):
            self.cameras[raw["camera_id"]] = CameraSourceRow(**raw)
        for raw in doc.get("placements", []):
            nr = raw["norm_rect"]
            pr = raw["pixel_rect"]
            self.placements[raw["placement_id"]] = CrossScreenPlacement(
                placement_id=raw["placement_id"],
                item_id=raw["item_id"],
                item_kind=raw["item_kind"],
                surface_id=raw["surface_id"],
                room=raw["room"],
                actor_id=raw["actor_id"],
                actor_kind=raw["actor_kind"],
                made_by=raw["made_by"],
                norm_x=float(nr[0]),
                norm_y=float(nr[1]),
                norm_w=float(nr[2]),
                norm_h=float(nr[3]),
                pixel_x=int(pr[0]),
                pixel_y=int(pr[1]),
                pixel_w=int(pr[2]),
                pixel_h=int(pr[3]),
                camera_id=raw.get("camera_id"),
                requires_wake=bool(raw.get("requires_wake", False)),
            )
        self.focused_surface_by_actor = dict(doc.get("focused_surface_by_actor", {}))

    def save_state(self) -> None:
        if self._state_path is None:
            return
        self._state_path.parent.mkdir(parents=True, exist_ok=True)
        doc = {
            "cameras": [c.to_dict() for c in self.cameras.values()],
            "placements": [p.to_dict() for p in self.placements.values()],
            "focused_surface_by_actor": dict(self.focused_surface_by_actor),
        }
        self._state_path.write_text(json.dumps(doc, indent=2, sort_keys=True), encoding="utf-8")

    def upsert_camera(self, camera: CameraSourceRow) -> CameraSourceRow:
        self.cameras[camera.camera_id] = camera
        return camera

    def _resolve_surface(self, surface_id: str) -> DisplaySurfaceRow:
        surface = self.displays.surfaces.get(surface_id)
        if surface is None:
            raise PlacementRouteError(
                f"{self.policy['reason_codes']['unknown_surface']}: {surface_id!r}",
                code="unknown_surface",
            )
        if self._require_reachable and (not surface.online) and (not surface.wake_capable):
            raise PlacementRouteError(
                f"{self.policy['reason_codes']['surface_unreachable']}: {surface_id!r}",
                code="surface_unreachable",
            )
        return surface

    def _validate_rect(self, x: float, y: float, w: float, h: float) -> tuple[float, float, float, float]:
        fx, fy, fw, fh = float(x), float(y), float(w), float(h)
        if (
            fw < self._min_size
            or fh < self._min_size
            or fx < 0.0
            or fy < 0.0
            or (fx + fw) > 1.0 + 1e-6
            or (fy + fh) > 1.0 + 1e-6
        ):
            raise PlacementRouteError(
                f"{self.policy['reason_codes']['invalid_rect']}: ({fx}, {fy}, {fw}, {fh})",
                code="invalid_rect",
            )
        return fx, fy, fw, fh

    def execute_verb(
        self,
        *,
        verb: str,
        actor_id: str,
        actor_kind: str,
        surface_id: str,
        item_id: str = "",
        item_kind: str = "card",
        placement_id: str | None = None,
        rect: tuple[float, float, float, float] = (0.1, 0.1, 0.4, 0.4),
        camera_id: str | None = None,
        made_by: str | None = None,
        persist: bool = False,
    ) -> dict[str, Any]:
        """Execute one cross-screen placement verb uniformly for any actor."""
        if verb not in self._verbs:
            raise PlacementRouteError(
                f"{self.policy['reason_codes']['unknown_verb']}: {verb!r}",
                code="unknown_verb",
            )
        if actor_kind not in self._actors:
            raise PlacementRouteError(
                f"{self.policy['reason_codes']['invalid_actor_kind']}: {actor_kind!r}",
                code="invalid_actor_kind",
            )

        surface = self._resolve_surface(surface_id)
        requires_wake = (not surface.online) and surface.wake_capable

        if verb == "hand_off_focus":
            self.focused_surface_by_actor[actor_id] = surface.surface_id
            if persist:
                self.save_state()
            return {
                "verb": verb,
                "actor_id": actor_id,
                "actor_kind": actor_kind,
                "surface_id": surface.surface_id,
                "room": surface.room,
                "requires_wake": requires_wake,
            }

        if verb == "pin_camera_feed":
            if not camera_id or camera_id not in self.cameras:
                raise PlacementRouteError(
                    f"{self.policy['reason_codes']['unknown_camera']}: {camera_id!r}",
                    code="unknown_camera",
                )
            item_kind = "camera_feed"
            item_id = item_id or camera_id

        if verb in ("move_item", "mirror_item"):
            if not placement_id or placement_id not in self.placements:
                raise PlacementRouteError(
                    f"{self.policy['reason_codes']['placement_not_found']}: {placement_id!r}",
                    code="placement_not_found",
                )
            existing = self.placements[placement_id]
            item_id = existing.item_id
            item_kind = existing.item_kind
            camera_id = existing.camera_id
            target_pid = placement_id if verb == "move_item" else f"{placement_id}:mirror:{surface.surface_id}"
        else:
            if item_kind not in self._items:
                raise PlacementRouteError(
                    f"{self.policy['reason_codes']['invalid_item_kind']}: {item_kind!r}",
                    code="invalid_item_kind",
                )
            target_pid = placement_id or f"pl:{surface.surface_id}:{item_id or len(self.placements) + 1}"

        nx, ny, nw, nh = self._validate_rect(*rect)
        px = int(round(nx * surface.width_px))
        py = int(round(ny * surface.height_px))
        pw = int(round(nw * surface.width_px))
        ph = int(round(nh * surface.height_px))

        row = CrossScreenPlacement(
            placement_id=target_pid,
            item_id=item_id,
            item_kind=item_kind,
            surface_id=surface.surface_id,
            room=surface.room,
            actor_id=actor_id,
            actor_kind=actor_kind,
            made_by=made_by or actor_id,
            norm_x=nx,
            norm_y=ny,
            norm_w=nw,
            norm_h=nh,
            pixel_x=px,
            pixel_y=py,
            pixel_w=pw,
            pixel_h=ph,
            camera_id=camera_id,
            requires_wake=requires_wake,
        )
        self.placements[target_pid] = row
        if persist:
            self.save_state()
        return {
            "verb": verb,
            "placement": row.to_dict(),
            "surface_pixel_size": [surface.width_px, surface.height_px],
        }

    def list_house_topology(self) -> dict[str, Any]:
        """Return unified inventory of every screen surface, camera source, and active placement."""
        return {
            "surfaces": [s.to_dict() for s in self.displays.surfaces.values()],
            "cameras": [c.to_dict() for c in self.cameras.values()],
            "placements": [p.to_dict() for p in self.placements.values()],
            "focused_surface_by_actor": dict(self.focused_surface_by_actor),
        }
