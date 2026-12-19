"""Open LayerNode algebra backed by native Rust `libspace_layer_engine`.

Provides composable, actor-symmetric, non-destructive layer operations:
- `set_opacity(layer_id, opacity: 0.0..1.0)`
- `select_layers(layer_ids, mode: "replace" | "add" | "toggle" | "all" | "none")`
- `merge_layers(source_layer_ids, target_layer_id, preserve_provenance=True)`
- `flatten_layers(space_id, target_layer_id, preserve_provenance=True)`
- `group_layers(layer_ids, group_title)`
- `duplicate_layer(layer_id, new_title=None)`
- `reorder_layers(ordered_layer_ids)`
- `view_all(space_id=None)` (clears solo/hide without clobbering saved custom opacities)
- `set_layer_look(layer_id, look_ref)` (optional per-layer theme override)

Every default is loaded from DATA (`read-data/space-layer-policy.json`).
Zero closed enums, zero actor-kind branches.
"""

from __future__ import annotations

import copy
import importlib.util
import json
import math
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

_POLICY_PATH = Path(__file__).resolve().parent.parent / "read-data" / "space-layer-policy.json"


def _load_rust_bridge():
    bridge_path = Path(__file__).resolve().parent / "_rust_bridge.py"
    if not bridge_path.is_file():
        return None
    name = "space_layer_algebra_rust_bridge"
    spec = importlib.util.spec_from_file_location(name, bridge_path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


_RUST_BRIDGE = _load_rust_bridge()
_POLICY_CACHE: dict[str, Any] | None = None


def load_policy() -> dict[str, Any]:
    global _POLICY_CACHE
    if _POLICY_CACHE is None:
        _POLICY_CACHE = json.loads(_POLICY_PATH.read_text(encoding="utf-8"))
    return _POLICY_CACHE


def layer_defaults() -> dict[str, Any]:
    pol = load_policy()
    defaults = dict(pol.get("layer_defaults") or {})
    return {
        "visible": bool(defaults.get("visible", True)),
        "opacity": float(defaults.get("opacity", 1.0)),
        "blend_mode": str(defaults.get("blend_mode", "normal")),
        "locked": bool(defaults.get("locked", False)),
        "selected": bool(defaults.get("selected", False)),
        "look_ref": defaults.get("look_ref", None),
    }


def _clamp_opacity(value: Any) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"opacity must be a finite number, got {value!r}")
    f = float(value)
    if not math.isfinite(f):
        raise ValueError("opacity must be finite")
    lo, hi = load_policy().get("opacity_range") or [0.0, 1.0]
    return max(float(lo), min(float(hi), f))


