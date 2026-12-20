"""V72-2c: Share an agent with a team strictly by verified identity, never by email.

Rules enforced from open DATA in `read-data/party-policies.json` (`identity_team_grant`):
1. Every grantee and grantor is identified by verified `(issuer, subject, person_id)` (and optional `actor_id`),
   never by email address.
2. Any attempt to pass an email field (`email`, `email_address`, `user_email`, `invite_email`) or an email-shaped
   string (`alice@example.com`, `mailto:...`, `email:...`) as a subject, person_id, or grantee fails closed with
   `EmailGrantForbiddenError`.
3. Every actor (person, AI, service) uses the same grant schema (`actor_kind` is a recorded fact, never a branch).
4. Grants persist atomically to an append-only JSONL ledger (or in-memory store) with revocation and O(1) readback.
"""

from __future__ import annotations

import json
import os
import re
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DEFAULT_POLICIES_PATH = Path(__file__).resolve().parents[1] / "read-data" / "party-policies.json"
_EMAIL_PREFIX_RE = re.compile(r"^(?:mailto:|email:)", re.IGNORECASE)


class IdentityGrantError(ValueError):
    """Base error for invalid identity-based team/agent share grants."""

    def __init__(self, message: str, code: str = "invalid_grant"):
        super().__init__(message)
        self.code = code


class EmailGrantForbiddenError(IdentityGrantError):
    """Raised when a caller attempts to join people or grant agent/team access by email."""

    def __init__(self, message: str):
        super().__init__(message, code="email_forbidden")


def load_identity_grant_policy(path: str | Path | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_POLICIES_PATH
    raw = json.loads(target.read_text(encoding="utf-8"))
    return dict(raw.get("identity_team_grant") or {})


def looks_like_email(value: Any, email_re: re.Pattern[str]) -> bool:
    if not isinstance(value, str):
        return False
    s = value.strip()
    if not s:
        return False
    if _EMAIL_PREFIX_RE.match(s):
        return True
    return bool(email_re.match(s))


@dataclass(frozen=True)
class VerifiedIdentity:
    """Canonical verified actor identity: bound by (issuer, subject, person_id)."""

    issuer: str
    subject: str
    person_id: str
    actor_kind: str = "human"
    display_name: str = ""
    verified: bool = True

    def key(self) -> tuple[str, str]:
        return (self.issuer.strip(), self.subject.strip())

    def to_dict(self) -> dict[str, Any]:
        return {
            "issuer": self.issuer,
            "subject": self.subject,
            "person_id": self.person_id,
            "actor_kind": self.actor_kind,
            "display_name": self.display_name,
            "verified": self.verified,
        }


@dataclass
class TeamAgentGrant:
    grant_id: str
    agent_id: str
    team_id: str
    grantee: VerifiedIdentity
    granted_by: VerifiedIdentity
    scope: str
    created_at: str
    revoked: bool = False
    revoked_at: str | None = None
    metadata: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "grant_id": self.grant_id,
            "agent_id": self.agent_id,
            "team_id": self.team_id,
            "grantee": self.grantee.to_dict(),
            "granted_by": self.granted_by.to_dict(),
            "scope": self.scope,
            "created_at": self.created_at,
            "revoked": self.revoked,
            "revoked_at": self.revoked_at,
            "metadata": dict(self.metadata),
        }


