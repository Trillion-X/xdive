"""V22 The reply follows the active device mid-reply: monotonic attention row, keyed playback continuation,
offline line outbox replay, Node CLI parity, and sub-1 ms handoff benchmark (Swarm #95 Wave 4).
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
ATTN_DIR = REPO / "tools" / "say-which-device-has-attention"
PLAY_DIR = REPO / "tools" / "stream-an-answer-in-keyed-parts"
MOD_PATH = ATTN_DIR / "do-work" / "reply_follow.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v22_reply_follow", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rf = _load_mod()


def test_v22_mid_reply_device_handoff_and_offline_outbox_and_node_parity(tmp_path) -> None:
    # Zero hardcoded device/vendor names in reply_follow.py
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("iphone", "macbook", "airpods", "apple", "watch"):
        assert banned not in src

    persist = tmp_path / "reply-follow-state.json"
    coord = rf.ReplyFollowCoordinator(persist_path=persist)

    # Surface A starts holding attention and plays parts 0 & 1 of a 4-part reply
    t1 = coord.touch("surface-desktop-1")
    assert t1 == {"ok": True, "seq": 1, "holder": "surface-desktop-1"}
    for i in range(4):
        assert coord.add_part("reply-1", f"Part {i} of the answer.", voice="voice-a") == {"ok": True, "key": i}

    p0 = coord.next_part("reply-1", surface_id="surface-desktop-1")
    assert p0["ok"] is True and p0["part"]["key"] == 0
    assert coord.ack_part("reply-1", 0, "surface-desktop-1")["ok"] is True
    # Duplicate ack refused
    assert coord.ack_part("reply-1", 0, "surface-desktop-1")["reason"] == "already played"
    # Out-of-order skip refused
    assert coord.ack_part("reply-1", 2, "surface-desktop-1")["reason"] == "out of order"
    assert coord.ack_part("reply-1", 1, "surface-desktop-1")["ok"] is True

    # Mid-reply handoff: user touches Surface B! Surface A can no longer play; Surface B resumes at exact part 2
    t2 = coord.touch("surface-handheld-2")
    assert t2 == {"ok": True, "seq": 2, "holder": "surface-handheld-2"}
    refused_a = coord.next_part("reply-1", surface_id="surface-desktop-1")
    assert refused_a["ok"] is False and refused_a["reason"] == "surface does not hold current attention"

    p2 = coord.next_part("reply-1", surface_id="surface-handheld-2")
    assert p2["ok"] is True and p2["part"]["key"] == 2
    assert coord.ack_part("reply-1", 2, "surface-handheld-2")["ok"] is True
    assert coord.ack_part("reply-1", 3, "surface-handheld-2")["ok"] is True
    assert coord.next_part("reply-1", surface_id="surface-handheld-2")["part"] is None

    # Offline outbox: keep 3 lines while sleeping, deliver all 3 once on wake in exact seq order
    assert coord.keep_offline_line("First note", origin_surface="surface-handheld-2") == {"ok": True, "seq": 1}
    assert coord.keep_offline_line("Second note", origin_surface="surface-handheld-2") == {"ok": True, "seq": 2}
    assert coord.keep_offline_line("Third note", origin_surface="surface-handheld-2") == {"ok": True, "seq": 3}

    # Reload from disk before wake delivery to prove persistence across process restart
    coord2 = rf.ReplyFollowCoordinator(persist_path=persist)
    wake1 = coord2.deliver_on_wake()
    assert [line["seq"] for line in wake1["delivered"]] == [1, 2, 3]
    assert wake1["delivered_through"] == 3
    # Second wake delivers 0 duplicates
    wake2 = coord2.deliver_on_wake()
    assert wake2["delivered"] == []
    assert wake2["delivered_through"] == 3

    # Verify real Node CLI parity for both reply-follow.mjs and keyed-playback.mjs
    node_attn = subprocess.run(
        ["node", str(ATTN_DIR / "do-work" / "reply-follow.mjs")],
        input=json.dumps(
            {
                "ops": [
                    {"op": "touch", "device": "surface-a"},
                    {"op": "touch", "device": "surface-b"},
                    {"op": "holder"},
                    {"op": "keep", "text": "offline line 1"},
                    {"op": "deliverOnWake"},
                    {"op": "deliverOnWake"},
                ]
            }
        ),
        capture_output=True,
        text=True,
        check=True,
    )
    out_attn = json.loads(node_attn.stdout)
    assert out_attn["results"][2] == {"ok": True, "seq": 2, "holder": "surface-b"}
    assert len(out_attn["results"][4]["delivered"]) == 1
    assert out_attn["results"][5]["delivered"] == []

    node_play = subprocess.run(
        ["node", str(PLAY_DIR / "do-work" / "keyed-playback.mjs")],
        input=json.dumps(
            {
                "ops": [
                    {"op": "addPart", "reply": "r1", "text": "part 0", "voice": "v1"},
                    {"op": "addPart", "reply": "r1", "text": "part 1", "voice": "v1"},
                    {"op": "ack", "reply": "r1", "key": 0, "surface": "surface-a"},
                    {"op": "nextPart", "reply": "r1"},
                    {"op": "ack", "reply": "r1", "key": 0, "surface": "surface-b"},
                    {"op": "ack", "reply": "r1", "key": 1, "surface": "surface-b"},
                ]
            }
        ),
        capture_output=True,
        text=True,
        check=True,
    )
    out_play = json.loads(node_play.stdout)
    assert out_play["results"][3]["part"]["key"] == 1
    assert out_play["results"][4]["ok"] is False and out_play["results"][4]["reason"] == "already played"
    assert out_play["results"][5] == {"ok": True, "key": 1, "acked": 1}


def test_v22_sub_ms_handoff_benchmark() -> None:
    coord = rf.ReplyFollowCoordinator()
    coord.touch("surface-a")
    for i in range(1000):
        coord.add_part("bench-reply", f"Sentence {i}", voice="v1")

    latencies_ms: list[float] = []
    for i in range(1000):
        surface = "surface-a" if i % 2 == 0 else "surface-b"
        t0 = time.perf_counter_ns()
        coord.touch(surface)
        nxt = coord.next_part("bench-reply", surface_id=surface)
        assert nxt["ok"] is True and nxt["part"]["key"] == i
        ack = coord.ack_part("bench-reply", i, surface)
        assert ack["ok"] is True
        latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)

    latencies_ms.sort()
    p50 = latencies_ms[500]
    p99 = latencies_ms[990]
    mx = latencies_ms[-1]
    print(f"\n[BENCH V22 mid-reply touch+next+ack 1000-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 <= 1.0
    assert p99 <= 1.0
