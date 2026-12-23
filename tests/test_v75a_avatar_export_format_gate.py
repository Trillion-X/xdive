"""V75-A avatar VRM export compatibility gate: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "show-an-ai-as-a-living-face" / "do-work" / "avatar_export_format_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75a_avatar_export_gate", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


aeg = _load_mod()


def test_v75a_avatar_export_format_gate_and_vrm_manifest(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "humanoit",
        "azakhary",
        "unity",
        "blender",
        "vroid",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "avatar-format-ledger.json"
    gate = aeg.AvatarExportFormatGate(store_file)

    # Humanoit (rigged GLB only, no native VRM export) fails closed for direct VRM intake
    with pytest.raises(aeg.AvatarFormatGateError) as exc_no_vrm:
        gate.check_generator_direct_intake("humanoit-character-editor")
    assert exc_no_vrm.value.code == "no_native_vrm_export"
    assert "glb_rigged" in exc_no_vrm.value.details["native_export_formats"]

    # Standard VRM exporter passes direct intake
    ok_gen = gate.check_generator_direct_intake("standard-vrm-exporter")
    assert ok_gen["direct_intake_allowed"] is True
    assert ok_gen["exports_vrm_natively"] is True

    # Plain GLB manifest without VRM extension fails closed
    with pytest.raises(aeg.AvatarFormatGateError) as exc_ext:
        gate.validate_gltf_vrm_manifest({"asset": {"version": "2.0"}, "extensionsUsed": []})
    assert exc_ext.value.code == "missing_vrm_extension"

    # VRM 1.0 manifest missing required humanoid bones fails closed
    with pytest.raises(aeg.AvatarFormatGateError) as exc_bones:
        gate.validate_gltf_vrm_manifest(
            {
                "extensionsUsed": ["VRMC_vrm"],
                "extensions": {"VRMC_vrm": {"humanoid": {"humanBones": {"hips": {"node": 0}}}}},
            }
        )
    assert exc_bones.value.code == "missing_humanoid_bones"
    assert "head" in exc_bones.value.details["missing_bones"]

    # Valid VRM 1.0 manifest passes
    valid_vrm = {
        "extensionsUsed": ["VRMC_vrm"],
        "extensions": {
            "VRMC_vrm": {
                "humanoid": {
                    "humanBones": {
                        "hips": {"node": 0},
                        "spine": {"node": 1},
                        "head": {"node": 2},
                        "leftUpperArm": {"node": 3},
                        "rightUpperArm": {"node": 4},
                    }
                }
            }
        },
    }
    res = gate.validate_gltf_vrm_manifest(valid_vrm)
    assert res["valid"] is True
    assert res["vrm_version"] == "vrm_1_0"

    # Registering a static-only exporter persists atomically and fails direct intake
    gate.register_generator(
        {
            "generator_id": "static-sculpt-only",
            "native_export_formats": ["obj_static"],
            "exports_vrm_natively": False,
        }
    )
    with pytest.raises(aeg.AvatarFormatGateError) as exc_static:
        gate.check_generator_direct_intake("static-sculpt-only")
    assert exc_static.value.code == "unsupported_static_format"

    reloaded = aeg.AvatarExportFormatGate(store_file)
    assert reloaded.digest == gate.digest


def test_v75a_avatar_export_format_gate_sub_1ms_benchmark() -> None:
    gate = aeg.AvatarExportFormatGate()
    valid_vrm = {
        "extensionsUsed": ["VRMC_vrm"],
        "extensions": {
            "VRMC_vrm": {
                "humanoid": {
                    "humanBones": {
                        "hips": {"node": 0},
                        "spine": {"node": 1},
                        "head": {"node": 2},
                        "leftUpperArm": {"node": 3},
                        "rightUpperArm": {"node": 4},
                    }
                }
            }
        },
    }
    for _ in range(100):
        gate.check_generator_direct_intake("standard-vrm-exporter")
        gate.validate_gltf_vrm_manifest(valid_vrm)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        g_ok = gate.check_generator_direct_intake("standard-vrm-exporter")
        m_ok = gate.validate_gltf_vrm_manifest(valid_vrm)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert g_ok["direct_intake_allowed"] is True and m_ok["valid"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-A avatar_export_format_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
