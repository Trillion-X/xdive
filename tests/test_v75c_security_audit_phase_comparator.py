"""V75-C Security Audit Phase Comparison: regression + real-repo audit + sub-1 ms benchmark (Swarm #123 Wave 11)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "check-an-action-before-an-ai-takes-it" / "do-work" / "security_audit_phase_comparator.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75c_security_audit_comparator", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


sac = _load_mod()


def test_v75c_security_audit_phase_comparison_and_repo_run(tmp_path: Path) -> None:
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
        "cloudflare",
    ):
        assert banned not in src

    store_file = tmp_path / "security-audit-reports.json"
    comp = sac.SecurityAuditPhaseComparator(store_file)

    diff = comp.compare_phases("cloudflare-security-audit-skill", "skill:security")
    assert set(diff["shared_phases"]) == {
        "auth_and_access_control",
        "input_validation_and_injection",
        "secrets_and_egress_boundaries",
    }
    assert "threat_model_and_attack_surface" in diff["candidate_only_phases"]
    assert "runtime_isolation_and_sandboxing" in diff["candidate_only_phases"]
    assert "supply_chain_and_dependencies" in diff["candidate_only_phases"]
    assert "data_scoping_and_ownership" in diff["baseline_only_phases"]

    # Static detector difference: eval() caught by candidate's runtime_isolation phase, not baseline
    sample_code = "def bad(x):\n    api_key = 'sk_live_{}'\n    return eval(x)\n".format("0123456789abcdef012345")
    cand_hits = comp.scan_text(sample_code, method_id="cloudflare-security-audit-skill")
    base_hits = comp.scan_text(sample_code, method_id="skill:security")
    assert {h["rule_id"] for h in cand_hits} == {"sec-hardcoded-secret-literal", "sec-unsafe-eval-exec"}
    assert {h["rule_id"] for h in base_hits} == {"sec-hardcoded-secret-literal"}

    # Real audit over xdive/tools/content-identity/do-work and atomic disk persistence
    report = comp.audit_directory(
        REPO / "tools" / "content-identity" / "do-work",
        candidate_method_id="cloudflare-security-audit-skill",
        baseline_method_id="skill:security",
    )
    assert report["files_scanned"] >= 4
    assert report["candidate_finding_count"] == 0
    assert report["baseline_finding_count"] == 0

    # Unknown method or missing target fails closed
    with pytest.raises(sac.AuditPhaseError) as exc_m:
        comp.compare_phases("nonexistent-method", "skill:security")
    assert exc_m.value.code == "unknown_method"

    with pytest.raises(sac.AuditPhaseError) as exc_d:
        comp.audit_directory(
            tmp_path / "does-not-exist",
            candidate_method_id="cloudflare-security-audit-skill",
            baseline_method_id="skill:security",
        )
    assert exc_d.value.code == "missing_target_path"

    reloaded = sac.SecurityAuditPhaseComparator(store_file)
    assert reloaded.digest == comp.digest


def test_v75c_security_audit_phase_comparator_sub_1ms_benchmark() -> None:
    comp = sac.SecurityAuditPhaseComparator()
    clean_snippet = "def check(a: int, b: int) -> int:\n    return a + b\n"

    for _ in range(100):
        comp.compare_phases("cloudflare-security-audit-skill", "skill:security")
        comp.scan_text(clean_snippet, method_id="cloudflare-security-audit-skill")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        d = comp.compare_phases("cloudflare-security-audit-skill", "skill:security")
        hits = comp.scan_text(clean_snippet, method_id="cloudflare-security-audit-skill")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert d["candidate_phase_count"] == 7 and len(hits) == 0
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-C security_audit_phase_comparator 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
