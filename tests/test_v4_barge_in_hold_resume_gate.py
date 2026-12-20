"""V4: Stop when he talks, carry on after a cough — single-clock barge-in gate, hold/resume, epoch playback, AEC guard.

Verifies:
1. Legacy PR 15/16/18/20 `STOP_ON_ONSET` / `confirm_onset` direct-stop path is retired from `session.py`.
2. On first voiced frame: `BargeInGate` issues `hold` within <= 60 ms on one monotonic clock + route latency.
3. Brief cough / transient burst (< 140 ms voiced): holds then `resume`s on the EXACT SAME epoch (playback carries on).
4. Sustained human speech: holds then `stop`s, increments `epoch` (rejecting stale chunks from prior epoch), and
   returns pre-rolled PCM frames as the person's next turn.
5. Loudspeaker route without Apple echo cancel refuses false self-trigger; headphones or AEC-active loudspeaker triggers.
6. Node `tools/talk-to-my-ais-by-voice/do-work/barge-in.mjs` `createHoldResumeGate()` matches Python parity.
7. 1,000-frame benchmark proves single-frame gate evaluation is sub-1ms.
"""

from __future__ import annotations

import json
import math
import shutil
import statistics
import struct
import subprocess
import sys
import time
from pathlib import Path

import pytest

XDIVE_ROOT = Path(__file__).resolve().parents[1]
VOICE_PY = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "python"
SESSION_PY = VOICE_PY / "voice_turn" / "server" / "session.py"
BARGE_IN_MJS = XDIVE_ROOT / "tools" / "talk-to-my-ais-by-voice" / "do-work" / "barge-in.mjs"
if str(VOICE_PY) not in sys.path:
    sys.path.insert(0, str(VOICE_PY))

from voice_turn.server.barge_in_gate import BargeInGate  # noqa: E402


def _make_frame(amp: float, *, sample_rate: int = 24000, frame_ms: float = 20.0, freq_hz: float = 220.0) -> bytes:
    n = int(sample_rate * frame_ms / 1000.0)
    vals = [
        int(max(-32767, min(32767, round(amp * 32767.0 * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)))))
        for i in range(n)
    ]
    return struct.pack(f"<{n}h", *vals)


def test_v4_legacy_onset_code_retired_from_session_py():
    src = SESSION_PY.read_text(encoding="utf-8")
    assert "STOP_ON_ONSET =" not in src
    assert "async def confirm_onset(" not in src
    assert "self.barge_in_gate = barge_in_gate.BargeInGate(" in src


def test_v4_hold_within_60ms_cough_resumes_same_epoch_and_speech_stops_new_epoch():
    quiet = _make_frame(0.001)
    loud = _make_frame(0.25)

    # Scenario A: brief cough (2 loud frames = 40ms, then quiet for rest of 200ms confirm window)
    gate = BargeInGate(route_latency_ms=27.29, output_transport="head")
    ep1 = gate.begin_playback()
    assert ep1 == 1
    assert gate.accept_playback_chunk(ep1) is True

    # Preroll silence
    assert gate.feed_frame(quiet, ts_ms=100.0).kind == "none"
    assert gate.feed_frame(quiet, ts_ms=120.0).kind == "none"

    # First voiced frame -> immediate HOLD within <= 60 ms
    hold_act = gate.feed_frame(loud, ts_ms=140.0)
    assert hold_act.kind == "hold"
    assert hold_act.epoch == ep1
    assert hold_act.within_budget is True
    assert hold_act.hold_latency_ms is not None and hold_act.hold_latency_ms <= 60.0
    assert hold_act.route_latency_ms == pytest.approx(27.29)
    assert gate.accept_playback_chunk(ep1) is False  # paused while held

    # One more cough frame, then quiet until confirm_ms (200 ms -> 10 frames total)
    assert gate.feed_frame(loud, ts_ms=160.0).kind == "none"
    res = None
    for idx in range(8):
        res = gate.feed_frame(quiet, ts_ms=180.0 + idx * 20.0)
    assert res is not None and res.kind == "resume"
    assert res.epoch == ep1  # SAME epoch!
    assert gate.state == "playing"
    assert gate.accept_playback_chunk(ep1) is True

    # Scenario B: sustained speech (10 loud frames = 200ms) -> HOLD then STOP + epoch bump
    hold2 = gate.feed_frame(loud, ts_ms=500.0)
    assert hold2.kind == "hold"
    assert hold2.within_budget is True
    stop_res = None
    for idx in range(9):
        stop_res = gate.feed_frame(loud, ts_ms=520.0 + idx * 20.0)
    assert stop_res is not None and stop_res.kind == "stop"
    assert stop_res.epoch == ep1 + 1
    assert len(stop_res.heard_pcm) >= len(loud) * 10
    assert gate.accept_playback_chunk(ep1) is False  # stale epoch rejected


