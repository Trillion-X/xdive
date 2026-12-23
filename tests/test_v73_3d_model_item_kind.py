"""V73 1c/2f: 3D model as a screen-layer item kind regression + sub-1 ms benchmark (Swarm #99 Wave 5)."""

from __future__ import annotations

import importlib.util
import json
import struct
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-a-space-board" / "do-work" / "model3d_item.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v73_model3d_item", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


m3d = _load_mod()


def _make_minimal_glb(path: Path) -> None:
    body = b'{"asset":{"version":"2.0"}} '
    total_len = 12 + len(body)
    header = struct.pack("<4sII", b"glTF", 2, total_len)
    path.write_bytes(header + body)


def test_v73_3d_model_item_kind_validation_and_projection(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in ("claude", "codex", "cursor", "openai", "jibran", "brian", "apple", "freefall"):
        assert banned not in src

    # 1. Reads canonical 'model-3d' descriptor directly from item-kinds.json
    kind_row = m3d.resolve_model3d_item_kind()
    assert kind_row["kind"] == "model-3d"
    assert kind_row["a2ui_component"] == "Model3DViewer"

    # 2. Valid .glb and .vrm assets build canonical screen-layer items
    glb_path = tmp_path / "chair.glb"
    vrm_path = tmp_path / "avatar.vrm"
    gltf_path = tmp_path / "lamp.gltf"
    _make_minimal_glb(glb_path)
    _make_minimal_glb(vrm_path)
    gltf_path.write_text(json.dumps({"asset": {"version": "2.0"}}), encoding="utf-8")

    item_glb = m3d.build_model3d_screen_layer_item(
        item_id="item:3d:chair",
        title="Studio Chair",
        file_path=glb_path,
        made_by="actor:designer",
        triangles=12400,
    )
    assert item_glb["kind"] == "model-3d"
    assert item_glb["stage_renderer"] == "gltf-stage"
    assert item_glb["asset"]["gltf_version"] == 2
    assert len(item_glb["asset"]["sha256"]) == 64
    assert item_glb["layer_rect"]["width"] > 0 and item_glb["layer_rect"]["height"] > 0

    item_vrm = m3d.build_model3d_screen_layer_item(
        item_id="item:3d:avatar",
        title="Living Face Avatar",
        file_path=vrm_path,
        made_by="actor:host",
        triangles=28000,
    )
    assert item_vrm["stage_renderer"] == "show-an-ai-as-a-living-face/vrm-stage"

    item_gltf = m3d.build_model3d_screen_layer_item(
        item_id="item:3d:lamp",
        title="Desk Lamp",
        file_path=gltf_path,
        made_by="actor:host",
        triangles=4000,
    )
    assert item_gltf["asset"]["mime"] == "model/gltf+json"

    # 3. Bad magic bytes and exceeded LOD triangle budget fail closed
    bad_glb = tmp_path / "corrupt.glb"
    bad_glb.write_bytes(b"NOT_A_GLB_HEADER_BYTES")
    with pytest.raises(m3d.Model3DValidationError) as exc_magic:
        m3d.inspect_model_header(bad_glb)
    assert exc_magic.value.code == "invalid_magic_header"

    with pytest.raises(m3d.Model3DValidationError) as exc_lod:
        m3d.validate_lod_budget(tier="overlay_card", triangles=95000, byte_size=1024)
    assert exc_lod.value.code == "triangle_budget_exceeded"


def test_v73_3d_model_sub_1ms_benchmark() -> None:
    for _ in range(20):
        m3d.validate_lod_budget(tier="overlay_card", triangles=24000, byte_size=4096000)
        m3d.project_to_layer_rect(bounds_extents_m=(0.8, 1.5, 0.7))

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        m3d.validate_lod_budget(tier="overlay_card", triangles=24000, byte_size=4096000)
        rect = m3d.project_to_layer_rect(bounds_extents_m=(0.8, 1.5, 0.7))
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert rect["width"] > 0

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V73-1c/2f benchmark] 1000 LOD+projection iters: p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
