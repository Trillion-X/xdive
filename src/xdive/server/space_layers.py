"""Thin glue wiring canonical tool-registry multiplayer space layers & gesture bindings into xdive.

Zero ACL, LWW merge, BLAKE3 verification, lens filtering, or gesture binding logic lives here:
every operation delegates 100% to canonical `tools/share-cursors-between-people-and-computers`:
- `do-work/space_layer.py` (`SpaceLayer`, `LayerItem`, `LayerGrant`, `filter_layers`,
  `export_space_layer_snapshot`, `take_space_layer_snapshot`, `merge_space_layer_snapshot`)
- `do-work/gesture_tracker.py` (`GestureBindingTable`, `PalmNormalizedTracker`, `PoseGate`,
  `AffineGazeCalibrator`)
- `read-data/default-gestures.json`
"""

from __future__ import annotations

import importlib.util
import os
import sys
from pathlib import Path
from typing import Any

from .. import tools_root

_TOOL_NAME = "share-cursors-between-people-and-computers"
_SPACE_LAYER_REL = Path("do-work") / "space_layer.py"
_GESTURE_TRACKER_REL = Path("do-work") / "gesture_tracker.py"
_DEFAULT_GESTURES_REL = Path("read-data") / "default-gestures.json"

_MODULE_CACHE: dict[tuple[str, str], Any] = {}


def cursor_tool_root(*, require_space_layer: bool = True) -> Path:
    """Locate canonical tools/share-cursors-between-people-and-computers via XDIVE_TOOL_REGISTRY or tools_root."""
    env_reg = os.environ.get("XDIVE_TOOL_REGISTRY")
    bundled = tools_root.root() / _TOOL_NAME
    candidates: list[Path] = []
    if env_reg:
        candidates.append(Path(env_reg) / "tools" / _TOOL_NAME)
    candidates.append(bundled)
    if not env_reg:
        candidates.append(Path.home() / "dev" / "tool-registry" / "tools" / _TOOL_NAME)

    for root in candidates:
        if require_space_layer:
            if (
                (root / _SPACE_LAYER_REL).is_file()
                and (root / _GESTURE_TRACKER_REL).is_file()
                and (root / _DEFAULT_GESTURES_REL).is_file()
            ):
                return root.resolve()
        elif (root / "do-work").is_dir():
            return root.resolve()

    searched = ", ".join(str(c) for c in candidates)
    raise FileNotFoundError(f"canonical {_TOOL_NAME} tool not found in: {searched}")