def validate_verified_identity(
    raw: VerifiedIdentity | dict[str, Any] | str,
    *,
    policy: dict[str, Any] | None = None,
) -> VerifiedIdentity:
    """Validate and normalize an identity object; fail closed on any email field or email string."""
    cfg = policy if policy is not None else load_identity_grant_policy()
    refusals = cfg.get("refusal_reasons") or {}
    email_re = re.compile(str(cfg.get("email_regex") or r"^[^\s@]+@[^\s@]+\.[^\s@]+$"))
    forbidden_fields = {str(k).lower() for k in (cfg.get("forbidden_grant_fields") or ("email",))}
    email_msg = str(refusals.get("email_forbidden") or "Grant refused: never grant access by email.")

    if isinstance(raw, str):
        if looks_like_email(raw, email_re):
            raise EmailGrantForbiddenError(email_msg)
        raise IdentityGrantError(
            str(refusals.get("missing_identity") or "Grant refused: verified identity object required."),
            code="missing_identity",
        )

    if isinstance(raw, VerifiedIdentity):
        data = raw.to_dict()
    elif isinstance(raw, dict):
        for k, v in raw.items():
            if str(k).strip().lower() in forbidden_fields:
                raise EmailGrantForbiddenError(email_msg)
            if isinstance(v, str) and looks_like_email(v, email_re):
                raise EmailGrantForbiddenError(email_msg)
        data = raw
    else:
        raise IdentityGrantError(
            str(refusals.get("missing_identity") or "Grant refused: verified identity object required."),
            code="missing_identity",
        )

    for fld in ("issuer", "subject", "person_id", "display_name"):
        val = data.get(fld)
        if isinstance(val, str) and looks_like_email(val, email_re):
            raise EmailGrantForbiddenError(email_msg)

    issuer = str(data.get("issuer") or "").strip()
    subject = str(data.get("subject") or "").strip()
    person_id = str(data.get("person_id") or "").strip()
    if not issuer or not subject or not person_id:
        raise IdentityGrantError(
            str(refusals.get("missing_identity") or "Grant refused: issuer, subject, and person_id are required."),
            code="missing_identity",
        )

    if bool(cfg.get("require_verified_identity", True)) and not bool(data.get("verified", True)):
        raise IdentityGrantError(
            str(refusals.get("unverified_identity") or "Grant refused: identity must be verified."),
            code="unverified_identity",
        )

    return VerifiedIdentity(
        issuer=issuer,
        subject=subject,
        person_id=person_id,
        actor_kind=str(data.get("actor_kind") or "human").strip() or "human",
        display_name=str(data.get("display_name") or "").strip(),
        verified=bool(data.get("verified", True)),
    )