@dataclass(slots=True)
class LayerNode:
    """Open composable layer node. Every actor (person, coworker, AI, raccoon) is symmetric."""

    id: str
    space_id: str = ""
    title: str = ""
    parent_id: str | None = None
    visible: bool = True
    opacity: float = 1.0
    blend_mode: str = "normal"
    locked: bool = False
    selected: bool = False
    order: int = 0
    look_ref: str | None = None
    actor_id: str | None = None
    made_by: str | None = None
    is_group: bool = False
    solo: bool = False
    merged_from_layers: list[str] = field(default_factory=list)
    archived: bool = False
    metadata: dict[str, Any] = field(default_factory=dict)

    def __post_init__(self) -> None:
        if not isinstance(self.id, str) or not self.id.strip():
            raise ValueError("layer id must be a non-empty string")
        self.id = self.id.strip()
        self.space_id = str(self.space_id or "").strip()
        self.title = str(self.title if self.title is not None else self.id)
        self.parent_id = str(self.parent_id).strip() if self.parent_id else None
        self.visible = bool(self.visible)
        self.opacity = _clamp_opacity(self.opacity)
        bm = str(self.blend_mode or "").strip()
        self.blend_mode = bm or layer_defaults()["blend_mode"]
        self.locked = bool(self.locked)
        self.selected = bool(self.selected)
        self.order = int(self.order)
        self.look_ref = str(self.look_ref).strip() if self.look_ref and str(self.look_ref).strip() else None
        self.actor_id = str(self.actor_id).strip() if self.actor_id else None
        self.made_by = str(self.made_by).strip() if self.made_by else None
        self.is_group = bool(self.is_group)
        self.solo = bool(self.solo)
        self.merged_from_layers = [str(x) for x in (self.merged_from_layers or []) if str(x).strip()]
        self.archived = bool(self.archived)
        self.metadata = copy.deepcopy(dict(self.metadata or {}))

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "space_id": self.space_id,
            "title": self.title,
            "parent_id": self.parent_id,
            "visible": self.visible,
            "opacity": self.opacity,
            "blend_mode": self.blend_mode,
            "locked": self.locked,
            "selected": self.selected,
            "order": self.order,
            "look_ref": self.look_ref,
            "actor_id": self.actor_id,
            "made_by": self.made_by,
            "is_group": self.is_group,
            "solo": self.solo,
            "merged_from_layers": list(self.merged_from_layers),
            "archived": self.archived,
            "metadata": copy.deepcopy(self.metadata),
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> LayerNode:
        defs = layer_defaults()
        return cls(
            id=data["id"],
            space_id=data.get("space_id", ""),
            title=data.get("title", data["id"]),
            parent_id=data.get("parent_id"),
            visible=bool(data.get("visible", defs["visible"])),
            opacity=float(data.get("opacity", defs["opacity"])),
            blend_mode=str(data.get("blend_mode", defs["blend_mode"])),
            locked=bool(data.get("locked", defs["locked"])),
            selected=bool(data.get("selected", defs["selected"])),
            order=int(data.get("order", 0)),
            look_ref=data.get("look_ref", defs["look_ref"]),
            actor_id=data.get("actor_id"),
            made_by=data.get("made_by"),
            is_group=bool(data.get("is_group", False)),
            solo=bool(data.get("solo", False)),
            merged_from_layers=list(data.get("merged_from_layers") or []),
            archived=bool(data.get("archived", False)),
            metadata=dict(data.get("metadata") or {}),
        )


