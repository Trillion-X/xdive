"""Actor-agnostic cross-computer Locket DropEnvelope primitive.

Generic, blind, universal drop router for `tools/share-anything`:
- Zero product or host assumptions; channels are open DATA in `read-data/drop-channels.json`
  and payload kinds are open strings.
- Fail-closed grant verification: strangers without a valid grant are refused cleanly.
- Posture-aware routing (`lock > dnd > knock > open`):
  - When recipient posture is `open` (or `knock` with an active live session) and not DND/locked,
    delivers directly to `screen_layer` (emitting a ready-to-render `screen_layer_put` payload).
  - When recipient posture is `dnd`, `lock`, or `knock` without a live session, automatically
    diverts cleanly to recipient's `inbox` with zero screen interruption and full audit receipt.
"""

from __future__ import annotations

import copy
import hashlib
import json
import os
import re
import secrets
import threading
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

from .party import (
    PartyRoomStore,
    _clean_id,
    _iso,
    _now_dt,
    get_default_store,
    load_party_policies,
    posture_policy_of,
    resolve_effective_posture,
)

TOOL_ROOT = Path(__file__).resolve().parents[3]
DROP_CHANNELS_PATH = TOOL_ROOT / "read-data" / "drop-channels.json"

_CHANNEL_CACHE_LOCK = threading.RLock()
_CHANNEL_CACHE: dict[str, tuple[float, dict[str, Any]]] = {}
_SAFE_SEGMENT_RE = re.compile(r"[^A-Za-z0-9._-]+")


class DropPermissionError(PermissionError):
    """Raised fail-closed when a sender lacks a valid grant to drop onto a recipient."""


def load_drop_channels(channels_path: str | Path | None = None) -> dict[str, Any]:
    """Load `read-data/drop-channels.json` with mtime caching."""
    path = Path(channels_path).resolve() if channels_path is not None else DROP_CHANNELS_PATH.resolve()
    key = str(path)
    mtime = path.stat().st_mtime
    with _CHANNEL_CACHE_LOCK:
        cached = _CHANNEL_CACHE.get(key)
        if cached is not None and cached[0] == mtime:
            return cached[1]
        data = json.loads(path.read_text(encoding="utf-8"))
        _CHANNEL_CACHE[key] = (mtime, data)
        return data


