"""V73 3g: CrossScreenPlacementRouter regression + sub-1 ms benchmark (Swarm #104 Wave 6)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
CTS_DO_WORK = REPO / "tools" / "capture-the-screen" / "do-work"
if str(CTS_DO_WORK) not in sys.path:
    sys.path.insert(0, str(CTS_DO_WORK))

MOD_PATH = CTS_DO_WORK / "capture_the_screen" / "cross_screen_router.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v73_cross_screen_router", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


csr = _load_mod()


def test_v73_3g_cross_screen_and_camera_placement_with_reload(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "sony",
        "lg",
        "samsung",
        "freefall",
    ):
        assert banned not in src

    state_file = tmp_path / "cross-screen.json"
    router = csr.CrossScreenPlacementRouter(state_path=state_file)
    surface_ids = list(router.displays.surfaces.keys())
    assert len(surface_ids) >= 3
    s0, s1 = surface_ids[0], surface_ids[1]

    # 1. Agent places a 3D model on screen 0 with exact physical pixel projection
    placed = router.execute_verb(
        verb="place_item",
        actor_id="agent:seat-3",
        actor_kind="agent",
        surface_id=s0,
        item_id="chair-01",
        item_kind="model-3d",
        rect=(0.25, 0.25, 0.50, 0.50),
    )
    pl = placed["placement"]
    surf0 = router.displays.surfaces[s0]
    assert pl["pixel_rect"] == [
        int(round(0.25 * surf0.width_px)),
        int(round(0.25 * surf0.height_px)),
        int(round(0.50 * surf0.width_px)),
        int(round(0.50 * surf0.height_px)),
    ]

    # 2. Human mirrors that item onto screen 1 and pins a house camera feed onto screen 1
    mirrored = router.execute_verb(
        verb="mirror_item",
        actor_id="person:owner-1",
        actor_kind="person",
        surface_id=s1,
        placement_id=pl["placement_id"],
        rect=(0.10, 0.10, 0.30, 0.30),
    )
    assert mirrored["placement"]["surface_id"] == s1

    pinned = router.execute_verb(
        verb="pin_camera_feed",
        actor_id="agent:seat-3",
        actor_kind="agent",
        surface_id=s1,
        camera_id="cam-studio-whiteboard",
        rect=(0.55, 0.10, 0.40, 0.40),
    )
    assert pinned["placement"]["item_kind"] == "camera_feed"
    assert pinned["placement"]["camera_id"] == "cam-studio-whiteboard"

    # 3. Focus handoff across rooms + JSON persistence reload
    handoff = router.execute_verb(
        verb="hand_off_focus",
        actor_id="agent:seat-3",
        actor_kind="agent",
        surface_id=s1,
        persist=True,
    )
    assert handoff["surface_id"] == s1

    reloaded = csr.CrossScreenPlacementRouter(state_path=state_file)
    topo = reloaded.list_house_topology()
    assert len(topo["placements"]) == 3
    assert topo["focused_surface_by_actor"]["agent:seat-3"] == s1

    # 4. Unknown camera, unknown surface, and out-of-bounds rect fail closed
    with pytest.raises(csr.PlacementRouteError) as exc1:
        router.execute_verb(
            verb="pin_camera_feed",
            actor_id="agent:seat-3",
            actor_kind="agent",
            surface_id=s0,
            camera_id="cam-nonexistent",
        )
    assert exc1.value.code == "unknown_camera"

    with pytest.raises(csr.PlacementRouteError) as exc2:
        router.execute_verb(
            verb="place_item",
            actor_id="agent:seat-3",
            actor_kind="agent",
            surface_id=s0,
            item_id="bad-rect",
            rect=(0.8, 0.8, 0.5, 0.5),
        )
    assert exc2.value.code == "invalid_rect"


def test_v73_3g_sub_1ms_benchmark() -> None:
    router = csr.CrossScreenPlacementRouter()
    surface_ids = list(router.displays.surfaces.keys())
    s0, s1 = surface_ids[0], surface_ids[1]

    for _ in range(20):
        router.execute_verb(
            verb="place_item",
            actor_id="agent:bench",
            actor_kind="agent",
            surface_id=s0,
            item_id="bench-item",
            placement_id="pl:bench",
            rect=(0.1, 0.1, 0.3, 0.3),
        )

    times_ms: list[float] = []
    for i in range(1000):
        target = s0 if (i & 1) == 0 else s1
        t0 = time.perf_counter()
        router.execute_verb(
            verb="move_item",
            actor_id="agent:bench",
            actor_kind="agent",
            surface_id=target,
            placement_id="pl:bench",
            rect=(0.15, 0.15, 0.35, 0.35),
        )
        times_ms.append((time.perf_counter() - t0) * 1000.0)

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(f"\n[V73-3g benchmark] 1000 cross-screen moves: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
