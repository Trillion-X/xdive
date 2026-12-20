#!/usr/bin/env python3
"""Interactive Input Router for tools/share-anything (Phase S3).

Translates normalized tile click/drag/scroll/keyboard events `(u, v) in [0, 1]^2`
(or letterboxed viewer `(vx, vy)` coordinates) into target window, isolated
virtual display, or remote WebRTC surface input envelopes:

1. Fail-closed ACL: enforces both `capture_bridge.evaluate_acl(..., operation="control")`
   AND optional canonical `ShareAnythingStore` grants + active non-expired per-session
   host approval records. `view` and `draw` are strictly refused; expired or revoked
   approvals are strictly refused.
2. Universal actor symmetry: every actor (`actor:maya`, `actor:claude-99`,
   `actor:raccoon-42`, remote peer) is ONE kind of actor (`actor_id` / `made_by`)
   with zero human-vs-AI branches.
3. Zero host foreground focus stealing: every routed envelope explicitly sets
   `steals_focus = False` and `activates_target_app = False`, targeting:
   - `virtual_display`: isolated off-screen display coordinates (`delivery_mode = "virtual_display_isolated"`)
   - `desktop_independent_window`: background process/window posting (`delivery_mode = "background_window_pid"`,
     mirroring `EventPoster.PostTarget.process(pid)` + `windowUnderPointer` / `windowThatCanHandle`)
   - `webrtc_peer`: normalized `(u, v)` control payload over the reliable `xdive-control`
     channel (`delivery_mode = "remote_webrtc_channel"`)

Zero external dependencies (Python standard library + sibling `surface_coords` / `capture_bridge`).
"""

from __future__ import annotations

import math
import time
from dataclasses import dataclass, field
from typing import Any, Callable

try:
    from . import capture_bridge, surface_coords
except ImportError:
    import capture_bridge  # type: ignore[no-redef]
    import surface_coords  # type: ignore[no-redef]


VALID_INPUT_KINDS = frozenset(
    {
        "click",
        "double_click",
        "right_click",
        "mouse_down",
        "mouse_up",
        "mouse_move",
        "drag",
        "scroll",
        "key_down",
        "key_up",
        "key_tap",
        "text",
        "control_click",
        "control_key",
        "control_scroll",
    }
)

VALID_BUTTONS = frozenset({"left", "right", "middle"})
VALID_MODIFIERS = frozenset({"shift", "ctrl", "control", "opt", "option", "alt", "cmd", "command", "meta"})
VALID_SCROLL_UNITS = frozenset({"line", "pixel"})

_MODIFIER_CANON = {
    "shift": "shift",
    "ctrl": "ctrl",
    "control": "ctrl",
    "opt": "opt",
    "option": "opt",
    "alt": "opt",
    "cmd": "cmd",
    "command": "cmd",
    "meta": "cmd",
}


class InputRoutingAccessError(capture_bridge.BridgeAccessError):
    """Raised when fail-closed ACL or share-anything grant verification refuses input routing."""


@dataclass(slots=True)
class InputTarget:
    """Registered interactive input destination (virtual display, background window, or remote WebRTC peer)."""

    surface_id: str
    owner_actor: str
    provider_id: str
    bounds: surface_coords.SurfaceBounds
    acl_mode: str = "control"
    computer_id: str = "local-mac"
    title: str = ""
    display_id: int | None = None
    window_id: int | None = None
    pid: int | None = None
    room_id: str | None = None
    grant_address: str | None = None

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "InputTarget":
        surface_id = str(data.get("surface_id") or "").strip()
        if not surface_id:
            raise ValueError("InputTarget requires non-empty surface_id")
        owner_actor = str(data.get("owner_actor") or "host").strip() or "host"
        provider_id = str(data.get("provider_id") or data.get("kind") or "desktop_independent_window").strip()
        raw_bounds = data.get("bounds") or {
            "origin_x": data.get("origin_x", 0.0),
            "origin_y": data.get("origin_y", 0.0),
            "width_pt": data.get("width_pt", data.get("width", 1280)),
            "height_pt": data.get("height_pt", data.get("height", 800)),
            "backing_scale": data.get("backing_scale", 1.0),
            "stream_w": data.get("stream_w", data.get("width", 1280)),
            "stream_h": data.get("stream_h", data.get("height", 800)),
        }
        return cls(
            surface_id=surface_id,
            owner_actor=owner_actor,
            provider_id=provider_id,
            bounds=surface_coords.normalize_surface_bounds(raw_bounds),
            acl_mode=str(data.get("acl_mode") or "control").strip().lower(),
            computer_id=str(data.get("computer_id") or "local-mac").strip() or "local-mac",
            title=str(data.get("title") or surface_id),
            display_id=int(data["display_id"]) if data.get("display_id") is not None else None,
            window_id=int(data["window_id"]) if data.get("window_id") is not None else None,
            pid=int(data["pid"]) if data.get("pid") is not None else None,
            room_id=str(data["room_id"]).strip() if data.get("room_id") else None,
            grant_address=str(data["grant_address"]).strip() if data.get("grant_address") else None,
        )

    @property
    def delivery_mode(self) -> str:
        pid = self.provider_id.strip().lower()
        if pid in ("virtual_display", "virtual_desktop"):
            return "virtual_display_isolated"
        if pid in ("webrtc_peer", "remote_webrtc", "remote"):
            return "remote_webrtc_channel"
        return "background_window_pid"


