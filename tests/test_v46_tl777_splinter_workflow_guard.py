"""V46-tl777: SplinterWorkflowGuard regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "check-an-action-before-an-ai-takes-it"
    / "do-work"
    / "check_an_action"
    / "splinter_workflow_guard.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_splinter_workflow_guard", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


swg = _load_mod()


def test_v46_tl777_splinter_workflow_detection_and_merge_plan() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    guard = swg.SplinterWorkflowGuard()

    canonical_keep = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:keep-a-thing",
        job_slug="keep-a-thing",
        intent="hash bytes store blob record owner metadata seed intake",
        steps=("hash-bytes", "store-blob", "write-thing-row", "emit-seed"),
    )
    reg = guard.register_canonical(canonical_keep)
    assert reg["registered"] is True
    assert len(reg["fingerprint_sha256"]) == 64

    # 1. Alias splinter ('ingest-media' -> 'keep-a-thing') fails closed
    alias_splinter = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:media-ingester-v2",
        job_slug="ingest-media",
        intent="upload clips quickly",
        steps=("upload", "save"),
    )
    with pytest.raises(swg.SplinterWorkflowError) as exc1:
        guard.register_canonical(alias_splinter)
    assert exc1.value.code == "alias_job_collision"
    assert exc1.value.canonical_id == "workflow:keep-a-thing"

    # 2. Intent overlap splinter fails closed
    intent_splinter = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:custom-blob-intake",
        job_slug="custom-blob-intake",
        intent="hash bytes store blob record owner metadata",
        steps=("custom-step",),
    )
    with pytest.raises(swg.SplinterWorkflowError) as exc2:
        guard.register_canonical(intent_splinter)
    assert exc2.value.code == "intent_splinter_detected"

    # 3. Step-sequence fingerprint splinter fails closed
    step_splinter = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:side-copy-ingest",
        job_slug="side-copy-ingest",
        intent="completely distinct prose description",
        steps=("hash-bytes", "store-blob", "write-thing-row", "emit-seed"),
    )
    with pytest.raises(swg.SplinterWorkflowError) as exc3:
        guard.register_canonical(step_splinter)
    assert exc3.value.code == "step_fingerprint_splinter_detected"

    # 4. Sweep over a mixed catalog produces deterministic canonical + merge plan with SHA-256 receipt
    fresh_guard = swg.SplinterWorkflowGuard()
    novel_content = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:make-one-piece-of-content-from-audience-to-publish",
        job_slug="make-one-piece-of-content-from-audience-to-publish",
        intent="audience idea hook script packaging edit publish",
        steps=("audience", "idea", "hook", "script", "packaging", "edit"),
    )
    plan = fresh_guard.plan_splinter_sweep(
        [canonical_keep, alias_splinter, step_splinter, novel_content]
    )
    assert plan["canonical_count"] == 2
    assert plan["splinter_count"] == 2
    assert len(plan["sweep_receipt_sha256"]) == 64


def test_v46_tl777_sub_1ms_benchmark() -> None:
    guard = swg.SplinterWorkflowGuard()
    for i in range(15):
        guard.register_canonical(
            swg.CanonicalWorkflowSpec(
                workflow_id=f"workflow:canonical-{i}",
                job_slug=f"canonical-job-{i}",
                intent=f"unique domain capability alpha{i} beta{i} gamma{i}",
                steps=(f"step-a-{i}", f"step-b-{i}", f"step-c-{i}"),
            )
        )
    cand = swg.CanonicalWorkflowSpec(
        workflow_id="workflow:novel-candidate",
        job_slug="novel-distinct-job",
        intent="fresh capability delta omega sigma",
        steps=("step-x", "step-y", "step-z"),
    )

    for _ in range(20):
        guard.check_candidate(cand)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = guard.check_candidate(cand)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["allowed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl777 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
