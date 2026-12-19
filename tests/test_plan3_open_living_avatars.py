"""Plan 3 Task T4 tests: Open Living Avatars & Dec 2026 Real-Time Local Lip-Sync.

Proves:
1. Zero tool taint & zero hardcoded model/vendor/product strings in code.
2. Complete open DATA driver catalog (`read-data/avatar-drivers.json`) with all 9 Dec 2026
   drivers and required capability fields, acyclic fallback graph, and MIT Apple Silicon
   >30 fps default (`musetalk-1.5-mlx`).
3. Open DATA extensibility: unseen custom drivers, asset kinds, platforms, generators, and
   actor kinds work with zero code changes.
4. Hardware-aware auto-selection & fallback walking: Apple Silicon >=16GB auto-selects
   `musetalk-1.5-mlx`; 8GB low-RAM cleanly falls back to `vrm-3d` / `procedural-svg`;
   missing weights, headless 0GB, and cycle-guarded fallbacks never crash.
5. Choose-preset, Bring-Your-Own (photo/video/VRM/GLB/sprite/URL + SHA-256/BLAKE3 identity),
   and Describe-and-Create provider-agnostic recipe pipeline with guided flow metadata.
6. Full actor symmetry across human user, friend, coworker, AI, and raccoon.
7. Exact Node (`avatar_creator.mjs`) / Python (`avatar_catalog.py`) parity.
8. `brain_tools.json` declarations and clean attachment to `person-profile` (`identity.avatar_asset`).
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import subprocess
from importlib.resources import files
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
TOOL_DIR = REPO_ROOT / "tools" / "show-an-ai-as-a-living-face"
DRIVERS_JSON = TOOL_DIR / "read-data" / "avatar-drivers.json"
PY_MODULE_PATH = TOOL_DIR / "do-work" / "avatar_catalog.py"
MJS_MODULE_PATH = TOOL_DIR / "do-work" / "avatar_creator.mjs"


def _load_avatar_catalog():
    spec = importlib.util.spec_from_file_location("avatar_catalog_t4", PY_MODULE_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _run_node_cli(command: str, payload: dict) -> dict | list:
    proc = subprocess.run(
        ["node", str(MJS_MODULE_PATH), command, json.dumps(payload)],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(proc.stdout)


# ---------------------------------------------------------------- 1. Zero Tool Taint & Zero Hardcoding


def test_zero_tool_taint_and_zero_hardcoded_models_in_code():
    taint_terms = ("xdive", "freefall", "goxdive")
    model_names = (
        "musetalk",
        "avatar-forcing",
        "audio-avatar",
        "echo-avatar",
        "latentsync",
        "live-portrait",
        "vrm-3d",
        "procedural-svg",
        "static-image",
    )

    for path in (
        DRIVERS_JSON,
        PY_MODULE_PATH,
        MJS_MODULE_PATH,
        TOOL_DIR / "what-this-tool-does-and-how-to-run-it.json",
    ):
        text = path.read_text(encoding="utf-8").lower()
        for term in taint_terms:
            assert term not in text, f"tool taint {term!r} found in {path}"

    for code_path in (PY_MODULE_PATH, MJS_MODULE_PATH):
        code_text = code_path.read_text(encoding="utf-8").lower()
        for model_name in model_names:
            assert model_name not in code_text, f"hardcoded driver {model_name!r} found in {code_path}"


# ---------------------------------------------------------------- 2. Open Dec 2026 Driver Catalog DATA


def test_driver_catalog_contains_all_verified_dec2026_drivers_and_required_fields():
    catalog = json.loads(DRIVERS_JSON.read_text(encoding="utf-8"))
    drivers = catalog["drivers"]
    by_id = {row["id"]: row for row in drivers}

    expected_ids = {
        "musetalk-1.5-mlx",
        "avatar-forcing",
        "audio-avatar-3dgs",
        "echo-avatar",
        "latentsync-1.6",
        "live-portrait",
        "vrm-3d",
        "procedural-svg",
        "static-image",
    }
    assert expected_ids.issubset(by_id.keys())

    required_fields = {
        "license",
        "local_capable",
        "platforms",
        "min_ram_gb",
        "realtime_fps",
        "input_asset_kinds",
        "audio_driven",
        "fallback_driver_id",
        "source_url",
        "setup_hint",
    }
    for row in drivers:
        missing = required_fields - set(row.keys())
        assert not missing, f"driver {row['id']} missing fields: {missing}"
        assert isinstance(row["platforms"], list) and len(row["platforms"]) >= 1
        assert isinstance(row["input_asset_kinds"], list) and len(row["input_asset_kinds"]) >= 1
        assert isinstance(row["local_capable"], bool)
        assert isinstance(row["audio_driven"], bool)
        assert row["min_ram_gb"] >= 0
        assert row["realtime_fps"] > 0

    musetalk = by_id["musetalk-1.5-mlx"]
    assert musetalk["license"] == "MIT"
    assert musetalk["local_capable"] is True
    assert musetalk["realtime_fps"] > 30
    assert "macos-arm64" in musetalk["platforms"]
    assert musetalk["working_memory_gb"] == [4, 7]
    assert musetalk["audio_driven"] is True

    # Fallback graph must have no dangling ids and no cycles.
    for row in drivers:
        seen = {row["id"]}
        nxt = row["fallback_driver_id"]
        while nxt is not None:
            assert nxt in by_id, f"dangling fallback_driver_id {nxt!r} on {row['id']}"
            assert nxt not in seen, f"fallback cycle detected at {nxt!r}"
            seen.add(nxt)
            nxt = by_id[nxt]["fallback_driver_id"]


# ---------------------------------------------------------------- 3. Hardware-Aware Auto-Selection & Fallbacks


@pytest.mark.parametrize("platform", ["macos-arm64", "apple-silicon", "darwin-arm64"])
@pytest.mark.parametrize("ram_gb", [16, 24, 32, 64])
def test_apple_silicon_16gb_plus_auto_selects_musetalk_1_5_mlx(platform, ram_gb):
    mod = _load_avatar_catalog()
    res = mod.select_driver("photo", platform, ram_gb, local_only=True)
    assert res["driver_id"] == "musetalk-1.5-mlx"
    assert res["selected_via"] == "auto"
    assert res["driver"]["license"] == "MIT"
    assert res["driver"]["realtime_fps"] > 30


def test_low_ram_8gb_cleanly_falls_back_to_vrm_3d_and_procedural_svg():
    mod = _load_avatar_catalog()

    vrm_res = mod.select_driver("vrm", "macos-arm64", 8, local_only=True)
    assert vrm_res["driver_id"] == "vrm-3d"
    assert vrm_res["selected_via"] == "auto"

    photo_res = mod.select_driver("photo", "macos-arm64", 8, local_only=True)
    assert photo_res["driver_id"] == "procedural-svg"
    assert photo_res["selected_via"] == "auto"
    skipped_ids = {item["driver_id"] for item in photo_res["fallback_trace"]}
    assert "musetalk-1.5-mlx" in skipped_ids

    pref_res = mod.select_driver(
        "photo", "macos-arm64", 8, preferred_driver_id="musetalk-1.5-mlx", local_only=True
    )
    assert pref_res["driver_id"] == "procedural-svg"
    assert pref_res["selected_via"] == "fallback_chain"
    assert pref_res["fallback_trace"][0]["driver_id"] == "musetalk-1.5-mlx"
    assert "insufficient_ram" in pref_res["fallback_trace"][0]["skipped_reason"]


def test_missing_weights_headless_0gb_and_fallback_cycles_never_crash():
    mod = _load_avatar_catalog()

    # Missing weights on 32GB Apple Silicon walks cleanly to procedural-svg.
    missing_w = mod.select_driver(
        "photo",
        "macos-arm64",
        32,
        preferred_driver_id="musetalk-1.5-mlx",
        local_only=True,
        available_drivers={"procedural-svg", "static-image"},
    )
    assert missing_w["driver_id"] == "procedural-svg"
    assert missing_w["selected_via"] == "fallback_chain"
    assert "weights_unavailable" in missing_w["fallback_trace"][0]["skipped_reason"]

    # Headless 0GB machine never crashes.
    zero_ram = mod.select_driver("photo", "headless", 0, local_only=True)
    assert zero_ram["driver_id"] == "procedural-svg"

    # CUDA 24GB selects avatar-forcing; CUDA 16GB selects echo-avatar.
    cuda_24 = mod.select_driver("photo", "linux-cuda", 24, local_only=True)
    assert cuda_24["driver_id"] == "avatar-forcing"
    cuda_16 = mod.select_driver("photo", "linux-cuda", 16, local_only=True)
    assert cuda_16["driver_id"] == "echo-avatar"

    # Adversarial fallback cycle in custom catalog terminates cleanly.
    cyclic_catalog = {
        "drivers": [
            {
                "id": "loop-a",
                "license": "MIT",
                "local_capable": True,
                "platforms": ["linux-cuda"],
                "min_ram_gb": 128,
                "realtime_fps": 30,
                "input_asset_kinds": ["photo"],
                "audio_driven": True,
                "fallback_driver_id": "loop-b",
                "source_url": "https://example.invalid/a",
                "setup_hint": "loop a",
            },
            {
                "id": "loop-b",
                "license": "MIT",
                "local_capable": True,
                "platforms": ["linux-cuda"],
                "min_ram_gb": 128,
                "realtime_fps": 30,
                "input_asset_kinds": ["photo"],
                "audio_driven": True,
                "fallback_driver_id": "loop-a",
                "source_url": "https://example.invalid/b",
                "setup_hint": "loop b",
            },
        ]
    }
    cycle_res = mod.select_driver(
        "photo", "linux-cuda", 8, preferred_driver_id="loop-a", catalog=cyclic_catalog
    )
    assert cycle_res["driver_id"] is None
    assert cycle_res["selected_via"] == "none"
    assert any(item["skipped_reason"] == "fallback_cycle" for item in cycle_res["fallback_trace"])


# ---------------------------------------------------------------- 4. Open DATA Extensibility (Zero Code Changes)


def test_unseen_custom_driver_and_asset_kind_work_with_zero_code_changes(tmp_path):
    mod = _load_avatar_catalog()
    custom_driver = {
        "id": "holo-vox-2027",
        "name": "HoloVox 2027 Spatial Driver",
        "license": "Apache-2.0",
        "local_capable": True,
        "platforms": ["quantum-os"],
        "min_ram_gb": 4,
        "realtime_fps": 120,
        "input_asset_kinds": ["hologram"],
        "audio_driven": True,
        "priority": 120,
        "fallback_driver_id": "procedural-svg",
        "source_url": "https://example.invalid/holo-vox-2027",
        "setup_hint": "custom unseen driver in DATA",
    }
    custom_catalog = mod.load_driver_catalog(extra_drivers=[custom_driver])
    py_sel = mod.select_driver("hologram", "quantum-os", 8, catalog=custom_catalog)
    assert py_sel["driver_id"] == "holo-vox-2027"
    assert py_sel["selected_via"] == "auto"

    node_sel = _run_node_cli(
        "select-driver",
        {
            "asset_kind": "hologram",
            "platform": "quantum-os",
            "ram_gb": 8,
            "catalog": custom_catalog,
        },
    )
    assert node_sel["driver_id"] == "holo-vox-2027"
    assert node_sel["selected_via"] == "auto"

    # Unseen BYO asset kind + unseen actor_kind + unseen generator_id all accepted cleanly.
    splat_file = tmp_path / "bandit.splat"
    splat_file.write_bytes(b"GAUSSIAN_SPLAT_V1_TEST_PAYLOAD")
    byo = mod.import_avatar_asset(
        "actor:bandit",
        str(splat_file),
        "gaussian-splat",
        label="Bandit 3DGS",
        actor_kind="raccoon",
    )
    assert byo["asset_kind"] == "gaussian-splat"
    assert byo["actor_kind"] == "raccoon"
    assert byo["content_identity"]["verified_bytes"] is True


# ---------------------------------------------------------------- 5. Presets, BYO Import & Describe-and-Create


def test_presets_byo_import_and_sha256_identity(tmp_path):
    mod = _load_avatar_catalog()

    presets = mod.list_presets()
    preset_ids = {row["preset_id"] for row in presets}
    assert {"seed-san", "vrm1-constraint-twist", "agent-shape", "globs", "illustrated-character", "clean-portrait-slot"}.issubset(
        preset_ids
    )

    chosen = mod.choose_preset_avatar(
        "actor:you", "globs", actor_kind="human", platform="macos-arm64", ram_gb=16
    )
    assert chosen["origin"] == "preset"
    assert chosen["preset_id"] == "globs"
    assert chosen["resolved_driver"]["driver_id"] == "procedural-svg"
    assert chosen["profile_attachment_path"] == "identity.avatar_asset"

    # BYO local photo, video, VRM, GLB, sprite.
    samples = [
        ("portrait.png", "photo", b"\x89PNG\r\n\x1a\nfake-png-portrait-bytes", "musetalk-1.5-mlx"),
        ("loop.mp4", "video", b"\x00\x00\x00\x18ftypmp42fake-video-bytes", "musetalk-1.5-mlx"),
        ("rig.vrm", "vrm", b"glTF\x02\x00\x00\x00fake-vrm-rig-bytes", "vrm-3d"),
        ("rig.glb", "glb", b"glTF\x02\x00\x00\x00fake-glb-rig-bytes", "vrm-3d"),
        ("sheet.json", "sprite", b'{"frames":4,"layout":"grid"}', "procedural-svg"),
    ]
    for filename, kind, raw, expected_driver in samples:
        p = tmp_path / filename
        p.write_bytes(raw)
        expected_sha = hashlib.sha256(raw).hexdigest()
        asset = mod.import_avatar_asset(
            "actor:you",
            str(p),
            kind,
            label=f"My {kind}",
            actor_kind="human",
            platform="macos-arm64",
            ram_gb=16,
        )
        assert asset["asset_kind"] == kind
        assert asset["origin"] == "byo"
        assert asset["content_identity"]["sha256"] == expected_sha
        assert asset["content_identity"]["bytes"] == len(raw)
        assert asset["content_identity"]["verified_bytes"] is True
        if asset["content_identity"]["blake3"] is not None:
            assert asset["content_identity"]["blake3"].startswith("1f:")
            assert len(asset["content_identity"]["blake3"]) == 67
        assert asset["resolved_driver"]["driver_id"] == expected_driver
        assert asset["asset_id"] == f"avatar:actor:you:{expected_sha[:12]}"

    # Auto-inferred asset_kind from extension.
    auto_photo = mod.import_avatar_asset("actor:you", str(tmp_path / "portrait.png"), "auto")
    assert auto_photo["asset_kind"] == "photo"

    # Remote HTTPS URL registration.
    remote = mod.import_avatar_asset(
        "actor:friend-maya",
        "https://example.com/avatars/maya.webp",
        "photo",
        label="Maya Portrait",
        actor_kind="friend",
    )
    assert remote["source"]["source_kind"] == "remote_url"
    assert remote["content_identity"]["verified_bytes"] is False
    assert remote["content_identity"]["sha256"] == hashlib.sha256(
        b"https://example.com/avatars/maya.webp"
    ).hexdigest()

    # Safety refusals: missing file, empty file, dangerous URI scheme, forbidden keys.
    with pytest.raises(FileNotFoundError):
        mod.import_avatar_asset("actor:you", str(tmp_path / "missing.png"), "photo")
    empty_file = tmp_path / "empty.png"
    empty_file.write_bytes(b"")
    with pytest.raises(ValueError, match="empty"):
        mod.import_avatar_asset("actor:you", str(empty_file), "photo")
    with pytest.raises(ValueError, match="blocked URI scheme"):
        mod.import_avatar_asset("actor:you", "javascript:alert(1)", "photo")
    with pytest.raises(ValueError, match="forbidden key"):
        mod.import_avatar_asset(
            "actor:you",
            str(tmp_path / "portrait.png"),
            "photo",
            metadata={"__proto__": {"polluted": True}},
        )


def test_describe_and_create_recipe_is_provider_agnostic_with_guided_flow():
    mod = _load_avatar_catalog()

    default_recipe = mod.build_avatar_creation_recipe(
        "actor:you",
        "Warm studio portrait with round glasses and calm lighting",
        style_ref="illustrated-character",
        generator_id=None,
        driver_id="auto",
        actor_kind="human",
        platform="macos-arm64",
        ram_gb=16,
    )
    assert default_recipe["format"] == "avatar-creation-recipe"
    assert default_recipe["generator"]["generator_id"] == "configured-default"
    assert default_recipe["generator"]["provider_agnostic"] is True
    assert default_recipe["driver"]["resolved"]["driver_id"] == "musetalk-1.5-mlx"
    assert len(default_recipe["guided_flow"]["modes"]) == 3
    assert len(default_recipe["guided_flow"]["steps"]) == 4
    assert len(default_recipe["prompt_spec"]["lip_sync_ready_guidance"]) >= 2

    # Swapping to any external or local generator works identically.
    for gen_id in ("flux", "nano-banana", "muse", "local-mlx-sdxl", "custom-3d-foundry"):
        rec = mod.build_avatar_creation_recipe(
            "actor:ai-nova",
            "Friendly stylized mentor portrait",
            generator_id=gen_id,
            driver_id="auto",
            actor_kind="ai",
        )
        assert rec["generator"]["generator_id"] == gen_id
        assert rec["generator"]["provider_agnostic"] is True
        assert len(rec["content_identity"]["sha256"]) == 64


# ---------------------------------------------------------------- 6. Actor Symmetry (Human, Friend, Coworker, AI, Raccoon)


def test_actor_symmetry_for_human_friend_coworker_ai_and_raccoon(tmp_path):
    mod = _load_avatar_catalog()
    photo = tmp_path / "face.jpg"
    photo.write_bytes(b"\xff\xd8\xff\xe0fake-jpeg-avatar")

    actors = [
        ("actor:you", "human"),
        ("actor:friend-maya", "friend"),
        ("actor:coworker-sam", "coworker"),
        ("actor:ai-nova", "ai"),
        ("actor:bandit", "raccoon"),
    ]
    key_sets = []
    drivers = []
    for actor_id, actor_kind in actors:
        asset = mod.import_avatar_asset(
            actor_id,
            str(photo),
            "photo",
            actor_kind=actor_kind,
            platform="macos-arm64",
            ram_gb=16,
        )
        recipe = mod.build_avatar_creation_recipe(
            actor_id,
            f"Portrait for {actor_id}",
            actor_kind=actor_kind,
            platform="macos-arm64",
            ram_gb=16,
        )
        assert asset["actor_kind"] == actor_kind
        assert recipe["actor_kind"] == actor_kind
        key_sets.append(set(asset.keys()))
        drivers.append((asset["resolved_driver"]["driver_id"], recipe["driver"]["resolved"]["driver_id"]))

    # Identical schema and identical driver behavior for every actor kind.
    assert all(keys == key_sets[0] for keys in key_sets)
    assert all(pair == ("musetalk-1.5-mlx", "musetalk-1.5-mlx") for pair in drivers)


# ---------------------------------------------------------------- 7. Node / Python Exact Parity


def test_node_and_python_exact_parity(tmp_path):
    mod = _load_avatar_catalog()

    # 1. Driver selection parity across Apple Silicon 16GB, 8GB photo, 8GB VRM, CUDA 24GB.
    cases = [
        ("photo", "macos-arm64", 16, None, True),
        ("photo", "macos-arm64", 8, None, True),
        ("photo", "macos-arm64", 8, "musetalk-1.5-mlx", True),
        ("vrm", "macos-arm64", 8, None, True),
        ("photo", "linux-cuda", 24, None, True),
        ("photo", "headless", 0, None, True),
    ]
    for asset_kind, platform, ram_gb, pref, local_only in cases:
        py_res = mod.select_driver(asset_kind, platform, ram_gb, pref, local_only)
        js_res = _run_node_cli(
            "select-driver",
            {
                "asset_kind": asset_kind,
                "platform": platform,
                "ram_gb": ram_gb,
                "preferred_driver_id": pref,
                "local_only": local_only,
            },
        )
        assert js_res["driver_id"] == py_res["driver_id"]
        assert js_res["selected_via"] == py_res["selected_via"]
        assert js_res["normalized_platform"] == py_res["normalized_platform"]
        assert js_res["fallback_trace"] == py_res["fallback_trace"]

    # 2. BYO import parity (local file + remote URL).
    photo = tmp_path / "parity.webp"
    photo.write_bytes(b"RIFF\x18\x00\x00\x00WEBPfake-webp-parity-payload")
    py_byo = mod.import_avatar_asset(
        "actor:parity", str(photo), "photo", label="Parity Photo", actor_kind="human", platform="macos-arm64", ram_gb=16
    )
    js_byo = _run_node_cli(
        "import",
        {
            "actor_id": "actor:parity",
            "source_path_or_url": str(photo),
            "asset_kind": "photo",
            "label": "Parity Photo",
            "actor_kind": "human",
            "platform": "macos-arm64",
            "ram_gb": 16,
        },
    )
    assert js_byo["asset_id"] == py_byo["asset_id"]
    assert js_byo["content_identity"]["sha256"] == py_byo["content_identity"]["sha256"]
    assert js_byo["content_identity"]["bytes"] == py_byo["content_identity"]["bytes"]
    assert js_byo["source"]["uri"] == py_byo["source"]["uri"]
    assert js_byo["resolved_driver"]["driver_id"] == py_byo["resolved_driver"]["driver_id"]

    # 3. Choose-preset parity.
    py_preset = mod.choose_preset_avatar(
        "actor:parity", "seed-san", actor_kind="raccoon", platform="macos-arm64", ram_gb=8
    )
    js_preset = _run_node_cli(
        "choose-preset",
        {
            "actor_id": "actor:parity",
            "preset_id": "seed-san",
            "actor_kind": "raccoon",
            "platform": "macos-arm64",
            "ram_gb": 8,
        },
    )
    assert js_preset["asset_id"] == py_preset["asset_id"]
    assert js_preset["content_identity"]["sha256"] == py_preset["content_identity"]["sha256"]
    assert js_preset["resolved_driver"]["driver_id"] == py_preset["resolved_driver"]["driver_id"] == "vrm-3d"

    # 4. Describe-and-create recipe parity.
    py_rec = mod.build_avatar_creation_recipe(
        "actor:parity",
        "Minimalist portrait with warm daylight",
        style_ref="clean-portrait-slot",
        generator_id="flux",
        driver_id="auto",
        actor_kind="human",
        platform="macos-arm64",
        ram_gb=16,
    )
    js_rec = _run_node_cli(
        "create-recipe",
        {
            "actor_id": "actor:parity",
            "description": "Minimalist portrait with warm daylight",
            "style_ref": "clean-portrait-slot",
            "generator_id": "flux",
            "driver_id": "auto",
            "actor_kind": "human",
            "platform": "macos-arm64",
            "ram_gb": 16,
        },
    )
    assert js_rec["recipe_id"] == py_rec["recipe_id"]
    assert js_rec["content_identity"]["sha256"] == py_rec["content_identity"]["sha256"]
    assert js_rec["driver"]["resolved"]["driver_id"] == py_rec["driver"]["resolved"]["driver_id"]
    assert js_rec["guided_flow"] == py_rec["guided_flow"]


# ---------------------------------------------------------------- 8. brain_tools.json & person-profile Integration


def test_brain_tools_manifest_and_person_profile_identity_attachment(tmp_path):
    manifest = json.loads(files("xdive").joinpath("brain_tools.json").read_text(encoding="utf-8"))
    row = manifest["tools"]["show-an-ai-as-a-living-face"]
    assert row["from"] == "registry"
    for required in (
        "do-work/avatar_catalog.py",
        "do-work/avatar_creator.mjs",
        "read-data/avatar-drivers.json",
    ):
        assert required in row["files"]
        assert (TOOL_DIR / required).is_file()

    # Attach portable AvatarAsset cleanly to a person-profile identity without mutating original.
    mod = _load_avatar_catalog()
    photo = tmp_path / "me.png"
    photo.write_bytes(b"\x89PNG\r\n\x1a\nme-avatar")
    asset = mod.import_avatar_asset(
        "actor:brian", str(photo), "photo", actor_kind="human", platform="macos-arm64", ram_gb=32
    )
    profile = {
        "schema_version": "2.0.0",
        "actor_id": "actor:brian",
        "actor_kind": "human",
        "identity": {
            "actor_id": "actor:brian",
            "display_name": "Brian",
            "actor_kind": "human",
        },
    }
    updated = mod.attach_avatar_to_profile_identity(profile, asset)
    assert "avatar_asset" not in profile["identity"]
    assert updated["identity"]["avatar_asset"]["asset_id"] == asset["asset_id"]
    assert updated["identity"]["avatar_asset"]["resolved_driver"]["driver_id"] == "musetalk-1.5-mlx"