class ControlApprovalRegistry:
    """Tracks explicit, time-bounded, instantaneously revocable per-session host control approvals."""

    def __init__(self, *, default_ttl_seconds: int = 900) -> None:
        self.default_ttl_seconds = max(1, int(default_ttl_seconds))
        self._records: dict[tuple[str, str | None], dict[str, Any]] = {}

    def approve(
        self,
        actor_id: str,
        *,
        approved_by: str,
        surface_id: str | None = None,
        ttl_seconds: int | None = None,
        now_ms: float | None = None,
    ) -> dict[str, Any]:
        actor = str(actor_id or "").strip()
        approver = str(approved_by or "").strip()
        if not actor:
            raise ValueError("approve requires non-empty actor_id")
        if not approver:
            raise ValueError("approve requires non-empty approved_by")
        ttl = self.default_ttl_seconds if ttl_seconds is None else int(ttl_seconds)
        if ttl <= 0:
            raise ValueError(f"ttl_seconds must be positive, got {ttl}")
        now = time.time() * 1000.0 if now_ms is None else float(now_ms)
        sid = str(surface_id).strip() if surface_id else None
        record = {
            "actor_id": actor,
            "approved_by": approver,
            "surface_id": sid,
            "approved_at": now,
            "expires_at": now + ttl * 1000.0,
            "revoked": False,
        }
        self._records[(actor, sid)] = record
        return dict(record)

    def revoke(self, actor_id: str, *, surface_id: str | None = None) -> bool:
        actor = str(actor_id or "").strip()
        sid = str(surface_id).strip() if surface_id else None
        removed = False
        if sid is None:
            for key, rec in list(self._records.items()):
                if key[0] == actor:
                    rec["revoked"] = True
                    self._records.pop(key, None)
                    removed = True
            return removed
        rec = self._records.pop((actor, sid), None)
        if rec is not None:
            rec["revoked"] = True
            return True
        return False

    def active_for(
        self,
        actor_id: str,
        *,
        surface_id: str | None = None,
        now_ms: float | None = None,
    ) -> dict[str, Any] | None:
        actor = str(actor_id or "").strip()
        sid = str(surface_id).strip() if surface_id else None
        now = time.time() * 1000.0 if now_ms is None else float(now_ms)
        for key in ((actor, sid), (actor, None)):
            rec = self._records.get(key)
            if rec is None:
                continue
            if rec.get("revoked") is True:
                continue
            if now <= float(rec.get("expires_at", 0.0)):
                return dict(rec)
        return None


@dataclass
class RecordingInputDispatcher:
    """Deterministic in-memory input dispatcher for unit/integration tests (zero OS side effects)."""

    envelopes: list[dict[str, Any]] = field(default_factory=list)

    def __call__(self, envelope: dict[str, Any]) -> dict[str, Any]:
        self.envelopes.append(envelope)
        return {
            "ok": True,
            "dispatched": True,
            "index": len(self.envelopes) - 1,
            "delivery_mode": envelope["delivery_mode"],
            "steals_focus": envelope["steals_focus"],
            "event_count": len(envelope.get("events") or []),
        }


