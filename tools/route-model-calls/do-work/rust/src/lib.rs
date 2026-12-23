//! `model-router` — Pure-Rust Open-DATA Model Routing Engine.
//!
//! Canonical Rust implementation for `tools/route-model-calls/` (non-WS modules +
//! open-DATA `TransportAdapterRegistry` hook for Items 2–4 realtime WS plug-in):
//! - `action_ladder`: V68 Gray Newfield `cli -> mcp -> app_api -> os_ax -> screen_pixel` ladder (Pattern 110 + 81)
//! - `catalog`: Live open-DATA model catalog parser/ranker/cache + `VendorRegistry` + `is_loopback`
//! - `circuit_breaker`: 3-state Circuit Breaker FSM with sliding window & permanent error bypass (Pattern 62)
//! - `instant`: Fast-path English/Spanish intent router + IANA TLD & URL safety validator
//! - `redact`: Secret Isolation Architecture + provider/URL/entropy/PII scrubbing (Pattern 71)
//! - `benchmark_registry`: One-pass action benchmark ledger & local route promotion gate
//! - `licence_gate`: Commercial-clean video model licence & zero-weight-download gate
//! - `transport`: Pluggable open-DATA `TransportAdapterRegistry` trait hook (Pattern 81)
//! - `ffi`: C-ABI JSON-in/JSON-out interface

pub mod action_ladder;
pub mod benchmark_registry;
pub mod catalog;
pub mod circuit_breaker;
pub mod errors;
pub mod ffi;
pub mod instant;
pub mod licence_gate;
pub mod redact;
pub mod transport;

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