def _payload_digest(payload_kind: str, payload: Any) -> str:
    canonical = json.dumps({"payload_kind": payload_kind, "payload": payload}, sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def _safe_layer_segment(actor_id: str) -> str:
    cleaned = _SAFE_SEGMENT_RE.sub("-", str(actor_id or "actor")).strip("-")
    return cleaned[:64] or "actor"


def _build_screen_layer_put(
    *,
    drop_id: str,
    from_actor_id: str,
    to_actor_id: str,
    payload_kind: str,
    payload: Any,
    channels_cfg: dict[str, Any],
) -> dict[str, Any]:
    defaults = channels_cfg.get("default_screen_placement") or {}
    payload_dict = payload if isinstance(payload, dict) else {"content": payload}
    layer_prefix = str(defaults.get("layer_prefix") or "/drops").rstrip("/")
    layer_path = str(payload_dict.get("layer_path") or f"{layer_prefix}/{_safe_layer_segment(from_actor_id)}")
    title = str(
        payload_dict.get("title")
        or payload_dict.get("label")
        or f"{payload_kind} from {from_actor_id}"
    )
    return {
        "id": f"drop:{drop_id}",
        "kind": payload_kind,
        "title": title,
        "x": float(payload_dict.get("x", defaults.get("x", 160.0))),
        "y": float(payload_dict.get("y", defaults.get("y", 140.0))),
        "width": float(payload_dict.get("width", defaults.get("width", 320.0))),
        "height": float(payload_dict.get("height", defaults.get("height", 220.0))),
        "layer_path": layer_path,
        "made_by": from_actor_id,
        "data": {
            "drop_id": drop_id,
            "from_actor_id": from_actor_id,
            "to_actor_id": to_actor_id,
            "payload_kind": payload_kind,
            "payload": copy.deepcopy(payload),
        },
    }


@dataclass
class DropEnvelope:
    drop_id: str
    from_actor_id: str
    to_actor_id: str
    made_by: str
    payload_kind: str
    payload: Any
    preferred_channel: str
    delivered_channel: str
    diverted: bool
    divert_reason: str | None
    recipient_effective_posture: str
    grant_ref: str | None
    screen_layer_put: dict[str, Any] | None
    acked: bool
    acked_at: str | None
    acked_by: str | None
    created_at: str
    audit_receipt: dict[str, Any]

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "DropEnvelope":
        return cls(
            drop_id=str(data["drop_id"]),
            from_actor_id=str(data["from_actor_id"]),
            to_actor_id=str(data["to_actor_id"]),
            made_by=str(data.get("made_by") or data["from_actor_id"]),
            payload_kind=str(data["payload_kind"]),
            payload=copy.deepcopy(data.get("payload")),
            preferred_channel=str(data["preferred_channel"]),
            delivered_channel=str(data["delivered_channel"]),
            diverted=bool(data.get("diverted", False)),
            divert_reason=data.get("divert_reason"),
            recipient_effective_posture=str(data["recipient_effective_posture"]),
            grant_ref=data.get("grant_ref"),
            screen_layer_put=copy.deepcopy(data.get("screen_layer_put")),
            acked=bool(data.get("acked", False)),
            acked_at=data.get("acked_at"),
            acked_by=data.get("acked_by"),
            created_at=str(data["created_at"]),
            audit_receipt=copy.deepcopy(data.get("audit_receipt") or {}),
        )


class DropStore:
    """Persistent, grant-enforced, posture-routed DropEnvelope store."""

    def __init__(
        self,
        store_path: str | Path | None = None,
        *,
        channels_path: str | Path | None = None,
        party_store: PartyRoomStore | None = None,
        screen_layer_put_fn: Callable[[dict[str, Any]], Any] | None = None,
    ) -> None:
        self.store_path = Path(store_path).expanduser() if store_path is not None else None
        self.channels_path = Path(channels_path).expanduser() if channels_path is not None else DROP_CHANNELS_PATH
        self.party_store = party_store
        self.screen_layer_put_fn = screen_layer_put_fn
        self._lock = threading.RLock()
        self._drops: list[dict[str, Any]] = []
        self._refusals: list[dict[str, Any]] = []
        self._load()

    def channels_config(self) -> dict[str, Any]:
        return load_drop_channels(self.channels_path)

    def _load(self) -> None:
        if self.store_path is None or not self.store_path.is_file():
            return
        try:
            raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return
        if not isinstance(raw, dict):
            return
        self._drops = list(raw.get("drops") or [])
        self._refusals = list(raw.get("refusals") or [])

    def _save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": "drops-state-v1",
            "drops": self._drops,
            "refusals": self._refusals,
        }
        tmp = self.store_path.with_suffix(self.store_path.suffix + ".tmp")
        tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, self.store_path)

    def send_drop(
        self,
        from_actor_id: str,
        to_actor_id: str,
        payload_kind: str,
        payload: Any,
        preferred_channel: str = "screen_layer",
        recipient_posture: str | None = None,
        grant: Any = None,
        *,
        schedule_availability: Any = None,
        party_store: PartyRoomStore | None = None,
        screen_layer_put_fn: Callable[[dict[str, Any]], Any] | None = None,
        now: str | datetime | None = None,
    ) -> DropEnvelope:
        """Verify grant, route by effective posture, persist audit receipt, and deliver drop."""
        sender = _clean_id(from_actor_id, "from_actor_id")
        recipient = _clean_id(to_actor_id, "to_actor_id")
        kind = _clean_id(payload_kind, "payload_kind")
        now_dt = _now_dt(now)
        ts = _iso(now_dt)

        pstore = party_store if party_store is not None else self.party_store
        checker = pstore if pstore is not None else PartyRoomStore()
        channels_cfg = self.channels_config()
        party_policies = pstore.policies() if pstore is not None else load_party_policies()

        channel_key = str(preferred_channel or channels_cfg.get("default_channel") or "screen_layer").strip().lower()
        fallback_channel = str(channels_cfg.get("fallback_channel") or "inbox").strip().lower()
        channels_map = channels_cfg.get("channels") or {}
        channel_cfg = channels_map.get(channel_key) if isinstance(channels_map.get(channel_key), dict) else {
            "label": channel_key,
            "interrupts_screen": False,
            "requires_open_or_live_session": False,
            "divert_to_when_unavailable": fallback_channel,
            "emits_screen_layer_put": False,
        }

        # 1. Fail-closed grant verification
        granted, grant_ref, _caps = checker.has_valid_grant(sender, recipient, grant=grant, now=now_dt)
        if not granted:
            refusal = {
                "receipt_id": f"refusal:{secrets.token_hex(6)}",
                "evaluated_at": ts,
                "from_actor_id": sender,
                "to_actor_id": recipient,
                "made_by": sender,
                "payload_kind": kind,
                "preferred_channel": channel_key,
                "grant_verified": False,
                "reason": f"actor '{sender}' has no valid grant for recipient '{recipient}'",
            }
            with self._lock:
                self._refusals.append(refusal)
                self._save()
            raise DropPermissionError(refusal["reason"])

        # 2. Resolve recipient effective posture (always honoring lock > dnd > knock > open)
        if recipient_posture is not None:
            sched_inputs: list[Any] = []
            if pstore is not None:
                sched_inputs.extend(pstore._schedule_inputs_for(recipient, schedule_availability))
            elif schedule_availability is not None:
                sched_inputs.append(schedule_availability)
            effective_posture = resolve_effective_posture(recipient_posture, sched_inputs, policies=party_policies)
        elif pstore is not None:
            effective_posture = pstore.get_posture(recipient, schedule_availability=schedule_availability)["effective_posture"]
        else:
            effective_posture = resolve_effective_posture(None, schedule_availability, policies=party_policies)

        posture_pol = posture_policy_of(effective_posture, party_policies)

        # 3. Route channel based on DATA policy
        delivered_channel = channel_key
        diverted = False
        divert_reason: str | None = None

        if channel_cfg.get("requires_open_or_live_session"):
            allow_direct = bool(posture_pol.get("allow_screen_drop", False))
            if not allow_direct and posture_pol.get("allow_screen_drop_in_live_session"):
                allow_direct = bool(pstore is not None and pstore.has_live_session(sender, recipient))
            if not allow_direct:
                delivered_channel = str(
                    posture_pol.get("divert_drop_to_channel")
                    or channel_cfg.get("divert_to_when_unavailable")
                    or fallback_channel
                ).strip().lower()
                diverted = delivered_channel != channel_key
                divert_reason = (
                    f"Recipient posture '{effective_posture}' does not permit live screen interruption; "
                    f"diverted cleanly to '{delivered_channel}'."
                )

        # 4. Build DropEnvelope + optional screen-layer put payload
        drop_id = f"drop:{secrets.token_hex(6)}"
        delivered_cfg = channels_map.get(delivered_channel) if isinstance(channels_map.get(delivered_channel), dict) else {}
        screen_layer_put: dict[str, Any] | None = None
        screen_layer_result: Any = None
        if delivered_cfg.get("emits_screen_layer_put") or delivered_channel == "screen_layer":
            screen_layer_put = _build_screen_layer_put(
                drop_id=drop_id,
                from_actor_id=sender,
                to_actor_id=recipient,
                payload_kind=kind,
                payload=payload,
                channels_cfg=channels_cfg,
            )
            put_fn = screen_layer_put_fn if screen_layer_put_fn is not None else self.screen_layer_put_fn
            if callable(put_fn):
                screen_layer_result = put_fn(copy.deepcopy(screen_layer_put))

        audit_receipt: dict[str, Any] = {
            "receipt_id": f"receipt:{secrets.token_hex(6)}",
            "evaluated_at": ts,
            "from_actor_id": sender,
            "to_actor_id": recipient,
            "made_by": sender,
            "grant_verified": True,
            "grant_ref": grant_ref,
            "preferred_channel": channel_key,
            "delivered_channel": delivered_channel,
            "diverted": diverted,
            "divert_reason": divert_reason,
            "recipient_effective_posture": effective_posture,
            "payload_digest_sha256": _payload_digest(kind, payload),
        }
        if screen_layer_result is not None:
            audit_receipt["screen_layer_result"] = screen_layer_result

        envelope = DropEnvelope(
            drop_id=drop_id,
            from_actor_id=sender,
            to_actor_id=recipient,
            made_by=sender,
            payload_kind=kind,
            payload=copy.deepcopy(payload),
            preferred_channel=channel_key,
            delivered_channel=delivered_channel,
            diverted=diverted,
            divert_reason=divert_reason,
            recipient_effective_posture=effective_posture,
            grant_ref=grant_ref,
            screen_layer_put=screen_layer_put,
            acked=False,
            acked_at=None,
            acked_by=None,
            created_at=ts,
            audit_receipt=audit_receipt,
        )

        with self._lock:
            self._drops.append(envelope.to_dict())
            self._save()
        return envelope

    def list_drops(
        self,
        actor_id: str,
        channel: str | None = None,
        unread_only: bool = False,
        *,
        include_sent: bool = False,
    ) -> list[DropEnvelope]:
        """List drops for `actor_id`, optionally filtered by delivered channel and unread status."""
        aid = _clean_id(actor_id, "actor_id")
        chan = str(channel).strip().lower() if channel else None
        with self._lock:
            out: list[DropEnvelope] = []
            for row in self._drops:
                matches_actor = row.get("to_actor_id") == aid or (include_sent and row.get("from_actor_id") == aid)
                if not matches_actor:
                    continue
                if chan is not None and str(row.get("delivered_channel") or "").lower() != chan:
                    continue
                if unread_only and row.get("acked") is True:
                    continue
                out.append(DropEnvelope.from_dict(row))
            return out

    def get_drop(self, drop_id: str) -> DropEnvelope | None:
        did = _clean_id(drop_id, "drop_id")
        with self._lock:
            for row in self._drops:
                if row.get("drop_id") == did:
                    return DropEnvelope.from_dict(row)
        return None

    def ack_drop(
        self,
        drop_id: str,
        *,
        actor_id: str | None = None,
        now: str | datetime | None = None,
    ) -> DropEnvelope:
        """Mark a drop as acknowledged/read and persist the receipt."""
        did = _clean_id(drop_id, "drop_id")
        ts = _iso(_now_dt(now))
        with self._lock:
            for row in self._drops:
                if row.get("drop_id") == did:
                    row["acked"] = True
                    row["acked_at"] = ts
                    row["acked_by"] = str(actor_id or row.get("to_actor_id") or "")
                    self._save()
                    return DropEnvelope.from_dict(row)
        raise KeyError(f"unknown drop_id: {did}")

    def refusals(self) -> list[dict[str, Any]]:
        with self._lock:
            return copy.deepcopy(self._refusals)


