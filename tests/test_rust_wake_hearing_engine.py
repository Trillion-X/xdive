"""Dedicated Wave 2B parity & stress tests for native arm64 `wake-hearing-engine`
(`libwake_hearing_engine.dylib` + `wake-hearing-engine` CLI + `_rust_bridge.py` + `wake.py` + `hearing.py`)."""

from __future__ import annotations

import asyncio
import json
import subprocess
import sys
from pathlib import Path

import pytest

from xdive.server import hearing, wake

REPO_ROOT = Path(__file__).resolve().parents[1]
TOOL_DIR = REPO_ROOT / "tools" / "keep-and-wake-ai-sessions-on-this-computer" / "do-work"
RUST_SRC_DIR = TOOL_DIR / "rust" / "src"


@pytest.fixture(autouse=True)
def _clean_rust_state():
    wake.reset_mailboxes()
    wake.reset_spawns()
    wake._RUST_BRIDGE.hearing_op("reset", roster_id="test-parity")
    yield
    wake.reset_mailboxes()
    wake.reset_spawns()
    wake._RUST_BRIDGE.hearing_op("reset", roster_id="test-parity")


def test_native_rust_bridge_and_artifacts_loaded():
    bridge = wake._RUST_BRIDGE
    assert bridge is hearing.rust_bridge()
    assert bridge.is_loaded() is True
    assert bridge.dylib_path().is_file()
    assert bridge.binary_path().is_file()


def test_unbounded_100_parallel_workers_in_rust_mailbox_zero_cap():
    bridge = wake._RUST_BRIDGE
    for i in range(1, 101):
        res = bridge.mailbox_op(
            "enqueue_or_dispatch",
            chat=f"worker-{i}",
            words=f"Parallel job {i}",
            argv=["/bin/echo", str(i)],
            now_ms=1000 + i,
            has_steer=False,
        )
        assert res["ok"] is True
        assert res["action"] == "dispatch"

    state = wake.mailbox_state()
    assert state["in_flight"] is True
    assert state["in_flight_count"] == 100
    assert state["total_dispatches"] == 100
    assert len(state["workers"]) == 100

    for i in range(1, 101):
        assert wake.is_busy(f"worker-{i}") is True
        fin = bridge.mailbox_op(
            "finish_dispatch_and_next",
            chat=f"worker-{i}",
            now_ms=2000 + i,
            failed=None,
            blocks_until_turn_complete=True,
        )
        assert fin["action"] == "done"
        assert wake.is_busy(f"worker-{i}") is False


def test_mailbox_coalescing_size_cap_and_idle_drain_parity(tmp_path):
    log = tmp_path / "drain.log"
    argv = [
        sys.executable,
        "-c",
        "import sys, pathlib; pathlib.Path(sys.argv[1]).write_text(sys.stdin.read(), encoding='utf-8')",
        str(log),
    ]

    # Mark externally busy, coalesce 25 rapid utterances with tight cap, then mark idle to drain once
    snap = wake.set_worker_busy("w-coal", True)
    assert snap["in_flight"] is True
    assert wake.is_busy("w-coal") is True

    for i in range(1, 26):
        res = wake.coalesce_pending("w-coal", f"Utterance number {i} payload", argv=argv, max_chars=220)
        assert res["ok"] is True

    st = wake.mailbox_state("w-coal")
    assert st["pending_count"] == 1
    assert st["coalesced_turns"] == 25
    assert st["total_coalesced"] == 25

    err = asyncio.run(wake.mark_worker_idle("w-coal"))
    assert err is None
    assert wake.is_busy("w-coal") is False
    written = log.read_text(encoding="utf-8")
    assert written.startswith("[coalesced 25 turns over ")
    assert "earlier trimmed]" in written
    assert len(written) <= 220
    assert "Utterance number 25 payload" in written


