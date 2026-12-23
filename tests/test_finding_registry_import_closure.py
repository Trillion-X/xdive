"""Finding registry-imports-reach-no-copy: import closure validator + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "content-identity" / "do-work" / "registry_import_closure_validator.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_finding_import_closure", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


icv = _load_mod()


def test_finding_registry_import_closure_validator_and_live_scan(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "kngf222",
        "workshop",
        "github",
        "trillion",
        "freefall",
        "jibran",
        "brian",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "apple",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "import-closure.json"
    val = icv.RegistryImportClosureValidator(store_file)

    # 1 MiB legacy buffer fails closed against ENOBUFS; 16 MiB passes
    with pytest.raises(icv.ImportClosureError) as exc_buf:
        val.check_subprocess_buffer(1024 * 1024)
    assert exc_buf.value.code == "stdout_buffer_too_small"
    assert val.check_subprocess_buffer(16 * 1024 * 1024)["safe"] is True

    # Missing copied tool (import_reaches_no_copy) fails closed with exact remediation list
    val.register_graph(
        copied_tools={
            "funnels-and-offers": ["tool.json"],
            "guided-tours": ["tool.json"],
            "screen-look": ["show/theme.css"],
        },
        imports={
            "funnels-and-offers": [
                {"target_tool": "funnel-offer-graph"},
                {"target_tool": "organize-the-sidebar"},
            ],
            "guided-tours": [{"target_tool": "tours-screen"}],
        },
    )
    with pytest.raises(icv.ImportClosureError) as exc_nocopy:
        val.authorize_sync()
    assert exc_nocopy.value.code == "import_reaches_no_copy"
    assert set(exc_nocopy.value.details["missing_tools"]) == {
        "funnel-offer-graph",
        "organize-the-sidebar",
        "tours-screen",
    }

    # Present tool with missing relative asset path (import_target_missing) fails closed
    val.register_graph(
        copied_tools={
            "ui": ["tool.json"],
            "screen-look": ["show/theme.css"],
        },
        imports={
            "ui": [{"target_tool": "screen-look", "target_path": "show/media-carousel.css"}],
        },
    )
    with pytest.raises(icv.ImportClosureError) as exc_asset:
        val.authorize_sync()
    assert exc_asset.value.code == "import_target_missing"

    # Dependency cycle fails closed
    with pytest.raises(icv.ImportClosureError) as exc_cyc:
        val.register_graph(
            copied_tools={"a": [], "b": []},
            imports={"a": [{"target_tool": "b"}], "b": [{"target_tool": "a"}]},
            persist=False,
        )
    assert exc_cyc.value.code == "dependency_cycle_detected"

    # Complete closure passes authorize_sync and persists atomically
    val.register_graph(
        copied_tools={
            "ui": ["tool.json"],
            "screen-look": ["show/theme.css", "show/media-carousel.css"],
        },
        imports={
            "ui": [{"target_tool": "screen-look", "target_path": "show/media-carousel.css"}],
        },
    )
    ok = val.authorize_sync()
    assert ok["sync_allowed"] is True

    reloaded = icv.RegistryImportClosureValidator(store_file)
    assert reloaded.digest == val.digest
    assert reloaded.authorize_sync()["sync_allowed"] is True

    # Live read-only scan of local xdive/tools directory succeeds
    live_report = icv.RegistryImportClosureValidator().scan_local_tools_directory(REPO / "tools")
    assert live_report["copied_tool_count"] >= 40
    assert live_report["sync_ready"] is True


def test_finding_registry_import_closure_sub_1ms_benchmark() -> None:
    val = icv.RegistryImportClosureValidator()
    val.register_graph(
        copied_tools={f"tool-{i:03d}": ["tool.json", "show/index.css"] for i in range(120)},
        imports={
            f"tool-{i:03d}": [{"target_tool": f"tool-{i - 1:03d}", "target_path": "tool.json"}] for i in range(1, 120)
        },
        persist=False,
    )
    for _ in range(100):
        val.authorize_sync()
        val.check_subprocess_buffer(16 * 1024 * 1024)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        ok = val.authorize_sync()
        buf = val.check_subprocess_buffer(16 * 1024 * 1024)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert ok["sync_allowed"] is True and buf["safe"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"Finding registry_import_closure 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
