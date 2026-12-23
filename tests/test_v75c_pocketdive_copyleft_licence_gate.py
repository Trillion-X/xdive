"""V75-C Pocketdive GPL-3.0-only: CopyleftLicenceGate regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "copyleft_licence_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75c_copyleft_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


clg = _load_mod()


def test_v75c_pocketdive_gpl_decision_and_copyleft_gate(tmp_path: Path) -> None:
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
        "pocketdive",
        "samraaj",
    ):
        assert banned not in src

    store_file = tmp_path / "copyleft-ledger.json"
    gate = clg.CopyleftLicenceGate(store_file)

    # Durable ledger records pocketdive (GPL-3.0-only) as method_only_no_code_copy
    method_ok = gate.evaluate("pocketdive", "read_method")
    assert method_ok["allowed"] is True
    assert method_ok["spdx_licence"] == "GPL-3.0-only"
    assert method_ok["decision"] == "method_only_no_code_copy"

    # Attempting to copy GPL-3.0-only pocketdive code fails closed
    with pytest.raises(clg.CopyleftLicenceError) as exc_copy:
        gate.evaluate("pocketdive", "copy_code")
    assert exc_copy.value.code == "copyleft_code_copy_blocked"

    # Unreviewed unknown source fails closed
    with pytest.raises(clg.CopyleftLicenceError) as exc_unk:
        gate.evaluate("unknown-repo", "copy_code")
    assert exc_unk.value.code == "unknown_source_unreviewed"

    # Trying to override copyleft without owner_id + approval_ref fails closed
    with pytest.raises(clg.CopyleftLicenceError) as exc_own:
        gate.record_decision(
            source_id="other-gpl-tool",
            repository="org/other-gpl-tool",
            spdx_licence="GPL-3.0-only",
            allow_code_copy=True,
        )
    assert exc_own.value.code == "owner_override_required"

    # Permissive MIT source is allowed to copy code and persists cleanly
    gate.record_decision(
        source_id="mit-helper",
        repository="org/mit-helper",
        spdx_licence="MIT",
        allow_code_copy=True,
        clean_room_note="Permissive MIT licence verified.",
    )
    assert gate.evaluate("mit-helper", "copy_code")["allowed"] is True

    reloaded = clg.CopyleftLicenceGate(store_file)
    assert reloaded.digest == gate.digest
    assert reloaded.evaluate("mit-helper", "copy_code")["allowed"] is True


def test_v75c_copyleft_licence_gate_sub_1ms_benchmark() -> None:
    gate = clg.CopyleftLicenceGate()
    gate.record_decision(
        source_id="mit-helper",
        repository="org/mit-helper",
        spdx_licence="MIT",
        allow_code_copy=True,
        persist=False,
    )

    for _ in range(100):
        gate.evaluate("pocketdive", "read_method")
        gate.evaluate("mit-helper", "copy_code")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        r1 = gate.evaluate("pocketdive", "read_method")
        r2 = gate.evaluate("mit-helper", "copy_code")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert r1["allowed"] is True and r2["allowed"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-C copyleft_licence_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