pub use action_ladder::{
    execute_with_ladder, infer_domain, planner_ladder_hint, resolve_ladder, ExecutionAttempt,
    ExecutionOutcome, FallbackReason, InterfaceAvailability, LadderConfig, LadderPolicy,
    LadderResolution, PlannerGuidance, ResolveOptions, RungCandidate,
};
pub use benchmark_registry::{
    ActBenchmarkPolicy, ActCandidate, ActiveLocalRoute, BenchmarkSummary,
    OnePassActBenchmarkRegistry, PromotionCheckResult,
};
pub use catalog::{
    fetch_catalog_url, fetch_catalog_url_with_limits, format_utc_ymdh_m, is_loopback,
    read_catalog_cache, tested_ids, validate_vendor_name, write_catalog_cache, CatalogManager,
    CatalogParser, CatalogParserRegistry, CatalogSnapshot, ModelEntry,
    OpenAiCompatibleCatalogParser, OpenRouterCatalogParser, VendorRegistry, VendorRow,
    VercelCatalogParser, CATALOG_MAX_BYTES, CATALOG_TTL_S,
};
pub use circuit_breaker::{
    CircuitBreaker, CircuitBreakerConfig, CircuitBreakerRegistry, CircuitBreakerSnapshot,
    CircuitState,
};
pub use errors::{Result, RouterError, RouterErrorCode};
pub use instant::{
    instant_link, is_browser, link_error, match_instant, plan_instant, pointer_in_frame,
    pointer_in_frame_meta, InstantIntent, InstantMatchContext, OPEN_INVALID, OPEN_REFUSED,
};
pub use licence_gate::{
    LicenceEvalRequest, LicenceEvaluation, NoDownloadAudit, NormalizedVideoModel,
    VideoModelCatalogue, VideoModelLicenceGate,
};
pub use redact::{
    error_text, redact, redact_pii, redact_provider_text, redact_url_origins, redact_with_secrets,
    scrub_long_tokens, SecretVaultBoundary, MARK, MAX_SCAN, MIN_SECRET_LEN,
};
pub use transport::{
    TransportAdapter, TransportAdapterRegistry, TransportDescriptor, TransportHealth,
    TransportRequest, TransportResponse,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::collections::{BTreeMap, BTreeSet};
    use std::ffi::{CStr, CString};
    use std::sync::Arc;

    #[test]
    fn action_ladder_resolves_structured_before_screen_and_executes_pattern_110() {
        let cfg = LadderConfig::load_default_or_path(None).unwrap();
        let res = resolve_ladder(
            "rename 1000 files in Downloads folder",
            &ResolveOptions::default(),
            &cfg,
        );
        assert_eq!(res.domain, "filesystem");
        assert_eq!(res.selected_rung_id, "cli");
        assert!(res.structured_first);
        assert!(!res.used_fallback_to_screen);

        // If all structured rungs fail, fallback to screen_pixel with exact reasons
        let opts_fb = ResolveOptions {
            failed_rungs: vec![
                "cli".into(),
                "mcp".into(),
                "app_api".into(),
                "os_ax".into(),
            ],
            ..Default::default()
        };
        let res_fb = resolve_ladder("rename files in Downloads", &opts_fb, &cfg);
        assert_eq!(res_fb.selected_rung_id, "screen_pixel");
        assert!(res_fb.used_fallback_to_screen);
        assert_eq!(res_fb.fallback_reasons.len(), 4);

        // Pattern 110 try-in-order-until-valid execution
        let mut handlers: BTreeMap<String, Box<dyn FnMut(&str, &RungCandidate) -> std::result::Result<Value, String>>> = BTreeMap::new();
        handlers.insert(
            "cli".into(),
            Box::new(|_, _| Ok(json!({"ok": false, "error": "permission denied"}))),
        );
        handlers.insert(
            "mcp".into(),
            Box::new(|task, cand| Ok(json!({"ok": true, "via": cand.rung_id, "task": task}))),
        );
        handlers.insert(
            "screen_pixel".into(),
            Box::new(|_, _| Ok(json!({"ok": true, "via": "screen"}))),
        );

        let outcome = execute_with_ladder(
            "rename files in folder",
            handlers,
            &ResolveOptions::default(),
            &cfg,
        );
        assert!(outcome.ok);
        assert_eq!(outcome.executed_rung_id.as_deref(), Some("mcp"));
        assert!(!outcome.used_fallback_to_screen);
        assert_eq!(outcome.attempts.len(), 2);

        // Open-DATA custom rung injection (Pattern 81)
        let mut custom = serde_json::Map::new();
        custom.insert("rung_id".into(), json!("custom_ipc"));
        custom.insert("label".into(), json!("Custom IPC"));
        custom.insert("insert_at".into(), json!(0));
        let res_custom = resolve_ladder(
            "run git status",
            &ResolveOptions {
                extra_rungs: vec![custom],
                ..Default::default()
            },
            &cfg,
        );
        assert_eq!(res_custom.selected_rung_id, "custom_ipc");

        let hint = planner_ladder_hint("run git status", &ResolveOptions::default(), &cfg);
        assert!(hint.contains("Command Line / Shell"));
    }

    #[test]
    fn redact_scrubs_secrets_urls_headers_entropy_and_preserves_support_ids() {
        let mut vault = SecretVaultBoundary::new();
        vault.register_secret_values(vec!["super-secret-value-12345".into()]);
        let s = vault.redact("failed with super-secret-value-12345 on server", &[]);
        assert_eq!(s, "failed with [redacted] on server");

        let url = redact("proxy https://alice:p@ss/word\u{40}proxy.local:8443/v1 failed", &[]);
        assert_eq!(url, "proxy https://[redacted]@proxy.local:8443/v1 failed");

        let hdr = redact("Authorization: Bearer abcdef123456 and ?api_key=xyz987654321", &[]);
        assert_eq!(hdr, "Authorization: Bearer [redacted] and ?api_key=[redacted]");

        let unknown_scheme = redact("Authorization: CustomWeirdScheme topsecret99999", &[]);
        assert!(unknown_scheme.contains("[redacted]"));
        assert!(!unknown_scheme.contains("topsecret99999"));

        let tokens = redact(
            "sk-ant-1234567890abcdef xoxb-1234567890 vck_1234567890abcdef AIzaSyD1234567890abcdef1234567890abcd eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig12345",
            &[],
        );
        assert!(!tokens.contains("sk-ant"));
        assert!(!tokens.contains("xoxb-"));
        assert!(!tokens.contains("vck_"));
        assert!(!tokens.contains("AIza"));
        assert!(!tokens.contains("eyJ"));

        // Support IDs survive scrub_long_tokens, random/masked keys are scrubbed
        let prov = redact_provider_text(
            "request_id=8f1a2b3c4d5e6f70a1b2c3d4 req_abc123456789012345 gsk_ab12****************wxyz",
            &[],
        );
        assert!(prov.contains("8f1a2b3c4d5e6f70a1b2c3d4"));
        assert!(prov.contains("req_abc123456789012345"));
        assert!(!prov.contains("gsk_ab12"));

        // URL origin collapsing preserves balanced parens
        let collapsed = redact_url_origins("(see https://api.example.com:8443/v1/secret?key=1)");
        assert_eq!(collapsed, "(see https://api.example.com:8443/…)");

        // PII scrubbing
        let pii = redact_pii("contact alice@example.com ssn 123-45-6789");
        assert_eq!(pii, "contact [redacted-email] ssn [redacted-ssn]");
    }

    #[test]
    fn catalog_parsing_ranking_cache_circuit_breaker_and_loopback() {
        assert!(is_loopback(Some("localhost")));
        assert!(is_loopback(Some("127.0.0.1")));
        assert!(is_loopback(Some("[::1]")));
        assert!(is_loopback(Some("::ffff:127.0.0.1")));
        assert!(!is_loopback(Some("example.com")));

        let vendors = VendorRegistry::load_default_or_path(None).unwrap();
        assert!(vendors.catalog_vendors().contains(&"openrouter".to_string()));
        assert!(vendors.live_default().unwrap().contains("gemini-live:"));

        let body = json!({
            "data": [
                {
                    "id": "demo/vision-tools",
                    "name": "Vision Tools",
                    "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]},
                    "supported_parameters": ["tools"],
                    "context_length": 128000
                },
                {
                    "id": "demo/text-only",
                    "name": "Text Only",
                    "architecture": {"input_modalities": ["text"], "output_modalities": ["text"]},
                    "supported_parameters": [],
                    "context_length": 32000
                }
            ]
        });

        let dir = tempfile::tempdir().unwrap();
        let cb_cfg = CircuitBreakerConfig {
            window_size: 4,
            min_volume: 2,
            failure_rate_threshold: 0.5,
            open_cooldown_ms: 5_000,
            half_open_success_threshold: 1,
        };
        let mut mgr = CatalogManager::new(dir.path().to_path_buf(), cb_cfg).unwrap();
        let snap = mgr
            .load_with_fetcher("openrouter", false, 1000.0, None, || Ok(body.clone()))
            .unwrap();
        assert_eq!(snap.source, "network");
        assert_eq!(snap.models.len(), 2);
        let ranked = snap.ranked(false, false);
        assert_eq!(ranked[0].id, "demo/vision-tools");
        assert!(ranked[0].can_drive());

        // Second call within TTL hits cache
        let snap2 = mgr
            .load_with_fetcher("openrouter", false, 1010.0, None, || {
                Err(RouterError::new(
                    RouterErrorCode::AdapterInvocationFailed,
                    "should_not_fetch",
                    "should have hit cache",
                ))
            })
            .unwrap();
        assert_eq!(snap2.source, "cache");

        // Forced refresh failure falls back to stale cache & trips breaker after 2 failures
        for i in 0..2 {
            let stale = mgr
                .load_with_fetcher("openrouter", true, 2000.0 + i as f64, None, || {
                    Err(RouterError::new(
                        RouterErrorCode::AdapterInvocationFailed,
                        "net_down",
                        "connection refused",
                    ))
                })
                .unwrap();
            assert!(stale.source.starts_with("stale cache"));
        }
        // Breaker is now open; returns stale cache immediately without invoking fetcher
        let open_res = mgr
            .load_with_fetcher("openrouter", true, 2003.0, None, || {
                panic!("fetcher must not be called while circuit breaker is open")
            })
            .unwrap();
        assert!(open_res.source.contains("circuit breaker open"));
    }

    #[test]
    fn instant_router_and_open_links_parity() {
        assert_eq!(
            instant_link("example.com/docs").as_deref(),
            Some("https://example.com/docs")
        );
        assert_eq!(instant_link("Notes.app"), None);
        assert_eq!(link_error("https://example.com"), None);
        assert_eq!(link_error("javascript:alert(1)"), Some(OPEN_REFUSED));
        assert_eq!(link_error("mailto:alice@example.com?subject=Hi"), None);
        assert_eq!(link_error("mailto:alice@example.com?attach=/etc/passwd"), Some(OPEN_INVALID));

        let ctx = InstantMatchContext {
            platform: Some("macos"),
            app: Some("Google Chrome Canary"),
            ..Default::default()
        };
        assert!(is_browser(ctx.app));

        let sc = match_instant("scroll down 2", &ctx).unwrap().unwrap();
        assert_eq!(sc.kind, "scroll");
        assert_eq!(sc.dy, 240);
        assert_eq!(plan_instant(&sc, 1000, 800, None).unwrap(), vec!["scroll 500 400 0 240"]);

        // Spanish decomposed accent shortcut in browser
        let es = match_instant("ir atra\u{0301}s", &ctx).unwrap().unwrap();
        assert_eq!(es.kind, "press");
        assert_eq!(es.keys, vec!["cmd", "["]);

        // Browser-only shortcut refused outside browser
        let non_browser = InstantMatchContext {
            platform: Some("macos"),
            app: Some("Xcode"),
            ..Default::default()
        };
        assert!(match_instant("reload the page", &non_browser).unwrap().is_none());
        assert!(match_instant("undo", &non_browser).unwrap().is_some());

        // Tasky sentence goes to model
        assert!(match_instant("open the settings and turn on dark mode", &ctx).unwrap().is_none());

        // P1 regressions: unknown platform fails closed; unknown key words rejected; open_links edge cases
        let bad_plat = InstantMatchContext {
            platform: Some("amigaos"),
            ..Default::default()
        };
        assert!(match_instant("undo", &bad_plat).is_err());
        assert!(match_instant("press banana+pancake", &ctx).unwrap().is_none());
        assert_eq!(instant_link("example.com:").as_deref(), Some("https://example.com:"));
        assert_eq!(link_error("https://example.com:"), Some(OPEN_INVALID));
        assert_eq!(link_error("mailto:a\u{40}b.com?"), None);

        // pointer_in_frame_meta region & display lookup
        let meta_region = json!({ "region": [100.0, 50.0, 200.0, 100.0] });
        let displays = json!({ "1": { "origin": [0.0, 0.0], "width_pt": 1000.0, "height_pt": 500.0 } });
        assert_eq!(
            pointer_in_frame_meta(200.0, 100.0, 400, 200, &meta_region, &displays),
            Some((200, 100))
        );
        let meta_disp = json!({ "display": "1" });
        assert_eq!(
            pointer_in_frame_meta(500.0, 250.0, 1000, 500, &meta_disp, &displays),
            Some((500, 250))
        );
    }

    #[test]
    fn benchmark_registry_and_video_licence_gate() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("bench.json");
        let mut reg = OnePassActBenchmarkRegistry::new(Some(store.clone()), None).unwrap();

        let ref_err = reg
            .check_route_promotion("v61-skysurf-astra-ref")
            .unwrap_err();
        assert_eq!(ref_err.code, RouterErrorCode::MissingPublicWeights);

        let ok = reg.check_route_promotion("v53-local-baseline-act").unwrap();
        assert!(ok.admitted);
        assert!(ok.is_best_local);

        let faster = ActCandidate {
            candidate_id: "v53-fast-local".into(),
            display_name: "Fast Local".into(),
            source_step: "V53".into(),
            source_reference: "local".into(),
            latency_ms: 95.0,
            action_hz: 10.5,
            hardware_class: "apple_silicon".into(),
            weights_public: true,
            measured_locally: true,
            status: "eligible_local".into(),
            notes: String::new(),
        };
        reg.append_candidate(faster, true).unwrap();
        assert_eq!(
            reg.select_active_local_route().selected.as_deref(),
            Some("v53-fast-local")
        );

        let reloaded = OnePassActBenchmarkRegistry::new(Some(store), None).unwrap();
        assert_eq!(reloaded.digest(), reg.digest());

        // Video model licence gate
        let gate = VideoModelLicenceGate::new(None).unwrap();
        assert!(gate.assert_no_weights_downloaded().unwrap().ok);

        // Weight download blocked fail-closed
        let dl_err = gate
            .evaluate_candidate(&LicenceEvalRequest {
                model_id: "wan-2.1".into(),
                target_backend: "cuda".into(),
                jurisdiction: "US".into(),
                annual_revenue_usd: 0,
                request_weight_download: true,
                require_commercial_clear: true,
            })
            .unwrap_err();
        assert_eq!(dl_err.code, RouterErrorCode::WeightDownloadBlocked);

        // Jurisdiction exclusion (Hunyuan in EU)
        let eu_err = gate
            .evaluate_candidate(&LicenceEvalRequest {
                model_id: "hunyuan-video".into(),
                target_backend: "cuda".into(),
                jurisdiction: "EU".into(),
                annual_revenue_usd: 0,
                request_weight_download: false,
                require_commercial_clear: true,
            })
            .unwrap_err();
        assert_eq!(eu_err.code, RouterErrorCode::JurisdictionExcluded);

        // Revenue threshold exceeded (LTX-2 > $10M)
        let rev_err = gate
            .evaluate_candidate(&LicenceEvalRequest {
                model_id: "ltx-video-2x".into(),
                target_backend: "mps".into(),
                jurisdiction: "US".into(),
                annual_revenue_usd: 25_000_000,
                request_weight_download: false,
                require_commercial_clear: true,
            })
            .unwrap_err();
        assert_eq!(rev_err.code, RouterErrorCode::RevenueThresholdExceeded);

        // Clean pass for LTX-2 on mps under cap
        let ok_ltx = gate
            .evaluate_candidate(&LicenceEvalRequest {
                model_id: "ltx-video-2x".into(),
                target_backend: "mps".into(),
                jurisdiction: "US".into(),
                annual_revenue_usd: 1_000_000,
                request_weight_download: false,
                require_commercial_clear: true,
            })
            .unwrap();
        assert!(ok_ltx.eligible);
        assert!(!ok_ltx.weights_downloaded);

        // CC-BY-NC / GPL blocked via DATA policy
        let mut custom_cat = VideoModelCatalogue::default_catalogue().unwrap();
        custom_cat.models.push(json!({
            "model_id": "noncommercial-vid",
            "repo_ref": "lab/nc-vid",
            "code_licence": "MIT",
            "weights_terms": "CC-BY-NC-4.0 Research Only",
            "weights_commercial_ok": true,
            "excluded_jurisdictions": [],
            "revenue_threshold_usd": null,
            "local_accelerator_status": "cuda",
            "supported_backends": ["cuda"],
            "weights_downloaded": false,
            "recorded_at": "2026-12-21T00:00:00Z"
        }));
        let custom_gate = VideoModelLicenceGate::from_catalogue(custom_cat).unwrap();
        let nc_err = custom_gate
            .evaluate_candidate(&LicenceEvalRequest {
                model_id: "noncommercial-vid".into(),
                target_backend: "cuda".into(),
                jurisdiction: "US".into(),
                annual_revenue_usd: 0,
                request_weight_download: false,
                require_commercial_clear: true,
            })
            .unwrap_err();
        assert_eq!(nc_err.code, RouterErrorCode::UnverifiedLicence);
    }

    #[test]
    fn transport_adapter_registry_and_ffi_roundtrip() {
        struct MockWsAdapter {
            desc: TransportDescriptor,
        }
        impl TransportAdapter for MockWsAdapter {
            fn descriptor(&self) -> &TransportDescriptor {
                &self.desc
            }
            fn invoke(&self, req: &TransportRequest) -> Result<TransportResponse> {
                Ok(TransportResponse {
                    request_id: req.request_id.clone(),
                    transport_id: self.desc.transport_id.clone(),
                    status_code: 200,
                    payload: json!({"echo": req.model}),
                    latency_ms: 0.4,
                })
            }
        }

        let mut reg = TransportAdapterRegistry::new(CircuitBreakerConfig::default()).unwrap();
        reg.register(Arc::new(MockWsAdapter {
            desc: TransportDescriptor {
                transport_id: "realtime-ws-v1".into(),
                protocol: "realtime_ws".into(),
                vendor: "gemini-live".into(),
                base_url: Some("wss://example.invalid/live".into()),
                keyless: false,
                capabilities: vec!["bidi_audio".into(), "vision".into()],
                metadata: json!({}),
            },
        }))
        .unwrap();

        assert_eq!(reg.find_by_capability("bidi_audio").len(), 1);
        let resp = reg
            .invoke_guarded(
                "realtime-ws-v1",
                &TransportRequest {
                    request_id: "r1".into(),
                    model: "gemini-live-1".into(),
                    payload: json!({}),
                    stream: true,
                    timeout_ms: Some(5000),
                },
                1000,
            )
            .unwrap();
        assert_eq!(resp.status_code, 200);

        // FFI smoke
        let req = CString::new(r#"{"task":"rename 1000 files in Downloads"}"#).unwrap();
        let ptr = unsafe { ffi::model_router_resolve_ladder_json(req.as_ptr()) };
        let out = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { ffi::model_router_free_string(ptr) };
        let val: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(val["ok"], true);
        assert_eq!(val["resolution"]["selected_rung_id"], "cli");
        let _ = BTreeSet::<String>::new();
    }

    #[test]
    fn circuit_breaker_half_open_recovery_and_permanent_error_bypass() {
        let mut cb = CircuitBreaker::new(
            "openrouter",
            CircuitBreakerConfig {
                window_size: 4,
                min_volume: 2,
                failure_rate_threshold: 0.5,
                open_cooldown_ms: 1000,
                half_open_success_threshold: 2,
            },
        )
        .unwrap();

        // Permanent errors (4xx) must NEVER trip breaker
        cb.record_failure(100, true);
        cb.record_failure(200, true);
        cb.record_failure(300, true);
        assert_eq!(cb.state(300), CircuitState::Closed);

        // Two transient failures trip breaker -> Open
        cb.record_failure(400, false);
        cb.record_failure(500, false);
        assert_eq!(cb.state(600), CircuitState::Open);
        assert!(cb.allow_request(600).is_err());

        // After cooldown -> HalfOpen -> 2 successes -> Closed
        assert!(cb.allow_request(1500).is_ok());
        assert_eq!(cb.state(1500), CircuitState::HalfOpen);
        cb.record_success();
        assert_eq!(cb.state(1500), CircuitState::HalfOpen);
        cb.record_success();
        assert_eq!(cb.state(1500), CircuitState::Closed);
    }

    #[test]
    fn ffi_null_and_invalid_json_guards_and_vercel_parser() {
        let null_ptr = unsafe { ffi::model_router_redact_json(std::ptr::null()) };
        let null_out = unsafe { CStr::from_ptr(null_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::model_router_free_string(null_ptr) };
        let nv: Value = serde_json::from_str(&null_out).unwrap();
        assert_eq!(nv["ok"], false);

        // Vercel catalog parsing
        let reg = CatalogParserRegistry::default();
        let vercel_body = json!({
            "data": [
                {
                    "id": "anthropic/claude-sonnet",
                    "name": "Claude Sonnet",
                    "type": "language",
                    "tags": ["vision", "tool-use"],
                    "context_window": 200000
                },
                {
                    "id": "openai/text-embedding-3",
                    "type": "embedding"
                }
            ]
        });
        let parsed = reg.parse("vercel", &vercel_body).unwrap();
        assert_eq!(parsed.len(), 1);
        assert!(parsed[0].can_drive());
        assert_eq!(parsed[0].context, 200000);

        // P0 regressions: unknown vendor parser fails closed (no silent openai-compatible fallback)
        assert_eq!(
            reg.parse("unknown-vendor", &vercel_body).unwrap_err().code,
            RouterErrorCode::UnknownCatalogVendor
        );
        // Vendor path-traversal blocked
        assert_eq!(
            validate_vendor_name("../etc/passwd").unwrap_err().code,
            RouterErrorCode::UnknownCatalogVendor
        );

        // P0 regressions: all 11 VendorRegistry helpers + absent vs explicit null key_vendor_of
        let vr = VendorRegistry::load_default_or_path(None).unwrap();
        assert!(vr.warm("chatgpt"));
        assert!(!vr.warm("openai"));
        assert!(vr.model_optional("fake"));
        assert!(vr.keyless("openai-compatible"));
        assert!(vr.base_url_table().contains_key("openrouter"));
        assert_eq!(vr.key_vendor_of("openai").as_deref(), Some("openai"));
        assert_eq!(vr.key_vendor_of("claude").as_deref(), Some("anthropic"));
        assert_eq!(vr.key_vendor_of("ollama"), None); // explicit null in vendors.json!
        assert_eq!(vr.cli_key_env_table().get("openai").map(String::as_str), Some("OPENAI_API_KEY"));
        assert!(vr.ping_table().contains_key("openai"));
        assert_eq!(vr.app_name_table().get("demo").map(String::as_str), Some("fake"));
        assert_eq!(vr.live_modules().get("gemini-live").map(String::as_str), Some("gemini"));
        assert_eq!(vr.live_default_model().unwrap(), "gemini-live-1");
        assert_eq!(vr.planner_modules().get("openrouter").map(String::as_str), Some("openrouter"));

        // CatalogSnapshot::date + to_json
        let snap = CatalogSnapshot {
            vendor: "openrouter".into(),
            models: parsed.clone(),
            fetched_at: 1_766_275_200.0, // 2025-12-21 00:00 UTC
            source: "network".into(),
        };
        assert_eq!(snap.date(), "2025-12-21 00:00 UTC");
        let j = snap.to_json(&parsed);
        assert_eq!(j["fetched_at"], "2025-12-21 00:00 UTC");

        // P0 regression: untrusted licence_gate JSON with non-string fields never panics
        let mut bad_cat = VideoModelCatalogue::default_catalogue().unwrap();
        bad_cat.models = vec![json!({
            "model_id": 12345,
            "code_licence": "MIT",
            "weights_terms": "MIT",
            "local_accelerator_status": "cuda",
            "weights_downloaded": false,
            "recorded_at": "2026-12-21T00:00:00Z"
        })];
        assert_eq!(
            VideoModelLicenceGate::from_catalogue(bad_cat).unwrap_err().code,
            RouterErrorCode::MissingEntryField
        );

        // P1 regressions: benchmark_registry empty digest & duplicate candidate on load
        let dir = tempfile::tempdir().unwrap();
        let empty_dig = dir.path().join("empty_dig.json");
        std::fs::write(&empty_dig, r#"{"schema_version":1,"candidates":[],"digest":""}"#).unwrap();
        assert_eq!(
            OnePassActBenchmarkRegistry::new(Some(empty_dig), None).unwrap_err().code,
            RouterErrorCode::DigestMismatch
        );
        let dup_store = dir.path().join("dup.json");
        std::fs::write(
            &dup_store,
            r#"{"schema_version":1,"digest":"abc","candidates":[
                {"candidate_id":"dup1","latency_ms":100.0,"action_hz":8.0,"weights_public":true,"measured_locally":true,"status":"eligible_local"},
                {"candidate_id":"dup1","latency_ms":120.0,"action_hz":7.0,"weights_public":true,"measured_locally":true,"status":"eligible_local"}
            ]}"#,
        )
        .unwrap();
        assert_eq!(
            OnePassActBenchmarkRegistry::new(Some(dup_store), None).unwrap_err().code,
            RouterErrorCode::DuplicateCandidate
        );

        // P1 regression: invalid port in redact_url_origins -> [url]
        assert_eq!(
            redact_url_origins("see https://example.com:99999/v1"),
            "see [url]"
        );
    }

    #[test]
    fn live_loopback_http_catalog_fetch_enforces_size_cap_and_no_redirect() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::time::Duration;

        // 1. Valid 200 JSON over loopback HTTP
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let handle = std::thread::spawn(move || {
            if let Ok((mut s, _)) = listener.accept() {
                let mut req_buf = [0u8; 1024];
                let _ = s.read(&mut req_buf);
                let body = r#"{"data":[{"id":"demo/a","name":"A","architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"supported_parameters":["tools"],"context_length":64000}]}"#;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = s.write_all(resp.as_bytes());
            }
        });
        let val = fetch_catalog_url(&format!("http://127.0.0.1:{port}/models")).unwrap();
        handle.join().unwrap();
        let reg = CatalogParserRegistry::default();
        let models = reg.parse("openrouter", &val).unwrap();
        assert_eq!(models.len(), 1);
        assert!(models[0].can_drive());

        // 2. 302 Redirect refused fail-closed
        let l2 = TcpListener::bind("127.0.0.1:0").unwrap();
        let p2 = l2.local_addr().unwrap().port();
        let h2 = std::thread::spawn(move || {
            if let Ok((mut s, _)) = l2.accept() {
                let mut req_buf = [0u8; 512];
                let _ = s.read(&mut req_buf);
                let _ = s.write_all(b"HTTP/1.1 302 Found\r\nLocation: https://evil.example/\r\nConnection: close\r\n\r\n");
            }
        });
        let redir_err = fetch_catalog_url(&format!("http://127.0.0.1:{p2}/models")).unwrap_err();
        h2.join().unwrap();
        assert_eq!(redir_err.code, RouterErrorCode::CatalogParseError);

        // 3. Oversized body refused fail-closed with CatalogSizeExceeded
        let l3 = TcpListener::bind("127.0.0.1:0").unwrap();
        let p3 = l3.local_addr().unwrap().port();
        let h3 = std::thread::spawn(move || {
            if let Ok((mut s, _)) = l3.accept() {
                let mut req_buf = [0u8; 512];
                let _ = s.read(&mut req_buf);
                let big = "a".repeat(2048);
                let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", big.len(), big);
                let _ = s.write_all(resp.as_bytes());
            }
        });
        let size_err = fetch_catalog_url_with_limits(
            &format!("http://127.0.0.1:{p3}/models"),
            512,
            Duration::from_secs(5),
        )
        .unwrap_err();
        h3.join().unwrap();
        assert_eq!(size_err.code, RouterErrorCode::CatalogSizeExceeded);
    }
}