def _to_layer_dicts(layers: Iterable[LayerNode | dict[str, Any]]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for layer in layers:
        if isinstance(layer, LayerNode):
            out.append(layer.to_dict())
        elif isinstance(layer, dict):
            out.append(LayerNode.from_dict(layer).to_dict())
        else:
            raise ValueError(f"unsupported layer type: {type(layer)!r}")
    return out


def _to_item_dicts(items: Iterable[Any] | None) -> list[dict[str, Any]]:
    if items is None:
        return []
    out: list[dict[str, Any]] = []
    for it in items:
        if isinstance(it, dict):
            out.append(copy.deepcopy(it))
        elif hasattr(it, "to_dict"):
            out.append(copy.deepcopy(it.to_dict()))
        else:
            raise ValueError(f"unsupported item type: {type(it)!r}")
    return out


def _collect_selected(layers: list[dict[str, Any]]) -> list[str]:
    rows = [(int(l.get("order", 0)), str(l["id"])) for l in layers if l.get("selected") and not l.get("archived")]
    rows.sort()
    return [lid for _, lid in rows]


def _next_unique_id(base: str, existing: set[str]) -> str:
    cand = f"{base}:copy"
    if cand not in existing:
        return cand
    n = 2
    while f"{base}:copy-{n}" in existing:
        n += 1
    return f"{base}:copy-{n}"


def _slugify_group_id(title: str, existing: set[str]) -> str:
    parts = [p for p in "".join(c if c.isalnum() else "-" for c in title.strip().lower()).split("-") if p]
    base = f"group:{'-'.join(parts)}" if parts else "group:layer"
    if base not in existing:
        return base
    n = 2
    while f"{base}-{n}" in existing:
        n += 1
    return f"{base}-{n}"


def _eval_python_fallback(req: dict[str, Any]) -> dict[str, Any]:
    """Pure-Python exact parity fallback when native Rust dylib is unavailable."""
    op = str(req.get("op") or "").strip().lower()
    layers = [LayerNode.from_dict(l).to_dict() for l in (req.get("layers") or [])]
    items = [copy.deepcopy(it) for it in (req.get("items") or [])]

    def _merge_impl(src_ids: list[str], target_id: str, preserve_prov: bool, op_name: str) -> dict[str, Any]:
        tid = str(target_id or "").strip()
        if not tid:
            raise ValueError("target_layer_id must be a non-empty string")
        target_layer = next((l for l in layers if l["id"] == tid), None)
        if target_layer is None:
            raise ValueError(f"target layer not found: {tid}")
        if target_layer.get("archived"):
            raise ValueError(f"target layer is archived: {tid}")
        eff: list[str] = []
        seen: set[str] = set()
        by_id = {l["id"]: l for l in layers}
        for raw_sid in src_ids:
            sid = str(raw_sid or "").strip()
            if not sid:
                continue
            if sid not in by_id:
                raise ValueError(f"source layer not found: {sid}")
            if sid == tid:
                continue
            if sid not in seen:
                seen.add(sid)
                eff.append(sid)
        if not eff:
            return {
                "ok": True,
                "op": op_name,
                "layers": layers,
                "items": items,
                "affected_layer_id": tid,
                "selected_layer_ids": _collect_selected(layers),
                "merged_from_layers": [],
                "changed_count": 0,
                "undo_record": None,
            }
        src_set = set(eff)
        prior_layers = [copy.deepcopy(l) for l in layers if l["id"] == tid or l["id"] in src_set]
        prior_item_layers: list[dict[str, Any]] = []
        moved = 0
        now_ts = req.get("now")
        for it in items:
            if it.get("deleted"):
                continue
            lid = str(it.get("layer_id") or "")
            if lid not in src_set:
                continue
            prior_item_layers.append(
                {
                    "item_id": it.get("item_id"),
                    "space_id": it.get("space_id"),
                    "layer_id": lid,
                    "original_layer_id": it.get("original_layer_id"),
                    "merged_from_layers": copy.deepcopy(it.get("merged_from_layers")),
                    "version": it.get("version"),
                    "updated_at": it.get("updated_at"),
                }
            )
            if preserve_prov:
                if not it.get("original_layer_id"):
                    it["original_layer_id"] = lid
                chain = [str(x) for x in (it.get("merged_from_layers") or [])]
                if lid not in chain:
                    chain.append(lid)
                it["merged_from_layers"] = chain
            it["layer_id"] = tid
            if isinstance(it.get("version"), int):
                it["version"] += 1
            if now_ts is not None:
                it["updated_at"] = float(now_ts)
            moved += 1
        archived_count = 0
        for l in layers:
            if l["id"] == tid:
                l["archived"] = False
                for sid in eff:
                    if sid not in l["merged_from_layers"]:
                        l["merged_from_layers"].append(sid)
            elif l["id"] in src_set:
                l["archived"] = True
                l["visible"] = False
                l["selected"] = False
                l["solo"] = False
                archived_count += 1
        undo_record = {
            "op": op_name,
            "target_layer_id": tid,
            "source_layer_ids": eff,
            "prior_layers": prior_layers,
            "prior_item_layers": prior_item_layers,
        }
        return {
            "ok": True,
            "op": op_name,
            "layers": layers,
            "items": items,
            "affected_layer_id": tid,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": eff,
            "changed_count": moved + archived_count,
            "undo_record": undo_record,
        }

    if op == "set_opacity":
        lid = str(req.get("layer_id") or "").strip()
        if not lid:
            raise ValueError("layer_id is required for set_opacity")
        clamped = _clamp_opacity(req.get("opacity"))
        target = next((l for l in layers if l["id"] == lid), None)
        if target is None:
            raise ValueError(f"layer not found: {lid}")
        target["opacity"] = clamped
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": lid,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": 1,
            "undo_record": None,
        }

    if op == "select_layers":
        mode = str(req.get("mode") or "replace").strip().lower()
        if mode not in ("replace", "add", "toggle", "all", "none"):
            raise ValueError(f"unknown select mode {mode!r}; expected replace|add|toggle|all|none")
        target_set = {str(x) for x in (req.get("layer_ids") or [])}
        scope_space = str(req.get("space_id") or "").strip() or None
        changed = 0
        for l in layers:
            if scope_space is not None and l["space_id"] != scope_space:
                continue
            prev = bool(l["selected"])
            if l.get("archived"):
                nxt = False
            elif mode == "replace":
                nxt = l["id"] in target_set
            elif mode == "add":
                nxt = prev or (l["id"] in target_set)
            elif mode == "toggle":
                nxt = (not prev) if (l["id"] in target_set) else prev
            elif mode == "all":
                nxt = True
            else:
                nxt = False
            if nxt != prev:
                l["selected"] = nxt
                changed += 1
        sel = _collect_selected(layers)
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": sel[0] if sel else None,
            "selected_layer_ids": sel,
            "merged_from_layers": [],
            "changed_count": changed,
            "undo_record": None,
        }

    if op == "merge_layers":
        src_ids = list(req.get("source_layer_ids") or [])
        if not src_ids:
            raise ValueError("source_layer_ids must be non-empty for merge_layers")
        return _merge_impl(
            src_ids,
            str(req.get("target_layer_id") or ""),
            bool(req.get("preserve_provenance", True)),
            "merge_layers",
        )

    if op == "flatten_layers":
        sid = str(req.get("space_id") or "").strip()
        tid = str(req.get("target_layer_id") or "").strip()
        if not sid:
            raise ValueError("space_id is required for flatten_layers")
        if not tid:
            raise ValueError("target_layer_id is required for flatten_layers")
        if not any(l["id"] == tid for l in layers):
            layers.append(
                LayerNode(
                    id=tid,
                    space_id=sid,
                    title=str(req.get("new_title") or "Flattened"),
                ).to_dict()
            )
        for l in layers:
            if l["id"] == tid:
                l["parent_id"] = None
                l["archived"] = False
        src_rows = sorted(
            [
                (int(l.get("order", 0)), l["id"])
                for l in layers
                if l["space_id"] == sid and not l.get("archived") and not l.get("is_group") and l["id"] != tid
            ]
        )
        return _merge_impl(
            [lid for _, lid in src_rows],
            tid,
            bool(req.get("preserve_provenance", True)),
            "flatten_layers",
        )

    if op == "group_layers":
        lids = list(req.get("layer_ids") or [])
        if not lids:
            raise ValueError("layer_ids must be non-empty for group_layers")
        by_id = {l["id"]: l for l in layers}
        for lid in lids:
            if lid not in by_id:
                raise ValueError(f"layer not found: {lid}")
            if by_id[lid].get("archived"):
                raise ValueError(f"cannot group archived layer: {lid}")
        title = str(req.get("group_title") or "").strip() or "Group"
        existing_ids = set(by_id.keys())
        gid = str(req.get("group_id") or "").strip() or _slugify_group_id(title, existing_ids)
        if gid in lids:
            raise ValueError(f"group {gid} cannot contain itself")
        space_id = str(req.get("space_id") or "").strip() or str(by_id[lids[0]].get("space_id") or "")
        min_order = min(int(by_id[lid].get("order", 0)) for lid in lids)
        if gid not in existing_ids:
            layers.append(
                LayerNode(id=gid, space_id=space_id, title=title, order=min_order, is_group=True).to_dict()
            )
        changed = 1
        member_set = set(lids)
        for l in layers:
            if l["id"] in member_set:
                l["parent_id"] = gid
                changed += 1
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": gid,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": changed,
            "undo_record": None,
        }

    if op == "duplicate_layer":
        lid = str(req.get("layer_id") or "").strip()
        if not lid:
            raise ValueError("layer_id is required for duplicate_layer")
        orig = next((l for l in layers if l["id"] == lid), None)
        if orig is None:
            raise ValueError(f"layer not found: {lid}")
        existing_layer_ids = {l["id"] for l in layers}
        explicit_new = str(req.get("new_layer_id") or "").strip()
        if explicit_new:
            if explicit_new in existing_layer_ids:
                raise ValueError(f"layer already exists: {explicit_new}")
            new_id = explicit_new
        else:
            new_id = _next_unique_id(lid, existing_layer_ids)
        new_title = str(req.get("new_title") or "").strip() or f"{orig.get('title') or lid} Copy"
        for l in layers:
            if l["space_id"] == orig["space_id"] and int(l["order"]) > int(orig["order"]):
                l["order"] = int(l["order"]) + 1
        dup = copy.deepcopy(orig)
        dup["id"] = new_id
        dup["title"] = new_title
        dup["order"] = int(orig["order"]) + 1
        dup["archived"] = False
        dup["selected"] = False
        dup["solo"] = False
        layers.append(dup)
        existing_item_ids = {str(it.get("item_id")) for it in items if it.get("item_id")}
        new_items: list[dict[str, Any]] = []
        now_ts = req.get("now")
        for it in items:
            if it.get("deleted") or it.get("layer_id") != lid:
                continue
            orig_iid = str(it.get("item_id") or "item")
            dup_iid = _next_unique_id(orig_iid, existing_item_ids)
            existing_item_ids.add(dup_iid)
            cloned = copy.deepcopy(it)
            cloned["item_id"] = dup_iid
            cloned["layer_id"] = new_id
            cloned["duplicated_from_layer_id"] = lid
            cloned["duplicated_from_item_id"] = orig_iid
            if now_ts is not None:
                cloned["updated_at"] = float(now_ts)
            new_items.append(cloned)
        items.extend(new_items)
        layers.sort(key=lambda l: (int(l["order"]), l["id"]))
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": new_id,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": 1 + len(new_items),
            "undo_record": None,
        }

    if op == "reorder_layers":
        ordered = list(req.get("ordered_layer_ids") or [])
        if not ordered:
            raise ValueError("ordered_layer_ids must be non-empty for reorder_layers")
        seen: set[str] = set()
        by_id = {l["id"]: l for l in layers}
        for lid in ordered:
            if lid in seen:
                raise ValueError(f"duplicate layer_id in ordered_layer_ids: {lid}")
            seen.add(lid)
            if lid not in by_id:
                raise ValueError(f"layer not found: {lid}")
        rank = {lid: idx for idx, lid in enumerate(ordered)}
        rest = sorted([(int(l["order"]), l["id"]) for l in layers if l["id"] not in rank])
        next_ord = len(ordered)
        for _, lid in rest:
            rank[lid] = next_ord
            next_ord += 1
        changed = 0
        for l in layers:
            if int(l["order"]) != rank[l["id"]]:
                l["order"] = rank[l["id"]]
                changed += 1
        layers.sort(key=lambda l: (int(l["order"]), l["id"]))
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": ordered[0],
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": changed,
            "undo_record": None,
        }

    if op == "view_all":
        scope_space = str(req.get("space_id") or "").strip() or None
        active_ids: set[str] = set()
        changed = 0
        for l in layers:
            if scope_space is not None and l["space_id"] != scope_space:
                continue
            if l.get("archived"):
                continue
            active_ids.add(l["id"])
            if not l.get("visible") or l.get("solo"):
                l["visible"] = True
                l["solo"] = False
                changed += 1
        for it in items:
            if it.get("deleted"):
                continue
            if scope_space is not None and it.get("space_id") != scope_space:
                continue
            if active_ids and it.get("layer_id") not in active_ids:
                continue
            if it.get("hidden"):
                it["hidden"] = False
                changed += 1
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": None,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": changed,
            "undo_record": None,
        }

    if op == "set_layer_look":
        lid = str(req.get("layer_id") or "").strip()
        if not lid:
            raise ValueError("layer_id is required for set_layer_look")
        target = next((l for l in layers if l["id"] == lid), None)
        if target is None:
            raise ValueError(f"layer not found: {lid}")
        raw_look = req.get("look_ref")
        target["look_ref"] = str(raw_look).strip() if raw_look and str(raw_look).strip() else None
        return {
            "ok": True,
            "op": op,
            "layers": layers,
            "items": items,
            "affected_layer_id": lid,
            "selected_layer_ids": _collect_selected(layers),
            "merged_from_layers": [],
            "changed_count": 1,
            "undo_record": None,
        }

    raise ValueError(f"unknown layer algebra op: {op!r}")


