"""V75-A: VideoModelLicenceGate regression + sub-1 ms benchmark (Swarm #113 Wave 8)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "route-model-calls" / "do-work" / "video_model_licence_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75a_video_model_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


vmg = _load_mod()


def test_v75a_video_model_catalogue_durable_and_enforces_licence_and_no_download() -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "macos",
        "nvidia",
        "hunyuan",
        "lightricks",
        "stability",
        "sora",
        "wan",
    ):
        assert banned not in src

    gate = vmg.VideoModelLicenceGate()
    assert gate.model_count == 10
    audit = gate.assert_no_weights_downloaded()
    assert audit["ok"] is True
    assert audit["weights_downloaded_count"] == 0

    # MPS-documented Apache-2.0 model passes under $10M threshold without downloading weights
    res = gate.evaluate_candidate(
        model_id="ltx-video-2x",
        target_backend="mps",
        jurisdiction="US",
        annual_revenue_usd=500_000,
    )
    assert res["eligible"] is True
    assert res["weights_downloaded"] is False
    assert "ltx-video-2x" in gate.list_models_for_backend("mps")

    # Requesting weight download fails closed
    with pytest.raises(vmg.VideoModelGateError) as exc_dl:
        gate.evaluate_candidate(
            model_id="ltx-video-2x",
            target_backend="mps",
            request_weight_download=True,
        )
    assert exc_dl.value.code == "weight_download_blocked"

    # Revenue threshold exceeded fails closed
    with pytest.raises(vmg.VideoModelGateError) as exc_rev:
        gate.evaluate_candidate(
            model_id="ltx-video-2x",
            target_backend="mps",
            annual_revenue_usd=25_000_000,
        )
    assert exc_rev.value.code == "revenue_threshold_exceeded"

    # Excluded jurisdiction (EU/UK/KR) fails closed
    with pytest.raises(vmg.VideoModelGateError) as exc_jur:
        gate.evaluate_candidate(
            model_id="hunyuan-video",
            target_backend="cuda",
            jurisdiction="UK",
            require_commercial_clear=False,
        )
    assert exc_jur.value.code == "jurisdiction_excluded"

    # CUDA-only model fails closed when MPS is requested
    with pytest.raises(vmg.VideoModelGateError) as exc_hw:
        gate.evaluate_candidate(
            model_id="framepack",
            target_backend="mps",
        )
    assert exc_hw.value.code == "hardware_unsupported"

    # NOASSERTION / unverified weights fail closed for commercial shipping
    with pytest.raises(vmg.VideoModelGateError) as exc_lic:
        gate.evaluate_candidate(
            model_id="wangp",
            target_backend="cuda",
            require_commercial_clear=True,
        )
    assert exc_lic.value.code == "unverified_licence"


def test_v75a_video_model_licence_gate_sub_1ms_benchmark() -> None:
    gate = vmg.VideoModelLicenceGate()
    for _ in range(100):
        gate.evaluate_candidate(
            model_id="ltx-video-2x", target_backend="mps", jurisdiction="US", annual_revenue_usd=100_000
        )

    samples_ms: list[float] = []
    for i in range(1000):
        mid = "ltx-video-2x" if i % 2 == 0 else "animatediff"
        t0 = time.perf_counter()
        res = gate.evaluate_candidate(model_id=mid, target_backend="mps", jurisdiction="US", annual_revenue_usd=100_000)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["eligible"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-A video_model_licence_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
