"""V21: RemoteComputerRouter regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "say-which-device-has-attention" / "do-work" / "remote_computer_router.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v21_remote_computer_router", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


rcr = _load_mod()


def test_v21_closed_app_delivery_wol_wake_and_wrong_computer_refusal() -> None:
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
        "youtube",
        "iphone",
        "macbook",
    ):
        assert banned not in src

    router = rcr.RemoteComputerRouter()
    router.register_computer(
        computer_id="comp:studio-a",
        state="awake_app_closed",
        capabilities=["voice_run", "video_edit", "shell"],
        daemon_reachable=True,
        lan_segment="lan:home",
        mac_address="aa:bb:cc:dd:ee:01",
    )
    router.register_computer(
        computer_id="comp:workstation-b",
        state="sleeping",
        capabilities=["voice_run", "gpu_render"],
        daemon_reachable=False,
        lan_segment="lan:home",
        mac_address="aa:bb:cc:dd:ee:02",
    )

    # 1. Readback 1: Closed-app line delivers directly via background daemon
    rb1 = router.route_line(
        target_computer_id="comp:studio-a",
        line_text="Export the latest recipe cut.",
        required_capability="video_edit",
        source_device_id="device:phone-1",
        ts_ms=10000,
    )
    assert rb1["outcome"] == "delivered"
    assert rb1["delivery_channel"] == "background_daemon_closed_app"
    assert rb1["target_computer_id"] == "comp:studio-a"

    # 2. Readback 2: Sleeping computer triggers 102-byte WoL magic packet via awake LAN helper + FIFO flush
    packet = rcr.build_wol_magic_packet("aa:bb:cc:dd:ee:02")
    assert len(packet) == 102
    assert packet[:6] == b"\xff" * 6
    assert packet[6:] == bytes.fromhex("aabbccddee02") * 16

    rb2 = router.route_line(
        target_computer_id="comp:workstation-b",
        line_text="Start the render batch.",
        required_capability="gpu_render",
        source_device_id="device:phone-1",
        ts_ms=10500,
    )
    assert rb2["outcome"] == "wake_requested_and_queued"
    assert rb2["wake_helper_computer_id"] == "comp:studio-a"
    assert rb2["wol_packet_bytes"] == 102

    flushed = router.acknowledge_computer_awake(
        computer_id="comp:workstation-b",
        ts_ms=12800,
    )
    assert len(flushed) == 1
    assert flushed[0]["outcome"] == "delivered_after_wake"
    assert flushed[0]["wake_wait_ms"] == 2300

    # 3. Readback 3: Wrong computer / missing capability refuses fail-closed naming the computer (NEVER reroutes)
    with pytest.raises(rcr.ComputerReachError) as exc_cap:
        router.route_line(
            target_computer_id="comp:studio-a",
            line_text="Run GPU render",
            required_capability="gpu_render",
            source_device_id="device:phone-1",
            ts_ms=13000,
        )
    assert exc_cap.value.code == "missing_capability"
    assert "comp:studio-a" in str(exc_cap.value)
    assert exc_cap.value.readback_row["outcome"] == "refused"

    # 4. Unknown computer pin fails closed naming the pin
    with pytest.raises(rcr.ComputerReachError) as exc_pin:
        router.route_line(
            target_computer_id="comp:unknown-99",
            line_text="Ping",
            ts_ms=13100,
        )
    assert exc_pin.value.code == "unknown_computer_pin"
    assert "comp:unknown-99" in str(exc_pin.value)

    # All readback rows with timestamps recorded in order
    assert len(router.readback_rows) == 5


def test_v21_remote_computer_router_sub_1ms_benchmark() -> None:
    router = rcr.RemoteComputerRouter()
    router.register_computer(
        computer_id="comp:studio-a",
        state="awake_app_closed",
        capabilities=["voice_run", "shell"],
        daemon_reachable=True,
        lan_segment="lan:home",
        mac_address="aa:bb:cc:dd:ee:01",
    )
    for _ in range(20):
        router.route_line(
            target_computer_id="comp:studio-a",
            line_text="Check build status.",
            required_capability="shell",
            ts_ms=20000,
        )

    times_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        rb = router.route_line(
            target_computer_id="comp:studio-a",
            line_text="Check build status.",
            required_capability="shell",
            ts_ms=21000 + i,
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert rb["outcome"] == "delivered"

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V21 benchmark] 1000 iters (closed-app route): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