def run_layer_algebra(req: dict[str, Any]) -> dict[str, Any]:
    """Execute one LayerAlgebra op via native Rust `libspace_layer_engine` (with Python fallback)."""
    # Guard non-finite opacity before JSON serialization (JSON forbids NaN/Infinity).
    if str(req.get("op") or "").strip().lower() == "set_opacity":
        req = {**req, "opacity": _clamp_opacity(req.get("opacity"))}
    if _RUST_BRIDGE is not None and _RUST_BRIDGE.is_loaded():
        res = _RUST_BRIDGE.call_json("space_layer_algebra_json", req)
        if res is not None:
            if "error" in res:
                raise ValueError(str(res["error"]))
            if res.get("ok"):
                return res
    return _eval_python_fallback(req)


# ---------------------------------------------------------------------------
# Functional Layer Algebra API
# ---------------------------------------------------------------------------


def set_opacity(
    layers: Iterable[LayerNode | dict[str, Any]],
    layer_id: str,
    opacity: float,
    *,
    items: Iterable[Any] | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "set_opacity",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "layer_id": layer_id,
            "opacity": opacity,
        }
    )


def select_layers(
    layers: Iterable[LayerNode | dict[str, Any]],
    layer_ids: Iterable[str] = (),
    mode: str = "replace",
    *,
    space_id: str | None = None,
    items: Iterable[Any] | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "select_layers",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "layer_ids": list(layer_ids),
            "mode": mode,
            "space_id": space_id,
        }
    )


