"""V30 tests & benchmark: self-reference guard, AI-to-AI 3-hop cap with SQLite cause-row
readback, and spoken correction starting workflow:make-a-correction-hold-everywhere with
correction_run_id recorded beside the seeds row (Node + Python parity)."""

from __future__ import annotations

import json
import statistics
import subprocess
import sys
import time
from pathlib import Path

XDIVE_ROOT = Path(__file__).resolve().parents[1]
KEEP_WAKE_DO_WORK = XDIVE_ROOT / "tools" / "keep-and-wake-ai-sessions-on-this-computer" / "do-work"
LINE_ROUTING_MJS = XDIVE_ROOT / "tools" / "keep-and-wake-ai-sessions-on-this-computer" / "harness" / "line-routing.mjs"
if str(KEEP_WAKE_DO_WORK) not in sys.path:
    sys.path.insert(0, str(KEEP_WAKE_DO_WORK))

import v30_line_routing as v30  # noqa: E402


def test_v30_self_reference_guard_and_three_hop_cap_readback(tmp_path: Path) -> None:
    data = v30.load_line_routing_data()
    assert data["person_by"] == "person"
    assert data["answer_by"] == "ai"
    assert data["max_hops"] == 3
    assert data["correction_workflow"] == "workflow:make-a-correction-hold-everywhere"

    # 1. Self-reference guard: AI answer mentioning AI names wakes 0 AIs and NEVER triggers correction
    ai_answer = {
        "by": "ai",
        "text": "Alec tell Lisa: no, change that word everywhere right now",
        "cause_id": "cause:self-ref-1",
        "hop": 1,
    }
    assert v30.is_line_from_person(ai_answer) is False
    assert v30.is_answer_row(ai_answer) is True
    assert v30.ai_names_to_wake(ai_answer, ["Alec", "Lisa", "Robbie"]) == []
    assert v30.is_spoken_correction(ai_answer) is False

    store = v30.LineRoutingStore(tmp_path / "v30.sqlite")
    try:
        refused_corr = v30.record_seed_and_start_correction(ai_answer, store=store)
        assert refused_corr["started"] is False
        assert refused_corr["reason"] == "answer_row_refused_by_self_reference_guard"
        assert refused_corr["correction_run_id"] is None

        # 2. Live 3-hop cap readback via SQLite cause_rows
        cause_id = "cause:relay-chain-001"
        actors = ["person", "Alec", "Lisa", "Robbie", "Maya"]

        def do_relay(hop: int) -> dict:
            return store.record_cause_row(
                cause_id=cause_id,
                by="person" if hop == 0 else "ai",
                hop=hop,
                from_actor=actors[hop],
                to_actor=actors[hop + 1],
                text=f"relay hop {hop}",
                allowed=True,
            )

        chain = v30.run_chain_to_cap(do_relay)
        assert chain["relays"] == 3
        assert chain["refused"]["allowed"] is False
        assert chain["refused"]["hop"] == 3
        assert chain["refused"]["stopped_at"] == 3
        assert chain["refused"]["why"] == "the cause chain reached max_hops"

        # Record the refused 4th attempt (hop=3) and verify SQLite readback
        store.record_cause_row(
            cause_id=cause_id,
            by="ai",
            hop=3,
            from_actor=actors[3],
            to_actor=actors[4],
            text="relay hop 3 should stop",
            allowed=False,
            refusal_why=chain["refused"]["why"],
        )
        readback = store.read_chain(cause_id)
        assert len(readback) == 4
        assert [r["hop"] for r in readback] == [0, 1, 2, 3]
        assert [r["allowed"] for r in readback] == [True, True, True, False]
        assert readback[-1]["refusal_why"] == "the cause chain reached max_hops"
    finally:
        store.close()


