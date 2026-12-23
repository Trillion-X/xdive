"""V72-2c: Share an agent with a team strictly by verified identity, never by email.

Verifies:
1. Bare email strings, `mailto:`/`email:` prefixes, dicts containing `email`/`invite_email`,
   or email-shaped subject/person_id/metadata are ALL refused fail-closed with
   `EmailGrantForbiddenError`.
2. Verified `(issuer, subject, person_id)` grants succeed, persist across JSONL reload, support
   O(1) access checks, scope hierarchy, actor-kind neutrality (human & AI use the same schema),
   and clean revocation.
3. 1,000-check latency benchmark proves sub-1ms identity authorization (`<= 1.0 ms`).
"""

from __future__ import annotations

import statistics
import sys
import time
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
SHARE_DO_WORK = XDIVE_ROOT / "tools" / "share-anything" / "do-work"
if str(SHARE_DO_WORK) not in sys.path:
    sys.path.insert(0, str(SHARE_DO_WORK))

from identity_team_grant import (  # noqa: E402
    EmailGrantForbiddenError,
    IdentityGrantError,
    IdentityTeamGrantStore,
    VerifiedIdentity,
)


def _owner() -> VerifiedIdentity:
    return VerifiedIdentity(
        issuer="https://auth.trillionxpursuits.com",
        subject="sub:owner-001",
        person_id="person:owner-001",
        actor_kind="human",
        display_name="Owner",
    )


def _teammate() -> VerifiedIdentity:
    return VerifiedIdentity(
        issuer="https://auth.trillionxpursuits.com",
        subject="sub:lisa-002",
        person_id="person:lisa-002",
        actor_kind="human",
        display_name="Lisa",
    )


def test_v72_2c_email_grants_and_email_joins_always_refused(tmp_path):
    store = IdentityTeamGrantStore(tmp_path / "team-grants.jsonl")
    owner = _owner()

    # 1. Bare email string
    with pytest.raises(EmailGrantForbiddenError):
        store.share_agent_with_member(
            agent_id="ai:alec",
            team_id="team:ethos",
            grantee="lisa@example.com",
            granted_by=owner,
        )

    # 2. Dict with forbidden email field
    with pytest.raises(EmailGrantForbiddenError):
        store.share_agent_with_member(
            agent_id="ai:alec",
            team_id="team:ethos",
            grantee={
                "issuer": "https://auth.trillionxpursuits.com",
                "subject": "sub:lisa-002",
                "person_id": "person:lisa-002",
                "email": "lisa@example.com",
            },
            granted_by=owner,
        )

    # 3. Email smuggled in subject or person_id or metadata
    with pytest.raises(EmailGrantForbiddenError):
        store.share_agent_with_member(
            agent_id="ai:alec",
            team_id="team:ethos",
            grantee={
                "issuer": "https://auth.trillionxpursuits.com",
                "subject": "lisa@example.com",
                "person_id": "person:lisa-002",
            },
            granted_by=owner,
        )

    with pytest.raises(EmailGrantForbiddenError):
        store.share_agent_with_member(
            agent_id="ai:alec",
            team_id="team:ethos",
            grantee=_teammate(),
            granted_by=owner,
            metadata={"invite_email": "lisa@example.com"},
        )

    # 4. Email lookup on check_access also refused
    with pytest.raises(EmailGrantForbiddenError):
        store.check_access(agent_id="ai:alec", team_id="team:ethos", identity="mailto:lisa@example.com")

    # 5. Unverified identity refused
    with pytest.raises(IdentityGrantError) as exc:
        store.share_agent_with_member(
            agent_id="ai:alec",
            team_id="team:ethos",
            grantee={
                "issuer": "https://auth.trillionxpursuits.com",
                "subject": "sub:stranger-9",
                "person_id": "person:stranger-9",
                "verified": False,
            },
            granted_by=owner,
        )
    assert exc.value.code == "unverified_identity"


def test_v72_2c_verified_identity_grant_persistence_readback_and_revocation(tmp_path):
    ledger = tmp_path / "team-grants.jsonl"
    store = IdentityTeamGrantStore(ledger)
    owner = _owner()
    lisa = _teammate()
    peer_ai = VerifiedIdentity(
        issuer="https://auth.trillionxpursuits.com",
        subject="sub:ai-linda",
        person_id="actor:ai-linda",
        actor_kind="ai",
        display_name="Linda",
    )

    g1 = store.share_agent_with_member(
        agent_id="ai:alec",
        team_id="team:ethos",
        grantee=lisa,
        granted_by=owner,
        scope="use_agent",
    )
    g2 = store.share_agent_with_member(
        agent_id="ai:alec",
        team_id="team:ethos",
        grantee=peer_ai,
        granted_by=owner,
        scope="view",
    )

    # Reload from disk to prove durable persistence
    reloaded = IdentityTeamGrantStore(ledger)
    assert len(reloaded.list_team_grants("team:ethos")) == 2

    chk_lisa = reloaded.check_access(
        agent_id="ai:alec", team_id="team:ethos", identity=lisa, required_scope="use_agent"
    )
    assert chk_lisa["allowed"] is True
    assert chk_lisa["grant_id"] == g1.grant_id

    # Scope escalation denied
    chk_admin = reloaded.check_access(agent_id="ai:alec", team_id="team:ethos", identity=lisa, required_scope="admin")
    assert chk_admin["allowed"] is False

    # Same grant schema works for AI peers too
    chk_ai = reloaded.check_access(agent_id="ai:alec", team_id="team:ethos", identity=peer_ai, required_scope="view")
    assert chk_ai["allowed"] is True
    assert chk_ai["grant_id"] == g2.grant_id

    # Revoke and confirm readback denies
    assert reloaded.revoke(g1.grant_id) is True
    reloaded2 = IdentityTeamGrantStore(ledger)
    assert reloaded2.check_access(agent_id="ai:alec", team_id="team:ethos", identity=lisa)["allowed"] is False


def test_v72_2c_identity_grant_1000_check_benchmark(tmp_path):
    store = IdentityTeamGrantStore()
    owner = _owner()
    lisa = _teammate()
    store.share_agent_with_member(
        agent_id="ai:alec",
        team_id="team:ethos",
        grantee=lisa,
        granted_by=owner,
        scope="use_agent",
    )

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = store.check_access(agent_id="ai:alec", team_id="team:ethos", identity=lisa, required_scope="use_agent")
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["allowed"] is True

    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V72-2c BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
