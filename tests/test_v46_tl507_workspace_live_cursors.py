"""V46-tl507: WorkspaceCursorHub regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = (
    REPO
    / "tools"
    / "share-cursors-between-people-and-computers"
    / "do-work"
    / "workspace_cursors.py"
)


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_workspace_cursors", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


wc = _load_mod()


def test_v46_tl507_workspace_wide_cursors_across_surfaces_and_persistence(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "openai", "anthropic", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    state_file = tmp_path / "cursors.json"
    hub = wc.WorkspaceCursorHub(state_path=state_file)

    # 1. Human, AI agent, and device cursors coexist uniformly across non-board surfaces
    c_doc, ch1 = hub.upsert_cursor(
        workspace_id="ws:main",
        surface_id="doc:roadmap",
        surface_kind="document",
        actor_id="person:owner-1",
        actor_kind="person",
        x=0.42,
        y=0.18,
        now_ms=1000.0,
        anchor_ref="para:4",
    )
    c_code, ch2 = hub.upsert_cursor(
        workspace_id="ws:main",
        surface_id="editor:main.py",
        surface_kind="code_editor",
        actor_id="agent:seat-1",
        actor_kind="agent",
        x=48.0,
        y=12.0,
        coord_mode="line_col",
        now_ms=1010.0,
        label="reviewing line 48",
    )
    c_term, ch3 = hub.upsert_cursor(
        workspace_id="ws:main",
        surface_id="term:shell-1",
        surface_kind="terminal",
        actor_id="device:watch-1",
        actor_kind="device",
        x=640.0,
        y=360.0,
        coord_mode="viewport_px",
        now_ms=1020.0,
        persist=True,
    )
    assert ch1 and ch2 and ch3
    assert c_doc.seq == 1 and c_code.seq == 2 and c_term.seq == 3

    # Coalescing micro-jitter skips redundant delta emission
    _, ch_jitter = hub.upsert_cursor(
        workspace_id="ws:main",
        surface_id="doc:roadmap",
        surface_kind="document",
        actor_id="person:owner-1",
        actor_kind="person",
        x=0.4201,
        y=0.1801,
        now_ms=1050.0,
        anchor_ref="para:4",
    )
    assert ch_jitter is False

    # Query across entire workspace + filtered by surface_kind
    all_ws = hub.list_workspace_cursors(workspace_id="ws:main")
    assert len(all_ws) == 3
    code_only = hub.list_workspace_cursors(workspace_id="ws:main", surface_kind="code_editor")
    assert len(code_only) == 1 and code_only[0]["actor_id"] == "agent:seat-1"

    # Delta stream tracks changes since seq=1
    deltas = hub.deltas_since(seq=1)
    assert deltas["head_seq"] == 3
    assert len(deltas["deltas"]) == 2

    # Unsupported surface or out-of-bounds coords fail closed
    with pytest.raises(wc.CursorSurfaceError) as exc1:
        hub.upsert_cursor(
            workspace_id="ws:main",
            surface_id="x",
            surface_kind="hologram_unknown",
            actor_id="agent:seat-1",
            actor_kind="agent",
            x=0.5,
            y=0.5,
        )
    assert exc1.value.code == "unsupported_surface_kind"

    with pytest.raises(wc.CursorSurfaceError) as exc2:
        hub.upsert_cursor(
            workspace_id="ws:main",
            surface_id="doc:roadmap",
            surface_kind="document",
            actor_id="agent:seat-1",
            actor_kind="agent",
            x=1.5,
            y=0.5,
        )
    assert exc2.value.code == "coordinates_out_of_bounds"

    # Reload from persisted JSON state + prune stale cursors
    reloaded = wc.WorkspaceCursorHub(state_path=state_file)
    assert len(reloaded.list_workspace_cursors(workspace_id="ws:main")) == 3
    pruned = reloaded.prune_stale(now_ms=30000.0)
    assert len(pruned) == 3
    assert reloaded.list_workspace_cursors(workspace_id="ws:main") == []


def test_v46_tl507_sub_1ms_benchmark() -> None:
    hub = wc.WorkspaceCursorHub()
    for i in range(20):
        hub.upsert_cursor(
            workspace_id="ws:bench",
            surface_id="doc:1",
            surface_kind="document",
            actor_id="agent:1",
            actor_kind="agent",
            x=0.1 + 0.01 * i,
            y=0.2,
            now_ms=float(i),
        )

    times_ms: list[float] = []
    for i in range(1000):
        x = (i % 100) / 100.0
        t0 = time.perf_counter()
        hub.upsert_cursor(
            workspace_id="ws:bench",
            surface_id="doc:1",
            surface_kind="document",
            actor_id="agent:1",
            actor_kind="agent",
            x=x,
            y=0.5,
            now_ms=1000.0 + i,
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V46-tl507 benchmark] 1000 iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