def merge_layers(
    layers: Iterable[LayerNode | dict[str, Any]],
    items: Iterable[Any],
    source_layer_ids: Iterable[str],
    target_layer_id: str,
    preserve_provenance: bool = True,
    *,
    now: float | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "merge_layers",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "source_layer_ids": list(source_layer_ids),
            "target_layer_id": target_layer_id,
            "preserve_provenance": bool(preserve_provenance),
            "now": time.time() if now is None else float(now),
        }
    )


def flatten_layers(
    layers: Iterable[LayerNode | dict[str, Any]],
    items: Iterable[Any],
    space_id: str,
    target_layer_id: str,
    preserve_provenance: bool = True,
    *,
    new_title: str | None = None,
    now: float | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "flatten_layers",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "space_id": space_id,
            "target_layer_id": target_layer_id,
            "preserve_provenance": bool(preserve_provenance),
            "new_title": new_title,
            "now": time.time() if now is None else float(now),
        }
    )


def group_layers(
    layers: Iterable[LayerNode | dict[str, Any]],
    layer_ids: Iterable[str],
    group_title: str,
    *,
    group_id: str | None = None,
    space_id: str | None = None,
    items: Iterable[Any] | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "group_layers",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "layer_ids": list(layer_ids),
            "group_title": group_title,
            "group_id": group_id,
            "space_id": space_id,
        }
    )