def _load_canonical(name: str, rel: Path) -> Any:
    path = (cursor_tool_root(require_space_layer=True) / rel).resolve()
    cache_key = (name, str(path))
    cached = _MODULE_CACHE.get(cache_key)
    if cached is not None:
        return cached
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise FileNotFoundError(f"cannot load canonical module {name} from {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except Exception:
        sys.modules.pop(name, None)
        raise
    _MODULE_CACHE[cache_key] = module
    return module


def space_layer_module() -> Any:
    """Import canonical `do-work/space_layer.py`."""
    return _load_canonical("xdive_canonical_space_layer", _SPACE_LAYER_REL)


def gesture_tracker_module() -> Any:
    """Import canonical `do-work/gesture_tracker.py`."""
    return _load_canonical("xdive_canonical_gesture_tracker", _GESTURE_TRACKER_REL)


def default_gestures_path() -> Path:
    """Return canonical `read-data/default-gestures.json`."""
    path = (cursor_tool_root(require_space_layer=True) / _DEFAULT_GESTURES_REL).resolve()
    if not path.is_file():
        raise FileNotFoundError(f"canonical default-gestures.json not found at {path}")
    return path


def new_store(path: str | Path | None = None, *, computer: str | None = None) -> Any:
    """Instantiate canonical `SpaceLayer`."""
    return space_layer_module().SpaceLayer(path=path, computer=computer)


def load_gesture_bindings(path: str | Path | None = None) -> Any:
    """Load canonical `GestureBindingTable` from `read-data/default-gestures.json`."""
    target = path if path is not None else default_gestures_path()
    return gesture_tracker_module().GestureBindingTable.load_default(target)


def space_layer_grant(store: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Configure optional space join rules and install/update a canonical `LayerGrant`."""
    if req.get("join_rows") is not None or req.get("space_owner") is not None or req.get("title") is not None:
        store.configure_space(
            req["space_id"],
            owner=req.get("space_owner"),
            join_rows=req.get("join_rows"),
            title=req.get("title"),
        )
    grant_payload = {
        k: v
        for k, v in req.items()
        if k
        in (
            "space_id",
            "actor_id",
            "role",
            "actor_kind",
            "state",
            "invited",
            "held_access",
            "revoked_at",
            "expires_at",
            "granted_by",
            "updated_at",
        )
    }
    granted = store.grant(grant_payload, now=req.get("now"))
    return {"grant": granted.to_dict()}


def space_layer_revoke(store: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Revoke an actor's grant immediately in canonical `SpaceLayer`."""
    space_id = req["space_id"]
    actor_id = req["actor_id"]
    revoked = store.revoke(
        space_id,
        actor_id,
        state=req.get("state", "revoked"),
        now=req.get("now"),
    )
    return {"revoked": bool(revoked), "space_id": space_id, "actor_id": actor_id}


def space_layer_publish(store: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Publish a cursor or placed screen item onto an actor's layer via canonical `SpaceLayer.publish`."""
    item_data = dict(req.get("item") or {k: v for k, v in req.items() if k not in ("op", "requester_actor_id", "now")})
    published = store.publish(
        item_data,
        requester_actor_id=req.get("requester_actor_id"),
        now=req.get("now"),
    )
    return {"item": published.to_dict()}


def space_layer_sync(store: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Export or merge a BLAKE3 content-addressed snapshot via canonical `space_layer`."""
    mod = space_layer_module()
    requester = req["requester_actor_id"]
    mode = req.get("mode")
    if mode is None:
        mode = "merge" if ("snapshot" in req or "source" in req) else "export"

    if mode == "export":
        snap = mod.export_space_layer_snapshot(
            store,
            req["space_id"],
            requester_actor_id=requester,
            outbox=req.get("outbox"),
            include_tombstones=bool(req.get("include_tombstones", True)),
            now=req.get("now"),
        )
        return {"mode": "export", "snapshot": snap}

    if mode == "merge":
        snapshot = req.get("snapshot")
        if snapshot is None and req.get("source") and req.get("name"):
            snapshot = mod.take_space_layer_snapshot(req["source"], req["name"])
            if snapshot is None:
                raise ValueError(f"snapshot {req['name']!r} not found in source")
        res = mod.merge_space_layer_snapshot(
            store,
            snapshot,
            requester_actor_id=requester,
            expected_identity=req.get("expected_identity"),
            now=req.get("now"),
        )
        return {"mode": "merge", **res}

    raise ValueError(f"unknown space_layer_sync mode: {mode!r}")


def space_layer_filter(store: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Read & filter visible actor space layers via canonical `SpaceLayer` / `filter_layers`."""
    if store is None or req.get("items") is not None:
        mod = space_layer_module()
        kept = mod.filter_layers(
            req.get("items") or [],
            actor_ids=req.get("actor_ids"),
            space_ids=req.get("space_ids"),
            include_hidden=bool(req.get("include_hidden", False)),
            layer_ids=req.get("layer_ids"),
            kinds=req.get("kinds"),
            include_expired=bool(req.get("include_expired", False)),
            created_after=req.get("created_after"),
            created_before=req.get("created_before"),
            now=req.get("now"),
        )
        serialized = [it.to_dict() if hasattr(it, "to_dict") else it for it in kept]
        return {"items": serialized, "count": len(serialized)}

    requester = req["requester_actor_id"]
    space_ids = req.get("space_ids")
    if space_ids is not None:
        kept = store.read_spaces(
            space_ids,
            requester_actor_id=requester,
            actor_ids=req.get("actor_ids"),
            layer_ids=req.get("layer_ids"),
            kinds=req.get("kinds"),
            include_hidden=bool(req.get("include_hidden", False)),
            include_expired=bool(req.get("include_expired", False)),
            created_after=req.get("created_after"),
            created_before=req.get("created_before"),
            now=req.get("now"),
        )
    else:
        kept = store.read_space(
            req["space_id"],
            requester_actor_id=requester,
            actor_ids=req.get("actor_ids"),
            layer_ids=req.get("layer_ids"),
            kinds=req.get("kinds"),
            include_hidden=bool(req.get("include_hidden", False)),
            include_expired=bool(req.get("include_expired", False)),
            created_after=req.get("created_after"),
            created_before=req.get("created_before"),
            now=req.get("now"),
        )
    serialized = [it.to_dict() for it in kept]
    return {"items": serialized, "count": len(serialized)}


def gesture_bindings_resolve(bindings: Any, req: dict[str, Any]) -> dict[str, Any]:
    """Resolve (and optionally register per-profile overrides for) canonical gesture bindings."""
    profile_id = req.get("profile_id")
    overrides = req.get("overrides")
    if overrides is not None:
        if not profile_id:
            raise ValueError("profile_id is required when registering gesture overrides")
        bindings.register_profile(profile_id, overrides)

    gesture = req.get("gesture")
    if gesture is not None:
        resolved = bindings.resolve(gesture, profile_id=profile_id)
        return {"gesture": gesture, "profile_id": profile_id, "binding": resolved}

    return {"profile_id": profile_id, "bindings": bindings.list_bindings(profile_id=profile_id)}


def normalize_lead_mode(req: dict[str, Any], *, current: dict[str, Any] | None = None) -> dict[str, Any]:
    """Compute canonical Lead Mode state (`enabled`, `leader_actor_id`, `active_focus_target`)."""
    import time

    prev = dict(current or {})
    enabled = bool(req.get("enabled", prev.get("enabled", False)))
    raw_leader = req.get("leader_actor_id")
    if raw_leader is None:
        raw_leader = req.get("actor_id") or prev.get("leader_actor_id")
    leader_actor_id = str(raw_leader).strip() if raw_leader else None
    if not enabled:
        return {
            "enabled": False,
            "leader_actor_id": leader_actor_id,
            "active_focus_target": None,
        }
    if not leader_actor_id:
        raise ValueError("lead_mode with enabled=true requires leader_actor_id")

    cursor = req.get("cursor") if isinstance(req.get("cursor"), dict) else None
    x_raw = cursor.get("x") if cursor is not None else req.get("x")
    y_raw = cursor.get("y") if cursor is not None else req.get("y")
    focus = prev.get("active_focus_target") if isinstance(prev.get("active_focus_target"), dict) else None
    if x_raw is not None and y_raw is not None:
        focus = {
            "actor_id": leader_actor_id,
            "x": float(x_raw),
            "y": float(y_raw),
            "space_id": str(req.get("space_id") or (cursor.get("space_id") if cursor else None) or "xdive-screen-layer"),
            "updated_at": float(req.get("now") or time.time()),
        }
    elif focus is not None and focus.get("actor_id") != leader_actor_id:
        focus = None
    return {
        "enabled": True,
        "leader_actor_id": leader_actor_id,
        "active_focus_target": focus,
    }


__all__ = [
    "cursor_tool_root",
    "default_gestures_path",
    "gesture_bindings_resolve",
    "gesture_tracker_module",
    "load_gesture_bindings",
    "new_store",
    "normalize_lead_mode",
    "space_layer_filter",
    "space_layer_grant",
    "space_layer_module",
    "space_layer_publish",
    "space_layer_revoke",
    "space_layer_sync",
]
