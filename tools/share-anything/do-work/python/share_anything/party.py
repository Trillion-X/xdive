"""Actor-agnostic multiplayer PartyRoom presence, knock workflow, and persistent roster.

Generic, blind, universal primitive for `tools/share-anything`:
- Zero product or host assumptions; all postures, priorities, schedule aliases, grant scopes,
  and presence statuses are open DATA in `read-data/party-policies.json`.
- Actor symmetry: humans, friends, coworkers, AIs, scripts, and remote peers are ONE kind of
  actor identified by `actor_id`. `kind` and `made_by` are recorded facts only, never branches.
- Priority resolution: `lock > dnd > knock > open` (or higher DATA `priority` value).
"""

from __future__ import annotations

import copy
import json
import os
import secrets
import threading
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable

TOOL_ROOT = Path(__file__).resolve().parents[3]
PARTY_POLICIES_PATH = TOOL_ROOT / "read-data" / "party-policies.json"

_POLICY_CACHE_LOCK = threading.RLock()
_POLICY_CACHE: dict[str, tuple[float, dict[str, Any]]] = {}


def _now_dt(now: str | datetime | None = None) -> datetime:
    if now is None:
        return datetime.now(timezone.utc)
    if isinstance(now, datetime):
        return now if now.tzinfo is not None else now.replace(tzinfo=timezone.utc)
    text = str(now).strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    parsed = datetime.fromisoformat(text)
    return parsed if parsed.tzinfo is not None else parsed.replace(tzinfo=timezone.utc)


def _iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _clean_id(value: Any, field: str) -> str:
    cleaned = str(value or "").strip()
    if not cleaned:
        raise ValueError(f"{field} is required")
    return cleaned


def load_party_policies(policies_path: str | Path | None = None) -> dict[str, Any]:
    """Load `read-data/party-policies.json` with mtime caching."""
    path = Path(policies_path).resolve() if policies_path is not None else PARTY_POLICIES_PATH.resolve()
    key = str(path)
    mtime = path.stat().st_mtime
    with _POLICY_CACHE_LOCK:
        cached = _POLICY_CACHE.get(key)
        if cached is not None and cached[0] == mtime:
            return cached[1]
        data = json.loads(path.read_text(encoding="utf-8"))
        _POLICY_CACHE[key] = (mtime, data)
        return data


def _normalize_posture_token(raw: Any, policies: dict[str, Any]) -> str | None:
    if raw is None:
        return None
    token = str(raw).strip().lower()
    if not token:
        return None
    aliases = policies.get("schedule_aliases") or {}
    return str(aliases.get(token, token)).strip().lower()


def _extract_schedule_postures(schedule_availability: Any, policies: dict[str, Any]) -> list[str]:
    if schedule_availability is None:
        return []
    out: list[str] = []
    if isinstance(schedule_availability, str):
        tok = _normalize_posture_token(schedule_availability, policies)
        if tok:
            out.append(tok)
        return out
    if isinstance(schedule_availability, (list, tuple)):
        for item in schedule_availability:
            out.extend(_extract_schedule_postures(item, policies))
        return out
    if isinstance(schedule_availability, dict):
        if schedule_availability.get("lock") is True or schedule_availability.get("locked") is True:
            out.append("lock")
        if schedule_availability.get("dnd") is True or schedule_availability.get("do_not_disturb") is True:
            out.append("dnd")
        for key in ("effective_posture", "party_posture", "posture", "availability", "mode", "state"):
            val = schedule_availability.get(key)
            if isinstance(val, str) and val.strip():
                tok = _normalize_posture_token(val, policies)
                if tok:
                    out.append(tok)
        for list_key in ("active_windows", "windows", "rules", "schedules"):
            nested = schedule_availability.get(list_key)
            if isinstance(nested, list):
                out.extend(_extract_schedule_postures(nested, policies))
        return out
    return out


def posture_priority_of(posture: str, policies: dict[str, Any]) -> int:
    key = str(posture or "").strip().lower()
    priority_map = policies.get("posture_priority") or {}
    if key in priority_map:
        return int(priority_map[key])
    posture_cfg = (policies.get("postures") or {}).get(key)
    if isinstance(posture_cfg, dict) and "priority" in posture_cfg:
        return int(posture_cfg["priority"])
    default_key = str(policies.get("default_posture") or "knock")
    return int(priority_map.get(default_key, 200))


def posture_policy_of(posture: str, policies: dict[str, Any]) -> dict[str, Any]:
    key = str(posture or "").strip().lower()
    postures = policies.get("postures") or {}
    if isinstance(postures.get(key), dict):
        return copy.deepcopy(postures[key])
    default_key = str(policies.get("default_posture") or "knock")
    fallback = copy.deepcopy(postures.get(default_key) or {})
    fallback.setdefault("priority", posture_priority_of(key, policies))
    fallback.setdefault("label", key.replace("_", " ").title())
    fallback.setdefault("auto_join_with_grant", False)
    fallback.setdefault("allow_knock", True)
    fallback.setdefault("allow_screen_drop", False)
    fallback.setdefault("allow_screen_drop_in_live_session", True)
    fallback.setdefault("divert_drop_to_channel", "inbox")
    fallback.setdefault("offer_inbox", True)
    return fallback