def test_v4_loudspeaker_requires_aec():
    loud = _make_frame(0.30)
    # Built-in loudspeaker without AEC -> refuses self-trigger
    gate_no_aec = BargeInGate(output_transport="bltn", aec_active=False)
    gate_no_aec.begin_playback()
    act = gate_no_aec.feed_frame(loud, ts_ms=100.0)
    assert act.kind == "none"
    assert act.reason == "loudspeaker_without_aec"

    # Built-in loudspeaker WITH Apple echo cancel -> holds cleanly
    gate_aec = BargeInGate(output_transport="bltn", aec_active=True)
    gate_aec.begin_playback()
    act2 = gate_aec.feed_frame(loud, ts_ms=100.0)
    assert act2.kind == "hold"
    assert act2.within_budget is True


def test_v4_node_barge_in_mjs_hold_resume_parity():
    node = shutil.which("node")
    if not node:
        pytest.skip("node not installed")
    uri = BARGE_IN_MJS.as_uri()
    script = f"""
    import assert from 'node:assert/strict';
    import {{ createHoldResumeGate }} from {json.dumps(uri)};

    const makeFrame = (amp) => {{
      const n = 480;
      const buf = Buffer.alloc(n * 2);
      for (let i = 0; i < n; i += 1) {{
        buf.writeInt16LE(Math.round(amp * 32767 * Math.sin((2 * Math.PI * 220 * i) / 24000)), i * 2);
      }}
      return buf;
    }};
    const quiet = makeFrame(0.001);
    const loud = makeFrame(0.25);

    const g = createHoldResumeGate({{ routeLatencyMs: 27.29, outputTransport: 'head' }});
    const ep = g.epoch;
    const h = g.push(loud, 100);
    assert.equal(h.kind, 'hold');
    assert.equal(h.within_budget, true);
    assert.equal(g.acceptChunk(ep), false);
    g.push(loud, 120);
    let r = null;
    for (let i = 0; i < 8; i += 1) r = g.push(quiet, 140 + i * 20);
    assert.equal(r.kind, 'resume');
    assert.equal(r.epoch, ep);
    assert.equal(g.acceptChunk(ep), true);

    assert.equal(g.push(loud, 500).kind, 'hold');
    let s = null;
    for (let i = 0; i < 9; i += 1) s = g.push(loud, 520 + i * 20);
    assert.equal(s.kind, 'stop');
    assert.equal(s.epoch, ep + 1);
    assert.equal(g.acceptChunk(ep), false);
    console.log('V4_NODE_PARITY_OK');
    """
    proc = subprocess.run([node, "--input-type=module", "-e", script], capture_output=True, text=True, timeout=15)
    assert proc.returncode == 0, proc.stderr or proc.stdout
    assert "V4_NODE_PARITY_OK" in proc.stdout


def test_v4_barge_in_gate_1000_frame_benchmark():
    quiet = _make_frame(0.001)
    loud = _make_frame(0.25)
    gate = BargeInGate(route_latency_ms=27.29, output_transport="head")
    samples_ms: list[float] = []
    for i in range(1000):
        gate.begin_playback()
        t0 = time.perf_counter()
        act = gate.feed_frame(loud if (i % 2 == 0) else quiet)
        samples_ms.append((time.perf_counter() - t0) * 1000.0)
        if i % 2 == 0:
            assert act.kind == "hold"
            assert act.within_budget is True

    samples_ms.sort()
    p50 = statistics.median(samples_ms)
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    print(f"\n[V4 BENCH] n=1000 p50={p50:.4f}ms p99={p99:.4f}ms max={samples_ms[-1]:.4f}ms")
    assert p99 < 1.0, f"p99 {p99:.4f}ms exceeded 1.0ms speed rule"