def test_mailbox_nonblocking_external_busy_and_error_preserves_pending():
    bridge = wake._RUST_BRIDGE
    # Non-blocking route transitions in_flight -> external_busy on completion
    r0 = bridge.mailbox_op(
        "enqueue_or_dispatch",
        chat="nb-1",
        words="first",
        argv=["/bin/true"],
        now_ms=100,
    )
    assert r0["action"] == "dispatch"
    r1 = bridge.mailbox_op(
        "finish_dispatch_and_next",
        chat="nb-1",
        now_ms=150,
        failed=None,
        blocks_until_turn_complete=False,
    )
    assert r1["action"] == "external_busy"
    assert wake.is_busy("nb-1") is True

    # Failure preserves pending slot and records last_error
    bridge.mailbox_op("enqueue_or_dispatch", chat="err-1", words="first", argv=["/bin/false"], now_ms=100)
    bridge.mailbox_op("enqueue_or_dispatch", chat="err-1", words="queued", argv=["/bin/true"], now_ms=120)
    rf = bridge.mailbox_op(
        "finish_dispatch_and_next",
        chat="err-1",
        now_ms=140,
        failed="exit 1: boom",
        blocks_until_turn_complete=True,
    )
    assert rf["action"] == "failed"
    st = wake.mailbox_state("err-1")
    assert st["in_flight"] is False
    assert st["last_error"] == "exit 1: boom"
    assert st["pending_count"] == 1


def test_hearing_rust_stateful_roster_touch_whoami_and_sweep():
    bridge = wake._RUST_BRIDGE
    t1 = bridge.hearing_op(
        "touch",
        roster_id="test-parity",
        client="conn-1",
        kind="cli",
        now_s=100.0,
        present=1,
    )
    assert t1["ok"] is True
    t2 = bridge.hearing_op(
        "touch",
        roster_id="test-parity",
        client="conn-1#planner",
        kind="cli",
        name="Planner",
        now_s=105.0,
        listens=True,
        waiting=1,
    )
    assert t2["ok"] is True

    who = bridge.hearing_op("whoami", roster_id="test-parity", client="conn-1", now_s=106.0)
    assert who["ok"] is True
    assert who["whoami"] == {"id": "conn-1#planner", "name": "Planner", "given": None, "kind": "cli"}

    active = bridge.hearing_op("active_listeners", roster_id="test-parity", now_s=110.0, ttl_s=60.0)
    assert active["alive_clients"] == ["conn-1#planner"]
    assert len(active["agents"]) == 2

    # Unheld stale client gets swept
    bridge.hearing_op("touch", roster_id="test-parity", client="stale-1", kind="cli", now_s=10.0, present=0)
    sw = bridge.hearing_op("sweep", roster_id="test-parity", now_s=200.0, ttl_s=60.0)
    assert sw["remove_clients"] == ["stale-1"]


def test_hearing_dedupe_shared_thread_and_anonymous_mcp_fallback_policy():
    shared = {"T3CODE_THREAD_ID": "thread-shared-99"}
    anon_shared = hearing.Listener(
        client="mcp_a132cb78fcb742afb47ae942f047d706", active=100.0, listens=True, present=1, where=shared
    )
    named_shared = hearing.Listener(
        client="t3-alpha", chosen="Alpha", active=95.0, listens=True, present=1, where=shared
    )
    anon_other = hearing.Listener(
        client="mcp_21f46cfc5ea44722bbd3f397921c444e",
        active=101.0,
        listens=False,
        present=1,
        where={"T3CODE_THREAD_ID": "thread-other-88"},
    )

    deduped = hearing.dedupe_shared_thread_listeners([anon_shared, named_shared, anon_other])
    assert deduped["ok"] is True
    assert deduped["kept_clients"] == ["t3-alpha", "mcp_21f46cfc5ea44722bbd3f397921c444e"]
    assert deduped["dropped_clients"] == ["mcp_a132cb78fcb742afb47ae942f047d706"]

    # Fallback policy excludes passive anonymous MCP when a named listener exists
    pol_mixed = hearing.anonymous_mcp_fallback_policy([named_shared, anon_other], policy="fallback_only")
    assert pol_mixed["kept_clients"] == ["t3-alpha"]
    assert pol_mixed["filtered_anonymous"] == ["mcp_21f46cfc5ea44722bbd3f397921c444e"]
    assert pol_mixed["used_fallback"] is False

    # When only anonymous MCP remains, fallback policy keeps it
    pol_alone = hearing.anonymous_mcp_fallback_policy([anon_other], policy="fallback_only")
    assert pol_alone["kept_clients"] == ["mcp_21f46cfc5ea44722bbd3f397921c444e"]
    assert pol_alone["used_fallback"] is True

    # Never policy always excludes anonymous MCP
    pol_never = hearing.anonymous_mcp_fallback_policy([anon_other], policy="never")
    assert pol_never["kept_clients"] == []
    assert pol_never["filtered_anonymous"] == ["mcp_21f46cfc5ea44722bbd3f397921c444e"]