class IdentityTeamGrantStore:
    """Identity-only team/agent share grant store with fail-closed email rejection."""

    def __init__(
        self,
        ledger_path: str | Path | None = None,
        *,
        policy: dict[str, Any] | None = None,
    ):
        self.ledger_path = Path(ledger_path) if ledger_path is not None else None
        self.policy = policy if policy is not None else load_identity_grant_policy()
        self._grants: dict[str, TeamAgentGrant] = {}
        # Index by (agent_id, team_id, issuer, subject) -> grant_id for O(1) authorization reads
        self._active_index: dict[tuple[str, str, str, str], str] = {}
        if self.ledger_path is not None and self.ledger_path.is_file():
            self._load()

    def _append_event(self, event: dict[str, Any]) -> None:
        if self.ledger_path is None:
            return
        self.ledger_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(self.ledger_path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")

    def _load(self) -> None:
        assert self.ledger_path is not None
        for raw_line in self.ledger_path.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line:
                continue
            ev = json.loads(line)
            kind = ev.get("event")
            if kind == "grant":
                g_row = ev["grant"]
                grantee = VerifiedIdentity(**g_row["grantee"])
                grantor = VerifiedIdentity(**g_row["granted_by"])
                grant = TeamAgentGrant(
                    grant_id=g_row["grant_id"],
                    agent_id=g_row["agent_id"],
                    team_id=g_row["team_id"],
                    grantee=grantee,
                    granted_by=grantor,
                    scope=g_row["scope"],
                    created_at=g_row["created_at"],
                    revoked=bool(g_row.get("revoked", False)),
                    revoked_at=g_row.get("revoked_at"),
                    metadata=dict(g_row.get("metadata") or {}),
                )
                self._grants[grant.grant_id] = grant
                if not grant.revoked:
                    self._active_index[(grant.agent_id, grant.team_id, grantee.issuer, grantee.subject)] = grant.grant_id
            elif kind == "revoke":
                gid = str(ev.get("grant_id") or "")
                grant = self._grants.get(gid)
                if grant is not None:
                    grant.revoked = True
                    grant.revoked_at = str(ev.get("revoked_at") or "")
                    self._active_index.pop(
                        (grant.agent_id, grant.team_id, grant.grantee.issuer, grant.grantee.subject),
                        None,
                    )

    def share_agent_with_member(
        self,
        *,
        agent_id: str,
        team_id: str,
        grantee: VerifiedIdentity | dict[str, Any] | str,
        granted_by: VerifiedIdentity | dict[str, Any] | str,
        scope: str = "use_agent",
        metadata: dict[str, Any] | None = None,
    ) -> TeamAgentGrant:
        """Grant `grantee` (strictly verified identity, never email) access to `agent_id` in `team_id`."""
        cfg = self.policy
        refusals = cfg.get("refusal_reasons") or {}
        allowed_scopes = set(cfg.get("allowed_team_scopes") or ("view", "use_agent", "co_edit", "admin"))
        clean_scope = str(scope or "").strip()
        if clean_scope not in allowed_scopes:
            raise IdentityGrantError(
                str(refusals.get("invalid_scope") or f"Invalid scope '{clean_scope}'."),
                code="invalid_scope",
            )
        if metadata is not None:
            email_re = re.compile(str(cfg.get("email_regex") or r"^[^\s@]+@[^\s@]+\.[^\s@]+$"))
            forbidden_fields = {str(k).lower() for k in (cfg.get("forbidden_grant_fields") or ("email",))}
            for k, v in metadata.items():
                if str(k).strip().lower() in forbidden_fields or (isinstance(v, str) and looks_like_email(v, email_re)):
                    raise EmailGrantForbiddenError(
                        str(refusals.get("email_forbidden") or "Grant refused: never grant access by email.")
                    )

        clean_grantee = validate_verified_identity(grantee, policy=cfg)
        clean_grantor = validate_verified_identity(granted_by, policy=cfg)

        clean_agent = str(agent_id or "").strip()
        clean_team = str(team_id or "").strip()
        if not clean_agent or not clean_team:
            raise IdentityGrantError("agent_id and team_id must be non-empty", code="missing_target")

        now_iso = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
        grant = TeamAgentGrant(
            grant_id=f"grant:team-agent:{uuid.uuid4().hex[:12]}",
            agent_id=clean_agent,
            team_id=clean_team,
            grantee=clean_grantee,
            granted_by=clean_grantor,
            scope=clean_scope,
            created_at=now_iso,
            metadata=dict(metadata or {}),
        )
        self._grants[grant.grant_id] = grant
        self._active_index[(clean_agent, clean_team, clean_grantee.issuer, clean_grantee.subject)] = grant.grant_id
        self._append_event({"event": "grant", "grant": grant.to_dict()})
        return grant

    def revoke(self, grant_id: str) -> bool:
        grant = self._grants.get(grant_id)
        if grant is None or grant.revoked:
            return False
        grant.revoked = True
        grant.revoked_at = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
        self._active_index.pop(
            (grant.agent_id, grant.team_id, grant.grantee.issuer, grant.grantee.subject),
            None,
        )
        self._append_event({"event": "revoke", "grant_id": grant_id, "revoked_at": grant.revoked_at})
        return True

    def check_access(
        self,
        *,
        agent_id: str,
        team_id: str,
        identity: VerifiedIdentity | dict[str, Any] | str,
        required_scope: str | None = None,
    ) -> dict[str, Any]:
        """O(1) identity-bound authorization read. Refuses bare email lookups fail-closed."""
        t0 = time.perf_counter()
        clean_id = validate_verified_identity(identity, policy=self.policy)
        gid = self._active_index.get((str(agent_id).strip(), str(team_id).strip(), clean_id.issuer, clean_id.subject))
        grant = self._grants.get(gid) if gid else None
        if grant is None or grant.revoked:
            return {
                "allowed": False,
                "reason": "no active identity grant for this (issuer, subject)",
                "grant_id": None,
                "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
            }
        # Bind check strictly on person_id parity as well (never join on email)
        if grant.grantee.person_id != clean_id.person_id:
            return {
                "allowed": False,
                "reason": "person_id does not match granted verified identity",
                "grant_id": grant.grant_id,
                "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
            }
        scope_rank = {"view": 1, "use_agent": 2, "co_edit": 3, "admin": 4}
        if required_scope is not None:
            if scope_rank.get(grant.scope, 0) < scope_rank.get(required_scope, 99):
                return {
                    "allowed": False,
                    "reason": f"grant scope '{grant.scope}' does not satisfy required '{required_scope}'",
                    "grant_id": grant.grant_id,
                    "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
                }
        return {
            "allowed": True,
            "reason": "verified identity grant active",
            "grant_id": grant.grant_id,
            "scope": grant.scope,
            "person_id": grant.grantee.person_id,
            "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
        }

    def list_team_grants(self, team_id: str, *, include_revoked: bool = False) -> list[dict[str, Any]]:
        return [
            g.to_dict()
            for g in self._grants.values()
            if g.team_id == team_id and (include_revoked or not g.revoked)
        ]
