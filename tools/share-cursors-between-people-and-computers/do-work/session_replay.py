"""Append-only persistent drawing/session timeline and deterministic replay.

Plain decoupled JSON/NDJSON session store (zero database lock-in, zero storage
adapter hierarchy). Every actor (human, coworker, AI, raccoon) is symmetric and
preserved via `actor_id` / `made_by`.

Operations:
- `append_event(session_id, event_type, actor_id, payload, ts_ms=None)`
- `save_session_snapshot(session_id, title, state_dict)`
- `list_saved_sessions(limit=50)`
- `replay_session(session_id, at_ms=None)`
"""

from __future__ import annotations

import copy
import importlib.util
import json
import os
import re
import sys
import threading
import time
from pathlib import Path
from typing import Any

import blake3

_SESSION_ID_RE = re.compile(r"^[A-Za-z0-9._:@-]{1,128}$")


def _load_sibling(filename: str, mod_name: str):
    path = Path(__file__).resolve().parent / filename
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location(mod_name, path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


_LAYER_ALGEBRA = _load_sibling("layer_algebra.py", "session_replay_layer_algebra")
_RUST_BRIDGE = _load_sibling("_rust_bridge.py", "session_replay_rust_bridge")


def _identity_of(data: bytes) -> str:
    if _RUST_BRIDGE is not None:
        res = _RUST_BRIDGE.identity_raw(data, "1f:")
        if res is not None:
            return res
    return "1f:" + blake3.blake3(data).hexdigest()


def _validate_session_id(session_id: Any) -> str:
    if not isinstance(session_id, str) or not session_id.strip():
        raise ValueError("session_id must be a non-empty string")
    sid = session_id.strip()
    if ".." in sid or "/" in sid or "\\" in sid or not _SESSION_ID_RE.match(sid):
        raise ValueError(f"invalid session_id: {session_id!r}")
    return sid


def _now_ms() -> int:
    return int(time.time() * 1000)


class SessionReplayStore:
    """Plain decoupled JSON/NDJSON session timeline and snapshot store.

    Pass `base_dir=Path(...)` for durable append-only NDJSON + atomic JSON snapshots,
    or `base_dir=None` for zero-disk in-memory sessions.
    """

    def __init__(self, base_dir: str | os.PathLike[str] | None = None) -> None:
        self.base_dir: Path | None = Path(base_dir).expanduser() if base_dir is not None else None
        if self.base_dir is not None:
            self.base_dir.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._events: dict[str, list[dict[str, Any]]] = {}
        self._snapshots: dict[str, dict[str, Any]] = {}

    def _events_path(self, session_id: str) -> Path | None:
        if self.base_dir is None:
            return None
        return self.base_dir / f"{session_id}.events.ndjson"

    def _snapshot_path(self, session_id: str) -> Path | None:
        if self.base_dir is None:
            return None
        return self.base_dir / f"{session_id}.snapshot.json"

    def _read_events_unlocked(self, session_id: str) -> list[dict[str, Any]]:
        path = self._events_path(session_id)
        if path is not None and path.is_file():
            out: list[dict[str, Any]] = []
            for raw_line in path.read_text(encoding="utf-8").splitlines():
                line = raw_line.strip()
                if not line:
                    continue
                out.append(json.loads(line))
            self._events[session_id] = out
            return out
        return list(self._events.get(session_id) or [])

    def _read_snapshot_unlocked(self, session_id: str) -> dict[str, Any] | None:
        path = self._snapshot_path(session_id)
        if path is not None and path.is_file():
            snap = json.loads(path.read_text(encoding="utf-8"))
            self._snapshots[session_id] = snap
            return snap
        return self._snapshots.get(session_id)

    def append_event(
        self,
        session_id: str,
        event_type: str,
        actor_id: str,
        payload: dict[str, Any],
        ts_ms: int | None = None,
    ) -> dict[str, Any]:
        """Append one immutable timestamped event to the session timeline."""
        sid = _validate_session_id(session_id)
        if not isinstance(event_type, str) or not event_type.strip():
            raise ValueError("event_type must be a non-empty string")
        if not isinstance(actor_id, str) or not actor_id.strip():
            raise ValueError("actor_id must be a non-empty string")
        if not isinstance(payload, dict):
            raise ValueError("payload must be a dict")

        ev_ts = _now_ms() if ts_ms is None else int(ts_ms)
        with self._lock:
            existing = self._read_events_unlocked(sid)
            seq = (existing[-1]["seq"] + 1) if existing else 1
            body = {
                "seq": seq,
                "session_id": sid,
                "ts_ms": ev_ts,
                "event_type": event_type.strip(),
                "actor_id": actor_id.strip(),
                "payload": copy.deepcopy(payload),
            }
            canonical = json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            event = {**body, "identity": _identity_of(canonical)}

            path = self._events_path(sid)
            if path is not None:
                with path.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
            self._events.setdefault(sid, []).append(event)
            return copy.deepcopy(event)

    def save_session_snapshot(
        self,
        session_id: str,
        title: str,
        state_dict: dict[str, Any],
        *,
        saved_at_ms: int | None = None,
    ) -> dict[str, Any]:
        """Save a named session snapshot atomically with BLAKE3 identity."""
        sid = _validate_session_id(session_id)
        if not isinstance(state_dict, dict):
            raise ValueError("state_dict must be a dict")
        clean_title = str(title or "").strip() or sid
        ts_ms = _now_ms() if saved_at_ms is None else int(saved_at_ms)

        with self._lock:
            events = self._read_events_unlocked(sid)
            ordered = sorted(events, key=lambda e: (int(e["ts_ms"]), int(e["seq"])))
            start_ms = int(ordered[0]["ts_ms"]) if ordered else 0
            end_ms = int(ordered[-1]["ts_ms"]) if ordered else 0
            duration_ms = max(0, end_ms - start_ms) if ordered else 0

            doc_body = {
                "kind": "space-layer-session-snapshot-v1",
                "session_id": sid,
                "title": clean_title,
                "saved_at_ms": ts_ms,
                "event_count": len(ordered),
                "start_ms": start_ms,
                "end_ms": end_ms,
                "duration_ms": duration_ms,
                "state": copy.deepcopy(state_dict),
            }
            payload_bytes = json.dumps(
                doc_body, sort_keys=True, separators=(",", ":"), ensure_ascii=False
            ).encode("utf-8")
            snapshot = {**doc_body, "identity": _identity_of(payload_bytes)}

            path = self._snapshot_path(sid)
            if path is not None:
                tmp = path.with_suffix(path.suffix + ".tmp")
                tmp.write_text(
                    json.dumps(snapshot, ensure_ascii=False, indent=2),
                    encoding="utf-8",
                )
                os.replace(tmp, path)
            self._snapshots[sid] = snapshot
            return copy.deepcopy(snapshot)

    def list_saved_sessions(self, limit: int = 50) -> list[dict[str, Any]]:
        """List saved sessions sorted newest-first (`saved_at_ms` descending)."""
        cap = max(0, int(limit))
        if cap == 0:
            return []

        with self._lock:
            records: dict[str, dict[str, Any]] = {}
            if self.base_dir is not None and self.base_dir.is_dir():
                for snap_path in self.base_dir.glob("*.snapshot.json"):
                    try:
                        snap = json.loads(snap_path.read_text(encoding="utf-8"))
                    except Exception:
                        continue
                    sid = snap.get("session_id")
                    if isinstance(sid, str) and sid:
                        records[sid] = snap
            for sid, snap in self._snapshots.items():
                records[sid] = snap

            out: list[dict[str, Any]] = []
            for sid, snap in records.items():
                events = self._read_events_unlocked(sid)
                event_count = max(int(snap.get("event_count", 0)), len(events))
                if events:
                    ordered = sorted(events, key=lambda e: (int(e["ts_ms"]), int(e["seq"])))
                    duration_ms = max(0, int(ordered[-1]["ts_ms"]) - int(ordered[0]["ts_ms"]))
                else:
                    duration_ms = int(snap.get("duration_ms", 0))
                out.append(
                    {
                        "session_id": sid,
                        "title": snap.get("title", sid),
                        "saved_at_ms": int(snap.get("saved_at_ms", 0)),
                        "event_count": event_count,
                        "duration_ms": duration_ms,
                        "identity": snap.get("identity"),
                    }
                )
            out.sort(key=lambda r: (-r["saved_at_ms"], r["session_id"]))
            return out[:cap]

    def replay_session(self, session_id: str, at_ms: int | None = None) -> dict[str, Any]:
        """Deterministically reconstruct exact canvas/layer state at `at_ms` (or end of timeline)."""
        sid = _validate_session_id(session_id)
        with self._lock:
            raw_events = self._read_events_unlocked(sid)
            snap = self._read_snapshot_unlocked(sid)

        if not raw_events and snap is None:
            raise ValueError(f"session not found: {sid}")

        timeline = sorted(
            [copy.deepcopy(e) for e in raw_events],
            key=lambda e: (int(e["ts_ms"]), int(e["seq"])),
        )
        start_ms = int(timeline[0]["ts_ms"]) if timeline else 0
        end_ms = int(timeline[-1]["ts_ms"]) if timeline else 0
        target_ms = end_ms if at_ms is None else int(at_ms)

        layers: list[dict[str, Any]] = []
        items: list[dict[str, Any]] = []
        custom_events: list[dict[str, Any]] = []

        # If a session has only a saved snapshot and zero events, return the snapshot state cleanly.
        if not timeline and snap is not None:
            st = copy.deepcopy(snap.get("state") or {})
            layers = list(st.get("layers") or [])
            items = list(st.get("items") or [])
            strokes = [it for it in items if not it.get("deleted") and it.get("kind") == "stroke"]
            return {
                "ok": True,
                "session_id": sid,
                "title": snap.get("title", sid),
                "start_ms": start_ms,
                "end_ms": end_ms,
                "at_ms": target_ms,
                "applied_events": 0,
                "total_events": 0,
                "layers": layers,
                "items": [it for it in items if not it.get("deleted")],
                "strokes": strokes,
                "timeline": [],
                "custom_events": [],
            }

        applied = 0
        for ev in timeline:
            if int(ev["ts_ms"]) > target_ms:
                break
            layers, items = _apply_replay_event(layers, items, ev, custom_events)
            applied += 1

        layers.sort(key=lambda l: (int(l.get("order", 0)), str(l.get("id", ""))))
        active_items = [copy.deepcopy(it) for it in items if not it.get("deleted")]
        active_strokes = [it for it in active_items if it.get("kind") == "stroke"]
        return {
            "ok": True,
            "session_id": sid,
            "title": (snap.get("title") if snap else None) or sid,
            "start_ms": start_ms,
            "end_ms": end_ms,
            "at_ms": target_ms,
            "applied_events": applied,
            "total_events": len(timeline),
            "layers": layers,
            "items": active_items,
            "strokes": active_strokes,
            "timeline": timeline,
            "custom_events": custom_events,
        }


def _ensure_replay_layer(
    layers: list[dict[str, Any]],
    layer_id: str,
    *,
    space_id: str = "default",
    actor_id: str | None = None,
    title: str | None = None,
) -> None:
    assert _LAYER_ALGEBRA is not None
    if any(l["id"] == layer_id for l in layers):
        return
    defs = _LAYER_ALGEBRA.layer_defaults()
    node = _LAYER_ALGEBRA.LayerNode(
        id=layer_id,
        space_id=space_id,
        title=title or layer_id,
        visible=defs["visible"],
        opacity=defs["opacity"],
        blend_mode=defs["blend_mode"],
        locked=defs["locked"],
        selected=defs["selected"],
        order=len(layers),
        look_ref=defs["look_ref"],
        actor_id=actor_id,
        made_by=actor_id,
    )
    layers.append(node.to_dict())


_ALGEBRA_EVENT_MAP = {
    "layer_set_opacity": "set_opacity",
    "set_opacity": "set_opacity",
    "layer_select": "select_layers",
    "select_layers": "select_layers",
    "layer_merge": "merge_layers",
    "merge_layers": "merge_layers",
    "layer_flatten": "flatten_layers",
    "flatten_layers": "flatten_layers",
    "layer_group": "group_layers",
    "group_layers": "group_layers",
    "layer_duplicate": "duplicate_layer",
    "duplicate_layer": "duplicate_layer",
    "layer_reorder": "reorder_layers",
    "reorder_layers": "reorder_layers",
    "layer_view_all": "view_all",
    "view_all": "view_all",
    "layer_set_look": "set_layer_look",
    "set_layer_look": "set_layer_look",
}


def _apply_replay_event(
    layers: list[dict[str, Any]],
    items: list[dict[str, Any]],
    ev: dict[str, Any],
    custom_events: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    assert _LAYER_ALGEBRA is not None
    etype = str(ev.get("event_type") or "").strip().lower()
    actor_id = str(ev.get("actor_id") or "actor:unknown")
    payload = copy.deepcopy(ev.get("payload") or {})
    ts_s = float(ev.get("ts_ms", 0)) / 1000.0

    if etype == "session_init":
        init_layers = [_LAYER_ALGEBRA.LayerNode.from_dict(l).to_dict() for l in (payload.get("layers") or [])]
        init_items = [copy.deepcopy(it) for it in (payload.get("items") or [])]
        return init_layers, init_items

    if etype == "layer_create":
        lid = str(payload.get("layer_id") or payload.get("id") or f"layer:{actor_id}")
        space_id = str(payload.get("space_id") or "default")
        defs = _LAYER_ALGEBRA.layer_defaults()
        existing = next((l for l in layers if l["id"] == lid), None)
        if existing is None:
            node = _LAYER_ALGEBRA.LayerNode(
                id=lid,
                space_id=space_id,
                title=str(payload.get("title") or lid),
                parent_id=payload.get("parent_id"),
                visible=bool(payload.get("visible", defs["visible"])),
                opacity=float(payload.get("opacity", defs["opacity"])),
                blend_mode=str(payload.get("blend_mode", defs["blend_mode"])),
                locked=bool(payload.get("locked", defs["locked"])),
                selected=bool(payload.get("selected", defs["selected"])),
                order=int(payload.get("order", len(layers))),
                look_ref=payload.get("look_ref", defs["look_ref"]),
                actor_id=payload.get("actor_id", actor_id),
                made_by=payload.get("made_by", actor_id),
                is_group=bool(payload.get("is_group", False)),
                solo=bool(payload.get("solo", False)),
                metadata=dict(payload.get("metadata") or {}),
            ).to_dict()
            layers.append(node)
        return layers, items

    if etype == "layer_set_visible":
        lid = str(payload.get("layer_id") or "")
        vis = bool(payload.get("visible", True))
        for l in layers:
            if l["id"] == lid:
                l["visible"] = vis
        for it in items:
            if it.get("layer_id") == lid and not it.get("deleted"):
                it["hidden"] = not vis
        return layers, items

    if etype == "layer_set_solo":
        lid = str(payload.get("layer_id") or "")
        solo = bool(payload.get("solo", True))
        target = next((l for l in layers if l["id"] == lid), None)
        if target is not None:
            sid = target.get("space_id", "")
            for l in layers:
                if l.get("space_id", "") != sid or l.get("archived"):
                    continue
                if solo:
                    l["solo"] = l["id"] == lid
                    l["visible"] = l["id"] == lid
                else:
                    l["solo"] = False
                    l["visible"] = True
        return layers, items

    if etype == "layer_set_locked":
        lid = str(payload.get("layer_id") or "")
        for l in layers:
            if l["id"] == lid:
                l["locked"] = bool(payload.get("locked", False))
        return layers, items

    if etype == "layer_set_blend_mode":
        lid = str(payload.get("layer_id") or "")
        bm = str(payload.get("blend_mode") or "normal").strip() or "normal"
        for l in layers:
            if l["id"] == lid:
                l["blend_mode"] = bm
        return layers, items

    if etype in _ALGEBRA_EVENT_MAP:
        alg_op = _ALGEBRA_EVENT_MAP[etype]
        req = {
            "op": alg_op,
            "layers": layers,
            "items": items,
            "now": ts_s,
            **payload,
        }
        res = _LAYER_ALGEBRA.run_layer_algebra(req)
        return list(res["layers"]), list(res["items"])

    if etype in ("stroke_add", "stroke", "item_place", "item_add"):
        is_stroke = etype in ("stroke_add", "stroke")
        item_id = str(payload.get("item_id") or payload.get("id") or f"item:{ev['seq']}")
        space_id = str(payload.get("space_id") or "default")
        layer_id = str(payload.get("layer_id") or "layer:default")
        _ensure_replay_layer(layers, layer_id, space_id=space_id, actor_id=actor_id)
        item_payload = copy.deepcopy(payload.get("payload") if isinstance(payload.get("payload"), dict) else {})
        for extra_k in ("points", "color", "width", "height", "x", "y", "stroke_width", "text", "url", "opacity"):
            if extra_k in payload and extra_k not in item_payload:
                item_payload[extra_k] = copy.deepcopy(payload[extra_k])
        record = {
            "item_id": item_id,
            "space_id": space_id,
            "layer_id": layer_id,
            "actor_id": str(payload.get("actor_id") or actor_id),
            "actor_kind": str(payload.get("actor_kind") or "actor"),
            "made_by": str(payload.get("made_by") or actor_id),
            "kind": "stroke" if is_stroke else str(payload.get("kind") or "item"),
            "payload": item_payload,
            "hidden": bool(payload.get("hidden", False)),
            "deleted": False,
            "version": int(payload.get("version", 1)),
            "updated_at": ts_s,
        }
        for pos_k in ("x", "y", "width", "height"):
            if pos_k in payload:
                record[pos_k] = payload[pos_k]
        idx = next((i for i, it in enumerate(items) if it.get("item_id") == item_id), None)
        if idx is not None:
            items[idx] = record
        else:
            items.append(record)
        return layers, items

    if etype == "item_move":
        item_id = str(payload.get("item_id") or payload.get("id") or "")
        for it in items:
            if it.get("item_id") == item_id and not it.get("deleted"):
                if "x" in payload:
                    it["x"] = payload["x"]
                    it.setdefault("payload", {})["x"] = payload["x"]
                if "y" in payload:
                    it["y"] = payload["y"]
                    it.setdefault("payload", {})["y"] = payload["y"]
                if "layer_id" in payload and payload["layer_id"]:
                    new_lid = str(payload["layer_id"])
                    _ensure_replay_layer(layers, new_lid, space_id=str(it.get("space_id") or "default"), actor_id=actor_id)
                    it["layer_id"] = new_lid
                it["version"] = int(it.get("version", 1)) + 1
                it["updated_at"] = ts_s
        return layers, items

    if etype == "item_resize":
        item_id = str(payload.get("item_id") or payload.get("id") or "")
        for it in items:
            if it.get("item_id") == item_id and not it.get("deleted"):
                for k in ("width", "height", "x", "y"):
                    if k in payload:
                        it[k] = payload[k]
                        it.setdefault("payload", {})[k] = payload[k]
                it["version"] = int(it.get("version", 1)) + 1
                it["updated_at"] = ts_s
        return layers, items

    if etype in ("item_update", "stroke_update"):
        item_id = str(payload.get("item_id") or payload.get("id") or "")
        for it in items:
            if it.get("item_id") == item_id and not it.get("deleted"):
                patch = payload.get("payload") if isinstance(payload.get("payload"), dict) else {
                    k: v for k, v in payload.items() if k not in ("item_id", "id")
                }
                it.setdefault("payload", {}).update(copy.deepcopy(patch))
                for k in ("x", "y", "width", "height"):
                    if k in patch:
                        it[k] = patch[k]
                it["version"] = int(it.get("version", 1)) + 1
                it["updated_at"] = ts_s
        return layers, items

    if etype in ("item_remove", "item_delete", "stroke_remove", "stroke_erase"):
        item_id = str(payload.get("item_id") or payload.get("id") or "")
        for it in items:
            if it.get("item_id") == item_id:
                it["deleted"] = True
                it["version"] = int(it.get("version", 1)) + 1
                it["updated_at"] = ts_s
        return layers, items

    # Open event model: unknown event types are preserved without failing.
    custom_events.append(copy.deepcopy(ev))
    return layers, items


# ---------------------------------------------------------------------------
# Module-level Convenience Functions + Socket Dispatcher
# ---------------------------------------------------------------------------

_DEFAULT_STORE = SessionReplayStore(base_dir=None)


def _resolve_store(
    store: SessionReplayStore | None = None,
    base_dir: str | os.PathLike[str] | None = None,
) -> SessionReplayStore:
    if store is not None:
        return store
    if base_dir is not None:
        return SessionReplayStore(base_dir=base_dir)
    return _DEFAULT_STORE


def append_event(
    session_id: str,
    event_type: str,
    actor_id: str,
    payload: dict[str, Any],
    ts_ms: int | None = None,
    *,
    store: SessionReplayStore | None = None,
    base_dir: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    return _resolve_store(store, base_dir).append_event(
        session_id, event_type, actor_id, payload, ts_ms=ts_ms
    )


def save_session_snapshot(
    session_id: str,
    title: str,
    state_dict: dict[str, Any],
    *,
    saved_at_ms: int | None = None,
    store: SessionReplayStore | None = None,
    base_dir: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    return _resolve_store(store, base_dir).save_session_snapshot(
        session_id, title, state_dict, saved_at_ms=saved_at_ms
    )


def list_saved_sessions(
    limit: int = 50,
    *,
    store: SessionReplayStore | None = None,
    base_dir: str | os.PathLike[str] | None = None,
) -> list[dict[str, Any]]:
    return _resolve_store(store, base_dir).list_saved_sessions(limit=limit)


def replay_session(
    session_id: str,
    at_ms: int | None = None,
    *,
    store: SessionReplayStore | None = None,
    base_dir: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    return _resolve_store(store, base_dir).replay_session(session_id, at_ms=at_ms)


SESSION_OPS = frozenset({"session_save", "session_list", "session_replay"})


def dispatch_session_op(
    store: SessionReplayStore,
    op: str,
    req: dict[str, Any],
    *,
    space_store: Any | None = None,
) -> dict[str, Any]:
    """Dispatch `session_save`, `session_list`, or `session_replay` onto `SessionReplayStore`."""
    if op == "session_save":
        session_id = req.get("session_id")
        if not session_id:
            raise ValueError("session_save requires session_id")
        for ev in req.get("events") or []:
            if isinstance(ev, dict):
                store.append_event(
                    session_id,
                    ev["event_type"],
                    ev.get("actor_id") or req.get("actor_id") or "actor:local",
                    ev.get("payload") or {},
                    ts_ms=ev.get("ts_ms"),
                )
        state = req.get("state_dict") if req.get("state_dict") is not None else req.get("state")
        if state is None:
            state = space_store.snapshot_state(req.get("space_id")) if space_store is not None else {}
        snap = store.save_session_snapshot(
            session_id,
            req.get("title") or session_id,
            state,
            saved_at_ms=req.get("saved_at_ms"),
        )
        return {"ok": True, "snapshot": snap}

    if op == "session_list":
        sessions = store.list_saved_sessions(limit=int(req.get("limit", 50)))
        return {"ok": True, "sessions": sessions, "count": len(sessions)}

    if op == "session_replay":
        session_id = req.get("session_id")
        if not session_id:
            raise ValueError("session_replay requires session_id")
        return store.replay_session(session_id, at_ms=req.get("at_ms"))

    raise ValueError(f"unknown session op: {op!r}")


__all__ = [
    "SESSION_OPS",
    "SessionReplayStore",
    "append_event",
    "dispatch_session_op",
    "list_saved_sessions",
    "replay_session",
    "save_session_snapshot",
]