def resolve_effective_posture(
    posture: str | None,
    schedule_availability: Any = None,
    *,
    policies: dict[str, Any] | None = None,
    policies_path: str | Path | None = None,
) -> str:
    """Resolve effective posture using DATA priority (`lock > dnd > knock > open`)."""
    pol = policies if policies is not None else load_party_policies(policies_path)
    default_posture = str(pol.get("default_posture") or "knock")
    base = _normalize_posture_token(posture, pol) or default_posture
    candidates = [base, *_extract_schedule_postures(schedule_availability, pol)]
    winner = base
    winner_prio = posture_priority_of(base, pol)
    for cand in candidates:
        prio = posture_priority_of(cand, pol)
        if prio > winner_prio:
            winner = cand
            winner_prio = prio
    return winner


def resolve_grant_scope_capabilities(
    grant_scope: str | list[str] | None,
    *,
    policies: dict[str, Any] | None = None,
    policies_path: str | Path | None = None,
) -> list[str]:
    """Expand an open grant_scope string (or explicit list) into capability strings via DATA."""
    pol = policies if policies is not None else load_party_policies(policies_path)
    if isinstance(grant_scope, list):
        caps = [str(c).strip() for c in grant_scope if str(c).strip()]
        return caps or ["view"]
    scope = str(grant_scope or pol.get("default_grant_scope") or "view_draw").strip()
    if not scope:
        return ["view"]
    scopes_map = pol.get("grant_scopes") or {}
    mapped = scopes_map.get(scope) or scopes_map.get(scope.lower())
    if isinstance(mapped, list) and mapped:
        return [str(c).strip() for c in mapped if str(c).strip()]
    return [scope]


@dataclass
class KnockRequest:
    knock_id: str
    from_actor_id: str
    to_actor_id: str
    note: str
    status: str
    effective_posture: str
    grant_scope: str | None
    grant_ref: str | None
    inbox_available: bool
    reason: str
    created_at: str
    updated_at: str
    expires_at: str | None
    made_by: str
    responded_by: str | None = None
    room_session_id: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "KnockRequest":
        return cls(
            knock_id=str(data["knock_id"]),
            from_actor_id=str(data["from_actor_id"]),
            to_actor_id=str(data["to_actor_id"]),
            note=str(data.get("note") or ""),
            status=str(data["status"]),
            effective_posture=str(data["effective_posture"]),
            grant_scope=data.get("grant_scope"),
            grant_ref=data.get("grant_ref"),
            inbox_available=bool(data.get("inbox_available", True)),
            reason=str(data.get("reason") or ""),
            created_at=str(data["created_at"]),
            updated_at=str(data["updated_at"]),
            expires_at=data.get("expires_at"),
            made_by=str(data.get("made_by") or data["from_actor_id"]),
            responded_by=data.get("responded_by"),
            room_session_id=data.get("room_session_id"),
        )