def duplicate_layer(
    layers: Iterable[LayerNode | dict[str, Any]],
    items: Iterable[Any],
    layer_id: str,
    new_title: str | None = None,
    *,
    new_layer_id: str | None = None,
    now: float | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "duplicate_layer",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "layer_id": layer_id,
            "new_title": new_title,
            "new_layer_id": new_layer_id,
            "now": time.time() if now is None else float(now),
        }
    )


def reorder_layers(
    layers: Iterable[LayerNode | dict[str, Any]],
    ordered_layer_ids: Iterable[str],
    *,
    space_id: str | None = None,
    items: Iterable[Any] | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "reorder_layers",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "ordered_layer_ids": list(ordered_layer_ids),
            "space_id": space_id,
        }
    )


def view_all(
    layers: Iterable[LayerNode | dict[str, Any]],
    items: Iterable[Any],
    space_id: str | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "view_all",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "space_id": space_id,
        }
    )


def set_layer_look(
    layers: Iterable[LayerNode | dict[str, Any]],
    layer_id: str,
    look_ref: str | None,
    *,
    items: Iterable[Any] | None = None,
) -> dict[str, Any]:
    return run_layer_algebra(
        {
            "op": "set_layer_look",
            "layers": _to_layer_dicts(layers),
            "items": _to_item_dicts(items),
            "layer_id": layer_id,
            "look_ref": look_ref,
        }
    )


