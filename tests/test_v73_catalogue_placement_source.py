"""V73 1d/1h: Generic bookmarked catalogue placement source regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-space-board" / "do-work" / "catalogue_placement.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v73_catalogue_placement", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


cp = _load_mod()


def test_v73_catalogue_bookmark_fit_collision_and_persistence(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("ikea", "wayfair", "westelm", "pottery", "claude", "codex", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    store_file = tmp_path / "catalogue.json"
    store = cp.CataloguePlacementStore(store_file)
    room = cp.RoomBounds(room_id="room:studio-a", width_m=4.5, depth_m=5.0, height_m=2.8)

    sofa = store.add_bookmark(
        title="Modular Lounge Sofa",
        category="seating",
        mount_surface="floor",
        width=220,
        depth=95,
        height=82,
        unit="cm",
        source_url="https://example.org/catalogue/sofa-01",
        asset_uri="files://models/sofa-01.glb",
        asset_sha256="a" * 64,
        bookmarked_by="person:owner",
        tags=("living", "linen"),
    )
    table = store.add_bookmark(
        title="Oak Work Desk",
        category="table",
        mount_surface="floor",
        width=60,
        depth=30,
        height=29,
        unit="in",
        source_url="https://example.org/catalogue/desk-02",
        asset_uri="files://models/desk-02.glb",
        asset_sha256="b" * 64,
        bookmarked_by="ai:spatial-planner",
    )

    # 1. Valid placement produces canonical model-3d space-board op
    op1 = store.place_item(
        bookmark_id=sofa.bookmark_id,
        room=room,
        placed_by="person:owner",
        x_m=0.5,
        y_m=0.2,
        z_m=0.0,
        yaw_deg=0.0,
    )
    assert op1["op"] == "place_catalogue_item"
    assert op1["kind"] == "model-3d"
    assert op1["made_by"] == "person:owner"

    # 2. Overlapping placement is refused with collision_with_existing_item
    with pytest.raises(cp.PlacementFitError) as exc_col:
        store.place_item(
            bookmark_id=table.bookmark_id,
            room=room,
            placed_by="ai:spatial-planner",
            x_m=1.0,
            y_m=0.5,
            z_m=0.0,
        )
    assert exc_col.value.reason_code == "collision_with_existing_item"

    # 3. Out-of-bounds placement is refused
    with pytest.raises(cp.PlacementFitError) as exc_oob:
        store.place_item(
            bookmark_id=table.bookmark_id,
            room=room,
            placed_by="ai:spatial-planner",
            x_m=4.0,
            y_m=2.0,
            z_m=0.0,
        )
    assert exc_oob.value.reason_code == "out_of_room_bounds"

    # 4. Non-colliding rotated placement succeeds & persists across reload
    op2 = store.place_item(
        bookmark_id=table.bookmark_id,
        room=room,
        placed_by="ai:spatial-planner",
        x_m=2.5,
        y_m=2.2,
        z_m=0.0,
        yaw_deg=90.0,
    )
    assert op2["transform"]["yaw_deg"] == 90.0

    reloaded = cp.CataloguePlacementStore(store_file)
    assert len(reloaded.bookmarks) == 2
    assert len(reloaded.placements) == 2


def test_v73_catalogue_sub_1ms_benchmark() -> None:
    store = cp.CataloguePlacementStore()
    room = cp.RoomBounds(room_id="room:bench", width_m=8.0, depth_m=8.0, height_m=3.0)
    bm = store.add_bookmark(
        title="Accent Chair",
        category="seating",
        mount_surface="floor",
        width=80,
        depth=80,
        height=85,
        unit="cm",
        source_url="https://example.org/chair",
        asset_uri="files://models/chair.glb",
        asset_sha256="c" * 64,
        bookmarked_by="actor:bench",
    )
    # Seed 10 existing items
    for i in range(10):
        store.place_item(
            bookmark_id=bm.bookmark_id,
            room=room,
            placed_by="actor:bench",
            x_m=0.1 + (i % 5) * 1.1,
            y_m=0.1 + (i // 5) * 1.2,
        )

    for _ in range(20):
        store.check_fit(bookmark_id=bm.bookmark_id, room=room, x_m=6.0, y_m=6.0)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = store.check_fit(bookmark_id=bm.bookmark_id, room=room, x_m=6.0, y_m=6.0)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert res["fits"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V73-1d/1h benchmark] 1000 fit checks (10 placed items): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
