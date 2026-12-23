"""Finding rows-check MD5->BLAKE3: WorkflowRowIdentityStore regression + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import hashlib
import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "workflow_row_identity.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_finding_blake3_row_identity", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


wri = _load_mod()


def test_finding_rows_check_blake3_identity_and_md5_rejection(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "iphone",
        "macos",
        "elestio",
        "hetzner",
        "workshop",
    ):
        assert banned not in src

    # Official BLAKE3 empty-input test vector
    assert wri.blake3_hex(b"") == "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"

    store_file = tmp_path / "row-judgements.json"
    store = wri.WorkflowRowIdentityStore(store_file)

    definition = {"workflow": "wf:sample-check", "steps": [{"id": "s1", "kind": "verify"}]}
    raw_bytes = wri.canonical_definition_bytes(definition)
    legacy_md5 = hashlib.md5(raw_bytes).hexdigest()
    expected_b3 = wri.blake3_hex(definition)
    assert len(legacy_md5) == 32
    assert len(expected_b3) == 64

    # Supplying a legacy 32-hex MD5 key on write fails closed
    with pytest.raises(wri.RowIdentityError) as exc_md5_w:
        store.record_judgement(
            workflow_id="wf:sample-check",
            definition=definition,
            verdict="pass",
            judged_at="2026-12-20T16:45:00Z",
            supplied_key=legacy_md5,
        )
    assert exc_md5_w.value.code == "legacy_md5_rejected"

    # Looking up by a legacy 32-hex MD5 key fails closed
    with pytest.raises(wri.RowIdentityError) as exc_md5_r:
        store.get_judgement("wf:sample-check", legacy_md5)
    assert exc_md5_r.value.code == "legacy_md5_rejected"

    # Audited one-shot migration from legacy MD5 key to canonical BLAKE3 key
    migrated = store.migrate_legacy_entry(
        workflow_id="wf:sample-check",
        legacy_md5_key=legacy_md5,
        definition=definition,
        verdict="pass",
        judged_at="2026-12-20T16:45:00Z",
    )
    assert migrated["hash_algorithm"] == "blake3"
    assert migrated["blake3_key"] == expected_b3
    assert migrated["migrated_from_legacy_key"] == legacy_md5
    assert store.lookup_migrated_key("wf:sample-check", legacy_md5) == expected_b3

    # O(1) lookup by BLAKE3 key succeeds and survives atomic reload
    fetched = store.get_judgement("wf:sample-check", expected_b3)
    assert fetched["verdict"] == "pass"

    reloaded = wri.WorkflowRowIdentityStore(store_file)
    assert reloaded.digest == store.digest
    assert reloaded.get_judgement("wf:sample-check", expected_b3)["blake3_key"] == expected_b3
    assert reloaded.lookup_migrated_key("wf:sample-check", legacy_md5) == expected_b3


def test_finding_rows_check_blake3_sub_1ms_benchmark() -> None:
    store = wri.WorkflowRowIdentityStore()
    definition = {"workflow": "wf:bench", "steps": [{"id": f"s{i}", "op": "check"} for i in range(10)]}
    row = store.record_judgement(
        workflow_id="wf:bench",
        definition=definition,
        verdict="pass",
        judged_at="2026-12-20T16:45:00Z",
        persist=False,
    )
    b3_key = row["blake3_key"]

    for _ in range(100):
        wri.blake3_hex(definition)
        store.get_judgement("wf:bench", b3_key)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        computed = wri.blake3_hex(definition)
        fetched = store.get_judgement("wf:bench", computed)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert fetched["verdict"] == "pass"
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"Finding BLAKE3 workflow_row_identity 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