def test_hearing_select_targets_word_boundaries_ambiguity_and_conversation_stickiness():
    t = 100.0
    h = hearing.Hearing(clock=lambda: t)
    a = h.touch("c1#voice-team", "cli", name="voice-team")
    a.listens = True
    b = h.touch("c2#builder", "cli", name="Builder")
    b.listens = True
    b.waiting = 1

    # Hyphenated name matches space/joined variants, never inside longer words
    assert h.addressee("Hey voice team check logs")[0].client == "c1#voice-team"
    assert h.addressee("voiceteam, run check")[0].client == "c1#voice-team"
    assert h.addressee("myvoiceteam check logs", named_only=True) is None

    # Waiting listener wins over non-waiting when unaddressed
    assert h.addressee("run the tests")[0].client == "c2#builder"

    # Conversation stickiness holds within CONVERSATION_S
    h.talking_to = ("c1#voice-team", 100.0)
    assert h.addressee("and check the next file")[0].client == "c1#voice-team"

    # Ambiguity detection when two listeners share identical name
    c = h.touch("c3#dup", "cli", name="Builder")
    c.listens = True
    ask = h.which_one("Builder, deploy now")
    assert ask == ["Builder (cli)", "Builder (cli)"]


def test_cli_binary_mailbox_hearing_and_sub_ms_bench():
    bin_path = str(wake._RUST_BRIDGE.binary_path())

    # 1. Mailbox CLI subcommand (batch of ops on stdin)
    m_ops = [
        {"op": "set_worker_busy", "chat": "cli-w1", "busy": True, "now_ms": 100},
        {"op": "enqueue_or_dispatch", "chat": "cli-w1", "words": "msg 1", "argv": ["cmd"], "now_ms": 150},
        {"op": "drain_next_for_idle", "chat": "cli-w1", "now_ms": 200},
    ]
    m_proc = subprocess.run([bin_path, "mailbox"], input=json.dumps(m_ops), capture_output=True, text=True, check=True)
    m_out = json.loads(m_proc.stdout)
    assert m_out[0]["snapshot"]["in_flight"] is True
    assert m_out[1]["action"] == "coalesced"
    assert m_out[2]["action"] == "dispatch"
    assert m_out[2]["words"] == "msg 1"

    # 2. Hearing CLI subcommand
    h_op = {
        "op": "select_targets_for_utterance",
        "text": "Beta, inspect metrics",
        "now_s": 50.0,
        "listeners": [
            {"client": "c1#alpha", "chosen": "Alpha", "listens": True, "active": 49.0},
            {"client": "c2#beta", "chosen": "Beta", "listens": True, "active": 48.0},
        ],
    }
    h_proc = subprocess.run([bin_path, "hearing"], input=json.dumps(h_op), capture_output=True, text=True, check=True)
    h_out = json.loads(h_proc.stdout)
    assert h_out["ok"] is True
    assert h_out["target_client"] == "c2#beta"
    assert h_out["addressed"] == "Beta"

    # 3. Sub-millisecond benchmark
    b_proc = subprocess.run([bin_path, "bench"], capture_output=True, text=True, check=True)
    b_out = json.loads(b_proc.stdout)
    assert b_out["ok"] is True
    assert b_out["mailbox_p95_us"] < 1000.0
    assert b_out["hearing_p95_us"] < 1000.0


def test_zero_society_leaks_in_rust_crate_and_bridge():
    forbidden = ("Jibran", "Brian", "Ada", "Theo", "Mina", "Neon", "Ethos", "Freefall")
    files = list(RUST_SRC_DIR.glob("*.rs")) + [TOOL_DIR / "_rust_bridge.py"]
    for p in files:
        text = p.read_text(encoding="utf-8")
        for word in forbidden:
            assert word not in text, f"society leak {word!r} found in {p}"