def apply_undo_record(
    layers: Iterable[LayerNode | dict[str, Any]],
    items: Iterable[Any],
    undo_record: dict[str, Any],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Restore original layers and item layer assignments from a non-destructive merge/flatten undo_record."""
    layer_list = _to_layer_dicts(layers)
    item_list = _to_item_dicts(items)
    prior_by_id = {l["id"]: copy.deepcopy(l) for l in (undo_record.get("prior_layers") or [])}
    restored_layers: list[dict[str, Any]] = []
    seen: set[str] = set()
    for l in layer_list:
        if l["id"] in prior_by_id:
            restored_layers.append(prior_by_id[l["id"]])
            seen.add(l["id"])
        else:
            restored_layers.append(l)
    for lid, prior in prior_by_id.items():
        if lid not in seen:
            restored_layers.append(prior)

    prior_items = {
        (p.get("space_id"), p.get("item_id")): p for p in (undo_record.get("prior_item_layers") or [])
    }
    for it in item_list:
        key = (it.get("space_id"), it.get("item_id"))
        prior = prior_items.get(key)
        if prior is None:
            continue
        it["layer_id"] = prior["layer_id"]
        if prior.get("original_layer_id") is None:
            it.pop("original_layer_id", None)
        else:
            it["original_layer_id"] = prior["original_layer_id"]
        if prior.get("merged_from_layers") is None:
            it.pop("merged_from_layers", None)
        else:
            it["merged_from_layers"] = copy.deepcopy(prior["merged_from_layers"])
        if prior.get("version") is not None:
            it["version"] = prior["version"]
        if prior.get("updated_at") is not None:
            it["updated_at"] = prior["updated_at"]
    restored_layers.sort(key=lambda l: (int(l.get("order", 0)), str(l["id"])))
    return restored_layers, item_list


# ---------------------------------------------------------------------------
# Socket / Control Op Dispatcher (used by thin server glue)
# ---------------------------------------------------------------------------

LAYER_OPS = frozenset(
    {
        "layer_set_opacity",
        "layer_select",
        "layer_merge",
        "layer_flatten",
        "layer_group",
        "layer_duplicate",
        "layer_reorder",
        "layer_view_all",
        "layer_set_look",
    }
)


def dispatch_layer_op(
    store: Any,
    op: str,
    req: dict[str, Any],
    *,
    replay_store: Any | None = None,
) -> dict[str, Any]:
    """Dispatch one of the 9 `layer_*` control ops onto a `SpaceLayer` store."""
    if op not in LAYER_OPS:
        raise ValueError(f"unknown layer op: {op!r}")

    if op == "layer_set_opacity":
        if "layer_id" not in req or "opacity" not in req:
            raise ValueError("layer_set_opacity requires layer_id and opacity")
        res = store.set_opacity(req["layer_id"], req["opacity"])
    elif op == "layer_select":
        res = store.select_layers(
            req.get("layer_ids") or [],
            mode=req.get("mode", "replace"),
            space_id=req.get("space_id"),
        )
    elif op == "layer_merge":
        if "target_layer_id" not in req:
            raise ValueError("layer_merge requires target_layer_id")
        res = store.merge_layers(
            req.get("source_layer_ids") or [],
            req["target_layer_id"],
            preserve_provenance=bool(req.get("preserve_provenance", True)),
            now=req.get("now"),
        )
    elif op == "layer_flatten":
        if "space_id" not in req or "target_layer_id" not in req:
            raise ValueError("layer_flatten requires space_id and target_layer_id")
        res = store.flatten_layers(
            req["space_id"],
            req["target_layer_id"],
            preserve_provenance=bool(req.get("preserve_provenance", True)),
            new_title=req.get("new_title"),
            now=req.get("now"),
        )
    elif op == "layer_group":
        res = store.group_layers(
            req.get("layer_ids") or [],
            req.get("group_title") or "Group",
            group_id=req.get("group_id"),
            space_id=req.get("space_id"),
        )
    elif op == "layer_duplicate":
        if "layer_id" not in req:
            raise ValueError("layer_duplicate requires layer_id")
        res = store.duplicate_layer(
            req["layer_id"],
            new_title=req.get("new_title"),
            new_layer_id=req.get("new_layer_id"),
            now=req.get("now"),
        )
    elif op == "layer_reorder":
        res = store.reorder_layers(
            req.get("ordered_layer_ids") or [],
            space_id=req.get("space_id"),
        )
    elif op == "layer_view_all":
        res = store.view_all(req.get("space_id"))
    elif op == "layer_set_look":
        if "layer_id" not in req:
            raise ValueError("layer_set_look requires layer_id")
        res = store.set_layer_look(req["layer_id"], req.get("look_ref"))
    else:
        raise ValueError(f"unknown layer op: {op!r}")

    session_id = req.get("session_id")
    if replay_store is not None and isinstance(session_id, str) and session_id.strip():
        actor_id = str(req.get("actor_id") or req.get("requester_actor_id") or "actor:local")
        event_payload = {k: v for k, v in req.items() if k not in ("op", "session_id", "ts_ms")}
        replay_store.append_event(
            session_id.strip(),
            op,
            actor_id,
            event_payload,
            ts_ms=req.get("ts_ms"),
        )

    return res


__all__ = [
    "LAYER_OPS",
    "LayerNode",
    "apply_undo_record",
    "dispatch_layer_op",
    "duplicate_layer",
    "flatten_layers",
    "group_layers",
    "layer_defaults",
    "load_policy",
    "merge_layers",
    "reorder_layers",
    "run_layer_algebra",
    "select_layers",
    "set_layer_look",
    "set_opacity",
    "view_all",
]
