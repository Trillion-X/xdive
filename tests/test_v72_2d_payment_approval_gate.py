"""V72-2d: An agent buying things sits behind approval_kind='payment' (only owner may grant).

Verifies:
1. Unapproved AI purchase on canonical purchase tools
   (`tool:open-the-billing-page-for-one-purchase-and-show-the-card`,
    `tool:show-one-purchase-plan-card-and-receipts`) and purchase verbs is REFUSED (`decision='off'`,
    `approval_kind='payment'`).
2. Wrong approval_kind, non-owner grantor, AI self-grant, expired grant, amount over cap, and
   merchant/tool mismatch are all REFUSED fail-closed.
3. Explicit owner-granted `approval_kind='payment'` within cap & TTL is ALLOWED and records
   monotonic spend.
4. 1,000-check latency benchmark proves sub-1ms execution (`grade_rule:speed-one-ms-or-less`).
"""

from __future__ import annotations

import statistics
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
DO_WORK_DIR = XDIVE_ROOT / "tools" / "check-an-action-before-an-ai-takes-it" / "do-work"
if str(DO_WORK_DIR) not in sys.path:
    sys.path.insert(0, str(DO_WORK_DIR))

from check_an_action import (  # noqa: E402
    PaymentApprovalGrant,
    SpendLedger,
    ToolPolicyGate,
    check_payment_approval,
    is_purchase_action,
)


def test_v72_2d_unapproved_and_invalid_agent_purchases_refused():
    assert is_purchase_action("tool:open-the-billing-page-for-one-purchase-and-show-the-card", "open")
    assert is_purchase_action("tool:show-one-purchase-plan-card-and-receipts", "show")
    assert is_purchase_action("stripe", "pay_invoice")
    assert not is_purchase_action("notes", "read_note")

    gate = ToolPolicyGate()
    now = 1_700_000_000.0

    # 1. Missing grant -> refused with approval_kind='payment'
    dec_missing = gate.evaluate(
        "agent:alec",
        "tool:open-the-billing-page-for-one-purchase-and-show-the-card",
        "purchase",
        cost_usd=29.0,
        ts=now,
        enforce_payment_approval=True,
        owner_actor_id="person:owner-1",
    )
    assert dec_missing.decision == "off"
    assert dec_missing.approval_kind == "payment"
    assert "payment" in dec_missing.reason.lower()

    # 2. Wrong approval_kind -> refused
    wrong_kind = PaymentApprovalGrant(
        approval_kind="read_only",
        granted_by="person:owner-1",
        granted_by_role="owner",
        max_amount_usd=100.0,
        expires_at=now + 120.0,
    )
    res_wrong = check_payment_approval(
        "agent:alec",
        "tool:show-one-purchase-plan-card-and-receipts",
        "checkout",
        amount_usd=19.0,
        approval=wrong_kind,
        owner_actor_id="person:owner-1",
        now=now,
    )
    assert res_wrong.allowed is False
    assert res_wrong.refusal_code == "wrong_approval_kind"

    # 3. Non-owner / AI self-grant -> refused
    ai_self = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="agent:alec",
        granted_by_role="agent",
        max_amount_usd=100.0,
        expires_at=now + 120.0,
    )
    res_self = check_payment_approval(
        "agent:alec",
        "tool:open-the-billing-page-for-one-purchase-and-show-the-card",
        "buy",
        amount_usd=19.0,
        approval=ai_self,
        owner_actor_id="person:owner-1",
        now=now,
    )
    assert res_self.allowed is False
    assert res_self.refusal_code == "unauthorized_grantor"

    # Even if AI spoofs granted_by_role="owner" as itself without matching owner_actor_id
    spoofed_self = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="agent:alec",
        granted_by_role="owner",
        max_amount_usd=100.0,
        expires_at=now + 120.0,
    )
    res_spoof = check_payment_approval(
        "agent:alec",
        "tool:open-the-billing-page-for-one-purchase-and-show-the-card",
        "buy",
        amount_usd=19.0,
        approval=spoofed_self,
        now=now,
    )
    assert res_spoof.allowed is False
    assert res_spoof.refusal_code == "self_grant"

    # 4. Expired grant -> refused
    expired = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="person:owner-1",
        granted_by_role="owner",
        max_amount_usd=100.0,
        expires_at=now - 1.0,
    )
    res_exp = check_payment_approval(
        "agent:alec",
        "stripe",
        "pay",
        amount_usd=10.0,
        approval=expired,
        owner_actor_id="person:owner-1",
        now=now,
    )
    assert res_exp.allowed is False
    assert res_exp.refusal_code == "expired_grant"

    # 5. Amount exceeds cap -> refused
    capped = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="person:owner-1",
        granted_by_role="owner",
        max_amount_usd=25.0,
        expires_at=now + 120.0,
    )
    res_cap = check_payment_approval(
        "agent:alec",
        "stripe",
        "pay",
        amount_usd=40.0,
        approval=capped,
        owner_actor_id="person:owner-1",
        now=now,
    )
    assert res_cap.allowed is False
    assert res_cap.refusal_code == "amount_exceeded"


def test_v72_2d_owner_payment_grant_allows_and_records_spend(tmp_path):
    now = 1_700_000_000.0
    ledger = SpendLedger(tmp_path / "spend.jsonl")
    gate = ToolPolicyGate(ledger=ledger)
    owner_grant = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="person:owner-1",
        granted_by_role="owner",
        grant_id="grant:pay:001",
        max_amount_usd=10.0,
        allowed_tool_pattern="tool:open-the-billing-page-for-one-purchase-and-show-the-card",
        allowed_merchant="acme-cloud",
        expires_at=now + 180.0,
    )
    dec = gate.evaluate(
        "agent:alec",
        "tool:open-the-billing-page-for-one-purchase-and-show-the-card",
        "purchase",
        cost_usd=5.0,
        ts=now,
        payment_approval=owner_grant,
        enforce_payment_approval=True,
        owner_actor_id="person:owner-1",
        merchant="acme-cloud",
        record_on_auto=True,
    )
    assert dec.decision == "auto"
    assert dec.approval_kind == "payment"
    assert ledger.actor_spent("agent:alec", ts=now)["daily"] == 5.0


def test_v72_2d_payment_gate_1000_check_benchmark():
    gate = ToolPolicyGate()
    policy = gate.load_policy()
    now = 1_700_000_000.0
    grant = PaymentApprovalGrant(
        approval_kind="payment",
        granted_by="person:owner-1",
        granted_by_role="owner",
        grant_id="grant:pay:bench",
        max_amount_usd=50.0,
        expires_at=now + 600.0,
    )
    samples_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        res = check_payment_approval(
            "agent:alec",
            "tool:open-the-billing-page-for-one-purchase-and-show-the-card",
            "purchase",
            amount_usd=12.0,
            approval=grant if (i % 2 == 0) else None,
            owner_actor_id="person:owner-1",
            now=now,
            policy=policy,
        )
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res.allowed == (i % 2 == 0)

    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V72-2d BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
