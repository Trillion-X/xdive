"""V46-tl794: RetiredEndpointGuard regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-secrets-out-of-answers" / "do-work" / "retired_endpoint_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_retired_endpoint", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


reg = _load_mod()


def test_v46_tl794_retired_host_egress_blocker_and_audit() -> None:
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
        "gettrillion",
        "cloudflare",
        "iphone",
        "macos",
    ):
        assert banned not in src

    guard = reg.RetiredEndpointGuard()

    # Canonical active workspace host is permitted
    ok = guard.check_egress("https://app.trillionxpursuits.com/api/health", transport="https")
    assert ok["allowed"] is True
    assert ok["host"] == "app.trillionxpursuits.com"

    # Exact retired host fails closed across HTTPS & MCP
    with pytest.raises(reg.RetiredEndpointError) as exc_exact:
        guard.check_egress("https://app.gettrillion.ai/v1/session", transport="https")
    assert exc_exact.value.code == "retired_host_blocked"
    assert exc_exact.value.details["replacement_host"] == "app.trillionxpursuits.com"

    # Wildcard subdomain (*.app.gettrillion.ai) fails closed across MCP & WS
    with pytest.raises(reg.RetiredEndpointError) as exc_wild:
        guard.check_egress("wss://x.app.gettrillion.ai/stream", transport="wss")
    assert exc_wild.value.code == "retired_host_blocked"

    # Config audit flags stale MCP server pointing at retired host while passing active entries
    report = guard.audit_config_endpoints(
        [
            {"name": "workspace-web", "endpoint": "https://app.trillionxpursuits.com/", "transport": "https"},
            {"name": "legacy-mcp", "endpoint": "https://app.gettrillion.ai/mcp", "transport": "mcp"},
            {"name": "legacy-wild", "endpoint": "x.app.gettrillion.ai", "transport": "dns"},
        ]
    )
    assert report["ok"] is False
    assert report["clean_count"] == 1
    assert len(report["findings"]) == 2
    assert {f["name"] for f in report["findings"]} == {"legacy-mcp", "legacy-wild"}


def test_v46_tl794_retired_endpoint_guard_sub_1ms_benchmark() -> None:
    guard = reg.RetiredEndpointGuard()

    for _ in range(100):
        guard.check_egress("https://app.trillionxpursuits.com/api/ping", transport="https")

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = guard.check_egress("https://app.trillionxpursuits.com/api/ping", transport="https")
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["allowed"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl794 retired_endpoint_guard 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
