//! Pure-Rust open 10-facet `ActorProfile` inheritance resolver & deterministic IANA schedule evaluator.
//!
//! Architectural guarantees:
//! - Pattern 1: Structured Error Taxonomy (`ProfileError`)
//! - Pattern 5: `ProfileConfig` with `validate()`
//! - Pattern 12: Data Integrity Guards (cycle detection in `extends`, forbidden-key & depth guards, canonical SHA-256 digest verification)
//! - Pattern 81: Enum Dissolution (open `String` facet, state, overlay, and recurrence registries)
//! - Pattern 106: Value With Provenance and Precedence (`lock > dnd > knock > open` + explicit facet provenance)

pub mod config;
pub mod error;
pub mod ffi;
pub mod resolver;
pub mod schedules;

pub use config::{AvailabilityPolicy, ProfileConfig, DEFAULT_FORBIDDEN_KEYS, FACET_NAMES};
pub use error::ProfileError;
pub use resolver::{
    assert_no_forbidden_keys, canonical_digest, deep_merge, default_profile, export_portable,
    import_portable, load_schema, load_starter_packs, resolve_cold_start_policy, resolve_profile,
    validate_actor_profile, ColdStartPolicy, FacetProvenance, LayerRef, ResolveOptions,
    ValidationResult,
};
pub use schedules::{
    default_availability_policies, default_availability_priority, evaluate_availability,
    ActiveRuleSummary, AvailabilityEvaluation,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Map, Value};
    use std::ffi::{CStr, CString};
    use std::path::PathBuf;

    fn read_data_dir() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("read-data")
    }

    fn starter_packs() -> Value {
        load_starter_packs(&read_data_dir().join("starter-packs.json")).unwrap()
    }

    fn schema_doc() -> Value {
        load_schema(&read_data_dir().join("profile-schema.json")).unwrap()
    }

    #[test]
    fn config_validation_rejects_bad_bounds() {
        let mut cfg = ProfileConfig::default();
        assert!(cfg.validate().is_ok());
        cfg.max_nesting_depth = 0;
        assert_eq!(cfg.validate().unwrap_err().code_string(), "PROFILE_INVALID_CONFIG");
        cfg.max_nesting_depth = 16;
        cfg.default_base_id = "   ".into();
        assert!(cfg.validate().is_err());
    }

    #[test]
    fn availability_priority_lock_beats_dnd_beats_knock_beats_open() {
        let schedules = vec![
            json!({"id": "r-open", "state": "open", "recurrence": "daily", "overlays": ["ov:open"]}),
            json!({"id": "r-knock", "state": "knock", "recurrence": "daily", "overlays": ["ov:knock"]}),
            json!({"id": "r-dnd", "state": "dnd", "recurrence": "daily", "overlays": ["ov:dnd"]}),
            json!({"id": "r-lock", "state": "lock", "recurrence": "daily", "overlays": ["ov:lock"]}),
        ];
        let eval = evaluate_availability(
            &schedules,
            Some("2026-12-21T15:00:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(eval.state, "lock");
        assert_eq!(eval.priority, 400);
        assert_eq!(eval.decided_by, "r-lock");
        assert!(!eval.allow_chimes);
        assert!(!eval.allow_screen_drops);
        assert_eq!(eval.default_drop_channel, "inbox");
        // Overlays ordered lowest-priority -> highest-priority
        assert_eq!(eval.active_overlays, vec!["ov:open", "ov:knock", "ov:dnd", "ov:lock"]);
    }

    #[test]
    fn availability_overnight_wrap_around_and_iana_dst() {
        // Overnight 22:00-07:00 on weekdays in America/Chicago.
        // 2026-03-08 is US Spring Forward DST transition (02:00 -> 03:00 CST->CDT).
        // Test Friday night 23:30 CST (Saturday 05:30Z) and Saturday morning 06:30 CST (Saturday 12:30Z -> anchored to Friday!).
        let schedules = vec![json!({
            "id": "overnight-workweek",
            "state": "dnd",
            "recurrence": "weekdays",
            "start": "22:00",
            "end": "07:00",
            "timezone": "America/Chicago"
        })];

        // Friday 2026-03-06 23:30 CST = 2026-03-07T05:30:00Z -> matches Friday anchor
        let fri_late = evaluate_availability(
            &schedules,
            Some("2026-03-07T05:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(fri_late.state, "dnd");

        // Saturday 2026-03-07 06:30 CST = 2026-03-07T12:30:00Z -> prev_date is Friday -> matches!
        let sat_early = evaluate_availability(
            &schedules,
            Some("2026-03-07T12:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(sat_early.state, "dnd");

        // Sunday 2026-03-08 03:30 CDT (after spring-forward DST!) = 2026-03-08T08:30:00Z -> prev_date is Saturday -> does NOT match weekdays!
        let sun_dst = evaluate_availability(
            &schedules,
            Some("2026-03-08T08:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(sun_dst.state, "open");

        // Monday 2026-03-09 22:30 CDT (UTC-5 after DST!) = 2026-03-10T03:30:00Z -> matches Monday!
        let mon_cdt = evaluate_availability(
            &schedules,
            Some("2026-03-10T03:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(mon_cdt.state, "dnd");
    }

    #[test]
    fn availability_context_predicates_and_custom_open_states() {
        let schedules = vec![json!({
            "id": "deep-focus",
            "state": "hyperfocus",
            "priority": 550,
            "when": {
                "meta.battery": {"gte": 20, "lte": 100},
                "location": {"in": ["studio", "office"]},
                "tags": {"contains": "writing"},
                "interrupt_allowed": {"exists": false}
            },
            "drop_channel": "delayed_digest"
        })];
        let ctx: Map<String, Value> = serde_json::from_value(json!({
            "meta": {"battery": 85},
            "location": "studio",
            "tags": ["writing", "research"]
        }))
        .unwrap();
        let eval = evaluate_availability(
            &schedules,
            Some("2026-12-21T10:00:00Z"),
            Some(&ctx),
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(eval.state, "hyperfocus");
        assert_eq!(eval.priority, 550);
        assert_eq!(eval.default_drop_channel, "delayed_digest");
    }

    #[test]
    fn resolver_inheritance_cycle_detection_and_provenance() {
        let packs = starter_packs();
        let schema = schema_doc();
        let cfg = ProfileConfig::default();

        // Cycle A -> B -> A must fail closed
        let cyclic_store = json!({
            "profiles": {
                "a": {"profile_id": "a", "extends": ["b"]},
                "b": {"profile_id": "b", "extends": ["a"]}
            }
        });
        let err = resolve_profile(
            &LayerRef::Id("a".into()),
            &ResolveOptions {
                overlays: &[],
                context: None,
                store: Some(&cyclic_store),
                now_dt: Some("2026-12-21T10:00:00Z"),
                starter_packs: &packs,
                schema: Some(&schema),
                include_default_base: true,
                config: &cfg,
            },
        )
        .unwrap_err();
        assert_eq!(err.code_string(), "PROFILE_INHERITANCE_CYCLE");
        assert!(err.is_fatal());

        // Valid chain + schedule auto-overlay + provenance check
        let store = json!({
            "profiles": {
                "team:eng": {
                    "profile_id": "team:eng",
                    "memory_scope": {"retention_days": 180},
                    "chimes_and_audio": {
                        "matrix": [
                            {"id": "default:error", "volume": 0.9},
                            {"id": "default:actor_joined", "$delete": true}
                        ]
                    }
                },
                "actor:brian": {
                    "profile_id": "actor:brian",
                    "extends": ["team:eng"],
                    "identity": {
                        "actor_id": "actor:brian",
                        "display_name": "Brian",
                        "actor_kind": "human",
                        "timezone": "America/Chicago"
                    }
                }
            }
        });
        let ctx: Map<String, Value> = serde_json::from_value(json!({"in_meeting": true})).unwrap();
        let resolved = resolve_profile(
            &LayerRef::Id("actor:brian".into()),
            &ResolveOptions {
                overlays: &[LayerRef::Id("overlay:work".into())],
                context: Some(&ctx),
                store: Some(&store),
                now_dt: Some("2026-12-21T16:00:00Z"),
                starter_packs: &packs,
                schema: Some(&schema),
                include_default_base: true,
                config: &cfg,
            },
        )
        .unwrap();

        assert_eq!(resolved["memory_scope"]["retention_days"], 180);
        // Meeting schedule auto-applies overlay:quiet which sets chimes_and_audio.enabled = false
        assert_eq!(resolved["chimes_and_audio"]["enabled"], false);
        assert_eq!(resolved["_resolved"]["availability"]["state"], "dnd");
        assert_eq!(resolved["_resolved"]["schedule_overlays"], json!(["overlay:quiet"]));
        // Provenance tracks exact last setter
        assert_eq!(
            resolved["_resolved"]["provenance"]["chimes_and_audio"]["source_layer"],
            "overlay:quiet"
        );
        assert_eq!(
            resolved["_resolved"]["provenance"]["memory_scope"]["source_layer"],
            "team:eng"
        );
        // Keyed list delete & merge worked
        let matrix = resolved["chimes_and_audio"]["matrix"].as_array().unwrap();
        assert!(!matrix.iter().any(|r| r["id"] == "default:actor_joined"));
        let err_row = matrix.iter().find(|r| r["id"] == "default:error").unwrap();
        assert_eq!(err_row["volume"], 0.9);
        assert_eq!(err_row["sound"], "chime:low-pulse");
    }

    #[test]
    fn forbidden_keys_rejected_fail_closed() {
        let cfg = ProfileConfig::default();
        let bad = json!({"identity": {"actor_id": "a", "display_name": "A", "__proto__": {}}});
        let res = validate_actor_profile(&bad, &cfg);
        assert!(!res.valid);
        assert!(res.errors.iter().any(|e| e.contains("__proto__")));
    }

    #[test]
    fn portable_export_import_roundtrip_and_tamper_detection() {
        let packs = starter_packs();
        let cfg = ProfileConfig::default();
        let mut prof = default_profile("actor:kora", "Kora", "ai", None, &packs, &cfg).unwrap();
        prof.as_object_mut()
            .unwrap()
            .insert("custom_open_facet".into(), json!({"vibe": "sharp"}));

        let bundle = export_portable(&prof, None, Some("2026-12-21T00:00:00Z"), &cfg).unwrap();
        assert!(bundle["digest"].as_str().unwrap().starts_with("sha256:"));
        assert_eq!(bundle["facets"]["custom_open_facet"]["vibe"], "sharp");

        let imported = import_portable(&bundle, None, Some(&packs), "merge", true, &cfg).unwrap();
        assert_eq!(imported["identity"]["actor_id"], "actor:kora");
        assert_eq!(imported["custom_open_facet"]["vibe"], "sharp");

        // Tamper with bundle -> digest mismatch
        let mut tampered = bundle.clone();
        tampered["facets"]["custom_open_facet"]["vibe"] = json!("tampered");
        let err = import_portable(&tampered, None, Some(&packs), "merge", true, &cfg).unwrap_err();
        assert_eq!(err.code_string(), "PROFILE_DIGEST_MISMATCH");
    }

    #[test]
    fn cold_start_policy_and_c_abi_roundtrip() {
        let packs = starter_packs();
        let cfg = ProfileConfig::default();
        let prof = default_profile("actor:x", "X", "human", None, &packs, &cfg).unwrap();
        let p0 = resolve_cold_start_policy(&prof, 0).unwrap();
        assert!(p0.should_dispatch);
        let p2 = resolve_cold_start_policy(&prof, 2).unwrap();
        assert!(!p2.should_dispatch);
        assert!(resolve_cold_start_policy(&prof, -1).is_err());

        // C-ABI smoke test
        let req = CString::new(
            json!({
                "schedules": [{"id": "s1", "state": "knock", "recurrence": "daily"}],
                "now_dt": "2026-12-21T12:00:00Z"
            })
            .to_string(),
        )
        .unwrap();
        let out_ptr = ffi::person_profile_eval_availability_json(req.as_ptr());
        assert!(!out_ptr.is_null());
        let out_str = unsafe { CStr::from_ptr(out_ptr) }.to_str().unwrap().to_string();
        ffi::person_profile_free_string(out_ptr);
        let parsed: Value = serde_json::from_str(&out_str).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["result"]["state"], "knock");
    }

    #[test]
    fn availability_fall_back_dst_and_24_00_and_date_datetime_bounds() {
        // US Fall Back DST: 2026-11-01 02:00 CDT -> 01:00 CST in America/Chicago.
        // 2026-11-01T06:30:00Z = 01:30 CDT (before fallback); 2026-11-01T07:30:00Z = 01:30 CST (after fallback).
        let schedules = vec![
            json!({
                "id": "late-shift",
                "state": "dnd",
                "start": "01:00",
                "end": "02:00",
                "timezone": "America/Chicago",
                "days": ["sun"],
                "start_date": "2026-11-01",
                "end_date": "2026-11-01"
            }),
            json!({
                "id": "end-of-day",
                "state": "knock",
                "start": "23:00",
                "end": "24:00",
                "timezone": "UTC"
            }),
            json!({
                "id": "bounded-event",
                "state": "lock",
                "start_at": "2026-12-21T14:00:00Z",
                "end_at": "2026-12-21T15:00:00Z"
            }),
        ];

        let before_fb = evaluate_availability(
            &schedules,
            Some("2026-11-01T06:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(before_fb.state, "dnd");

        let after_fb = evaluate_availability(
            &schedules,
            Some("2026-11-01T07:30:00Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(after_fb.state, "dnd");

        let eod = evaluate_availability(
            &schedules,
            Some("2026-12-21T23:59:59Z"),
            None,
            "open",
            None,
            None,
        )
        .unwrap();
        assert_eq!(eod.state, "knock");

        // At exact start_at -> active; at exact end_at -> exclusive (inactive)
        assert_eq!(
            evaluate_availability(&schedules, Some("2026-12-21T14:00:00Z"), None, "open", None, None)
                .unwrap()
                .state,
            "lock"
        );
        assert_eq!(
            evaluate_availability(&schedules, Some("2026-12-21T15:00:00Z"), None, "open", None, None)
                .unwrap()
                .state,
            "open"
        );
    }

    #[test]
    fn availability_rejects_unknown_timezone_and_bad_weekday() {
        let bad_tz = vec![json!({"id": "s1", "state": "dnd", "timezone": "Mars/Olympus"})];
        assert_eq!(
            evaluate_availability(&bad_tz, Some("2026-12-21T12:00:00Z"), None, "open", None, None)
                .unwrap_err()
                .code_string(),
            "SCHEDULE_UNKNOWN_TIMEZONE"
        );

        let bad_day = vec![json!({"id": "s2", "state": "dnd", "days": ["funday"]})];
        assert_eq!(
            evaluate_availability(&bad_day, Some("2026-12-21T12:00:00Z"), None, "open", None, None)
                .unwrap_err()
                .code_string(),
            "SCHEDULE_INVALID_WEEKDAY"
        );
    }

    #[test]
    fn deep_merge_replace_and_delete_and_chime_actor_event_key() {
        let base = json!({
            "spatial_chrome": {"hide_floating_overlays": false, "extra": 1},
            "chimes_and_audio": {
                "matrix": [
                    {"actor": "kora", "event": "done", "volume": 0.5}
                ]
            },
            "trigger_bindings": [
                {"id": "t1", "modality": "hotkey", "operations": [{"op": "a"}]}
            ]
        });
        let overlay = json!({
            "spatial_chrome": {"$replace": true, "hide_floating_overlays": true},
            "chimes_and_audio": {
                "matrix": [
                    {"actor": "kora", "event": "done", "volume": 0.95}
                ]
            },
            "trigger_bindings": [
                {"id": "t1", "$remove": true}
            ]
        });
        let merged = deep_merge(&base, &overlay, &[]);
        assert_eq!(merged["spatial_chrome"], json!({"hide_floating_overlays": true}));
        assert_eq!(merged["chimes_and_audio"]["matrix"][0]["volume"], 0.95);
        assert_eq!(merged["trigger_bindings"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn import_portable_replace_mode_and_invalid_mode_error() {
        let packs = starter_packs();
        let cfg = ProfileConfig::default();
        let prof = default_profile("actor:a", "Alpha", "ai", None, &packs, &cfg).unwrap();
        let bundle = export_portable(
            &prof,
            Some(&["memory_scope".to_string()]),
            Some("2026-12-21T00:00:00Z"),
            &cfg,
        )
        .unwrap();
        let target = json!({
            "identity": {"actor_id": "actor:b", "display_name": "Beta"},
            "memory_scope": {"extra_field": "should_be_replaced"}
        });
        let replaced = import_portable(&bundle, Some(&target), None, "replace", true, &cfg).unwrap();
        assert!(replaced["memory_scope"].get("extra_field").is_none());
        assert_eq!(replaced["memory_scope"]["retention_days"], 90);

        let err = import_portable(&bundle, Some(&target), None, "upsert", true, &cfg).unwrap_err();
        assert_eq!(err.code_string(), "PROFILE_UNSUPPORTED_IMPORT_MODE");
    }

    #[test]
    fn c_abi_full_surface_and_error_envelope() {
        let packs = starter_packs();
        let schema = schema_doc();

        // Resolve via C-ABI
        let req = CString::new(
            json!({
                "profile": {"identity": {"actor_id": "actor:ffi", "display_name": "FFI"}},
                "overlays": ["overlay:focus"],
                "starter_packs": packs,
                "schema": schema,
                "now_dt": "2026-12-21T12:00:00Z"
            })
            .to_string(),
        )
        .unwrap();
        let ptr = ffi::person_profile_resolve_json(req.as_ptr());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        ffi::person_profile_free_string(ptr);
        let parsed: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["result"]["chimes_and_audio"]["enabled"], false);

        // Error envelope via C-ABI (null pointer)
        let err_ptr = ffi::person_profile_validate_json(std::ptr::null());
        let err_s = unsafe { CStr::from_ptr(err_ptr) }.to_str().unwrap().to_string();
        ffi::person_profile_free_string(err_ptr);
        let err_val: Value = serde_json::from_str(&err_s).unwrap();
        assert_eq!(err_val["ok"], false);
        assert_eq!(err_val["code"], "PROFILE_JSON_ERROR");
    }

    #[test]
    fn parse_date_and_ffi_handle_hostile_multibyte_utf8_without_panic() {
        // Hostile multi-byte UTF-8 where byte index 10 falls inside a 4-byte character
        let hostile_dates = ["🔥🔥🔥-12-21", "2026-12-2🎉", "ééééééééééé"];
        for bad in hostile_dates {
            let err = schedules::parse_date(bad).unwrap_err();
            assert_eq!(err.code_string(), "SCHEDULE_INVALID_DATE");

            // Also test directly across the extern "C" FFI boundary
            let req = CString::new(
                json!({
                    "schedules": [{"id": "s-utf8", "state": "dnd", "start_date": bad}],
                    "now_dt": "2026-12-21T12:00:00Z"
                })
                .to_string(),
            )
            .unwrap();
            let ptr = ffi::person_profile_eval_availability_json(req.as_ptr());
            let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
            ffi::person_profile_free_string(ptr);
            let parsed: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(parsed["ok"], false);
            assert_eq!(parsed["code"], "SCHEDULE_INVALID_DATE");
        }
    }

    #[test]
    fn null_and_empty_fallback_parity_and_file_path_store() {
        let packs = starter_packs();
        let schema = schema_doc();
        let cfg = ProfileConfig::default();

        // Site 1 + Site 2 + file-path store:
        // inheritance.extends = null falls back to top-level extends;
        // empty profile_id & null actor_id fall back to identity.actor_id;
        // store passed as JSON file path string.
        let dir = tempfile::tempdir().unwrap();
        let store_path = dir.path().join("profiles.json");
        std::fs::write(
            &store_path,
            json!({
                "profiles": {
                    "team:parent": {
                        "profile_id": "team:parent",
                        "memory_scope": {"retention_days": 365}
                    }
                }
            })
            .to_string(),
        )
        .unwrap();

        let inline = json!({
            "profile_id": "",
            "actor_id": null,
            "extends": ["team:parent"],
            "inheritance": {"extends": null},
            "identity": {"actor_id": "actor:deep", "display_name": "Deep"}
        });
        let store_val = json!(store_path.to_str().unwrap());
        let resolved = resolve_profile(
            &LayerRef::Inline(inline),
            &ResolveOptions {
                overlays: &[],
                context: None,
                store: Some(&store_val),
                now_dt: Some("2026-12-21T12:00:00Z"),
                starter_packs: &packs,
                schema: Some(&schema),
                include_default_base: true,
                config: &cfg,
            },
        )
        .unwrap();
        assert_eq!(resolved["memory_scope"]["retention_days"], 365);
        assert!(resolved["_resolved"]["source_chain"]
            .as_array()
            .unwrap()
            .contains(&json!("actor:deep")));

        // Site 3: validate_actor_profile falls back when identity fields are null or blank
        let prof_with_nulls = json!({
            "actor_id": "actor:top",
            "display_name": "Top Name",
            "identity": {"actor_id": null, "display_name": "   "}
        });
        let vres = validate_actor_profile(&prof_with_nulls, &cfg);
        assert!(vres.valid, "unexpected validation errors: {:?}", vres.errors);

        // Site 4: export_portable falls back when identity.actor_id is null or blank
        let exported = export_portable(&prof_with_nulls, None, Some("2026-12-21T00:00:00Z"), &cfg).unwrap();
        assert_eq!(exported["source_actor_id"], "actor:top");

        // Site 5: import_portable falls back to source_actor_id when facets.identity.actor_id is blank
        let mut bundle = export_portable(
            &json!({"actor_id": "actor:from-source", "identity": {"actor_id": "", "display_name": "Blank Inner"}}),
            None,
            Some("2026-12-21T00:00:00Z"),
            &cfg,
        )
        .unwrap();
        // Verify bundle's source_actor_id was populated and import uses it when identity.actor_id is ""
        assert_eq!(bundle["source_actor_id"], "actor:from-source");
        // Verify import_portable with verify_digest=true picks up source_actor_id
        let imported = import_portable(&bundle, None, Some(&packs), "merge", true, &cfg).unwrap();
        assert_eq!(imported["actor_id"], "actor:from-source");
        // Also test explicit null identity.actor_id in bundle (with verify_digest=false)
        bundle["facets"]["identity"]["actor_id"] = Value::Null;
        let imported2 = import_portable(&bundle, None, Some(&packs), "merge", false, &cfg).unwrap();
        assert_eq!(imported2["actor_id"], "actor:from-source");
    }
}
