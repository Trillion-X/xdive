"""V46-tl751: ClaimEvidenceVerifier regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-step-log" / "do-work" / "claim_verifier.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_claim_verifier", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


cv = _load_mod()


def test_v46_tl751_claim_verifier_rejects_vague_nouns_and_missing_citations() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    verifier = cv.ClaimEvidenceVerifier()

    # 1. Concrete claim with file:line, DB row ID, and UTC timestamp passes — even when backtick code mentions 'engine'
    good = (
        "Updated `tools/keep-a-step-log/do-work/claim_verifier.py:42` and verified "
        "`record:calendar-task:voice-plan:v46-tl751` at 2026-12-20T15:40:00Z; "
        "symbol `step_engine_adapter` stays intact."
    )
    verdict = verifier.enforce(good)
    assert verdict["passed"] is True
    assert verdict["citations"]["file_path_line"]
    assert verdict["citations"]["database_row_id"]
    assert verdict["citations"]["timestamp"]

    # 2. Vague prose nouns ('engine', 'worker', 'helper', 'small model') fail closed
    vague = (
        "The engine spawned a worker helper running a small model at "
        "tools/keep-a-step-log/do-work/claim_verifier.py:12 for record:calendar-task:voice-plan:v46-tl751 "
        "on 2026-12-20T15:40:00Z."
    )
    with pytest.raises(cv.UngroundedClaimError) as exc1:
        verifier.enforce(vague)
    terms = {v["term"] for v in exc1.value.verdict["violations"] if v["code"] == "vague_term_used"}
    assert {"engine", "worker", "helper", "small model"}.issubset(terms)

    # 3. Missing file:line, DB row, and timestamp all caught explicitly
    bare = "Everything looks fixed and ready now."
    bad = verifier.verify(bare)
    assert bad["passed"] is False
    codes = {v["code"] for v in bad["violations"]}
    assert codes == {"missing_file_path_line", "missing_database_row_id", "missing_timestamp"}


def test_v46_tl751_sub_1ms_benchmark() -> None:
    verifier = cv.ClaimEvidenceVerifier()
    sample = (
        "Verified tools/keep-a-step-log/do-work/claim_verifier.py:78-95 against "
        "record:calendar-task:voice-plan:v46-tl751 at 2026-12-20T15:41:00Z."
    )
    for _ in range(20):
        verifier.verify(sample)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        v = verifier.verify(sample)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert v["passed"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl751 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
