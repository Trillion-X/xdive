"""V72-5a MCP DAG canvas as rows + lease-based entity locks + sub-1 ms benchmark (Swarm #95 Wave 4)."""

from __future__ import annotations

import importlib.util
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "graph-canvas" / "do-work" / "dag_canvas_rows.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v72_5a_dag_canvas", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


dag = _load_mod()


def test_v72_5a_dag_canvas_rows_cycle_refusal_and_entity_locks(tmp_path) -> None:
    schema = dag.load_canvas_schema()
    assert schema["forbid_cycles"] is True
    assert set(schema["lock_modes"]) == {"exclusive", "shared"}

    now = [100.0]
    db_file = tmp_path / "canvas.sqlite"
    store = dag.DagCanvasRowStore(db_file, clock=lambda: now[0])
    try:
        # Both human and AI actors use the exact same MCP row ops
        store.apply_mcp_op(
            {
                "op": "upsert_node",
                "node_id": "n-clip",
                "room_id": "room-1",
                "kind": "clip",
                "title": "Opening A-roll",
                "made_by": "person:jibran",
                "x": 10,
                "y": 20,
            }
        )
        store.apply_mcp_op(
            {
                "op": "upsert_node",
                "node_id": "n-step",
                "room_id": "room-1",
                "kind": "step",
                "title": "Caption placement",
                "made_by": "ai:alec",
                "x": 220,
                "y": 20,
            }
        )
        store.apply_mcp_op(
            {
                "op": "upsert_node",
                "node_id": "n-out",
                "room_id": "room-1",
                "kind": "output",
                "title": "Accepted cut",
                "made_by": "ai:lisa",
                "x": 440,
                "y": 20,
            }
        )
        store.apply_mcp_op(
            {
                "op": "add_edge",
                "edge_id": "e1",
                "room_id": "room-1",
                "src_id": "n-clip",
                "dst_id": "n-step",
                "kind": "feeds",
                "made_by": "ai:alec",
            }
        )
        store.apply_mcp_op(
            {
                "op": "add_edge",
                "edge_id": "e2",
                "room_id": "room-1",
                "src_id": "n-step",
                "dst_id": "n-out",
                "kind": "feeds",
                "made_by": "ai:lisa",
            }
        )

        # Cycle refused cleanly
        with pytest.raises(dag.DagCycleError):
            store.apply_mcp_op(
                {
                    "op": "add_edge",
                    "edge_id": "e-cycle",
                    "room_id": "room-1",
                    "src_id": "n-out",
                    "dst_id": "n-clip",
                    "kind": "feeds",
                    "made_by": "ai:alec",
                }
            )

        # Entity exclusive lock blocks competing actor (whether human or AI) until released or expired
        store.apply_mcp_op(
            {"op": "acquire_lock", "entity_id": "n-step", "actor": "ai:alec", "mode": "exclusive", "ttl_s": 10.0}
        )
        with pytest.raises(dag.EntityLockConflictError):
            store.apply_mcp_op(
                {"op": "acquire_lock", "entity_id": "n-step", "actor": "person:jibran", "mode": "exclusive"}
            )
        with pytest.raises(dag.EntityLockConflictError):
            store.apply_mcp_op(
                {
                    "op": "upsert_node",
                    "node_id": "n-step",
                    "room_id": "room-1",
                    "kind": "step",
                    "title": "Hijacked",
                    "made_by": "person:jibran",
                }
            )

        # Holder can mutate while holding exclusive lock
        updated = store.apply_mcp_op(
            {
                "op": "upsert_node",
                "node_id": "n-step",
                "room_id": "room-1",
                "kind": "step",
                "title": "Caption placement v2",
                "made_by": "ai:alec",
            }
        )
        assert updated["node"]["revision"] == 2

        # Lease expiry frees the entity lock automatically
        now[0] += 11.0
        store.apply_mcp_op({"op": "acquire_lock", "entity_id": "n-step", "actor": "person:jibran", "mode": "shared"})
        store.apply_mcp_op({"op": "acquire_lock", "entity_id": "n-step", "actor": "ai:lisa", "mode": "shared"})
        snap = store.apply_mcp_op({"op": "snapshot", "room_id": "room-1"})["snapshot"]
        assert snap["topological_order"] == ["n-clip", "n-step", "n-out"]
        assert len(snap["locks"]) == 2
    finally:
        store.close()

    # Reopen from disk and confirm persistence
    reopened = dag.DagCanvasRowStore(db_file, clock=lambda: now[0])
    try:
        snap2 = reopened.room_snapshot("room-1")
        assert len(snap2["nodes"]) == 3
        assert len(snap2["edges"]) == 2
        assert snap2["topological_order"] == ["n-clip", "n-step", "n-out"]
    finally:
        reopened.close()


def test_v72_5a_sub_ms_dag_lock_and_mutation_benchmark() -> None:
    store = dag.DagCanvasRowStore(":memory:")
    try:
        store.upsert_node(node_id="n0", room_id="bench", kind="clip", title="Root", made_by="ai:alec")
        latencies_ms: list[float] = []
        for i in range(1, 501):
            t0 = time.perf_counter_ns()
            store.acquire_lock("n0", "ai:alec", mode="exclusive", ttl_s=30.0)
            store.upsert_node(node_id=f"n{i}", room_id="bench", kind="step", title=f"Step {i}", made_by="ai:alec")
            store.release_lock("n0", "ai:alec")
            latencies_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
        latencies_ms.sort()
        p50 = latencies_ms[250]
        p99 = latencies_ms[495]
        mx = latencies_ms[-1]
        print(f"\n[BENCH V72-5a DAG lock+upsert+release 500-iter] p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
        assert p50 <= 1.0
        assert p99 <= 1.0
    finally:
        store.close()
