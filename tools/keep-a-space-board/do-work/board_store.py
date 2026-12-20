"""Append-only board & placed-item store for Python runtimes.

Replaces ad-hoc text-only placed items with canonical board items carrying:
``id``, ``kind``, ``renderer_owner``, ``renderer``, ``layer_path``, ``made_by``,
``x``, ``y``, ``width``, ``height``, ``title``, ``data``, ``selected``, ``z_index``.

Reads open DATA item-kind descriptors from ``../read-data/item-kinds.json`` (zero
hardcoded ``if kind == ...`` switches; unknown kinds fall back to ``link-card``).
"""

from __future__ import annotations

import copy
import json
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

ITEM_KINDS_PATH = Path(__file__).resolve().parent.parent / "read-data" / "item-kinds.json"


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _new_id(prefix: str = "item") -> str:
    return f"{prefix}:{uuid.uuid4().hex[:12]}"


def load_item_kinds(path: Path = ITEM_KINDS_PATH) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def resolve_item_kind(kind: str, registry: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    reg = registry if registry is not None else load_item_kinds()
    by_kind = {
        str(row["kind"]).strip().lower(): row
        for row in reg.get("kinds", [])
        if isinstance(row, dict) and row.get("kind")
    }
    key = str(kind or "").strip().lower()
    if key in by_kind:
        return {**copy.deepcopy(by_kind[key]), "matched": True}
    fallback = copy.deepcopy(reg.get("fallback", {"kind": "url", "renderer_owner": "link-card", "renderer": "link-card"}))
    fallback["requested_kind"] = key or None
    fallback["matched"] = False
    return fallback


class SpaceBoardStore:
    """Append-only placed-item store speaking ``put``, ``move``, ``resize``, ``select``, ``remove``, ``list``,
    plus attached ``links``, per-item ``comments``, provenance ``reason``/``step_id``, and job/age TTLs."""

    def __init__(
        self,
        store_dir: Optional[Path | str] = None,
        *,
        item_kinds_path: Path = ITEM_KINDS_PATH,
    ) -> None:
        self.store_dir = Path(store_dir) if store_dir is not None else None
        self._kinds_registry = load_item_kinds(item_kinds_path)
        self._events: List[Dict[str, Any]] = []
        self._items: Dict[str, Dict[str, Any]] = {}
        self._links: Dict[str, Dict[str, Any]] = {}
        self._comments: Dict[str, List[Dict[str, Any]]] = {}
        self._z_counter = 0

        if self.store_dir is not None:
            self.store_dir.mkdir(parents=True, exist_ok=True)
            self._load_existing()

    def _log_path(self) -> Optional[Path]:
        if self.store_dir is None:
            return None
        return self.store_dir / "board-events.jsonl"

    def _append_event(self, event: Dict[str, Any]) -> None:
        self._events.append(event)
        path = self._log_path()
        if path is not None:
            with path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(event, separators=(",", ":"), ensure_ascii=False) + "\n")

    def _prune_links_for_item(self, item_id: str) -> None:
        stale = [
            lid
            for lid, link in self._links.items()
            if link.get("from_id") == item_id or link.get("to_id") == item_id
        ]
        for lid in stale:
            del self._links[lid]

    def _apply_event(self, event: Dict[str, Any]) -> None:
        op = event.get("op")
        item_id = str(event.get("id") or "")
        if op == "put":
            item = copy.deepcopy(event["item"])
            self._items[item["id"]] = item
            z = item.get("z_index", 0)
            if isinstance(z, int) and z > self._z_counter:
                self._z_counter = z
        elif op == "move" and item_id in self._items:
            self._items[item_id]["x"] = float(event["x"])
            self._items[item_id]["y"] = float(event["y"])
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "resize" and item_id in self._items:
            self._items[item_id]["width"] = float(event["width"])
            self._items[item_id]["height"] = float(event["height"])
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "select":
            selected_ids = set(event.get("selected_ids") or [])
            for iid, row in self._items.items():
                row["selected"] = iid in selected_ids
                if iid in selected_ids:
                    self._z_counter += 1
                    row["z_index"] = self._z_counter
        elif op == "patch_data" and item_id in self._items:
            existing = self._items[item_id].get("data")
            if event.get("replace"):
                self._items[item_id]["data"] = copy.deepcopy(event.get("data"))
            elif isinstance(existing, dict) and isinstance(event.get("data"), dict):
                merged = copy.deepcopy(existing)
                merged.update(copy.deepcopy(event["data"]))
                self._items[item_id]["data"] = merged
            else:
                self._items[item_id]["data"] = copy.deepcopy(event.get("data"))
            self._items[item_id]["updated_at"] = event.get("at")
        elif op == "remove" and item_id in self._items:
            del self._items[item_id]
            self._prune_links_for_item(item_id)
        elif op == "link_items":
            link = copy.deepcopy(event.get("link"))
            if isinstance(link, dict) and link.get("id"):
                self._links[str(link["id"])] = link
        elif op == "unlink_items":
            lid = str(event.get("link_id") or event.get("id") or "")
            self._links.pop(lid, None)
        elif op == "add_comment":
            comment = copy.deepcopy(event.get("comment"))
            if isinstance(comment, dict) and comment.get("item_id"):
                cid_item = str(comment["item_id"])
                self._comments.setdefault(cid_item, []).append(comment)
        elif op == "expire_job":
            removed_ids = event.get("removed_ids")
            if isinstance(removed_ids, list):
                for rid in removed_ids:
                    rid_s = str(rid)
                    if rid_s in self._items:
                        del self._items[rid_s]
                        self._prune_links_for_item(rid_s)
            else:
                target_job = str(event.get("job_id") or "")
                for rid_s in [
                    iid
                    for iid, row in list(self._items.items())
                    if row.get("job_id") == target_job and row.get("ttl_mode") == "job"
                ]:
                    del self._items[rid_s]
                    self._prune_links_for_item(rid_s)

    def _load_existing(self) -> None:
        path = self._log_path()
        if path is None or not path.exists():
            return
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                    if isinstance(ev, dict):
                        self._events.append(ev)
                        self._apply_event(ev)
                except json.JSONDecodeError:
                    continue

    def put(
        self,
        *,
        kind: str,
        x: float = 120.0,
        y: float = 120.0,
        width: Optional[float] = None,
        height: Optional[float] = None,
        data: Any = None,
        title: Optional[str] = None,
        layer_path: str = "/default",
        made_by: str = "actor:unknown",
        item_id: Optional[str] = None,
        reason: Optional[str] = None,
        step_id: Optional[str] = None,
        job_id: Optional[str] = None,
        ttl_mode: Optional[str] = None,
        fade_policy: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        descriptor = resolve_item_kind(kind, self._kinds_registry)
        default_size = descriptor.get("default_size") or {"width": 360, "height": 240}
        now = _now_iso()
        self._z_counter += 1
        iid = str(item_id or _new_id("item"))
        item: Dict[str, Any] = {
            "id": iid,
            "kind": str(kind or descriptor.get("kind") or "url"),
            "renderer_owner": descriptor["renderer_owner"],
            "renderer": descriptor["renderer"],
            "supports_improve": bool(descriptor.get("supports_improve", False)),
            "layer_path": str(layer_path),
            "made_by": str(made_by),
            "title": str(title) if title is not None else descriptor.get("label", str(kind)),
            "x": float(x),
            "y": float(y),
            "width": float(width if width is not None else default_size.get("width", 360)),
            "height": float(height if height is not None else default_size.get("height", 240)),
            "data": copy.deepcopy(data if data is not None else {}),
            "selected": False,
            "z_index": self._z_counter,
            "created_at": now,
            "updated_at": now,
        }
        if reason is not None:
            item["reason"] = str(reason)
        if step_id is not None:
            item["step_id"] = str(step_id)
        if job_id is not None:
            item["job_id"] = str(job_id)
        if ttl_mode is not None:
            mode_norm = str(ttl_mode).strip().lower()
            if mode_norm not in ("job", "age"):
                raise ValueError(f"ttl_mode must be 'job' or 'age', got {ttl_mode!r}")
            item["ttl_mode"] = mode_norm
        if fade_policy is not None:
            if not isinstance(fade_policy, dict):
                raise ValueError("fade_policy must be a dict")
            item["fade_policy"] = copy.deepcopy(fade_policy)
        ev = {"op": "put", "id": iid, "at": now, "made_by": made_by, "item": item}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[iid])

    def link_items(
        self,
        from_id: str,
        to_id: str,
        *,
        label: str = "",
        made_by: str = "actor:local",
        link_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        src = str(from_id or "").strip()
        dst = str(to_id or "").strip()
        if src not in self._items:
            raise KeyError(f"Unknown source board item: {src}")
        if dst not in self._items:
            raise KeyError(f"Unknown target board item: {dst}")
        now = _now_iso()
        lid = str(link_id or _new_id("link"))
        link: Dict[str, Any] = {
            "id": lid,
            "from_id": src,
            "to_id": dst,
            "label": str(label or ""),
            "made_by": str(made_by or "actor:local"),
            "created_at": now,
        }
        ev = {"op": "link_items", "id": lid, "at": now, "made_by": link["made_by"], "link": link}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._links[lid])

    def unlink_items(self, link_id: str, *, made_by: Optional[str] = None) -> bool:
        lid = str(link_id or "").strip()
        if lid not in self._links:
            return False
        ev = {"op": "unlink_items", "link_id": lid, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return True

    def list_links(self, *, item_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rows = list(self._links.values())
        if item_id is not None:
            rows = [r for r in rows if r.get("from_id") == item_id or r.get("to_id") == item_id]
        rows.sort(key=lambda r: (str(r.get("created_at") or ""), str(r.get("id") or "")))
        return copy.deepcopy(rows)

    def add_comment(
        self,
        item_id: str,
        text: str,
        *,
        made_by: str = "actor:local",
        parent_comment_id: Optional[str] = None,
        comment_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        iid = str(item_id or "").strip()
        if iid not in self._items:
            raise KeyError(f"Unknown board item: {iid}")
        body = str(text or "").strip()
        if not body:
            raise ValueError("Comment text must be non-empty")
        now = _now_iso()
        cid = str(comment_id or _new_id("comment"))
        comment: Dict[str, Any] = {
            "id": cid,
            "item_id": iid,
            "text": body,
            "made_by": str(made_by or "actor:local"),
            "parent_comment_id": str(parent_comment_id) if parent_comment_id is not None else None,
            "created_at": now,
        }
        ev = {"op": "add_comment", "id": cid, "item_id": iid, "at": now, "made_by": comment["made_by"], "comment": comment}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(comment)

    def list_comments(self, item_id: str) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._comments.get(str(item_id), []))

    def all_comments(self) -> Dict[str, List[Dict[str, Any]]]:
        return copy.deepcopy(self._comments)

    def expire_job(self, job_id: str, *, made_by: str = "actor:system") -> List[str]:
        jid = str(job_id or "").strip()
        if not jid:
            return []
        removed_ids = [
            iid
            for iid, row in self._items.items()
            if row.get("job_id") == jid and row.get("ttl_mode") == "job"
        ]
        if not removed_ids:
            return []
        ev = {
            "op": "expire_job",
            "job_id": jid,
            "removed_ids": removed_ids,
            "at": _now_iso(),
            "made_by": str(made_by or "actor:system"),
        }
        self._append_event(ev)
        self._apply_event(ev)
        return list(removed_ids)

    def move(self, item_id: str, x: float, y: float, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        ev = {"op": "move", "id": item_id, "x": float(x), "y": float(y), "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def resize(self, item_id: str, width: float, height: float, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        w = max(80.0, float(width))
        h = max(60.0, float(height))
        ev = {"op": "resize", "id": item_id, "width": w, "height": h, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def select(self, item_ids: Optional[List[str]] = None, *, made_by: Optional[str] = None) -> List[str]:
        valid = [iid for iid in (item_ids or []) if iid in self._items]
        ev = {"op": "select", "selected_ids": valid, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return valid

    def patch_data(self, item_id: str, data: Any, *, made_by: Optional[str] = None) -> Dict[str, Any]:
        if item_id not in self._items:
            raise KeyError(f"Unknown board item: {item_id}")
        ev = {"op": "patch_data", "id": item_id, "data": copy.deepcopy(data), "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return copy.deepcopy(self._items[item_id])

    def remove(self, item_id: str, *, made_by: Optional[str] = None) -> bool:
        if item_id not in self._items:
            return False
        ev = {"op": "remove", "id": item_id, "at": _now_iso(), "made_by": made_by}
        self._append_event(ev)
        self._apply_event(ev)
        return True

    def undo_by_actor(
        self,
        made_by: str,
        *,
        count: int = 1,
        actor: Optional[str] = None,
    ) -> List[Dict[str, Any]]:
        """Append-only actor-scoped undo (`ledger:item:096`).

        Reverts up to ``count`` of ``made_by``'s most recent reversible board
        operations (``put``, ``move``, ``resize``, ``patch_data``, ``remove``)
        by appending inverse events without touching any other actor's work.
        """
        target_actor = str(made_by or "").strip()
        if not target_actor or count <= 0:
            return []

        requested_by = str(actor or target_actor)
        undone_indices: set[int] = {
            int(ev["undo_of_event_index"])
            for ev in self._events
            if isinstance(ev, dict) and isinstance(ev.get("undo_of_event_index"), int)
        }

        # Replay historical states before each event so inverse ops restore exact prior values.
        sim_items: Dict[str, Dict[str, Any]] = {}
        pre_states: List[Optional[Dict[str, Any]]] = []
        for ev in self._events:
            iid = str(ev.get("id") or "")
            pre_states.append(copy.deepcopy(sim_items.get(iid)) if iid else None)
            op = ev.get("op")
            if op == "put" and isinstance(ev.get("item"), dict):
                sim_items[ev["item"]["id"]] = copy.deepcopy(ev["item"])
            elif op == "move" and iid in sim_items:
                sim_items[iid]["x"] = float(ev["x"])
                sim_items[iid]["y"] = float(ev["y"])
            elif op == "resize" and iid in sim_items:
                sim_items[iid]["width"] = float(ev["width"])
                sim_items[iid]["height"] = float(ev["height"])
            elif op == "patch_data" and iid in sim_items:
                if ev.get("replace"):
                    sim_items[iid]["data"] = copy.deepcopy(ev.get("data"))
                elif isinstance(sim_items[iid].get("data"), dict) and isinstance(ev.get("data"), dict):
                    merged = copy.deepcopy(sim_items[iid]["data"])
                    merged.update(copy.deepcopy(ev["data"]))
                    sim_items[iid]["data"] = merged
                else:
                    sim_items[iid]["data"] = copy.deepcopy(ev.get("data"))
            elif op == "remove" and iid in sim_items:
                del sim_items[iid]

        reversible = {"put", "move", "resize", "patch_data", "remove"}
        emitted: List[Dict[str, Any]] = []

        for idx in range(len(self._events) - 1, -1, -1):
            if len(emitted) >= count:
                break
            if idx in undone_indices:
                continue
            ev = self._events[idx]
            if ev.get("is_undo"):
                continue
            if ev.get("op") not in reversible:
                continue
            ev_actor = str(ev.get("made_by") or (ev.get("item") or {}).get("made_by") or "").strip()
            if ev_actor != target_actor:
                continue

            iid = str(ev.get("id") or (ev.get("item") or {}).get("id") or "")
            if not iid:
                continue
            prior = pre_states[idx]
            now = _now_iso()
            op = ev["op"]
            inv: Optional[Dict[str, Any]] = None

            if op == "put":
                if prior is None:
                    if iid not in self._items:
                        continue
                    inv = {
                        "op": "remove",
                        "id": iid,
                        "at": now,
                        "made_by": requested_by,
                        "undo_target_actor": target_actor,
                        "undo_of_event_index": idx,
                        "is_undo": True,
                    }
                else:
                    inv = {
                        "op": "put",
                        "id": iid,
                        "at": now,
                        "made_by": requested_by,
                        "item": prior,
                        "undo_target_actor": target_actor,
                        "undo_of_event_index": idx,
                        "is_undo": True,
                    }
            elif op == "remove" and prior is not None:
                inv = {
                    "op": "put",
                    "id": iid,
                    "at": now,
                    "made_by": requested_by,
                    "item": prior,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "move" and prior is not None and iid in self._items:
                inv = {
                    "op": "move",
                    "id": iid,
                    "x": float(prior["x"]),
                    "y": float(prior["y"]),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "resize" and prior is not None and iid in self._items:
                inv = {
                    "op": "resize",
                    "id": iid,
                    "width": float(prior["width"]),
                    "height": float(prior["height"]),
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }
            elif op == "patch_data" and prior is not None and iid in self._items:
                inv = {
                    "op": "patch_data",
                    "id": iid,
                    "data": copy.deepcopy(prior.get("data")),
                    "replace": True,
                    "at": now,
                    "made_by": requested_by,
                    "undo_target_actor": target_actor,
                    "undo_of_event_index": idx,
                    "is_undo": True,
                }

            if inv is not None:
                self._append_event(inv)
                self._apply_event(inv)
                undone_indices.add(idx)
                emitted.append(copy.deepcopy(inv))

        return emitted

    def get(self, item_id: str) -> Optional[Dict[str, Any]]:
        item = self._items.get(item_id)
        return copy.deepcopy(item) if item is not None else None

    def list(self, *, layer_path: Optional[str] = None, kind: Optional[str] = None) -> List[Dict[str, Any]]:
        rows = list(self._items.values())
        if layer_path is not None:
            rows = [r for r in rows if r.get("layer_path") == layer_path]
        if kind is not None:
            rows = [r for r in rows if r.get("kind") == kind]
        rows.sort(key=lambda r: (r.get("z_index", 0), r.get("id", "")))
        return copy.deepcopy(rows)

    def events(self) -> List[Dict[str, Any]]:
        return copy.deepcopy(self._events)