class PartyRoomStore:
    """Persistent, actor-agnostic PartyRoom presence, knock, grant, and roster store."""

    def __init__(
        self,
        store_path: str | Path | None = None,
        *,
        policies_path: str | Path | None = None,
        grants_store: Any | None = None,
        schedule_resolver: Callable[[str], Any] | None = None,
    ) -> None:
        self.store_path = Path(store_path).expanduser() if store_path is not None else None
        self.policies_path = Path(policies_path).expanduser() if policies_path is not None else PARTY_POLICIES_PATH
        self.grants_store = grants_store
        self.schedule_resolver = schedule_resolver
        self._lock = threading.RLock()
        self._rooms: dict[str, dict[str, Any]] = {}
        self._knocks: dict[str, dict[str, Any]] = {}
        self._roster: dict[str, dict[str, Any]] = {}
        self._grants: dict[str, dict[str, Any]] = {}
        self._sessions: dict[str, dict[str, dict[str, Any]]] = {}
        self._load()

    def policies(self) -> dict[str, Any]:
        return load_party_policies(self.policies_path)

    def _load(self) -> None:
        if self.store_path is None or not self.store_path.is_file():
            return
        try:
            raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return
        if not isinstance(raw, dict):
            return
        self._rooms = dict(raw.get("rooms") or {})
        self._knocks = dict(raw.get("knocks") or {})
        self._roster = dict(raw.get("roster") or {})
        self._grants = dict(raw.get("grants") or {})
        self._sessions = dict(raw.get("sessions") or {})

    def _save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": "party-state-v1",
            "rooms": self._rooms,
            "knocks": self._knocks,
            "roster": self._roster,
            "grants": self._grants,
            "sessions": self._sessions,
        }
        tmp = self.store_path.with_suffix(self.store_path.suffix + ".tmp")
        tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, self.store_path)

    def _schedule_inputs_for(self, actor_id: str, explicit_schedule: Any = None) -> list[Any]:
        inputs: list[Any] = []
        room = self._rooms.get(actor_id)
        if isinstance(room, dict) and room.get("schedule_availability") is not None:
            inputs.append(room["schedule_availability"])
        roster_row = self._roster.get(actor_id)
        if isinstance(roster_row, dict) and roster_row.get("schedule_availability") is not None:
            inputs.append(roster_row["schedule_availability"])
        if self.schedule_resolver is not None:
            try:
                resolved = self.schedule_resolver(actor_id)
                if resolved is not None:
                    inputs.append(resolved)
            except Exception:
                pass
        if explicit_schedule is not None:
            inputs.append(explicit_schedule)
        return inputs

    # ------------------------------------------------------------------ Posture

    def set_posture(
        self,
        actor_id: str,
        posture: str,
        schedule_availability: Any = None,
        *,
        now: str | datetime | None = None,
    ) -> dict[str, Any]:
        """Set an actor's room posture and compute effective posture (`lock > dnd > knock > open`)."""
        aid = _clean_id(actor_id, "actor_id")
        pol = self.policies()
        configured = _normalize_posture_token(posture, pol)
        if not configured:
            raise ValueError("posture is required")
        ts = _iso(_now_dt(now))
        with self._lock:
            sched = schedule_availability
            sched_inputs = [sched] if sched is not None else []
            if self.schedule_resolver is not None:
                try:
                    ext = self.schedule_resolver(aid)
                    if ext is not None:
                        sched_inputs.append(ext)
                except Exception:
                    pass
            effective = resolve_effective_posture(configured, sched_inputs, policies=pol)
            record = {
                "actor_id": aid,
                "posture": configured,
                "schedule_availability": copy.deepcopy(sched),
                "effective_posture": effective,
                "updated_at": ts,
            }
            self._rooms[aid] = record
            if aid in self._roster:
                self._roster[aid]["posture"] = configured
                self._roster[aid]["schedule_availability"] = copy.deepcopy(sched)
                self._roster[aid]["effective_posture"] = effective
                self._roster[aid]["updated_at"] = ts
            self._save()
            return {
                "ok": True,
                "actor_id": aid,
                "configured_posture": configured,
                "posture": configured,
                "schedule_availability": copy.deepcopy(sched),
                "effective_posture": effective,
                "policy": posture_policy_of(effective, pol),
                "updated_at": ts,
            }

    def get_posture(self, actor_id: str, *, schedule_availability: Any = None) -> dict[str, Any]:
        aid = _clean_id(actor_id, "actor_id")
        pol = self.policies()
        default_posture = str(pol.get("default_posture") or "knock")
        with self._lock:
            room = self._rooms.get(aid) or {}
            configured = str(room.get("posture") or default_posture)
            sched_inputs = self._schedule_inputs_for(aid, schedule_availability)
            effective = resolve_effective_posture(configured, sched_inputs, policies=pol)
            return {
                "actor_id": aid,
                "configured_posture": configured,
                "posture": configured,
                "schedule_availability": copy.deepcopy(
                    schedule_availability if schedule_availability is not None else room.get("schedule_availability")
                ),
                "effective_posture": effective,
                "policy": posture_policy_of(effective, pol),
                "updated_at": room.get("updated_at"),
            }

    # ------------------------------------------------------------------ Grants & Sessions

    @staticmethod
    def _grant_pair_key(owner_actor_id: str, peer_actor_id: str) -> str:
        return f"{owner_actor_id}<-{peer_actor_id}"

    def grant_actor(
        self,
        owner_actor_id: str,
        peer_actor_id: str,
        *,
        grant_scope: str | None = None,
        capabilities: list[str] | None = None,
        grant_ref: str | None = None,
        expires_at: str | None = None,
        made_by: str | None = None,
        now: str | datetime | None = None,
    ) -> dict[str, Any]:
        """Record an active grant allowing `peer_actor_id` to interact with `owner_actor_id`."""
        owner = _clean_id(owner_actor_id, "owner_actor_id")
        peer = _clean_id(peer_actor_id, "peer_actor_id")
        pol = self.policies()
        scope = str(grant_scope or pol.get("default_grant_scope") or "view_draw")
        caps = (
            [str(c).strip() for c in capabilities if str(c).strip()]
            if capabilities is not None
            else resolve_grant_scope_capabilities(scope, policies=pol)
        )
        ts = _iso(_now_dt(now))
        ref = str(grant_ref or f"party-grant:{owner}:{peer}:{secrets.token_hex(4)}")
        rec = {
            "grant_ref": ref,
            "owner_actor_id": owner,
            "peer_actor_id": peer,
            "grant_scope": scope,
            "capabilities": caps,
            "expires_at": expires_at,
            "revoked": False,
            "revoked_at": None,
            "made_by": str(made_by or owner),
            "created_at": ts,
            "updated_at": ts,
        }
        with self._lock:
            self._grants[self._grant_pair_key(owner, peer)] = rec
            if peer in self._roster:
                self._roster[peer]["grant_scopes"] = sorted(
                    set([*(self._roster[peer].get("grant_scopes") or []), scope])
                )
                self._roster[peer]["updated_at"] = ts
            self._save()
        return copy.deepcopy(rec)

    def revoke_actor(
        self,
        owner_actor_id: str,
        peer_actor_id: str,
        *,
        now: str | datetime | None = None,
    ) -> dict[str, Any]:
        owner = _clean_id(owner_actor_id, "owner_actor_id")
        peer = _clean_id(peer_actor_id, "peer_actor_id")
        ts = _iso(_now_dt(now))
        with self._lock:
            key = self._grant_pair_key(owner, peer)
            rec = self._grants.get(key)
            revoked = False
            if rec is not None:
                rec["revoked"] = True
                rec["revoked_at"] = ts
                rec["updated_at"] = ts
                revoked = True
            sess = self._sessions.get(owner)
            if isinstance(sess, dict):
                sess.pop(peer, None)
            self._save()
            return {"ok": True, "owner_actor_id": owner, "peer_actor_id": peer, "revoked": revoked, "revoked_at": ts}

    @staticmethod
    def _is_expired(expires_at: Any, now_dt: datetime) -> bool:
        if not expires_at:
            return False
        try:
            return now_dt >= _now_dt(expires_at)
        except Exception:
            return True

    def _check_explicit_grant(
        self,
        grant: Any,
        from_actor_id: str,
        to_actor_id: str,
        *,
        required_capability: str | None,
        now_dt: datetime,
    ) -> tuple[bool, str | None, list[str]]:
        if grant is None:
            return False, None, []
        if isinstance(grant, str):
            # Look up by grant address in attached ShareAnythingStore or local grant_ref
            with self._lock:
                for rec in self._grants.values():
                    if rec.get("grant_ref") == grant and not rec.get("revoked"):
                        if rec.get("owner_actor_id") == to_actor_id and rec.get("peer_actor_id") == from_actor_id:
                            if not self._is_expired(rec.get("expires_at"), now_dt):
                                caps = list(rec.get("capabilities") or [])
                                if required_capability and "*" not in caps and required_capability not in caps:
                                    return False, None, []
                                return True, grant, caps
            return self._check_share_anything_grant(
                from_actor_id, to_actor_id, grant_addr=grant, required_capability=required_capability, now_dt=now_dt
            )
        if not isinstance(grant, dict):
            return False, None, []
        if grant.get("revoked") is True or grant.get("revoked_at"):
            return False, None, []
        state = str(grant.get("state") or "open").strip().lower()
        if state in ("stopped", "ended", "revoked", "denied", "refused"):
            return False, None, []
        if self._is_expired(grant.get("expires_at") or grant.get("until"), now_dt):
            return False, None, []
        # Check target owner if constrained
        grant_owner = grant.get("owner_actor_id") or grant.get("to_actor_id")
        if grant_owner is not None and str(grant_owner).strip() != to_actor_id:
            return False, None, []
        # Check sender identity if constrained
        allowed_senders: set[str] = set()
        for k in ("peer_actor_id", "from_actor_id", "actor_id", "principal"):
            if grant.get(k):
                allowed_senders.add(str(grant[k]).strip())
        for list_k in ("actor_ids", "principals"):
            if isinstance(grant.get(list_k), list):
                for item in grant[list_k]:
                    if str(item).strip():
                        allowed_senders.add(str(item).strip())
        if isinstance(grant.get("people"), list):
            for p in grant["people"]:
                if isinstance(p, dict) and p.get("principal"):
                    allowed_senders.add(str(p["principal"]).strip())
                elif isinstance(p, str) and p.strip():
                    allowed_senders.add(p.strip())
        if allowed_senders and from_actor_id not in allowed_senders and "*" not in allowed_senders:
            return False, None, []
        if not allowed_senders and not (grant.get("grant_ref") or grant.get("grant") or grant.get("grant_id")):
            return False, None, []
        caps_raw = grant.get("capabilities")
        if caps_raw is None and isinstance(grant.get("actor_capabilities"), dict):
            caps_raw = grant["actor_capabilities"].get(from_actor_id)
        if caps_raw is None and grant.get("grant_scope"):
            caps_raw = resolve_grant_scope_capabilities(grant["grant_scope"], policies=self.policies())
        caps = [str(c).strip() for c in (caps_raw or ["*"]) if str(c).strip()]
        if required_capability and "*" not in caps and required_capability not in caps:
            return False, None, []
        ref = str(grant.get("grant_ref") or grant.get("grant") or grant.get("grant_id") or "grant:inline")
        return True, ref, caps

    def _check_share_anything_grant(
        self,
        from_actor_id: str,
        to_actor_id: str,
        *,
        grant_addr: str | None = None,
        required_capability: str | None = None,
        now_dt: datetime,
    ) -> tuple[bool, str | None, list[str]]:
        gs = self.grants_store
        if gs is None:
            return False, None, []
        records = getattr(gs, "_records", None)
        caps_table = getattr(gs, "_capabilities", None) or {}
        if not isinstance(records, dict):
            return False, None, []
        addrs = [grant_addr] if grant_addr else list(records.keys())
        for addr in addrs:
            rec = records.get(addr)
            if not isinstance(rec, dict):
                continue
            if rec.get("revoked_at"):
                continue
            if self._is_expired(rec.get("expires_at"), now_dt):
                continue
            # Match either target_id == to_actor_id or explicit grant_addr
            if grant_addr is None:
                reach = rec.get("reach") or []
                matches_recipient = any(
                    isinstance(r, dict)
                    and (
                        str(r.get("id") or "") == to_actor_id
                        or str(r.get("id") or "").endswith(f":{to_actor_id}")
                        or str(r.get("type") or "") in ("party-room", "drop-target", "surface-room", "screen")
                    )
                    for r in reach
                )
                if not matches_recipient and to_actor_id not in str(addr):
                    continue
            people = rec.get("people") or []
            principals = {
                str(p.get("principal") if isinstance(p, dict) else p).strip()
                for p in people
                if p
            }
            if from_actor_id not in principals:
                continue
            actor_caps = (caps_table.get(addr) or {}).get(from_actor_id)
            caps = list(actor_caps) if isinstance(actor_caps, list) and actor_caps else ["*"]
            if required_capability and "*" not in caps and required_capability not in caps:
                continue
            return True, str(addr), caps
        return False, None, []

    def has_valid_grant(
        self,
        from_actor_id: str,
        to_actor_id: str,
        *,
        required_capability: str | None = None,
        grant: Any = None,
        now: str | datetime | None = None,
    ) -> tuple[bool, str | None, list[str]]:
        """Fail-closed grant check uniting inline grants, local party grants, and ShareAnythingStore."""
        sender = _clean_id(from_actor_id, "from_actor_id")
        recipient = _clean_id(to_actor_id, "to_actor_id")
        if sender == recipient:
            return True, "grant:self", ["*"]
        now_dt = _now_dt(now)
        if grant is not None:
            ok, ref, caps = self._check_explicit_grant(
                grant, sender, recipient, required_capability=required_capability, now_dt=now_dt
            )
            if ok:
                return True, ref, caps
        with self._lock:
            rec = self._grants.get(self._grant_pair_key(recipient, sender))
            if isinstance(rec, dict) and not rec.get("revoked") and not self._is_expired(rec.get("expires_at"), now_dt):
                caps = list(rec.get("capabilities") or [])
                if not required_capability or "*" in caps or required_capability in caps:
                    return True, str(rec.get("grant_ref") or "grant:party"), caps
        return self._check_share_anything_grant(
            sender, recipient, required_capability=required_capability, now_dt=now_dt
        )

    def has_live_session(self, from_actor_id: str, to_actor_id: str) -> bool:
        with self._lock:
            room_sess = self._sessions.get(to_actor_id) or {}
            return from_actor_id in room_sess

    def _open_session(self, owner_actor_id: str, peer_actor_id: str, *, grant_scope: str, ts: str) -> str:
        session_id = f"psess:{secrets.token_hex(6)}"
        room_sess = self._sessions.setdefault(owner_actor_id, {})
        room_sess[peer_actor_id] = {
            "session_id": session_id,
            "peer_actor_id": peer_actor_id,
            "owner_actor_id": owner_actor_id,
            "grant_scope": grant_scope,
            "joined_at": ts,
        }
        return session_id

    def leave_session(self, from_actor_id: str, to_actor_id: str) -> bool:
        with self._lock:
            room_sess = self._sessions.get(to_actor_id)
            if isinstance(room_sess, dict) and from_actor_id in room_sess:
                room_sess.pop(from_actor_id, None)
                self._save()
                return True
            return False

    # ------------------------------------------------------------------ Knock Workflow

    def knock(
        self,
        from_actor_id: str,
        to_actor_id: str,
        note: str = "",
        *,
        schedule_availability: Any = None,
        grant: Any = None,
        grant_scope: str | None = None,
        now: str | datetime | None = None,
    ) -> KnockRequest:
        """Request to join `to_actor_id`'s party room.

        - `open` + valid grant -> auto-joins immediately (`status="auto_joined"`).
        - `knock` (or `open` without grant) -> queues a pending knock (`status="pending"`).
        - `lock` or `dnd` -> politely refuses with `inbox_available=True` (`status="refused"`).
        """
        sender = _clean_id(from_actor_id, "from_actor_id")
        recipient = _clean_id(to_actor_id, "to_actor_id")
        now_dt = _now_dt(now)
        ts = _iso(now_dt)
        pol = self.policies()
        ttl_s = int(pol.get("knock_ttl_seconds") or 900)
        default_scope = str(grant_scope or pol.get("default_grant_scope") or "view_draw")
        knock_id = f"knock:{secrets.token_hex(6)}"

        with self._lock:
            posture_info = self.get_posture(recipient, schedule_availability=schedule_availability)
            effective = posture_info["effective_posture"]
            policy = posture_info["policy"]

            if not policy.get("allow_knock", True):
                req = KnockRequest(
                    knock_id=knock_id,
                    from_actor_id=sender,
                    to_actor_id=recipient,
                    note=str(note or ""),
                    status="refused",
                    effective_posture=effective,
                    grant_scope=None,
                    grant_ref=None,
                    inbox_available=bool(policy.get("offer_inbox", True)),
                    reason=str(
                        policy.get("refusal_message")
                        or f"Recipient posture is '{effective}'; please leave an inbox drop instead."
                    ),
                    created_at=ts,
                    updated_at=ts,
                    expires_at=None,
                    made_by=sender,
                    responded_by=None,
                    room_session_id=None,
                )
                self._knocks[knock_id] = req.to_dict()
                self._save()
                return req

            granted, grant_ref, _caps = self.has_valid_grant(sender, recipient, grant=grant, now=now_dt)
            if policy.get("auto_join_with_grant") and granted:
                sess_id = self._open_session(recipient, sender, grant_scope=default_scope, ts=ts)
                req = KnockRequest(
                    knock_id=knock_id,
                    from_actor_id=sender,
                    to_actor_id=recipient,
                    note=str(note or ""),
                    status="auto_joined",
                    effective_posture=effective,
                    grant_scope=default_scope,
                    grant_ref=grant_ref,
                    inbox_available=True,
                    reason="Auto-joined open party room with active grant.",
                    created_at=ts,
                    updated_at=ts,
                    expires_at=None,
                    made_by=sender,
                    responded_by=recipient,
                    room_session_id=sess_id,
                )
                self._knocks[knock_id] = req.to_dict()
                self._save()
                return req

            expires_at = _iso(now_dt + timedelta(seconds=ttl_s))
            reason = (
                "Knock queued for recipient approval."
                if not policy.get("auto_join_with_grant")
                else "Room is open but sender has no active grant yet; knock queued for approval."
            )
            req = KnockRequest(
                knock_id=knock_id,
                from_actor_id=sender,
                to_actor_id=recipient,
                note=str(note or ""),
                status="pending",
                effective_posture=effective,
                grant_scope=None,
                grant_ref=grant_ref if granted else None,
                inbox_available=True,
                reason=reason,
                created_at=ts,
                updated_at=ts,
                expires_at=expires_at,
                made_by=sender,
                responded_by=None,
                room_session_id=None,
            )
            self._knocks[knock_id] = req.to_dict()
            self._save()
            return req

    def respond_knock(
        self,
        knock_id: str,
        accept: bool,
        grant_scope: str = "view_draw",
        *,
        responded_by: str | None = None,
        now: str | datetime | None = None,
    ) -> KnockRequest:
        """Accept or decline a pending knock request."""
        kid = _clean_id(knock_id, "knock_id")
        now_dt = _now_dt(now)
        ts = _iso(now_dt)
        with self._lock:
            raw = self._knocks.get(kid)
            if raw is None:
                raise KeyError(f"unknown knock_id: {kid}")
            req = KnockRequest.from_dict(raw)
            if req.status != "pending":
                raise ValueError(f"knock {kid} is already {req.status}")
            if req.expires_at and self._is_expired(req.expires_at, now_dt):
                req.status = "expired"
                req.updated_at = ts
                req.reason = "Knock request expired before response."
                self._knocks[kid] = req.to_dict()
                self._save()
                raise ValueError(f"knock {kid} has expired")

            responder = str(responded_by or req.to_actor_id)
            req.responded_by = responder
            req.updated_at = ts

            if accept:
                grant_rec = self.grant_actor(
                    req.to_actor_id,
                    req.from_actor_id,
                    grant_scope=grant_scope,
                    made_by=responder,
                    now=now_dt,
                )
                sess_id = self._open_session(req.to_actor_id, req.from_actor_id, grant_scope=grant_scope, ts=ts)
                req.status = "accepted"
                req.grant_scope = grant_scope
                req.grant_ref = grant_rec["grant_ref"]
                req.room_session_id = sess_id
                req.reason = f"Accepted knock with scope '{grant_scope}'."
                if req.from_actor_id not in self._roster:
                    self.roster_upsert(
                        req.from_actor_id,
                        display_name=req.from_actor_id,
                        grant_scopes=[grant_scope],
                        made_by=responder,
                        now=now_dt,
                    )
            else:
                req.status = "declined"
                req.reason = "Knock declined by recipient; inbox drop remains available if granted."

            self._knocks[kid] = req.to_dict()
            self._save()
            return req

    # ------------------------------------------------------------------ Persistent Contacts / Actors Roster

    def roster_upsert(
        self,
        actor_id: str,
        *,
        display_name: str | None = None,
        kind: str | None = None,
        relationship: str | None = None,
        presence_status: str | None = None,
        activity: str | None = None,
        posture: str | None = None,
        schedule_availability: Any = None,
        share_link: str | None = None,
        grant_scopes: list[str] | None = None,
        tags: list[str] | None = None,
        metadata: dict[str, Any] | None = None,
        made_by: str | None = None,
        now: str | datetime | None = None,
    ) -> dict[str, Any]:
        """Persist or update any actor (friend, coworker, AI, remote peer) in the roster."""
        aid = _clean_id(actor_id, "actor_id")
        pol = self.policies()
        ts = _iso(_now_dt(now))
        status_catalog = pol.get("presence_statuses") or {}
        default_status = str(pol.get("default_presence_status") or "online")
        default_posture = str(pol.get("default_posture") or "knock")

        with self._lock:
            existing = copy.deepcopy(self._roster.get(aid) or {})
            room = self._rooms.get(aid) or {}

            next_status = str(presence_status or existing.get("presence_status") or default_status).strip()
            status_meta = status_catalog.get(next_status.lower())
            is_online = bool(status_meta.get("online", True)) if isinstance(status_meta, dict) else (next_status.lower() != "offline")

            next_posture = (
                _normalize_posture_token(posture, pol)
                if posture is not None
                else str(existing.get("posture") or room.get("posture") or default_posture)
            )
            next_sched = (
                copy.deepcopy(schedule_availability)
                if schedule_availability is not None
                else copy.deepcopy(existing.get("schedule_availability", room.get("schedule_availability")))
            )
            effective = resolve_effective_posture(next_posture, next_sched, policies=pol)

            merged_meta = dict(existing.get("metadata") or {})
            if isinstance(metadata, dict):
                merged_meta.update(metadata)

            entry = {
                "actor_id": aid,
                "display_name": str(display_name or existing.get("display_name") or aid).strip(),
                "kind": str(kind or existing.get("kind") or "actor").strip(),
                "relationship": str(relationship or existing.get("relationship") or "contact").strip(),
                "presence_status": next_status,
                "online": is_online,
                "activity": str(activity if activity is not None else existing.get("activity") or ""),
                "posture": next_posture,
                "schedule_availability": next_sched,
                "effective_posture": effective,
                "share_link": share_link if share_link is not None else existing.get("share_link"),
                "grant_scopes": (
                    [str(s) for s in grant_scopes]
                    if grant_scopes is not None
                    else list(existing.get("grant_scopes") or [])
                ),
                "tags": [str(t) for t in tags] if tags is not None else list(existing.get("tags") or []),
                "metadata": merged_meta,
                "made_by": str(made_by or existing.get("made_by") or aid),
                "created_at": str(existing.get("created_at") or ts),
                "last_seen_at": ts if is_online else str(existing.get("last_seen_at") or ts),
                "updated_at": ts,
            }
            self._roster[aid] = entry
            if posture is not None or schedule_availability is not None:
                self._rooms[aid] = {
                    "actor_id": aid,
                    "posture": next_posture,
                    "schedule_availability": copy.deepcopy(next_sched),
                    "effective_posture": effective,
                    "updated_at": ts,
                }
            self._save()
            return copy.deepcopy(entry)

    def roster_presence(
        self,
        actor_id: str,
        presence_status: str,
        *,
        activity: str | None = None,
        schedule_availability: Any = None,
        share_link: str | None = None,
        now: str | datetime | None = None,
    ) -> dict[str, Any]:
        """Update live presence (`online`, `working`, `playing`, `dnd`, `offline`, etc.) for an actor."""
        return self.roster_upsert(
            actor_id,
            presence_status=presence_status,
            activity=activity,
            schedule_availability=schedule_availability,
            share_link=share_link,
            now=now,
        )

    def roster_list(
        self,
        *,
        kind: str | None = None,
        relationship: str | None = None,
        status: str | None = None,
        online_only: bool = False,
        tag: str | None = None,
    ) -> list[dict[str, Any]]:
        """List saved roster actors with live status, effective posture, and share links."""
        pol = self.policies()
        status_catalog = pol.get("presence_statuses") or {}
        with self._lock:
            out: list[dict[str, Any]] = []
            for aid, row in self._roster.items():
                entry = copy.deepcopy(row)
                posture_info = self.get_posture(aid)
                entry["posture"] = posture_info["configured_posture"]
                entry["effective_posture"] = posture_info["effective_posture"]
                if kind is not None and entry.get("kind") != kind:
                    continue
                if relationship is not None and entry.get("relationship") != relationship:
                    continue
                if status is not None and str(entry.get("presence_status") or "").lower() != str(status).lower():
                    continue
                if online_only and not entry.get("online"):
                    continue
                if tag is not None and tag not in (entry.get("tags") or []):
                    continue
                out.append(entry)

        def _sort_key(item: dict[str, Any]) -> tuple[int, str, str]:
            st = str(item.get("presence_status") or "offline").lower()
            meta = status_catalog.get(st)
            rank = int(meta.get("rank", 60)) if isinstance(meta, dict) else (30 if item.get("online") else 100)
            return (rank, str(item.get("display_name") or "").lower(), str(item.get("actor_id") or ""))

        out.sort(key=_sort_key)
        return out

    def party_status(
        self,
        actor_id: str | None = None,
        *,
        schedule_availability: Any = None,
    ) -> dict[str, Any]:
        """Return live party room posture, active sessions, pending knocks, and roster summary."""
        with self._lock:
            if actor_id:
                posture_info = self.get_posture(actor_id, schedule_availability=schedule_availability)
                pending = [
                    copy.deepcopy(k)
                    for k in self._knocks.values()
                    if k.get("to_actor_id") == actor_id and k.get("status") == "pending"
                ]
                sessions = list((self._sessions.get(actor_id) or {}).values())
                return {
                    "ok": True,
                    "actor_id": actor_id,
                    "posture": posture_info["configured_posture"],
                    "effective_posture": posture_info["effective_posture"],
                    "schedule_availability": posture_info["schedule_availability"],
                    "policy": posture_info["policy"],
                    "active_sessions": copy.deepcopy(sessions),
                    "pending_knocks": pending,
                    "roster_count": len(self._roster),
                }
            rooms = {aid: self.get_posture(aid) for aid in sorted(self._rooms)}
            pending_all = [
                copy.deepcopy(k) for k in self._knocks.values() if k.get("status") == "pending"
            ]
            return {
                "ok": True,
                "rooms": rooms,
                "active_sessions": copy.deepcopy(self._sessions),
                "pending_knocks": pending_all,
                "roster_count": len(self._roster),
            }