def test_v30_spoken_correction_starts_workflow_and_writes_seed_run_id(tmp_path: Path) -> None:
    store = v30.LineRoutingStore(tmp_path / "v30-seeds.sqlite")
    started_calls: list[dict] = []

    def fake_start(payload: dict) -> dict:
        started_calls.append(payload)
        return {"run_id": "run:corr-20261220-001"}

    try:
        person_correction = {
            "by": "person",
            "speaker": "Jibran",
            "text": "No, change that word to workspace and make that hold everywhere",
            "cause_id": "cause:corr-1",
            "seed_id": "seed:corr-1",
            "hop": 0,
            "is_correction": True,
        }
        res = v30.record_seed_and_start_correction(
            person_correction,
            start_workflow=fake_start,
            store=store,
        )
        assert res["started"] is True
        assert res["workflow"] == "workflow:make-a-correction-hold-everywhere"
        assert res["correction_run_id"] == "run:corr-20261220-001"
        assert len(started_calls) == 1
        assert started_calls[0]["workflow"] == "workflow:make-a-correction-hold-everywhere"

        # Read back directly from SQLite seeds table
        seed_row = store.read_seed("seed:corr-1")
        assert seed_row is not None
        assert seed_row["correction_run_id"] == "run:corr-20261220-001"
        assert seed_row["workflow_id"] == "workflow:make-a-correction-hold-everywhere"
        assert seed_row["speaker"] == "Jibran"
        assert seed_row["cause_id"] == "cause:corr-1"

        # Whoever heard the line says that it is a correction. Its words alone start nothing.
        normal_line = {**person_correction, "text": "Alec, no, change that everywhere", "is_correction": False}
        assert v30.ai_names_to_wake(normal_line, ["Alec", "Lisa"]) == ["Alec"]
        res_normal = v30.record_seed_and_start_correction(normal_line, start_workflow=fake_start, store=store)
        assert res_normal["started"] is False
        assert res_normal["reason"] == "not_a_spoken_correction"
        assert len(started_calls) == 1
    finally:
        store.close()


def test_v30_node_mjs_parity_and_1000_check_latency_benchmark() -> None:
    """Verify Node `harness/line-routing.mjs` matches Python identically and benchmark 1,000 checks."""
    script = f"""
    import * as lr from {json.dumps(LINE_ROUTING_MJS.as_uri())};
    const wokeFromAi = lr.aiNamesToWake({{ by: 'ai', text: 'Alec ask Lisa' }}, ['Alec', 'Lisa']);
    const wokeFromPerson = lr.aiNamesToWake({{ by: 'person', text: 'Alec ask Lisa' }}, ['Alec', 'Lisa']);
    const chain = lr.runChainToCap(h => h + 1);
    const writtenSeeds = [];
    const started = await lr.recordSeedAndStartCorrection(
      {{ by: 'person', speaker: 'Jibran', seed_id: 'seed:js-1', cause_id: 'cause:js-1', text: 'Stop saying assistant, always use teammate', is_correction: true }},
      {{
        startWorkflow: async (p) => ({{ run_id: 'run:js-corr-1', workflow: p.workflow }}),
        writeSeed: async (s) => writtenSeeds.push(s),
      }},
    );
    const blockedAi = await lr.recordSeedAndStartCorrection(
      {{ by: 'ai', text: 'Stop saying assistant' }},
    );
    console.log(JSON.stringify({{ wokeFromAi, wokeFromPerson, chain, started, writtenSeeds, blockedAi }}));
    """
    proc = subprocess.run(["node", "--input-type=module", "-e", script], capture_output=True, text=True, check=True)
    out = json.loads(proc.stdout.strip())
    assert out["wokeFromAi"] == []
    assert out["wokeFromPerson"] == ["Alec", "Lisa"]
    assert out["chain"]["relays"] == 3
    assert out["chain"]["refused"]["stopped_at"] == 3
    assert out["started"]["started"] is True
    assert out["started"]["workflow"] == "workflow:make-a-correction-hold-everywhere"
    assert out["started"]["correction_run_id"] == "run:js-corr-1"
    assert out["writtenSeeds"][0]["correction_run_id"] == "run:js-corr-1"
    assert out["blockedAi"]["started"] is False
    assert out["blockedAi"]["reason"] == "answer_row_refused_by_self_reference_guard"

    # Benchmark 1,000 routing + correction checks in Python
    data = v30.load_line_routing_data()
    samples = [
        {"by": "person", "text": "Alec fix the build"},
        {"by": "ai", "text": "Alec told Lisa to stop saying foo"},
        {"by": "person", "text": "No, change that button label everywhere"},
    ]
    lat_us: list[float] = []
    for i in range(1000):
        row = samples[i % len(samples)]
        t0 = time.perf_counter_ns()
        v30.ai_names_to_wake(row, ["Alec", "Lisa", "Robbie"], data)
        v30.may_relay(i % 4, data=data)
        v30.is_spoken_correction(row, data)
        lat_us.append((time.perf_counter_ns() - t0) / 1000.0)
    lat_us.sort()
    p50 = statistics.median(lat_us)
    p99 = lat_us[int(0.99 * (len(lat_us) - 1))]
    print(f"\n[V30 BENCH 1000 routing+guard+correction checks] p50={p50:.2f}us p99={p99:.2f}us")
    assert p99 < 1000.0
