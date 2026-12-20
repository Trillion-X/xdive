"""V46-tl770: Every actor reads newest messages (seeds) from every chat before acting — harness-independent,
hooks-independent fail-closed PreActSeedGate + sub-1 ms verification benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "read-the-newest-seeds-about-a-subject" / "do-work" / "pre_act_seed_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_pre_act_seed_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


psg = _load_mod()


def test_v46_tl770_pre_act_seed_gate_all_chats_and_fail_closed(tmp_path) -> None:
    # Zero hardcoded harness/vendor names in pre_act_seed_gate.py
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "freefall", "openai"):
        assert banned not in src

    now = [1000.0]
    store = psg.SharedSeedsStore(tmp_path / "seeds.sqlite")
    gate = psg.PreActSeedGate(store, clock=lambda: now[0])
    try:
        # Seeds arrive from multiple chat surfaces (voice, web_chat, mobile_chat)
        store.put_seed(
            seed_id="seed-001",
            words="Captions should sit inside the black bars on vertical cuts.",
            at="2026-12-20T14:00:00Z",
            source="voice",
        )
        store.put_seed(
            seed_id="seed-002",
            words="Keep natural pauses on vertical captions unless I name one.",
            at="2026-12-20T14:15:00Z",
            source="mobile_chat",
        )
        gate.notify_seed_written()

        # 1. Acting without reading seeds fails closed (even with hooks off)
        with pytest.raises(psg.SeedsNotReadError):
            gate.run_gated_action(
                actor_id="ai:alec",
                subject="captions",
                receipt=None,
                action_fn=lambda: "should-not-run",
            )

        # 2. Reading newest seeds across all chats yields valid receipt covering newest seed first
        receipt = gate.read_for_actor("ai:alec", "captions", statement="Placing captions in bars and keeping pauses.")
        assert receipt.read_seed_ids == ["seed-002", "seed-001"]
        assert set(receipt.sources_covered) == {"voice", "mobile_chat"}

        ran = gate.run_gated_action(
            actor_id="ai:alec",
            subject="captions",
            receipt=receipt,
            action_fn=lambda: "applied-cleanly",
        )
        assert ran["result"] == "applied-cleanly"
        assert ran["verdict"]["allowed"] is True
        assert ran["verdict"]["newest_seed_id"] == "seed-002"
        assert ran["verdict"]["citation_line"].startswith("SEEDS-READ:")

        # 3. A newer message arrives from web_chat -> old receipt immediately becomes stale & fails closed!
        store.put_seed(
            seed_id="seed-003",
            words="Actually move captions 12px higher on the black bar.",
            at="2026-12-20T14:20:00Z",
            source="web_chat",
        )
        gate.notify_seed_written()
        with pytest.raises(psg.SeedsNotReadError):
            gate.verify_before_act(actor_id="ai:alec", subject="captions", receipt=receipt)

        # 4. Re-reading covers all 3 chat surfaces and succeeds
        fresh_receipt = gate.read_for_actor("ai:alec", "captions", statement="Moving captions 12px higher.")
        assert fresh_receipt.read_seed_ids == ["seed-003", "seed-002", "seed-001"]
        assert set(fresh_receipt.sources_covered) == {"voice", "mobile_chat", "web_chat"}
        v = gate.verify_before_act(actor_id="ai:alec", subject="captions", receipt=fresh_receipt)
        assert v["allowed"] is True and v["newest_seed_id"] == "seed-003"

        # 5. Expired receipt fails closed
        now[0] += 130.0
        with pytest.raises(psg.SeedsNotReadError):
            gate.verify_before_act(actor_id="ai:alec", subject="captions", receipt=fresh_receipt)
    finally:
        store.close()


def test_v46_tl770_sub_ms_gate_benchmark() -> None:
    store = psg.SharedSeedsStore(":memory:")
    gate = psg.PreActSeedGate(store)
    try:
        for i in range(25):
            store.put_seed(
                seed_id=f"seed-{i:03d}",
                words=f"Update {i} about captions and timing.",
                at=f"2026-12-20T14:{i:02d}:00Z",
                source="voice" if i % 2 == 0 else "web_chat",
            )
        gate.notify_seed_written()
        receipt = gate.read_for_actor("ai:alec", "captions", statement="Ready.")

        latencies_ms: list[float] = []
        for _ in range(1000):
            t0 = time.perf_counter_ns()
            verdict = gate.verify_before_act(actor_id="ai:alec", subject="captions", receipt=receipt)
            latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
            assert verdict["allowed"] is True

        latencies_ms.sort()
        p50 = latencies_ms[500]
        p99 = latencies_ms[990]
        mx = latencies_ms[-1]
        print(f"\n[BENCH V46-tl770 verify_before_act 1000-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
        assert p50 <= 1.0
        assert p99 <= 1.0
    finally:
        store.close()