# ------------------------------------------------------------------ Default Store & Module API

_DEFAULT_STORE: PartyRoomStore | None = None


def get_default_store() -> PartyRoomStore:
    global _DEFAULT_STORE
    if _DEFAULT_STORE is None:
        _DEFAULT_STORE = PartyRoomStore()
    return _DEFAULT_STORE


def set_default_store(store: PartyRoomStore | None) -> None:
    global _DEFAULT_STORE
    _DEFAULT_STORE = store


def set_posture(
    actor_id: str,
    posture: str,
    schedule_availability: Any = None,
    *,
    store: PartyRoomStore | None = None,
    now: str | datetime | None = None,
) -> dict[str, Any]:
    return (store or get_default_store()).set_posture(
        actor_id, posture, schedule_availability=schedule_availability, now=now
    )


def knock(
    from_actor_id: str,
    to_actor_id: str,
    note: str = "",
    *,
    store: PartyRoomStore | None = None,
    schedule_availability: Any = None,
    grant: Any = None,
    grant_scope: str | None = None,
    now: str | datetime | None = None,
) -> KnockRequest:
    return (store or get_default_store()).knock(
        from_actor_id,
        to_actor_id,
        note=note,
        schedule_availability=schedule_availability,
        grant=grant,
        grant_scope=grant_scope,
        now=now,
    )


