"""Actor-agnostic multiplayer PartyRoom, Roster, and DropEnvelope package (`tools/share-anything`)."""

from __future__ import annotations

from typing import Any, Callable

from . import drops, party
from .drops import (
    DROP_CHANNELS_PATH,
    DropEnvelope,
    DropPermissionError,
    DropStore,
    ack_drop,
    list_drops,
    load_drop_channels,
    send_drop,
)
from .party import (
    PARTY_POLICIES_PATH,
    KnockRequest,
    PartyRoomStore,
    knock,
    load_party_policies,
    party_status,
    resolve_effective_posture,
    respond_knock,
    roster_list,
    roster_presence,
    roster_upsert,
    set_posture,
)

PARTY_AND_DROP_OPS = frozenset(
    {
        "party_status",
        "party_set_mode",
        "party_knock",
        "party_respond",
        "roster_list",
        "roster_upsert",
        "roster_presence",
        "drop_send",
        "drop_list",
        "drop_ack",
    }
)


def dispatch_op(
    op: str,
    req: dict[str, Any],
    *,
    party_store: PartyRoomStore,
    drop_store: DropStore,
    default_actor: str | None = None,
    screen_layer_put_fn: Callable[[dict[str, Any]], Any] | None = None,
) -> dict[str, Any]:
    """Generic JSON-op dispatcher delegating 100% of party, roster, and drop ops to canonical stores."""
    if op == "party_status":
        return party_store.party_status(
            req.get("actor_id"),
            schedule_availability=req.get("schedule_availability"),
        )
    if op == "party_set_mode":
        actor_id = req.get("actor_id") or default_actor or "actor:local"
        posture = req.get("posture") or req.get("mode")
        return party_store.set_posture(
            str(actor_id),
            str(posture or ""),
            schedule_availability=req.get("schedule_availability"),
            now=req.get("now"),
        )
    if op == "party_knock":
        from_actor = req.get("from_actor_id") or default_actor
        to_actor = req.get("to_actor_id")
        res = party_store.knock(
            str(from_actor or ""),
            str(to_actor or ""),
            note=str(req.get("note") or ""),
            schedule_availability=req.get("schedule_availability"),
            grant=req.get("grant"),
            grant_scope=req.get("grant_scope"),
            now=req.get("now"),
        )
        return {"ok": True, "knock": res.to_dict()}
    if op == "party_respond":
        res = party_store.respond_knock(
            str(req.get("knock_id") or ""),
            bool(req.get("accept")),
            grant_scope=str(req.get("grant_scope") or "view_draw"),
            responded_by=req.get("responded_by") or default_actor,
            now=req.get("now"),
        )
        return {"ok": True, "knock": res.to_dict()}
    if op == "roster_list":
        entries = party_store.roster_list(
            kind=req.get("actor_kind") or req.get("filter_kind") or req.get("kind"),
            relationship=req.get("relationship"),
            status=req.get("status") or req.get("presence_status"),
            online_only=bool(req.get("online_only", False)),
            tag=req.get("tag"),
        )
        return {"ok": True, "roster": entries, "count": len(entries)}
    if op == "roster_upsert":
        entry = party_store.roster_upsert(
            str(req.get("actor_id") or ""),
            display_name=req.get("display_name"),
            kind=req.get("actor_kind") or req.get("kind"),
            relationship=req.get("relationship"),
            presence_status=req.get("presence_status") or req.get("status"),
            activity=req.get("activity"),
            posture=req.get("posture") or req.get("mode"),
            schedule_availability=req.get("schedule_availability"),
            share_link=req.get("share_link"),
            grant_scopes=req.get("grant_scopes"),
            tags=req.get("tags"),
            metadata=req.get("metadata"),
            made_by=req.get("made_by") or default_actor,
            now=req.get("now"),
        )
        return {"ok": True, "entry": entry}
    if op == "roster_presence":
        entry = party_store.roster_presence(
            str(req.get("actor_id") or default_actor or ""),
            str(req.get("presence_status") or req.get("status") or "online"),
            activity=req.get("activity"),
            schedule_availability=req.get("schedule_availability"),
            share_link=req.get("share_link"),
            now=req.get("now"),
        )
        return {"ok": True, "entry": entry}
    if op == "drop_send":
        env = drop_store.send_drop(
            str(req.get("from_actor_id") or default_actor or ""),
            str(req.get("to_actor_id") or ""),
            str(req.get("payload_kind") or req.get("kind") or ""),
            req.get("payload"),
            preferred_channel=str(req.get("preferred_channel") or "screen_layer"),
            recipient_posture=req.get("recipient_posture"),
            grant=req.get("grant"),
            schedule_availability=req.get("schedule_availability"),
            party_store=party_store,
            screen_layer_put_fn=screen_layer_put_fn,
            now=req.get("now"),
        )
        return {"ok": True, "drop": env.to_dict()}
    if op == "drop_list":
        actor_id = req.get("actor_id") or default_actor
        items = drop_store.list_drops(
            str(actor_id or ""),
            channel=req.get("channel"),
            unread_only=bool(req.get("unread_only", False)),
            include_sent=bool(req.get("include_sent", False)),
        )
        return {"ok": True, "drops": [d.to_dict() for d in items], "count": len(items)}
    if op == "drop_ack":
        env = drop_store.ack_drop(
            str(req.get("drop_id") or ""),
            actor_id=req.get("actor_id") or default_actor,
            now=req.get("now"),
        )
        return {"ok": True, "drop": env.to_dict()}
    raise ValueError(f"unsupported party/drop op: {op}")


__all__ = [
    "DROP_CHANNELS_PATH",
    "DropEnvelope",
    "DropPermissionError",
    "DropStore",
    "KnockRequest",
    "PARTY_AND_DROP_OPS",
    "PARTY_POLICIES_PATH",
    "PartyRoomStore",
    "ack_drop",
    "dispatch_op",
    "drops",
    "knock",
    "list_drops",
    "load_drop_channels",
    "load_party_policies",
    "party",
    "party_status",
    "resolve_effective_posture",
    "respond_knock",
    "roster_list",
    "roster_presence",
    "roster_upsert",
    "send_drop",
    "set_posture",
]
