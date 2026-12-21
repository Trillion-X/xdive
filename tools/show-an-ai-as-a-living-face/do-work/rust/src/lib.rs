//! Pure-Rust BYO Living-Face Avatar Importer, Creation Recipe Builder, Catalog Indexer,
//! and VRM/GLB Export-Format Intake Gate.
//!
//! Architectural guarantees:
//! - Pattern 1: Structured Error Taxonomy (`AvatarError`)
//! - Pattern 5: `AvatarCatalogConfig` with `validate()`
//! - Pattern 12: Data Integrity Guards (path traversal guards, size bounds, URI scheme blocklist, GLB binary header/chunk validation)
//! - Pattern 81: Enum Dissolution (open DATA driver, style, platform, extension, and generator registries)
//! - Pattern 106: Provenance & Fallback Trace on driver resolution

pub mod catalog;
pub mod config;
pub mod error;
pub mod ffi;
pub mod vrm_gate;

pub use catalog::{
    assert_no_forbidden_keys, attach_avatar_to_profile_identity, build_avatar_creation_recipe,
    canonical_json, choose_preset_avatar, hash_bytes, hash_json, import_avatar_asset, list_presets,
    load_driver_catalog, normalize_platform, select_driver, ChoosePresetOptions, ContentHash,
    CreationRecipeOptions, ImportAssetOptions,
};
pub use config::{AvatarCatalogConfig, DEFAULT_BLOCKED_URI_SCHEMES, DEFAULT_FORBIDDEN_KEYS};
pub use error::AvatarError;
pub use vrm_gate::{
    load_avatar_format_policy, AvatarExportFormatGate, GLB_CHUNK_JSON, GLB_MAGIC, GLB_VERSION_2,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::ffi::{CStr, CString};
    use std::fs;
    use std::path::PathBuf;
    use tempfile::tempdir;

    fn read_data_dir() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("read-data")
    }

    fn load_catalog() -> Value {
        let cfg = AvatarCatalogConfig::default();
        load_driver_catalog(&read_data_dir().join("avatar-drivers.json"), None, &cfg).unwrap()
    }

    fn build_glb(json_chunk: &[u8]) -> Vec<u8> {
        let padded_len = (json_chunk.len() + 3) & !3;
        let total_len = 12 + 8 + padded_len;
        let mut out = Vec::with_capacity(total_len);
        out.extend_from_slice(&GLB_MAGIC.to_le_bytes());
        out.extend_from_slice(&GLB_VERSION_2.to_le_bytes());
        out.extend_from_slice(&(total_len as u32).to_le_bytes());
        out.extend_from_slice(&(padded_len as u32).to_le_bytes());
        out.extend_from_slice(&GLB_CHUNK_JSON.to_le_bytes());
        out.extend_from_slice(json_chunk);
        while out.len() < total_len {
            out.push(b' ');
        }
        out
    }

    #[test]
    fn driver_selection_and_fallback_chain() {
        let cat = load_catalog();
        let cfg = AvatarCatalogConfig::default();

        // Apple Silicon + 16 GB + photo -> musetalk-1.5-mlx
        let sel = select_driver("photo", "apple-silicon", 16.0, None, true, &cat, None, &cfg).unwrap();
        assert_eq!(sel["driver_id"], "musetalk-1.5-mlx");
        assert_eq!(sel["normalized_platform"], "macos-arm64");
        assert_eq!(sel["selected_via"], "auto");

        // Low RAM (4 GB) -> walks preferred fallback from musetalk-1.5-mlx to procedural-svg
        let low = select_driver(
            "photo",
            "apple-silicon",
            4.0,
            Some("musetalk-1.5-mlx"),
            true,
            &cat,
            None,
            &cfg,
        )
        .unwrap();
        assert_eq!(low["driver_id"], "procedural-svg");
        assert_eq!(low["selected_via"], "fallback_chain");
        assert_eq!(low["fallback_trace"][0]["driver_id"], "musetalk-1.5-mlx");
    }

    #[test]
    fn list_presets_and_choose_preset() {
        let cat = load_catalog();
        let cfg = AvatarCatalogConfig::default();
        let styles = read_data_dir().join("styles.json");

        let all = list_presets(None, Some(&styles), &cat).unwrap();
        assert!(all.iter().any(|p| p["preset_id"] == "seed-san"));
        assert!(all.iter().any(|p| p["preset_id"] == "dimensional-studio"));
        assert!(all.iter().any(|p| p["preset_id"] == "illustrated-character"));

        let chosen = choose_preset_avatar(
            "actor:kora",
            "seed-san",
            &cat,
            &ChoosePresetOptions {
                platform: Some("apple-silicon"),
                ram_gb: Some(16.0),
                local_only: true,
                styles_path: Some(&styles),
                ..Default::default()
            },
            &cfg,
        )
        .unwrap();
        assert_eq!(chosen["asset_kind"], "vrm");
        assert_eq!(chosen["resolved_driver"]["driver_id"], "vrm-3d");
        assert!(chosen["content_identity"]["blake3"].as_str().unwrap().starts_with("1f:"));
    }

    #[test]
    fn byo_import_guards_path_traversal_size_and_schemes() {
        let cat = load_catalog();
        let dir = tempdir().unwrap();
        let img = dir.path().join("portrait.png");
        fs::write(&img, b"\x89PNG\r\n\x1a\nfake-png-bytes").unwrap();

        let mut cfg = AvatarCatalogConfig::default();
        cfg.allowed_import_roots = Some(vec![dir.path().to_path_buf()]);

        // Valid import with auto asset_kind inference
        let imported = import_avatar_asset(
            "actor:brian",
            img.to_str().unwrap(),
            "auto",
            &cat,
            &ImportAssetOptions {
                platform: Some("macos-arm64"),
                ram_gb: Some(24.0),
                local_only: true,
                ..Default::default()
            },
            &cfg,
        )
        .unwrap();
        assert_eq!(imported["asset_kind"], "photo");
        assert_eq!(imported["content_identity"]["verified_bytes"], true);
        assert!(imported["content_identity"]["blake3"].as_str().unwrap().starts_with("1f:"));

        // Path traversal rejected fail-closed
        let bad_path = format!("{}/../etc/passwd", dir.path().display());
        let err = import_avatar_asset(
            "actor:brian",
            &bad_path,
            "photo",
            &cat,
            &ImportAssetOptions::default(),
            &cfg,
        )
        .unwrap_err();
        assert_eq!(err.code_string(), "AVATAR_PATH_TRAVERSAL");

        // Blocked URI scheme rejected fail-closed
        let err2 = import_avatar_asset(
            "actor:brian",
            "javascript:alert(1)",
            "photo",
            &cat,
            &ImportAssetOptions::default(),
            &cfg,
        )
        .unwrap_err();
        assert_eq!(err2.code_string(), "AVATAR_BLOCKED_URI_SCHEME");

        // Size limit guard
        let mut small_cfg = AvatarCatalogConfig::default();
        small_cfg.max_import_bytes = 1024;
        let big = dir.path().join("big.png");
        fs::write(&big, vec![1u8; 2048]).unwrap();
        let err3 = import_avatar_asset(
            "actor:brian",
            big.to_str().unwrap(),
            "photo",
            &cat,
            &ImportAssetOptions::default(),
            &small_cfg,
        )
        .unwrap_err();
        assert_eq!(err3.code_string(), "AVATAR_ASSET_TOO_LARGE");
    }

    #[test]
    fn creation_recipe_and_attach_profile() {
        let cat = load_catalog();
        let cfg = AvatarCatalogConfig::default();
        let recipe = build_avatar_creation_recipe(
            "actor:nova",
            "Minimalist clay robot portrait with warm studio lighting",
            &cat,
            &CreationRecipeOptions {
                platform: Some("apple-silicon"),
                ram_gb: Some(32.0),
                ..Default::default()
            },
            &cfg,
        )
        .unwrap();
        assert_eq!(recipe["format"], "avatar-creation-recipe");
        assert_eq!(recipe["generator"]["generator_id"], "configured-default");
        assert_eq!(recipe["driver"]["resolved"]["driver_id"], "musetalk-1.5-mlx");

        let profile = json!({"identity": {"actor_id": "actor:nova"}});
        let attached = attach_avatar_to_profile_identity(&profile, &recipe, &cfg).unwrap();
        assert_eq!(attached["identity"]["avatar_asset"]["recipe_id"], recipe["recipe_id"]);
    }

    #[test]
    fn vrm_gate_generators_manifest_and_binary_glb() {
        let dir = tempdir().unwrap();
        let store = dir.path().join("ledger.json");
        let policy_path = read_data_dir().join("avatar-export-format-policy.json");
        let cfg = AvatarCatalogConfig::default();

        let mut gate = AvatarExportFormatGate::from_policy_file(&policy_path, Some(store.clone())).unwrap();
        // Direct VRM generator passes
        let ok = gate.check_generator_direct_intake("standard-vrm-exporter").unwrap();
        assert_eq!(ok["direct_intake_allowed"], true);
        // GLB-only generator fails closed with no_native_vrm_export
        let err = gate.check_generator_direct_intake("humanoit-character-editor").unwrap_err();
        assert_eq!(err.code_string(), "no_native_vrm_export");
        // Unknown generator fails closed
        assert_eq!(
            gate.check_generator_direct_intake("mystery-gen").unwrap_err().code_string(),
            "unknown_generator"
        );

        // Register custom generator & persist atomically
        gate.register_generator(
            &json!({
                "generator_id": "custom-vrm-maker",
                "native_export_formats": ["vrm_1_0"],
                "exports_vrm_natively": true
            }),
            true,
        )
        .unwrap();
        let reloaded = AvatarExportFormatGate::from_policy_file(&policy_path, Some(store)).unwrap();
        assert_eq!(
            reloaded.check_generator_direct_intake("custom-vrm-maker").unwrap()["intake_verdict"],
            "direct_vrm_ready"
        );

        // Valid binary VRM 1.0 GLB passes
        let manifest_v1 = json!({
            "asset": {"version": "2.0"},
            "extensionsUsed": ["VRMC_vrm"],
            "extensions": {
                "VRMC_vrm": {
                    "humanoid": {
                        "humanBones": {
                            "hips": {"node": 0},
                            "spine": {"node": 1},
                            "head": {"node": 2},
                            "leftUpperArm": {"node": 3},
                            "rightUpperArm": {"node": 4}
                        }
                    }
                }
            }
        });
        let glb_bytes = build_glb(manifest_v1.to_string().as_bytes());
        let valid_glb = gate.validate_glb_vrm_bytes(&glb_bytes, &cfg).unwrap();
        assert_eq!(valid_glb["valid"], true);
        assert_eq!(valid_glb["vrm_version"], "vrm_1_0");
        assert_eq!(valid_glb["container"], "glb_v2");

        // Bad magic bytes fail closed
        let bad_magic = b"NOTGLTF_0000000000000000";
        assert_eq!(
            gate.validate_glb_vrm_bytes(bad_magic, &cfg).unwrap_err().code_string(),
            "AVATAR_INVALID_GLB"
        );

        // VRM 0.x missing bones fails closed
        let manifest_missing = json!({
            "extensionsUsed": ["VRM"],
            "extensions": {"VRM": {"humanoid": {"humanBones": [{"bone": "hips"}]}}}
        });
        let missing_err = gate.validate_gltf_vrm_manifest(&manifest_missing).unwrap_err();
        assert_eq!(missing_err.code_string(), "missing_humanoid_bones");
    }

    #[test]
    fn c_abi_smoke_test() {
        let policy = load_avatar_format_policy(&read_data_dir().join("avatar-export-format-policy.json")).unwrap();
        let req = CString::new(
            json!({"policy": policy, "generator_id": "standard-vrm-exporter"}).to_string(),
        )
        .unwrap();
        let ptr = ffi::living_face_check_generator_json(req.as_ptr());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        ffi::living_face_free_string(ptr);
        let parsed: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["result"]["direct_intake_allowed"], true);
    }

    #[test]
    fn driver_fallback_cycle_detection_and_extra_drivers_overlay() {
        let cfg = AvatarCatalogConfig::default();
        let cat_path = read_data_dir().join("avatar-drivers.json");
        let extras = vec![
            json!({
                "id": "cycle-a",
                "local_capable": true,
                "platforms": ["linux-cuda"],
                "min_ram_gb": 128,
                "input_asset_kinds": ["photo"],
                "fallback_driver_id": "cycle-b"
            }),
            json!({
                "id": "cycle-b",
                "local_capable": true,
                "platforms": ["linux-cuda"],
                "min_ram_gb": 128,
                "input_asset_kinds": ["photo"],
                "fallback_driver_id": "cycle-a"
            }),
        ];
        let cat = load_driver_catalog(&cat_path, Some(&extras), &cfg).unwrap();
        let res = select_driver(
            "photo",
            "linux-cuda",
            8.0,
            Some("cycle-a"),
            true,
            &cat,
            None,
            &cfg,
        )
        .unwrap();
        // Cycle detected cleanly without infinite loop and falls back to auto selection
        let trace = res["fallback_trace"].as_array().unwrap();
        assert!(trace.iter().any(|t| t["skipped_reason"] == "fallback_cycle"));
        assert_eq!(res["selected_via"], "fallback_auto");
    }

    #[test]
    fn remote_url_import_and_vrm_0x_and_glb_edge_cases() {
        let cat = load_catalog();
        let cfg = AvatarCatalogConfig::default();

        // Remote URL import
        let remote = import_avatar_asset(
            "actor:cloud",
            "https://example.org/models/hero.vrm",
            "auto",
            &cat,
            &ImportAssetOptions::default(),
            &cfg,
        )
        .unwrap();
        assert_eq!(remote["asset_kind"], "vrm");
        assert_eq!(remote["source"]["source_kind"], "remote_url");
        assert_eq!(remote["content_identity"]["verified_bytes"], false);

        // VRM 0.x binary GLB passes when all 5 required humanoid bones exist
        let policy_path = read_data_dir().join("avatar-export-format-policy.json");
        let gate = AvatarExportFormatGate::from_policy_file(&policy_path, None).unwrap();
        let vrm0_manifest = json!({
            "asset": {"version": "2.0"},
            "extensionsUsed": ["VRM"],
            "extensions": {
                "VRM": {
                    "humanoid": {
                        "humanBones": [
                            {"bone": "hips", "node": 0},
                            {"bone": "spine", "node": 1},
                            {"bone": "head", "node": 2},
                            {"bone": "leftUpperArm", "node": 3},
                            {"bone": "rightUpperArm", "node": 4}
                        ]
                    }
                }
            }
        });
        let glb_v0 = build_glb(vrm0_manifest.to_string().as_bytes());
        let ok = gate.validate_glb_vrm_bytes(&glb_v0, &cfg).unwrap();
        assert_eq!(ok["vrm_version"], "vrm_0_x");
        assert_eq!(ok["bone_count"], 5);

        // Standalone .gltf JSON supported
        let gltf_ok = gate
            .validate_glb_vrm_bytes(vrm0_manifest.to_string().as_bytes(), &cfg)
            .unwrap();
        assert_eq!(gltf_ok["container"], "gltf_json");

        // Truncated GLB fails closed
        let mut trunc = glb_v0.clone();
        trunc.truncate(16);
        assert_eq!(
            gate.validate_glb_vrm_bytes(&trunc, &cfg).unwrap_err().code_string(),
            "AVATAR_INVALID_GLB"
        );

        // Forbidden key inside GLB JSON chunk fails closed
        let poisoned = json!({"extensionsUsed": ["VRMC_vrm"], "__proto__": {}});
        let glb_poison = build_glb(poisoned.to_string().as_bytes());
        assert_eq!(
            gate.validate_glb_vrm_bytes(&glb_poison, &cfg)
                .unwrap_err()
                .code_string(),
            "AVATAR_FORBIDDEN_KEY"
        );

        // File-based validation with path traversal guard
        let dir = tempdir().unwrap();
        let vrm_file = dir.path().join("avatar.vrm");
        fs::write(&vrm_file, &glb_v0).unwrap();
        let file_ok = gate.validate_glb_vrm_file(&vrm_file, &cfg).unwrap();
        assert_eq!(file_ok["valid"], true);

        let escape_path = dir.path().join("..").join("avatar.vrm");
        assert_eq!(
            gate.validate_glb_vrm_file(&escape_path, &cfg)
                .unwrap_err()
                .code_string(),
            "AVATAR_PATH_TRAVERSAL"
        );
    }

    #[test]
    fn options_defaults_enforce_local_only_true() {
        assert!(ChoosePresetOptions::default().local_only);
        assert!(ImportAssetOptions::default().local_only);
        assert!(CreationRecipeOptions::default().local_only);

        // Verify a cloud-only driver with huge priority is NOT selected when using ImportAssetOptions::default()
        let cfg = AvatarCatalogConfig::default();
        let cat_path = read_data_dir().join("avatar-drivers.json");
        let cloud_driver = json!({
            "id": "cloud-super-driver",
            "local_capable": false,
            "platforms": ["*"],
            "min_ram_gb": 0,
            "input_asset_kinds": ["photo"],
            "priority": 9999
        });
        let cat = load_driver_catalog(&cat_path, Some(&[cloud_driver]), &cfg).unwrap();
        let imported = import_avatar_asset(
            "actor:privacy",
            "https://example.org/face.png",
            "photo",
            &cat,
            &ImportAssetOptions {
                platform: Some("apple-silicon"),
                ram_gb: Some(16.0),
                ..Default::default()
            },
            &cfg,
        )
        .unwrap();
        assert_eq!(imported["resolved_driver"]["local_only"], true);
        assert_eq!(imported["resolved_driver"]["driver_id"], "musetalk-1.5-mlx");
    }
}
