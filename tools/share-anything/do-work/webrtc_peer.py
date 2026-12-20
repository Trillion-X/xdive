#!/usr/bin/env python3
"""Remote WebRTC Peer Tile State & Signaling Glue for tools/share-anything (Phase S3).

Provides:
1. Unified `SurfaceTile` contract shared identically across local actors
   (`virtual_display`, `desktop_independent_window`, `activity_canvas`) and
   remote WebRTC peers (`webrtc_peer`) — zero human-vs-AI or local-vs-remote
   structural splits (`made_by` / `actor_id` is a recorded fact).
2. `SurfaceTileRegistry`: unified multi-tile state holder with deterministic
   non-overlapping Spatial Canvas coordinates (`spatial_x`, `spatial_y`,
   `spatial_width`, `spatial_height`, `z_index`).
3. `WebRTCPeerTileSession`: signaling & remote-frame client bridging
   `signal_server.mjs` (`/join`, `/snapshot`, `/offer`, `/answer`, `/ice`,
   `/frames/:surfaceId`, `/input`, `/events`) with injectable HTTP transport
   for 100% deterministic unit & integration testing.

Zero external dependencies (Python standard library + sibling `capture_bridge` / `surface_coords`).
"""

from __future__ import annotations

import base64
import json
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

try:
    from . import capture_bridge, surface_coords
except ImportError:
    import capture_bridge  # type: ignore[no-redef]
    import surface_coords  # type: ignore[no-redef]


VALID_SIGNALING_STATES = frozenset(
    {
        "idle",
        "joining",
        "offering",
        "answering",
        "ice_gathering",
        "connected",
        "reconnecting",
        "closed",
        "failed",
    }
)

VALID_TILE_STATUSES = frozenset(
    {
        "dormant",
        "connecting",
        "waiting_for_first_frame",
        "streaming",
        "reconnecting",
        "disconnected",
        "no_attached_surface",
    }
)