def _normalize_modifiers(raw: Any) -> list[str]:
    if raw is None:
        return []
    if not isinstance(raw, (list, tuple, set)):
        raise ValueError("modifiers must be a list of strings")
    out: list[str] = []
    for item in raw:
        key = str(item or "").strip().lower()
        if not key:
            continue
        if key not in VALID_MODIFIERS:
            raise ValueError(f"unsupported modifier: {item!r}")
        canon = _MODIFIER_CANON[key]
        if canon not in out:
            out.append(canon)
    return out


def _assert_finite_number(val: Any, name: str) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
        raise ValueError(f"{name} must be a finite number, got {val!r}")
    return float(val)


class InteractiveInputRouter:
    """Translates normalized tile pointer/scroll/keyboard events into ACL-checked non-focus-stealing input plans."""

    def __init__(
        self,
        *,
        grant_store: Any | None = None,
        approvals: ControlApprovalRegistry | None = None,
        dispatcher: Callable[[dict[str, Any]], dict[str, Any]] | None = None,
    ) -> None:
        self.grant_store = grant_store
        self.approvals = approvals if approvals is not None else ControlApprovalRegistry()
        self.dispatcher = dispatcher
        self.targets: dict[str, InputTarget] = {}

    def register_target(self, target: InputTarget | dict[str, Any]) -> InputTarget:
        rec = target if isinstance(target, InputTarget) else InputTarget.from_dict(target)
        self.targets[rec.surface_id] = rec
        return rec

    def unregister_target(self, surface_id: str) -> bool:
        return self.targets.pop(str(surface_id), None) is not None

    def get_target(self, surface_id: str) -> InputTarget | None:
        return self.targets.get(str(surface_id))

    def _check_grant_store(self, target: InputTarget, actor_id: str, *, now_iso: str | None = None) -> None:
        if self.grant_store is None or not target.grant_address:
            return
        access = self.grant_store.access(grant=target.grant_address, now=now_iso)
        if access.get("state") != "open":
            raise InputRoutingAccessError(
                f"share-anything grant {target.grant_address!r} is not open (state={access.get('state')!r})",
                "GRANT_NOT_OPEN",
            )
        principals = {str(p.get("principal") or "") for p in (access.get("people") or [])}
        if actor_id not in principals:
            raise InputRoutingAccessError(
                f"actor {actor_id!r} does not hold an active share-anything grant on {target.grant_address!r}",
                "GRANT_ACTOR_MISSING",
            )
        caps = (access.get("actor_capabilities") or {}).get(actor_id) or []
        if "control" not in caps:
            raise InputRoutingAccessError(
                f"actor {actor_id!r} lacks 'control' capability on {target.grant_address!r} (has {caps!r})",
                "GRANT_CONTROL_CAPABILITY_MISSING",
            )

    def _resolve_point(
        self,
        event: dict[str, Any],
        target: InputTarget,
        *,
        u_key: str = "u",
        v_key: str = "v",
        reject_outside_video: bool = True,
    ) -> dict[str, Any]:
        viewer_rect = event.get("viewer_rect")
        if viewer_rect is not None and "vx" in event and "vy" in event and u_key == "u":
            mapped = surface_coords.viewer_to_host(
                event["vx"],
                event["vy"],
                viewer_rect,
                target.bounds,
                clamp=False,
            )
            if reject_outside_video and not mapped["inside_video"]:
                raise ValueError("viewer pointer landed outside contained surface video area (letterbox/pillarbox)")
            return {
                "u": mapped["u"],
                "v": mapped["v"],
                "screen_x": mapped["screen_x"],
                "screen_y": mapped["screen_y"],
                "local_x": mapped["local_x"],
                "local_y": mapped["local_y"],
                "pixel_x": mapped["pixel_x"],
                "pixel_y": mapped["pixel_y"],
                "stream_x": mapped["stream_x"],
                "stream_y": mapped["stream_y"],
                "inside_video": mapped["inside_video"],
            }
        if u_key not in event or v_key not in event:
            raise ValueError(f"pointer event requires normalized ({u_key}, {v_key}) coordinates")
        u = _assert_finite_number(event[u_key], u_key)
        v = _assert_finite_number(event[v_key], v_key)
        mapped = surface_coords.normalized_to_host(u, v, target.bounds, clamp=True)
        return {**mapped, "inside_video": 0.0 <= u <= 1.0 and 0.0 <= v <= 1.0}

    def route(
        self,
        event: dict[str, Any],
        *,
        peer_acl_mode: str = "control",
        is_owner: bool = False,
        control_approval: dict[str, Any] | None = None,
        now_ms: float | None = None,
        now_iso: str | None = None,
        reject_outside_video: bool = True,
        dispatch: bool = False,
    ) -> dict[str, Any]:
        if not isinstance(event, dict):
            raise TypeError("input event must be a dict")
        surface_id = str(event.get("surface_id") or "").strip()
        if surface_id not in self.targets:
            raise KeyError(f"unknown surface_id: {surface_id!r}")
        target = self.targets[surface_id]

        actor_id = str(event.get("actor_id") or event.get("made_by") or "").strip()
        if not actor_id:
            raise ValueError("input event requires non-empty actor_id")
        actor_kind = str(event.get("actor_kind") or "person").strip() or "person"

        raw_kind = str(event.get("kind") or "").strip().lower()
        if raw_kind not in VALID_INPUT_KINDS:
            raise ValueError(f"unsupported input event kind: {raw_kind!r}")
        kind = {
            "control_click": "click",
            "control_key": "key_tap",
            "control_scroll": "scroll",
        }.get(raw_kind, raw_kind)

        owner_flag = bool(is_owner or actor_id == target.owner_actor)
        if not owner_flag:
            self._check_grant_store(target, actor_id, now_iso=now_iso)

        resolved_approval = (
            control_approval
            if control_approval is not None
            else self.approvals.active_for(actor_id, surface_id=surface_id, now_ms=now_ms)
        )
        try:
            effective_acl = capture_bridge.evaluate_acl(
                actor_id=actor_id,
                peer_acl_mode=str(peer_acl_mode).strip().lower(),
                surface_acl_mode=target.acl_mode,
                operation="control",
                is_owner=owner_flag,
                control_approval=resolved_approval,
                now_ms=now_ms,
            )
        except capture_bridge.BridgeAccessError as exc:
            raise InputRoutingAccessError(str(exc), exc.code) from exc

        modifiers = _normalize_modifiers(event.get("modifiers"))
        button = str(event.get("button") or ("right" if kind == "right_click" else "left")).strip().lower()
        if button not in VALID_BUTTONS:
            raise ValueError(f"unsupported mouse button: {button!r}")

        mapped: dict[str, Any] | None = None
        events: list[dict[str, Any]] = []

        if kind in ("click", "double_click", "right_click"):
            pt = self._resolve_point(event, target, reject_outside_video=reject_outside_video)
            mapped = pt
            x = round(pt["screen_x"], 2)
            y = round(pt["screen_y"], 2)
            clicks = 2 if kind == "double_click" else int(event.get("click_count", 1))
            clicks = max(1, min(3, clicks))
            for click_state in range(1, clicks + 1):
                events.append(
                    {
                        "kind": "mouseDown",
                        "x": x,
                        "y": y,
                        "u": pt["u"],
                        "v": pt["v"],
                        "button": button,
                        "clickState": click_state,
                        "modifiers": modifiers,
                    }
                )
                events.append(
                    {
                        "kind": "mouseUp",
                        "x": x,
                        "y": y,
                        "u": pt["u"],
                        "v": pt["v"],
                        "button": button,
                        "clickState": click_state,
                        "modifiers": modifiers,
                    }
                )
        elif kind in ("mouse_down", "mouse_up", "mouse_move"):
            pt = self._resolve_point(event, target, reject_outside_video=reject_outside_video)
            mapped = pt
            os_kind = {"mouse_down": "mouseDown", "mouse_up": "mouseUp", "mouse_move": "mouseMove"}[kind]
            events.append(
                {
                    "kind": os_kind,
                    "x": round(pt["screen_x"], 2),
                    "y": round(pt["screen_y"], 2),
                    "u": pt["u"],
                    "v": pt["v"],
                    "button": button,
                    "clickState": int(event.get("click_count", 1)),
                    "modifiers": modifiers,
                }
            )
        elif kind == "drag":
            p1 = self._resolve_point(event, target, u_key="u1", v_key="v1", reject_outside_video=reject_outside_video)
            p2 = self._resolve_point(event, target, u_key="u2", v_key="v2", reject_outside_video=reject_outside_video)
            mapped = {"start": p1, "end": p2}
            x1, y1 = round(p1["screen_x"], 2), round(p1["screen_y"], 2)
            x2, y2 = round(p2["screen_x"], 2), round(p2["screen_y"], 2)
            events.extend(
                [
                    {"kind": "mouseDown", "x": x1, "y": y1, "u": p1["u"], "v": p1["v"], "button": button, "clickState": 1, "modifiers": modifiers},
                    {"kind": "mouseDrag", "x": x2, "y": y2, "u": p2["u"], "v": p2["v"], "button": button, "clickState": 1, "modifiers": modifiers},
                    {"kind": "mouseUp", "x": x2, "y": y2, "u": p2["u"], "v": p2["v"], "button": button, "clickState": 1, "modifiers": modifiers},
                ]
            )
        elif kind == "scroll":
            pt = self._resolve_point(event, target, reject_outside_video=reject_outside_video)
            mapped = pt
            dx = _assert_finite_number(event.get("dx", 0.0), "dx")
            dy = _assert_finite_number(event.get("dy", 0.0), "dy")
            units = str(event.get("units") or "line").strip().lower()
            if units not in VALID_SCROLL_UNITS:
                raise ValueError(f"unsupported scroll units: {units!r}")
            events.append(
                {
                    "kind": "scroll",
                    "x": round(pt["screen_x"], 2),
                    "y": round(pt["screen_y"], 2),
                    "u": pt["u"],
                    "v": pt["v"],
                    "dx": dx,
                    "dy": dy,
                    "units": units,
                    "modifiers": modifiers,
                }
            )
        elif kind in ("key_down", "key_up", "key_tap"):
            key = str(event.get("key") or "").strip()
            if not key:
                raise ValueError(f"{kind} requires non-empty key")
            if "u" in event and "v" in event:
                mapped = self._resolve_point(event, target, reject_outside_video=reject_outside_video)
            if kind in ("key_down", "key_tap"):
                events.append({"kind": "keyDown", "key": key, "modifiers": modifiers})
            if kind in ("key_up", "key_tap"):
                events.append({"kind": "keyUp", "key": key, "modifiers": modifiers})
        elif kind == "text":
            text = str(event.get("text") or "")
            if not text:
                raise ValueError("text input event requires non-empty text")
            if "u" in event and "v" in event:
                mapped = self._resolve_point(event, target, reject_outside_video=reject_outside_video)
            events.append({"kind": "unicode", "text": text, "modifiers": modifiers})

        delivery_mode = target.delivery_mode
        post_target: dict[str, Any]
        if delivery_mode == "virtual_display_isolated":
            post_target = {
                "kind": "virtual_display",
                "display_id": target.display_id,
                "computer_id": target.computer_id,
            }
        elif delivery_mode == "remote_webrtc_channel":
            post_target = {
                "kind": "remote_webrtc",
                "room_id": target.room_id,
                "surface_id": target.surface_id,
                "data_channel": "xdive-control",
                "computer_id": target.computer_id,
            }
        else:
            post_target = {
                "kind": "process",
                "pid": target.pid,
                "window_id": target.window_id,
                "computer_id": target.computer_id,
            }

        envelope: dict[str, Any] = {
            "op": "surface_input",
            "surface_id": surface_id,
            "provider_id": target.provider_id,
            "delivery_mode": delivery_mode,
            "steals_focus": False,
            "activates_target_app": False,
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "made_by": actor_id,
            "effective_acl": effective_acl,
            "kind": kind,
            "post_target": post_target,
            "mapped": mapped,
            "events": events,
            "ts": time.time() * 1000.0 if now_ms is None else float(now_ms),
        }

        if dispatch and self.dispatcher is not None:
            envelope["dispatch_receipt"] = self.dispatcher(envelope)

        return envelope


__all__ = [
    "ControlApprovalRegistry",
    "InputRoutingAccessError",
    "InputTarget",
    "InteractiveInputRouter",
    "RecordingInputDispatcher",
    "VALID_BUTTONS",
    "VALID_INPUT_KINDS",
    "VALID_MODIFIERS",
    "VALID_SCROLL_UNITS",
]