def respond_knock(
    knock_id: str,
    accept: bool,
    grant_scope: str = "view_draw",
    *,
    store: PartyRoomStore | None = None,
    responded_by: str | None = None,
    now: str | datetime | None = None,
) -> KnockRequest:
    return (store or get_default_store()).respond_knock(
        knock_id, accept, grant_scope=grant_scope, responded_by=responded_by, now=now
    )


def roster_upsert(
    actor_id: str,
    *,
    store: PartyRoomStore | None = None,
    **kwargs: Any,
) -> dict[str, Any]:
    return (store or get_default_store()).roster_upsert(actor_id, **kwargs)


def roster_list(
    *,
    store: PartyRoomStore | None = None,
    **kwargs: Any,
) -> list[dict[str, Any]]:
    return (store or get_default_store()).roster_list(**kwargs)


def roster_presence(
    actor_id: str,
    presence_status: str,
    *,
    store: PartyRoomStore | None = None,
    **kwargs: Any,
) -> dict[str, Any]:
    return (store or get_default_store()).roster_presence(actor_id, presence_status, **kwargs)


def party_status(
    actor_id: str | None = None,
    *,
    store: PartyRoomStore | None = None,
    schedule_availability: Any = None,
) -> dict[str, Any]:
    return (store or get_default_store()).party_status(actor_id, schedule_availability=schedule_availability)


__all__ = [
    "KnockRequest",
    "PARTY_POLICIES_PATH",
    "PartyRoomStore",
    "get_default_store",
    "knock",
    "load_party_policies",
    "party_status",
    "posture_policy_of",
    "posture_priority_of",
    "resolve_effective_posture",
    "resolve_grant_scope_capabilities",
    "respond_knock",
    "roster_list",
    "roster_presence",
    "roster_upsert",
    "set_default_store",
    "set_posture",
]