# ------------------------------------------------------------------ Default Store & Module API

_DEFAULT_DROP_STORE: DropStore | None = None


def get_default_drop_store() -> DropStore:
    global _DEFAULT_DROP_STORE
    if _DEFAULT_DROP_STORE is None:
        _DEFAULT_DROP_STORE = DropStore(party_store=get_default_store())
    return _DEFAULT_DROP_STORE


def set_default_drop_store(store: DropStore | None) -> None:
    global _DEFAULT_DROP_STORE
    _DEFAULT_DROP_STORE = store


def send_drop(
    from_actor_id: str,
    to_actor_id: str,
    payload_kind: str,
    payload: Any,
    preferred_channel: str = "screen_layer",
    recipient_posture: str | None = None,
    grant: Any = None,
    *,
    schedule_availability: Any = None,
    party_store: PartyRoomStore | None = None,
    drop_store: DropStore | None = None,
    screen_layer_put_fn: Callable[[dict[str, Any]], Any] | None = None,
    now: str | datetime | None = None,
) -> DropEnvelope:
    store = drop_store or get_default_drop_store()
    return store.send_drop(
        from_actor_id,
        to_actor_id,
        payload_kind,
        payload,
        preferred_channel=preferred_channel,
        recipient_posture=recipient_posture,
        grant=grant,
        schedule_availability=schedule_availability,
        party_store=party_store,
        screen_layer_put_fn=screen_layer_put_fn,
        now=now,
    )


def list_drops(
    actor_id: str,
    channel: str | None = None,
    unread_only: bool = False,
    *,
    include_sent: bool = False,
    drop_store: DropStore | None = None,
) -> list[DropEnvelope]:
    return (drop_store or get_default_drop_store()).list_drops(
        actor_id, channel=channel, unread_only=unread_only, include_sent=include_sent
    )


def ack_drop(
    drop_id: str,
    *,
    actor_id: str | None = None,
    drop_store: DropStore | None = None,
    now: str | datetime | None = None,
) -> DropEnvelope:
    return (drop_store or get_default_drop_store()).ack_drop(drop_id, actor_id=actor_id, now=now)


__all__ = [
    "DROP_CHANNELS_PATH",
    "DropEnvelope",
    "DropPermissionError",
    "DropStore",
    "ack_drop",
    "get_default_drop_store",
    "list_drops",
    "load_drop_channels",
    "send_drop",
    "set_default_drop_store",
]