@dataclass(slots=True)
class SurfaceTile:
    """Unified live surface tile contract across local actors, AI agents, and remote WebRTC peers."""

    tile_id: str
    actor_id: str
    actor_name: str
    actor_kind: str = "person"
    made_by: str = ""
    provider_id: str = "desktop_independent_window"
    locality: str = "local"
    title: str = ""
    computer_id: str = "local-mac"
    room_id: str | None = None
    surface_id: str | None = None
    status: str = "waiting_for_first_frame"
    width: int = 1280
    height: int = 800
    fps: float = 0.0
    acl_mode: str = "view"
    supports_input_routing: bool = False
    isolates_user_desktop: bool = False
    frame_seq: int = 0
    frame_url: str | None = None
    last_frame_at_ms: float | None = None
    spatial_x: float = 0.0
    spatial_y: float = 0.0
    spatial_width: float = 420.0
    spatial_height: float = 280.0
    z_index: int = 0
    bounds: dict[str, Any] = field(default_factory=dict)

    def __post_init__(self) -> None:
        if not self.made_by:
            self.made_by = self.actor_id
        if not self.title:
            self.title = self.actor_name or self.actor_id

    @property
    def is_remote_webrtc(self) -> bool:
        return self.provider_id == "webrtc_peer" or self.locality == "remote"

    def to_dict(self) -> dict[str, Any]:
        return {
            "tile_id": self.tile_id,
            "actor_id": self.actor_id,
            "actor_name": self.actor_name,
            "actor_kind": self.actor_kind,
            "made_by": self.made_by,
            "provider_id": self.provider_id,
            "locality": self.locality,
            "title": self.title,
            "computer_id": self.computer_id,
            "room_id": self.room_id,
            "surface_id": self.surface_id,
            "status": self.status,
            "width": self.width,
            "height": self.height,
            "fps": self.fps,
            "acl_mode": self.acl_mode,
            "supports_input_routing": self.supports_input_routing,
            "isolates_user_desktop": self.isolates_user_desktop,
            "frame_seq": self.frame_seq,
            "frame_url": self.frame_url,
            "last_frame_at_ms": self.last_frame_at_ms,
            "spatial": {
                "x": self.spatial_x,
                "y": self.spatial_y,
                "width": self.spatial_width,
                "height": self.spatial_height,
                "z_index": self.z_index,
            },
            "bounds": dict(self.bounds),
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "SurfaceTile":
        spatial = data.get("spatial") or {}
        return cls(
            tile_id=str(data["tile_id"]),
            actor_id=str(data["actor_id"]),
            actor_name=str(data.get("actor_name") or data["actor_id"]),
            actor_kind=str(data.get("actor_kind") or "person"),
            made_by=str(data.get("made_by") or data["actor_id"]),
            provider_id=str(data.get("provider_id") or "desktop_independent_window"),
            locality=str(data.get("locality") or "local"),
            title=str(data.get("title") or data.get("actor_name") or data["actor_id"]),
            computer_id=str(data.get("computer_id") or "local-mac"),
            room_id=str(data["room_id"]) if data.get("room_id") else None,
            surface_id=str(data["surface_id"]) if data.get("surface_id") else None,
            status=str(data.get("status") or "waiting_for_first_frame"),
            width=int(data.get("width", 1280)),
            height=int(data.get("height", 800)),
            fps=float(data.get("fps", 0.0)),
            acl_mode=str(data.get("acl_mode") or "view"),
            supports_input_routing=bool(data.get("supports_input_routing", False)),
            isolates_user_desktop=bool(data.get("isolates_user_desktop", False)),
            frame_seq=int(data.get("frame_seq", 0)),
            frame_url=str(data["frame_url"]) if data.get("frame_url") else None,
            last_frame_at_ms=float(data["last_frame_at_ms"]) if data.get("last_frame_at_ms") is not None else None,
            spatial_x=float(spatial.get("x", data.get("spatial_x", 0.0))),
            spatial_y=float(spatial.get("y", data.get("spatial_y", 0.0))),
            spatial_width=float(spatial.get("width", data.get("spatial_width", 420.0))),
            spatial_height=float(spatial.get("height", data.get("spatial_height", 280.0))),
            z_index=int(spatial.get("z_index", data.get("z_index", 0))),
            bounds=dict(data.get("bounds") or {}),
        )

    @classmethod
    def from_local_surface(
        cls,
        *,
        actor_id: str,
        actor_name: str,
        actor_kind: str = "person",
        provider_id: str = "virtual_display",
        title: str | None = None,
        surface_id: str | None = None,
        width: int = 1280,
        height: int = 800,
        fps: float = 30.0,
        status: str = "streaming",
        acl_mode: str = "control",
        bounds: dict[str, Any] | None = None,
    ) -> "SurfaceTile":
        sid = surface_id or f"local:{actor_id}"
        return cls(
            tile_id=f"tile:{sid}",
            actor_id=actor_id,
            actor_name=actor_name,
            actor_kind=actor_kind,
            made_by=actor_id,
            provider_id=provider_id,
            locality="local",
            title=title or actor_name,
            computer_id="local-mac",
            room_id=None,
            surface_id=sid,
            status=status,
            width=width,
            height=height,
            fps=fps,
            acl_mode=acl_mode,
            supports_input_routing=provider_id in ("virtual_display", "desktop_independent_window"),
            isolates_user_desktop=provider_id == "virtual_display",
            bounds=dict(bounds or {"origin_x": 0.0, "origin_y": 0.0, "width_pt": width, "height_pt": height, "backing_scale": 1.0, "stream_w": width, "stream_h": height}),
        )

    @classmethod
    def from_remote_surface(
        cls,
        surface: dict[str, Any],
        *,
        room_id: str,
        signal_url: str | None = None,
        token: str | None = None,
    ) -> "SurfaceTile":
        sid = str(surface["surface_id"])
        owner = str(surface.get("owner_actor") or "remote-peer")
        frame_seq = int(surface.get("frame_seq") or 0)
        frame_url: str | None = None
        if signal_url:
            base = signal_url.rstrip("/")
            q = f"?token={urllib.parse.quote(token)}" if token else ""
            frame_url = f"{base}/rooms/{urllib.parse.quote(room_id)}/frames/{urllib.parse.quote(sid)}{q}"
        return cls(
            tile_id=f"tile:{room_id}:{sid}",
            actor_id=owner,
            actor_name=str(surface.get("owner_name") or owner),
            actor_kind=str(surface.get("owner_actor_kind") or "person"),
            made_by=owner,
            provider_id="webrtc_peer",
            locality="remote",
            title=str(surface.get("title") or sid),
            computer_id=str(surface.get("computer_id") or "remote-computer"),
            room_id=room_id,
            surface_id=sid,
            status="streaming" if frame_seq > 0 else "waiting_for_first_frame",
            width=int(surface.get("width") or 1280),
            height=int(surface.get("height") or 800),
            fps=float(surface.get("fps") or 30.0),
            acl_mode=str(surface.get("acl_mode") or "view"),
            supports_input_routing=str(surface.get("acl_mode") or "view") == "control",
            isolates_user_desktop=True,
            frame_seq=frame_seq,
            frame_url=frame_url,
            last_frame_at_ms=float(surface["last_frame_at"]) if surface.get("last_frame_at") is not None else None,
            bounds=dict(surface.get("bounds") or {}),
        )


class SurfaceTileRegistry:
    """Unified multi-tile registry holding local AND remote WebRTC surfaces with spatial coordinates."""

    def __init__(self, *, default_tile_width: float = 420.0, default_tile_height: float = 280.0, spacing: float = 24.0) -> None:
        self.default_tile_width = default_tile_width
        self.default_tile_height = default_tile_height
        self.spacing = spacing
        self._tiles: dict[str, SurfaceTile] = {}
        self._next_z: int = 1

    def upsert(self, tile: SurfaceTile, *, preserve_spatial: bool = True) -> SurfaceTile:
        existing = self._tiles.get(tile.tile_id)
        if existing is not None and preserve_spatial:
            tile.spatial_x = existing.spatial_x
            tile.spatial_y = existing.spatial_y
            tile.spatial_width = existing.spatial_width
            tile.spatial_height = existing.spatial_height
            tile.z_index = existing.z_index
        elif existing is None:
            idx = len(self._tiles)
            cols = 3
            col = idx % cols
            row = idx // cols
            if tile.spatial_x == 0.0 and tile.spatial_y == 0.0 and idx > 0:
                tile.spatial_x = col * (self.default_tile_width + self.spacing)
                tile.spatial_y = row * (self.default_tile_height + self.spacing)
            if tile.z_index == 0:
                tile.z_index = self._next_z
                self._next_z += 1
        self._tiles[tile.tile_id] = tile
        return tile

    def remove(self, tile_id: str) -> bool:
        return self._tiles.pop(tile_id, None) is not None

    def get(self, tile_id: str) -> SurfaceTile | None:
        return self._tiles.get(tile_id)

    def find_by_surface(self, surface_id: str, *, room_id: str | None = None) -> SurfaceTile | None:
        for tile in self._tiles.values():
            if tile.surface_id == surface_id and (room_id is None or tile.room_id == room_id):
                return tile
        return None

    def list_tiles(self) -> list[SurfaceTile]:
        return sorted(self._tiles.values(), key=lambda t: (t.z_index, t.tile_id))

    def tiles_for_actor(self, actor_id: str) -> list[SurfaceTile]:
        return [t for t in self.list_tiles() if t.actor_id == actor_id]

    def move_tile(self, tile_id: str, *, x: float, y: float) -> SurfaceTile:
        tile = self._tiles[tile_id]
        tile.spatial_x = float(x)
        tile.spatial_y = float(y)
        tile.z_index = self._next_z
        self._next_z += 1
        return tile

    def to_snapshot_payload(self) -> dict[str, Any]:
        tiles = self.list_tiles()
        return {
            "count": len(tiles),
            "local_count": sum(1 for t in tiles if not t.is_remote_webrtc),
            "remote_count": sum(1 for t in tiles if t.is_remote_webrtc),
            "tiles": [t.to_dict() for t in tiles],
        }


def _default_http_bytes(url: str, *, token: str | None = None) -> tuple[bytes, dict[str, str]]:
    headers = {"accept": "*/*"}
    if token:
        headers["authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=10.0) as resp:
        data = resp.read()
        resp_headers = {k.lower(): v for k, v in resp.headers.items()}
        return data, resp_headers


class WebRTCPeerTileSession:
    """Manages WebRTC signaling state + remote frame binding for one room, populating `SurfaceTileRegistry`."""

    def __init__(
        self,
        *,
        signal_url: str,
        room_id: str,
        token: str,
        local_actor_id: str,
        registry: SurfaceTileRegistry | None = None,
        http_json_fn: Callable[..., dict[str, Any]] | None = None,
        http_bytes_fn: Callable[..., tuple[bytes, dict[str, str]]] | None = None,
    ) -> None:
        self.signal_url = str(signal_url).rstrip("/")
        self.room_id = str(room_id).strip()
        self.token = str(token).strip()
        self.local_actor_id = str(local_actor_id).strip()
        self.registry = registry if registry is not None else SurfaceTileRegistry()
        self._http_json = http_json_fn if http_json_fn is not None else capture_bridge.http_json
        self._http_bytes = http_bytes_fn if http_bytes_fn is not None else _default_http_bytes

        self.signaling_state: str = "idle"
        self.transport_policy: dict[str, Any] = {}
        self.peers: dict[str, dict[str, Any]] = {}
        self.offers: list[dict[str, Any]] = []
        self.answers: list[dict[str, Any]] = []
        self.ice_candidates: list[dict[str, Any]] = []
        self.latest_frames: dict[str, bytes] = {}
        self.received_inputs: list[dict[str, Any]] = []

    def _room_endpoint(self, suffix: str) -> str:
        return f"{self.signal_url}/rooms/{urllib.parse.quote(self.room_id)}/{suffix.lstrip('/')}"

    def _sync_snapshot(self, snapshot: dict[str, Any]) -> list[SurfaceTile]:
        if isinstance(snapshot.get("transport"), dict):
            self.transport_policy = dict(snapshot["transport"])
        for peer in snapshot.get("peers") or []:
            pid = str(peer.get("actor_id") or "").strip()
            if pid:
                self.peers[pid] = dict(peer)
        synced: list[SurfaceTile] = []
        active_ids: set[str] = set()
        for surf in snapshot.get("surfaces") or []:
            tile = SurfaceTile.from_remote_surface(
                surf,
                room_id=self.room_id,
                signal_url=self.signal_url,
                token=self.token,
            )
            self.registry.upsert(tile)
            synced.append(tile)
            active_ids.add(tile.tile_id)
        for existing in list(self.registry.list_tiles()):
            if existing.room_id == self.room_id and existing.tile_id not in active_ids:
                self.registry.remove(existing.tile_id)
        return synced

    def join(self) -> dict[str, Any]:
        self.signaling_state = "joining"
        res = self._http_json(self._room_endpoint("join"), method="POST", token=self.token, payload={})
        snapshot = res.get("snapshot") or {}
        tiles = self._sync_snapshot(snapshot)
        self.signaling_state = "connected" if tiles else "ice_gathering"
        return {
            "ok": bool(res.get("ok", True)),
            "peer": res.get("peer"),
            "signaling_state": self.signaling_state,
            "tiles": [t.to_dict() for t in tiles],
            "transport": self.transport_policy,
        }

    def refresh_snapshot(self) -> list[SurfaceTile]:
        res = self._http_json(self._room_endpoint("snapshot"), method="GET", token=self.token)
        return self._sync_snapshot(res.get("snapshot") or {})

    def send_offer(self, *, sdp: str, surface_id: str | None = None, to_actor: str | None = None) -> dict[str, Any]:
        self.signaling_state = "offering"
        payload: dict[str, Any] = {"sdp": sdp}
        if surface_id:
            payload["surface_id"] = surface_id
        if to_actor:
            payload["to_actor"] = to_actor
        res = self._http_json(self._room_endpoint("offer"), method="POST", token=self.token, payload=payload)
        self.offers.append({"direction": "outbound", **payload})
        return res

    def send_answer(self, *, sdp: str, surface_id: str | None = None, to_actor: str | None = None) -> dict[str, Any]:
        self.signaling_state = "answering"
        payload: dict[str, Any] = {"sdp": sdp}
        if surface_id:
            payload["surface_id"] = surface_id
        if to_actor:
            payload["to_actor"] = to_actor
        res = self._http_json(self._room_endpoint("answer"), method="POST", token=self.token, payload=payload)
        self.answers.append({"direction": "outbound", **payload})
        self.signaling_state = "connected"
        return res

    def send_ice_candidate(
        self,
        *,
        candidate: dict[str, Any] | str,
        surface_id: str | None = None,
        to_actor: str | None = None,
    ) -> dict[str, Any]:
        if self.signaling_state in ("joining", "offering", "answering"):
            self.signaling_state = "ice_gathering"
        payload: dict[str, Any] = {"candidate": candidate}
        if surface_id:
            payload["surface_id"] = surface_id
        if to_actor:
            payload["to_actor"] = to_actor
        res = self._http_json(self._room_endpoint("ice"), method="POST", token=self.token, payload=payload)
        self.ice_candidates.append({"direction": "outbound", **payload})
        return res

    def upload_frame(
        self,
        surface_id: str,
        image_bytes: bytes,
        *,
        content_type: str = "image/jpeg",
    ) -> dict[str, Any]:
        payload = {
            "content_type": content_type,
            "data_b64": base64.b64encode(image_bytes).decode("ascii"),
        }
        res = self._http_json(
            self._room_endpoint(f"frames/{urllib.parse.quote(surface_id)}"),
            method="POST",
            token=self.token,
            payload=payload,
        )
        tile = self.registry.find_by_surface(surface_id, room_id=self.room_id)
        if tile is not None:
            tile.frame_seq = int(res.get("seq", tile.frame_seq + 1))
            tile.last_frame_at_ms = float(res.get("updated_at", time.time() * 1000.0))
            tile.status = "streaming"
        self.latest_frames[surface_id] = image_bytes
        return res

    def fetch_latest_frame(self, surface_id: str) -> dict[str, Any]:
        url = self._room_endpoint(f"frames/{urllib.parse.quote(surface_id)}")
        raw_bytes, headers = self._http_bytes(url, token=self.token)
        seq = int(headers.get("x-surface-seq") or 1)
        self.latest_frames[surface_id] = raw_bytes
        tile = self.registry.find_by_surface(surface_id, room_id=self.room_id)
        if tile is not None:
            tile.frame_seq = seq
            tile.last_frame_at_ms = time.time() * 1000.0
            tile.status = "streaming"
        return {
            "surface_id": surface_id,
            "seq": seq,
            "content_type": headers.get("content-type", "image/jpeg"),
            "byte_length": len(raw_bytes),
            "bytes": raw_bytes,
        }

    def send_input(self, surface_id: str, input_event: dict[str, Any]) -> dict[str, Any]:
        payload = {**input_event, "surface_id": surface_id}
        return self._http_json(self._room_endpoint("input"), method="POST", token=self.token, payload=payload)

    def handle_signal_event(self, event_name: str, data: dict[str, Any]) -> dict[str, Any]:
        if event_name == "room.snapshot":
            tiles = self._sync_snapshot(data)
            return {"handled": event_name, "tile_count": len(tiles)}
        if event_name == "surface.published" and isinstance(data.get("surface"), dict):
            tile = SurfaceTile.from_remote_surface(
                data["surface"],
                room_id=self.room_id,
                signal_url=self.signal_url,
                token=self.token,
            )
            self.registry.upsert(tile)
            return {"handled": event_name, "tile_id": tile.tile_id}
        if event_name == "surface.removed":
            sid = str(data.get("surface_id") or "")
            tile = self.registry.find_by_surface(sid, room_id=self.room_id)
            removed = self.registry.remove(tile.tile_id) if tile is not None else False
            self.latest_frames.pop(sid, None)
            return {"handled": event_name, "removed": removed}
        if event_name == "peer.joined" and isinstance(data.get("peer"), dict):
            pid = str(data["peer"].get("actor_id") or "")
            if pid:
                self.peers[pid] = dict(data["peer"])
            return {"handled": event_name, "actor_id": pid}
        if event_name == "webrtc.offer":
            self.offers.append({"direction": "inbound", **data})
            self.signaling_state = "answering"
            return {"handled": event_name, "from_actor": data.get("from_actor")}
        if event_name == "webrtc.answer":
            self.answers.append({"direction": "inbound", **data})
            self.signaling_state = "connected"
            return {"handled": event_name, "from_actor": data.get("from_actor")}
        if event_name == "webrtc.ice":
            self.ice_candidates.append({"direction": "inbound", **data})
            return {"handled": event_name, "from_actor": data.get("from_actor")}
        if event_name == "frame.updated":
            sid = str(data.get("surface_id") or "")
            tile = self.registry.find_by_surface(sid, room_id=self.room_id)
            if tile is not None:
                tile.frame_seq = int(data.get("seq", tile.frame_seq + 1))
                tile.last_frame_at_ms = float(data.get("updated_at", time.time() * 1000.0))
                tile.status = "streaming"
            return {"handled": event_name, "surface_id": sid, "seq": data.get("seq")}
        if event_name == "acl.updated":
            actor_id = str(data.get("actor_id") or "")
            if data.get("revoked"):
                self.peers.pop(actor_id, None)
            elif actor_id in self.peers and data.get("acl_mode"):
                self.peers[actor_id]["acl_mode"] = data["acl_mode"]
            return {"handled": event_name, "actor_id": actor_id}
        if event_name == "input.event":
            self.received_inputs.append(dict(data))
            return {"handled": event_name, "surface_id": data.get("surface_id")}
        return {"handled": event_name, "ignored": True}

    def close(self) -> None:
        self.signaling_state = "closed"
        for tile in list(self.registry.list_tiles()):
            if tile.room_id == self.room_id:
                tile.status = "disconnected"


__all__ = [
    "SurfaceTile",
    "SurfaceTileRegistry",
    "VALID_SIGNALING_STATES",
    "VALID_TILE_STATUSES",
    "WebRTCPeerTileSession",
]
