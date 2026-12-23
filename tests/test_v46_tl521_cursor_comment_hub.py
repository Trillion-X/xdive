"""V46-tl521: CursorCommentHub regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "share-cursors-between-people-and-computers" / "do-work" / "cursor_comment_hub.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_cursor_comment_hub", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


cch = _load_mod()


def test_v46_tl521_workspace_comments_and_talk_to_agent_cursor(tmp_path: Path) -> None:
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
    ):
        assert banned not in src

    hub = cch.CursorCommentHub(
        expected_token="tok-local-777",
        allowed_origins=("http://127.0.0.1:8765",),
    )

    # 1. Token, Host, and Origin guard fails closed on mismatch and passes on match
    hub.verify_request_guard(
        token="tok-local-777",
        host="127.0.0.1:8765",
        origin="http://127.0.0.1:8765",
    )
    with pytest.raises(cch.CursorCommentError) as exc_tok:
        hub.verify_request_guard(token="wrong", host="127.0.0.1:8765", origin="http://127.0.0.1:8765")
    assert exc_tok.value.code == "unauthorized_request"

    with pytest.raises(cch.CursorCommentError) as exc_host:
        hub.verify_request_guard(token="tok-local-777", host="evil.example", origin="http://127.0.0.1:8765")
    assert exc_host.value.code == "unauthorized_request"

    # 2. Track a live agent cursor on a shared workspace timeline surface and speak directly to it
    hub.track_cursor(
        surface_id="workspace:doc-42",
        surface_kind="document",
        actor_id="actor:editor-agent",
        actor_kind="agent",
        x=0.42,
        y=0.61,
        element_id="para-7",
        ts_ms=1000,
    )
    spoke = hub.speak_to_cursor(
        surface_id="workspace:doc-42",
        target_cursor_actor_id="actor:editor-agent",
        utterance="Tighten that sentence right where your cursor is.",
        speaker={"actor_id": "actor:owner-1", "actor_kind": "person"},
        ts_ms=1050,
    )
    assert spoke["dispatched"] is True
    env = spoke["dispatch_envelope"]
    assert env["target_actor_id"] == "actor:editor-agent"
    assert env["coords"] == {"x": 0.42, "y": 0.61}
    assert env["element_id"] == "para-7"
    assert spoke["thread"]["messages"][0]["spoken_turn"] is True

    # 3. Agent replies on the same comment thread and resolves it (uniform actor schema)
    tid = spoke["thread"]["thread_id"]
    replied = hub.reply_comment(
        thread_id=tid,
        body="Done — shortened paragraph 7 by 9 words.",
        made_by={"actor_id": "actor:editor-agent", "actor_kind": "agent"},
        next_state="resolved",
        ts_ms=1120,
    )
    assert replied["state"] == "resolved"
    assert len(replied["messages"]) == 2

    # 4. Speaking to an inactive/missing cursor fails closed
    with pytest.raises(cch.CursorCommentError) as exc_missing:
        hub.speak_to_cursor(
            surface_id="workspace:doc-42",
            target_cursor_actor_id="actor:ghost",
            utterance="Move left",
            speaker={"actor_id": "actor:owner-1", "actor_kind": "person"},
        )
    assert exc_missing.value.code == "target_cursor_not_found"

    # 5. Persistence round-trip preserves threads and cursor state
    save_path = tmp_path / "cursor-comments.json"
    hub.save_state(save_path)
    reloaded = cch.CursorCommentHub.load_state(save_path)
    threads = reloaded.list_surface_threads("workspace:doc-42")
    assert len(threads) == 1
    assert threads[0]["state"] == "resolved"


def test_v46_tl521_sub_1ms_benchmark() -> None:
    hub = cch.CursorCommentHub()
    hub.track_cursor(
        surface_id="workspace:timeline-9",
        surface_kind="timeline",
        actor_id="actor:cursor-1",
        actor_kind="agent",
        x=0.55,
        y=0.30,
        element_id="clip-12",
        ts_ms=5000,
    )
    speaker = {"actor_id": "actor:owner-1", "actor_kind": "person"}
    for _ in range(20):
        hub.speak_to_cursor(
            surface_id="workspace:timeline-9",
            target_cursor_actor_id="actor:cursor-1",
            utterance="Trim two frames here.",
            speaker=speaker,
            ts_ms=5010,
        )

    times_ms: list[float] = []
    for i in range(1000):
        t0 = time.perf_counter()
        res = hub.speak_to_cursor(
            surface_id="workspace:timeline-9",
            target_cursor_actor_id="actor:cursor-1",
            utterance="Trim two frames here.",
            speaker=speaker,
            ts_ms=6000 + i,
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["dispatched"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V46-tl521 benchmark] 1000 iters (speak_to_cursor): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
