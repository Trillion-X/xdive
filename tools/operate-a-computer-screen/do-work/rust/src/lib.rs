//! `screen-ops-gate` — Pure-Rust Screen Operation Safety Gates & Input Contracts.
//!
//! Canonical Rust implementation for `tools/operate-a-computer-screen/`:
//! - Fail-closed no-global-input policy gate & candidate rejection ledger (`no_global_input_gate`)
//! - Bounded fault-to-patch RL oracle loop with budget/convergence/rollback guards (`fault_to_patch`)
//! - Open-DATA N-strike & stall escalation tracker (`escalation`)
//! - Cross-platform key, mapping, event planner, V75-C ref-only AX press, V76-18c cleanup,
//!   interrupt double-Esc monitor, and front-app focus contracts (`contracts`)
//! - C-ABI JSON-in/JSON-out FFI (`ffi`)

pub mod contracts;
pub mod errors;
pub mod escalation;
pub mod fault_to_patch;
pub mod ffi;
pub mod no_global_input_gate;

/// Locate a `read-data/<filename>` file at runtime without embedding build-machine paths.
pub(crate) fn resolve_read_data_file(filename: &str) -> Option<std::path::PathBuf> {
    if let Some(manifest_dir) = std::env::var_os("CARGO_MANIFEST_DIR").map(std::path::PathBuf::from)
    {
        let p = manifest_dir
            .join("..")
            .join("..")
            .join("read-data")
            .join(filename);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            let direct = parent.join("read-data").join(filename);
            if direct.is_file() {
                return Some(direct);
            }
            let resources = parent
                .join("..")
                .join("Resources")
                .join("read-data")
                .join(filename);
            if resources.is_file() {
                return Some(resources);
            }
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        let p = cwd.join("read-data").join(filename);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

pub use contracts::{
    bring_to_front, build_cleanup_report, flags_for, is_modifier, is_windows_extended_vk,
    macos_key_code, normalize_absolute, normalize_key, parse_combo, plan_events, press_ref,
    release_all, type_refusal, windows_vk_code, AppSnapshot, AxElement, AxPressResult,
    CleanupReport, DisplayMapping, FrontAppController, HeldState, InputCommand,
    MonitorEventOutcome, OsEvent, UserInputMonitorState, ESC_KEYCODE_MACOS, ESC_KEYCODE_WINDOWS,
    OUR_TAG, SCROLL_PX_PER_LINE, TYPE_CHUNK, TYPE_GAP_MS, WINDOW_ID_FIELD,
    WINDOW_THAT_CAN_HANDLE_FIELD, WINDOW_UNDER_POINTER_FIELD,
};
pub use errors::{Result, ScreenOpsError, ScreenOpsErrorCode};
pub use escalation::{EscalationDecision, EscalationPolicy, EscalationTracker, FailedStepRecord};
pub use fault_to_patch::{
    AdoptionBoundaryCheck, FaultToPatchOracleLoop, FaultToPatchPolicy, FootprintCheck,
    PatchAttemptRequest, PatchAttemptStep, RewardWeights, RollbackReceipt, SourceProvenance,
};
pub use no_global_input_gate::{
    ActionCheckResult, CandidateHostRunResult, CandidateVerdict, NoGlobalInputGate,
    NoGlobalInputPolicy, RecordCandidateInput,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeMap;
    use std::ffi::{CStr, CString};

    #[test]
    fn no_global_input_gate_blocks_global_mechanisms_and_allows_scoped() {
        let gate = NoGlobalInputGate::new(None, None).unwrap();
        let ok = gate
            .check_action("window_scoped_ax_action", &[])
            .unwrap();
        assert!(ok.allowed);

        let sandbox_ok = gate
            .check_action(
                "virtual_display_sandbox",
                &["global_hid_keyboard".to_string()],
            )
            .unwrap();
        assert!(sandbox_ok.allowed);

        let err = gate
            .check_action(
                "window_scoped_ax_action",
                &["global_hid_keyboard".to_string()],
            )
            .unwrap_err();
        assert_eq!(err.code, ScreenOpsErrorCode::GlobalInputForbidden);
        assert_eq!(err.code_string(), "E2001");
        assert!(err.is_fatal());
        assert!(!err.is_retryable());

        let unknown_mode = gate.check_action("unlisted_mode", &[]).unwrap_err();
        assert_eq!(unknown_mode.code, ScreenOpsErrorCode::UnknownIsolationMode);
    }

    #[test]
    fn no_global_input_gate_candidates_and_atomic_persistence_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("ledger.json");
        let mut gate = NoGlobalInputGate::new(Some(store.clone()), None).unwrap();

        let err = gate.check_candidate_for_host_run("anydive").unwrap_err();
        assert_eq!(err.code, ScreenOpsErrorCode::CandidateRejectedGlobalInput);

        let ok = gate
            .check_candidate_for_host_run("window-scoped-ax-runner")
            .unwrap();
        assert!(ok.allowed);

        let recorded = gate
            .record_candidate_verdict(RecordCandidateInput {
                candidate_id: "new-global-bot".to_string(),
                repository: "example/global-bot".to_string(),
                spdx_licence: "MIT".to_string(),
                required_mechanisms: vec!["global_cursor_warp".to_string()],
                isolation_mode: "window_scoped_ax_action".to_string(),
                recorded_at: "2026-12-21T00:00:00Z".to_string(),
                rationale: "Requires cursor warp".to_string(),
                persist: true,
            })
            .unwrap();
        assert!(!recorded.host_execution_allowed);
        assert_eq!(recorded.decision, "rejected_paper_comparison_only");
        assert_eq!(recorded.isolation_mode, "paper_comparison_only");

        let digest_before = gate.digest().to_string();
        let reloaded = NoGlobalInputGate::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), digest_before);
        assert_eq!(
            reloaded.get_candidate("new-global-bot").unwrap().decision,
            "rejected_paper_comparison_only"
        );

        // Tamper test (Pattern 12) + empty digest fail-closed regression test
        let mut raw = std::fs::read_to_string(&store).unwrap();
        raw = raw.replace("rejected_paper_comparison_only", "tampered_decision");
        std::fs::write(&store, raw).unwrap();
        let tamper_err = NoGlobalInputGate::new(Some(store.clone()), None).unwrap_err();
        assert_eq!(tamper_err.code, ScreenOpsErrorCode::DigestMismatch);

        let empty_digest_store = dir.path().join("empty_digest.json");
        std::fs::write(
            &empty_digest_store,
            r#"{"schema_version":1,"revision":1,"digest":"","recorded_candidates":[]}"#,
        )
        .unwrap();
        let empty_err = NoGlobalInputGate::new(Some(empty_digest_store), None).unwrap_err();
        assert_eq!(empty_err.code, ScreenOpsErrorCode::DigestMismatch);
    }

    #[test]
    fn fault_to_patch_enforces_adoption_footprint_budget_and_rollback() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("f2p.json");
        let mut ctrl = FaultToPatchOracleLoop::new(Some(store.clone()), None).unwrap();

        let adopt_err = ctrl.verify_adoption_boundary("copy_code").unwrap_err();
        assert_eq!(adopt_err.code, ScreenOpsErrorCode::CodeAdoptionForbidden);
        assert!(ctrl.verify_adoption_boundary("implement_idea").unwrap().allowed);

        let fp_err = ctrl.verify_footprint_claim(113.0, 1638.0).unwrap_err();
        assert_eq!(fp_err.code, ScreenOpsErrorCode::UnconfirmedFootprintClaim);
        assert!(ctrl.verify_footprint_claim(f64::NAN, 100.0).is_err());
        let fp_ok = ctrl.verify_footprint_claim(100.0, 120.0).unwrap();
        assert!(fp_ok.confirmed);
        assert_eq!(fp_ok.ratio, 1.2);

        // Missing oracle verdict fails closed
        let missing_oracle = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-1".to_string(),
                fault_class: "selector_miss".to_string(),
                patch_id: "p0".to_string(),
                oracle_passed: None,
                introduced_regression: false,
                persist: false,
            })
            .unwrap_err();
        assert_eq!(missing_oracle.code, ScreenOpsErrorCode::MissingOracleVerdict);

        // Attempt 1: fail without regression
        let s1 = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-1".to_string(),
                fault_class: "selector_miss".to_string(),
                patch_id: "p1".to_string(),
                oracle_passed: Some(false),
                introduced_regression: false,
                persist: true,
            })
            .unwrap();
        assert_eq!(s1.reward, 0.0);
        assert_eq!(s1.status, "retry_or_halt");

        // Attempt 2: introduces regression -> rollback_required + status parity "retry_or_halt"
        let s2 = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-1".to_string(),
                fault_class: "timing_race".to_string(),
                patch_id: "p2".to_string(),
                oracle_passed: Some(false),
                introduced_regression: true,
                persist: true,
            })
            .unwrap();
        assert!(s2.rollback_required);
        assert_eq!(s2.rollback_to_attempt, Some(1));
        assert_eq!(s2.status, "retry_or_halt");
        assert_eq!(s2.reward, -2.1);

        let sum = ctrl.episode_summary("ep-1");
        assert!(sum.needs_rollback);
        assert_eq!(sum.last_clean_attempt, Some(1));
        assert_eq!(sum.cumulative_attempts_used, 2);
        assert_eq!(sum.remaining_budget, 1);

        // Explicit rollback restores to attempt 1, but NEVER resets cumulative_attempts_used (2 of 3 spent!)
        let rb = ctrl.rollback_regressed_tail("ep-1", true).unwrap();
        assert_eq!(rb.restored_to_attempt, 1);
        assert_eq!(rb.discarded_attempts, 1);
        assert_eq!(rb.cumulative_attempts_used, 2);
        assert_eq!(rb.remaining_budget, 1);

        // Attempt 3 (post-rollback): consumes final budget slot & passes cleanly -> converged
        let s3_clean = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-1".to_string(),
                fault_class: "timing_race".to_string(),
                patch_id: "p3b".to_string(),
                oracle_passed: Some(true),
                introduced_regression: false,
                persist: true,
            })
            .unwrap();
        assert_eq!(s3_clean.attempt, 3);
        assert_eq!(s3_clean.status, "resolved");
        assert_eq!(s3_clean.reward, 0.8);
        assert!(ctrl.episode_summary("ep-1").converged);
        assert_eq!(ctrl.episode_summary("ep-1").remaining_budget, 0);

        // Attempt 4 on ep-1 MUST fail closed with PatchAttemptBudgetExhausted (rollback never bypassed budget!)
        let bypass_err = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-1".to_string(),
                fault_class: "timing_race".to_string(),
                patch_id: "p4-bypass".to_string(),
                oracle_passed: Some(true),
                introduced_regression: false,
                persist: false,
            })
            .unwrap_err();
        assert_eq!(bypass_err.code, ScreenOpsErrorCode::PatchAttemptBudgetExhausted);

        // Reload persistence check + tamper & empty digest fail-closed checks
        let reloaded = FaultToPatchOracleLoop::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), ctrl.digest());
        assert!(reloaded.episode_summary("ep-1").converged);

        let mut tampered_f2p = std::fs::read_to_string(&store).unwrap();
        tampered_f2p = tampered_f2p.replace("p3b", "p3b-tampered");
        std::fs::write(&store, tampered_f2p).unwrap();
        let f2p_tamper_err = FaultToPatchOracleLoop::new(Some(store), None).unwrap_err();
        assert_eq!(f2p_tamper_err.code, ScreenOpsErrorCode::DigestMismatch);

        // Budget exhaustion on new episode
        for i in 1..=3 {
            ctrl.record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-budget".to_string(),
                fault_class: "focus_drift".to_string(),
                patch_id: format!("b{i}"),
                oracle_passed: Some(false),
                introduced_regression: false,
                persist: false,
            })
            .unwrap();
        }
        let budget_err = ctrl
            .record_patch_attempt(PatchAttemptRequest {
                episode_id: "ep-budget".to_string(),
                fault_class: "focus_drift".to_string(),
                patch_id: "b4".to_string(),
                oracle_passed: Some(true),
                introduced_regression: false,
                persist: false,
            })
            .unwrap_err();
        assert_eq!(
            budget_err.code,
            ScreenOpsErrorCode::PatchAttemptBudgetExhausted
        );
    }

    #[test]
    fn escalation_tracker_n_strike_stall_and_reset() {
        let pol = EscalationPolicy::load_default_or_path(None).unwrap();
        let mut tracker = EscalationTracker::new(pol).unwrap();

        let d1 = tracker.record_failure("s1", "click Save", "ax_timeout", 1600, 1000);
        assert!(!d1.escalated);
        assert_eq!(d1.strike_count, 1);
        assert!(d1.retained_failed_steps[0].verify_timed_out);

        let d2 = tracker.record_failure("s2", "click Save", "ax_timeout", 1700, 2000);
        assert!(d2.escalated);
        assert_eq!(d2.reason.as_deref(), Some("strike_limit_reached"));
        assert_eq!(d2.escalate_target.as_deref(), Some("coordinator"));
        assert!(d2.emit_overlay);
        assert_eq!(d2.overlay_label.as_deref(), Some("Needs review"));
        assert!(d2.pause_auto_clicks);

        let reset = tracker.record_verified_success(3000);
        assert!(!reset.escalated);
        assert_eq!(reset.strike_count, 0);
        assert!(!reset.pause_auto_clicks);

        let stalled = tracker.check_stall(13_500);
        assert!(stalled.escalated);
        assert_eq!(stalled.reason.as_deref(), Some("stall_timeout_exceeded"));
    }

    #[test]
    fn keys_mapping_events_ax_cleanup_interrupt_and_focus_contracts() {
        assert_eq!(normalize_key("Command", "macos").as_deref(), Some("cmd"));
        assert_eq!(normalize_key("CTRL", "macos").as_deref(), Some("control"));
        assert_eq!(normalize_key("Enter", "macos").as_deref(), Some("return"));
        assert_eq!(normalize_key("delete", "windows").as_deref(), Some("forwarddelete"));
        assert_eq!(parse_combo("cmd+shift+t", "macos"), Some(vec!["cmd".into(), "shift".into(), "t".into()]));
        assert_eq!(parse_combo("cmd++", "macos"), Some(vec!["cmd".into(), "+".into()]));
        assert_eq!(parse_combo("+", "macos"), None);
        assert_eq!(flags_for(["cmd", "shift"]), 0x0010_0000 | 0x0002_0000);
        assert_eq!(windows_vk_code("return"), Some(0x0D));
        assert_eq!(windows_vk_code("cmd"), Some(0x5B));
        assert_eq!(normalize_absolute(1919.0, 1079.0, 0, 0, 1920, 1080), (65535, 65535));

        let m = DisplayMapping {
            shot_w: 1000,
            shot_h: 500,
            origin_x: -100.0,
            origin_y: 50.0,
            width_pt: 2000.0,
            height_pt: 1000.0,
            display_id: 1,
        };
        let (gx, gy) = m.to_global(500.0, 250.0).unwrap();
        assert_eq!((gx, gy), (901.0, 551.0));
        assert_eq!(m.to_shot(gx, gy), Some((500, 250)));
        assert_eq!(m.to_shot(-500.0, 0.0), None);
        assert_eq!(m.scale_delta(10.0, 20.0), (20.0, 40.0));

        let mut held = HeldState::default();
        let click_cmd = InputCommand {
            verb: "click".to_string(),
            args: BTreeMap::from([("x".into(), json!(10)), ("y".into(), json!(20))]),
            max_type_chars: None,
        };
        let evs = plan_events(&click_cmd, Some(&m), &mut held).unwrap();
        assert_eq!(
            evs.iter().map(|e| e.kind.as_str()).collect::<Vec<_>>(),
            vec!["mouse_move", "mouse_down", "mouse_up"]
        );

        let type_cmd = InputCommand {
            verb: "type".to_string(),
            args: BTreeMap::from([("text".into(), json!("a".repeat(45)))]),
            max_type_chars: Some(50),
        };
        assert_eq!(plan_events(&type_cmd, None, &mut held).unwrap().len(), 3);

        // V75-C ref-only AXPress
        let el = AxElement {
            role: "AXButton".to_string(),
            title: "Save".to_string(),
            ref_id: Some("ax-ref-1".to_string()),
            ..AxElement {
                role: String::new(),
                title: String::new(),
                description: String::new(),
                value: String::new(),
                x: 0.0,
                y: 0.0,
                w: 0.0,
                h: 0.0,
                ref_id: None,
            }
        };
        assert_eq!(
            press_ref(&el, true, |_| true).unwrap_err().code,
            ScreenOpsErrorCode::GlobalCoordinateClickExcluded
        );
        assert!(press_ref(&el, false, |id| id == "ax-ref-1").unwrap().ok);

        // V76-18c cleanup diff
        let s_snap = AppSnapshot {
            running_apps: vec!["com.apple.Finder".into()],
            frontmost_app: Some("com.apple.Finder".into()),
        };
        let e_snap = AppSnapshot {
            running_apps: vec!["com.apple.Finder".into()],
            frontmost_app: Some("com.apple.Finder".into()),
        };
        let report = build_cleanup_report(vec![], &held, vec![], vec![], Some(&s_snap), &e_snap);
        assert!(report.is_clean());

        // Double-Esc monitor
        let mut mon = UserInputMonitorState::new("macos");
        assert_eq!(mon.handle("key_down", Some(53), true, 1.0), MonitorEventOutcome::IgnoredTagged);
        assert_eq!(mon.user_events, 0);
        assert_eq!(mon.handle("key_down", Some(53), false, 3.0), MonitorEventOutcome::UserInputRecorded);
        assert_eq!(mon.handle("key_down", Some(53), false, 3.2), MonitorEventOutcome::KillSwitchTriggered);
        assert!(mon.stopped);

        // Focus bring_to_front
        struct FakeFront {
            pid: u32,
        }
        impl FrontAppController for FakeFront {
            fn front_pid(&self) -> Option<u32> { Some(self.pid) }
            fn activate(&mut self, pid: u32) -> bool { self.pid = pid; true }
            fn open_app(&mut self, _pid: u32) -> bool { false }
        }
        let mut front = FakeFront { pid: 10 };
        assert_eq!(bring_to_front(&mut front, 10, 3, 0), Some("already"));
        assert_eq!(bring_to_front(&mut front, 20, 3, 1), Some("activate"));
    }

    #[test]
    fn ffi_json_roundtrip_smoke() {
        let req = CString::new(r#"{"isolation_mode":"window_scoped_ax_action","mechanisms":[]}"#).unwrap();
        let ptr = unsafe { ffi::screen_ops_check_no_global_input_json(req.as_ptr()) };
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { ffi::screen_ops_free_string(ptr) };
        let val: serde_json::Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(val["ok"], true);
        assert_eq!(val["result"]["allowed"], true);

        // Null pointer & invalid JSON safety
        let null_ptr = unsafe { ffi::screen_ops_check_no_global_input_json(std::ptr::null()) };
        let null_resp = unsafe { CStr::from_ptr(null_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::screen_ops_free_string(null_ptr) };
        let nv: serde_json::Value = serde_json::from_str(&null_resp).unwrap();
        assert_eq!(nv["ok"], false);

        // P0 regression: screen_ops_press_ref_json MUST fail closed with E2006 when no live AX callback is bound
        ffi::screen_ops_register_ax_press_callback(None);
        let ax_req = CString::new(
            r#"{"element":{"role":"AXButton","title":"Save","ref_id":"ax-123"},"allow_coordinate_fallback":false}"#,
        )
        .unwrap();
        let ax_ptr = unsafe { ffi::screen_ops_press_ref_json(ax_req.as_ptr()) };
        let ax_resp = unsafe { CStr::from_ptr(ax_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::screen_ops_free_string(ax_ptr) };
        let ax_val: serde_json::Value = serde_json::from_str(&ax_resp).unwrap();
        assert_eq!(ax_val["ok"], false);
        assert_eq!(ax_val["error"]["code"], "ax_backend_unavailable");
    }

    #[test]
    fn pattern_12_data_integrity_and_config_validation_guards() {
        let bad_map = DisplayMapping {
            shot_w: 0,
            shot_h: 100,
            origin_x: 0.0,
            origin_y: 0.0,
            width_pt: 100.0,
            height_pt: 100.0,
            display_id: 0,
        };
        assert!(bad_map.to_global(10.0, 10.0).is_err());

        let good_map = DisplayMapping {
            shot_w: 100,
            shot_h: 100,
            origin_x: 0.0,
            origin_y: 0.0,
            width_pt: 100.0,
            height_pt: 100.0,
            display_id: 0,
        };
        assert!(good_map.to_global(f64::NAN, 10.0).is_err());
        assert_eq!(good_map.to_shot(f64::INFINITY, 10.0), None);

        let mut bad_pol = EscalationPolicy::default_policy().unwrap();
        bad_pol.strike_limit = 0;
        assert!(bad_pol.validate().is_err());

        let mut bad_f2p = FaultToPatchPolicy::default_policy().unwrap();
        bad_f2p.max_footprint_ratio_tolerance = 0.5;
        assert!(bad_f2p.validate().is_err());
    }
}
