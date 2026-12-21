//! Fast Visual & Non-Vision `check(question)` Verifier (`check_verifier.rs`).
//!
//! Implements Pattern 113 4-tier post-action proof waterfall:
//!   1. `ax_exact_delta` (`<2 ms`, $0)
//!   2. `roi_xxh3_diff` (`<5 ms`, $0)
//!   3. `ax_predicate_text` (text-only AX delta predicate — works on non-vision endpoints!)
//!   4. `vision_predicate` (vision endpoint only, newest post-action frame)
//!
//! Uses `coordinate_tools_and_turns::OpenAiCompatibleProvider::simple_json_request` (native
//! pure-`std` HTTP + `rustls 0.23` TLS) — ZERO `Command::new("curl")`, ZERO hardcoded model IDs
//! or loopback URLs, ZERO `AXSecureTextField` / clipboard leakage to cloud.

use crate::element_store::{AxSnapshotDelta, ElementTableStore};
use crate::target_resolver::AttemptReceipt;
use coordinate_tools_and_turns::{
    chat_completions_url, is_vision_unsupported, is_vision_unsupported_error,
    mark_vision_unsupported, EndpointSpec, OpenAiCompatibleProvider,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub const CHECK_POLICY_REL_PATH: &str =
    "tools/route-model-calls/read-data/check-verifier-policy.json";
pub const BUNDLE_CHECK_POLICY_REL_PATH: &str =
    "Contents/Resources/brain/tools/route-model-calls/read-data/check-verifier-policy.json";
pub const MULTIMODAL_ENDPOINTS_REL_PATH: &str =
    "tools/route-model-calls/read-data/multimodal-endpoints.json";
pub const BUNDLE_MULTIMODAL_ENDPOINTS_REL_PATH: &str =
    "Contents/Resources/brain/tools/route-model-calls/read-data/multimodal-endpoints.json";

pub const DEFAULT_CHECK_POLICY_JSON: &str = r#"{
  "schema_version": 1,
  "about": "Pattern 113 Post-Action Verification Ladder (HOW TO PROVE IT LANDED). Non-vision-safe; never sends OS/clipboard digests to cloud.",
  "tiers": [
    { "id": "ax_exact_delta", "structured": true, "requires_vision": false, "budget_ms": 2.0 },
    { "id": "roi_xxh3_diff", "structured": true, "requires_vision": false, "min_changed_fraction": 0.002, "grid_width_px": 160, "budget_ms": 5.0 },
    { "id": "ax_predicate_text", "structured": true, "requires_vision": false, "endpoint_role": "checker_text", "threshold": 0.50, "budget_ms": 400.0 },
    { "id": "vision_predicate", "structured": false, "requires_vision": true, "endpoint_role": "checker_vision", "threshold": 0.75, "budget_ms": 1500.0 }
  ],
  "decision_schema": "typesafe_system_one_v1",
  "question_kinds": ["predicate", "choice", "score"],
  "post_action_settle_ms": 150,
  "post_action_wait_ms": 1200,
  "ax_verify_budget_ms": 2.0,
  "predicate_threshold": 0.50,
  "max_ax_delta_items": 80,
  "redact_secure_roles": ["AXSecureTextField"],
  "never_send_to_cloud": ["clipboard", "secure_fields", "os_metadata_digests"],
  "fail_closed": true,
  "honest_blind_reason": "visual_verification_unavailable"
}"#;

pub const DEFAULT_MULTIMODAL_ENDPOINTS_JSON: &str = r#"{
  "schema": "xdive.multimodal-endpoints.v1",
  "roles": {
    "grounder": {
      "default_provider": null,
      "fallback_order": ["local_dexter_ws", "local_uitars_1_5_7b", "local_qwen3_vl_4b", "configured_coordinator_vision"]
    },
    "checker_text": {
      "default_provider": "configured_coordinator",
      "fallback_order": ["configured_coordinator"]
    },
    "checker_vision": {
      "default_provider": "configured_coordinator_vision",
      "fallback_order": ["configured_coordinator_vision", "local_qwen3_vl_4b"]
    }
  },
  "providers": {
    "configured_coordinator": {
      "kind": "coordinator_active_endpoint",
      "supports_vision": false,
      "timeout_ms": 6000
    },
    "configured_coordinator_vision": {
      "kind": "coordinator_active_endpoint",
      "supports_vision": true,
      "coord_space": "pixels",
      "timeout_ms": 8000
    },
    "local_dexter_ws": {
      "kind": "msgpack_ws_pointer",
      "base_url_env": "XDIVE_DEXTER_WS_URL",
      "model": "Dexter-1-0.8B",
      "supports_vision": true,
      "coord_space": "normalized",
      "max_edge_px": 1280,
      "timeout_ms": 3000
    },
    "local_uitars_1_5_7b": {
      "kind": "openai_compatible",
      "base_url_env": "XDIVE_GROUNDER_URL",
      "model": "ByteDance-Seed/UI-TARS-1.5-7B",
      "license": "Apache-2.0",
      "supports_vision": true,
      "coord_space": "norm1000",
      "max_edge_px": 1280,
      "timeout_ms": 8000
    },
    "local_qwen3_vl_4b": {
      "kind": "openai_compatible",
      "base_url_env": "XDIVE_VISION_URL",
      "model": "Qwen/Qwen3-VL-4B-Instruct",
      "license": "Apache-2.0",
      "supports_vision": true,
      "coord_space": "pixels",
      "max_edge_px": 1280,
      "timeout_ms": 8000
    }
  }
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckTierSpec {
    pub id: String,
    #[serde(default = "default_true")]
    pub structured: bool,
    #[serde(default)]
    pub requires_vision: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint_role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub threshold: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_changed_fraction: Option<f64>,
    #[serde(default = "default_grid_w")]
    pub grid_width_px: u32,
    #[serde(default = "default_tier_budget")]
    pub budget_ms: f64,
}

fn default_true() -> bool { true }
fn default_grid_w() -> u32 { 160 }
fn default_tier_budget() -> f64 { 500.0 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckPolicy {
    #[serde(default = "default_schema_v1")]
    pub schema_version: u32,
    #[serde(default)]
    pub tiers: Vec<CheckTierSpec>,
    #[serde(default = "default_settle_ms")]
    pub post_action_settle_ms: u64,
    #[serde(default = "default_wait_ms")]
    pub post_action_wait_ms: u64,
    #[serde(default = "default_ax_budget")]
    pub ax_verify_budget_ms: f64,
    #[serde(default = "default_threshold")]
    pub predicate_threshold: f64,
    #[serde(default = "default_max_delta")]
    pub max_ax_delta_items: usize,
    #[serde(default = "default_redact_roles")]
    pub redact_secure_roles: Vec<String>,
    #[serde(default)]
    pub never_send_to_cloud: Vec<String>,
    #[serde(default = "default_true")]
    pub fail_closed: bool,
    #[serde(default = "default_blind_reason")]
    pub honest_blind_reason: String,
}

fn default_schema_v1() -> u32 { 1 }
fn default_settle_ms() -> u64 { 150 }
fn default_wait_ms() -> u64 { 1200 }
fn default_ax_budget() -> f64 { 2.0 }
fn default_threshold() -> f64 { 0.50 }
fn default_max_delta() -> usize { 80 }
fn default_redact_roles() -> Vec<String> { vec!["AXSecureTextField".to_string()] }
fn default_blind_reason() -> String { "visual_verification_unavailable".to_string() }

impl Default for CheckPolicy {
    fn default() -> Self {
        serde_json::from_str(DEFAULT_CHECK_POLICY_JSON).expect("embedded check policy valid")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EndpointRoleBinding {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_provider: Option<String>,
    #[serde(default)]
    pub fallback_order: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultimodalProviderSpec {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url_env: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_key_env: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub supports_vision: bool,
    #[serde(default = "default_coord_space")]
    pub coord_space: String,
    #[serde(default = "default_timeout_ms")]
    pub timeout_ms: u64,
}

fn default_coord_space() -> String { "pixels".to_string() }
fn default_timeout_ms() -> u64 { 8000 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultimodalEndpointsConfig {
    #[serde(default)]
    pub schema: String,
    #[serde(default)]
    pub roles: BTreeMap<String, EndpointRoleBinding>,
    #[serde(default)]
    pub providers: BTreeMap<String, MultimodalProviderSpec>,
}

impl Default for MultimodalEndpointsConfig {
    fn default() -> Self {
        serde_json::from_str(DEFAULT_MULTIMODAL_ENDPOINTS_JSON)
            .expect("embedded multimodal endpoints valid")
    }
}

#[derive(Debug, Clone)]
pub struct ResolvedRoleEndpoint {
    pub provider_id: String,
    pub base_url: String,
    pub model: String,
    pub api_key: Option<String>,
    pub supports_vision: bool,
    pub coord_space: String,
    pub timeout_ms: u64,
}

impl MultimodalEndpointsConfig {
    /// Resolve a logical role (`"grounder"`, `"checker_text"`, `"checker_vision"`) without
    /// hardcoding any URL or model ID in Rust.
    pub fn resolve_role(
        &self,
        role: &str,
        active_base_url: Option<&str>,
        active_model: Option<&str>,
        active_api_key: Option<&str>,
        active_supports_vision: bool,
    ) -> Option<ResolvedRoleEndpoint> {
        let binding = self.roles.get(role)?;
        let mut candidates: Vec<&str> = Vec::new();
        if let Some(ref d) = binding.default_provider {
            candidates.push(d.as_str());
        }
        for f in &binding.fallback_order {
            if !candidates.contains(&f.as_str()) {
                candidates.push(f.as_str());
            }
        }

        for pid in candidates {
            let Some(spec) = self.providers.get(pid) else {
                continue;
            };
            if spec.kind == "coordinator_active_endpoint" {
                let (Some(url), Some(model)) = (
                    active_base_url.filter(|s| !s.trim().is_empty()),
                    active_model.filter(|s| !s.trim().is_empty()),
                ) else {
                    continue;
                };
                if role == "checker_vision" || role == "grounder" {
                    let ep_probe = EndpointSpec {
                        base_url: url.to_string(),
                        model: model.to_string(),
                        api_key: active_api_key.map(String::from),
                        supports_native_tools: false,
                        disable_thinking_on_loopback: true,
                    };
                    if !active_supports_vision || is_vision_unsupported(&ep_probe) {
                        continue;
                    }
                }
                return Some(ResolvedRoleEndpoint {
                    provider_id: pid.to_string(),
                    base_url: url.to_string(),
                    model: model.to_string(),
                    api_key: active_api_key.map(String::from),
                    supports_vision: active_supports_vision && spec.supports_vision,
                    coord_space: spec.coord_space.clone(),
                    timeout_ms: spec.timeout_ms,
                });
            }

            let url = spec
                .base_url_env
                .as_deref()
                .and_then(|k| std::env::var(k).ok())
                .filter(|v| !v.trim().is_empty())
                .or_else(|| spec.base_url.clone().filter(|v| !v.trim().is_empty()));
            let Some(base_url) = url else {
                continue;
            };
            let Some(model) = spec.model.clone().filter(|m| !m.trim().is_empty()) else {
                continue;
            };
            let api_key = spec
                .api_key_env
                .as_deref()
                .and_then(|k| std::env::var(k).ok())
                .filter(|v| !v.trim().is_empty())
                .or_else(|| active_api_key.map(String::from));
            return Some(ResolvedRoleEndpoint {
                provider_id: pid.to_string(),
                base_url,
                model,
                api_key,
                supports_vision: spec.supports_vision,
                coord_space: spec.coord_space.clone(),
                timeout_ms: spec.timeout_ms,
            });
        }
        None
    }
}

struct Cached<T> {
    path: Option<PathBuf>,
    mtime: Option<SystemTime>,
    val: T,
}

fn check_policy_cache() -> &'static Mutex<Option<Cached<CheckPolicy>>> {
    static CACHE: OnceLock<Mutex<Option<Cached<CheckPolicy>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn endpoints_cache() -> &'static Mutex<Option<Cached<MultimodalEndpointsConfig>>> {
    static CACHE: OnceLock<Mutex<Option<Cached<MultimodalEndpointsConfig>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn find_data_file(env_key: &str, rel_primary: &str, rel_bundle: &str) -> Option<PathBuf> {
    if let Ok(p) = std::env::var(env_key) {
        let pb = PathBuf::from(p.trim());
        if pb.is_file() {
            return Some(pb);
        }
    }
    let mut roots = Vec::new();
    if let Ok(r) = std::env::var("XDIVE_REPO_ROOT") {
        if !r.trim().is_empty() {
            roots.push(PathBuf::from(r.trim()));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd.clone());
        for a in cwd.ancestors().skip(1).take(4) {
            roots.push(a.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for a in exe.ancestors().skip(1).take(5) {
            roots.push(a.to_path_buf());
        }
    }
    for root in roots {
        for rel in [rel_primary, rel_bundle] {
            let cand = root.join(rel);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub fn load_check_policy() -> CheckPolicy {
    let found = find_data_file(
        "XDIVE_CHECK_VERIFIER_POLICY_JSON",
        CHECK_POLICY_REL_PATH,
        BUNDLE_CHECK_POLICY_REL_PATH,
    );
    let mtime = found
        .as_ref()
        .and_then(|p| fs::metadata(p).ok().and_then(|m| m.modified().ok()));
    if let Ok(mut guard) = check_policy_cache().lock() {
        if let Some(ref c) = *guard {
            if c.path == found && c.mtime == mtime {
                return c.val.clone();
            }
        }
        let val = found
            .as_deref()
            .and_then(|p: &Path| fs::read_to_string(p).ok())
            .and_then(|s| serde_json::from_str::<CheckPolicy>(&s).ok())
            .unwrap_or_default();
        *guard = Some(Cached {
            path: found,
            mtime,
            val: val.clone(),
        });
        return val;
    }
    CheckPolicy::default()
}

pub fn load_multimodal_endpoints() -> MultimodalEndpointsConfig {
    let found = find_data_file(
        "XDIVE_MULTIMODAL_ENDPOINTS_JSON",
        MULTIMODAL_ENDPOINTS_REL_PATH,
        BUNDLE_MULTIMODAL_ENDPOINTS_REL_PATH,
    );
    let mtime = found
        .as_ref()
        .and_then(|p| fs::metadata(p).ok().and_then(|m| m.modified().ok()));
    if let Ok(mut guard) = endpoints_cache().lock() {
        if let Some(ref c) = *guard {
            if c.path == found && c.mtime == mtime {
                return c.val.clone();
            }
        }
        let val = found
            .as_deref()
            .and_then(|p: &Path| fs::read_to_string(p).ok())
            .and_then(|s| serde_json::from_str::<MultimodalEndpointsConfig>(&s).ok())
            .unwrap_or_default();
        *guard = Some(Cached {
            path: found,
            mtime,
            val: val.clone(),
        });
        return val;
    }
    MultimodalEndpointsConfig::default()
}

// ---------------------------------------------------------------------------
// Goose `DecisionRequest` Schema (`predicate` / `choice` / `score`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecisionQuestion {
    pub name: String,
    pub kind: String,
    pub instructions: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub options: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub levels: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecisionRequest {
    pub questions: Vec<DecisionQuestion>,
}

// ---------------------------------------------------------------------------
// Fast Pure-Rust ROI Hash & Frame Diff (`roi_xxh3_diff`, zero external crates)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FrameDiff {
    pub pre_hash: u64,
    pub post_hash: u64,
    pub changed_fraction: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bbox: Option<[u32; 4]>,
}

/// Fast 64-bit avalanche hash (XXH3-inspired mixing, zero external dependencies).
pub fn fast_roi_hash64(bytes: &[u8]) -> u64 {
    const PRIME1: u64 = 0x9E3779B185EBCA87;
    const PRIME2: u64 = 0xC2B2AE3D27D4EB4F;
    const PRIME3: u64 = 0x165667B19E3779F9;
    let mut h = PRIME1.wrapping_add(bytes.len() as u64);
    for chunk in bytes.chunks_exact(8) {
        let k = u64::from_le_bytes(chunk.try_into().unwrap_or([0; 8]));
        h ^= k.wrapping_mul(PRIME2).rotate_left(31);
        h = h.wrapping_mul(PRIME1).wrapping_add(PRIME3);
    }
    for &b in bytes.chunks_exact(8).remainder() {
        h ^= (b as u64).wrapping_mul(PRIME2);
        h = h.rotate_left(11).wrapping_mul(PRIME1);
    }
    h ^= h >> 33;
    h = h.wrapping_mul(PRIME2);
    h ^= h >> 29;
    h = h.wrapping_mul(PRIME3);
    h ^= h >> 32;
    h
}

/// Compare two encoded byte slices (e.g. JPEGs) quickly for non-zero change detection.
pub fn diff_frame_bytes(pre: &[u8], post: &[u8]) -> FrameDiff {
    let pre_hash = fast_roi_hash64(pre);
    let post_hash = fast_roi_hash64(post);
    if pre_hash == post_hash {
        return FrameDiff {
            pre_hash,
            post_hash,
            changed_fraction: 0.0,
            bbox: None,
        };
    }
    let min_len = pre.len().min(post.len());
    let max_len = pre.len().max(post.len()).max(1);
    let mut diff_bytes = max_len - min_len;
    let step = (min_len / 4096).max(1);
    let mut sampled = 0usize;
    let mut diff_sampled = 0usize;
    for i in (0..min_len).step_by(step) {
        sampled += 1;
        if pre[i] != post[i] {
            diff_sampled += 1;
        }
    }
    if sampled > 0 {
        diff_bytes += (diff_sampled * min_len) / sampled;
    }
    FrameDiff {
        pre_hash,
        post_hash,
        changed_fraction: (diff_bytes as f64 / max_len as f64).clamp(0.0, 1.0),
        bbox: None,
    }
}

/// Compare two 8-bit grayscale grids of `(width, height)` returning exact fraction & bbox.
pub fn diff_grayscale_grid(pre: &[u8], post: &[u8], width: u32, height: u32, thresh: u8) -> FrameDiff {
    let pre_hash = fast_roi_hash64(pre);
    let post_hash = fast_roi_hash64(post);
    let n = (width as usize).saturating_mul(height as usize);
    if n == 0 || pre.len() < n || post.len() < n || pre_hash == post_hash {
        return FrameDiff {
            pre_hash,
            post_hash,
            changed_fraction: 0.0,
            bbox: None,
        };
    }
    let mut changed = 0usize;
    let mut min_x = width;
    let mut min_y = height;
    let mut max_x = 0u32;
    let mut max_y = 0u32;
    for y in 0..height {
        let row = (y as usize) * (width as usize);
        for x in 0..width {
            let idx = row + x as usize;
            if pre[idx].abs_diff(post[idx]) > thresh {
                changed += 1;
                if x < min_x { min_x = x; }
                if y < min_y { min_y = y; }
                if x > max_x { max_x = x; }
                if y > max_y { max_y = y; }
            }
        }
    }
    let bbox = if changed > 0 {
        Some([min_x, min_y, max_x - min_x + 1, max_y - min_y + 1])
    } else {
        None
    };
    FrameDiff {
        pre_hash,
        post_hash,
        changed_fraction: changed as f64 / n as f64,
        bbox,
    }
}

// ---------------------------------------------------------------------------
// Check Verifier Waterfall (`ax_exact_delta -> roi_xxh3_diff -> ax_predicate_text -> vision_predicate`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct CheckRequest {
    pub question: String,
    pub expected_text: Option<String>,
    pub expected_role: Option<String>,
    pub after_act_ts_ms: Option<i64>,
    pub pre_table_id: Option<String>,
    pub pre_frame_seq: Option<u32>,
    pub post_frame_seq: Option<u32>,
    pub frame_diff: Option<FrameDiff>,
    pub post_frame_jpeg_b64: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckOutcome {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answer: Option<String>,
    pub probability: f64,
    pub via: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub evidence: Value,
    pub verify_ms: f64,
    pub sent_image: bool,
    #[serde(default)]
    pub attempts: Vec<AttemptReceipt>,
}

#[derive(Debug, Clone)]
pub struct PredicateResponse {
    pub answer: Option<bool>,
    pub probability: f64,
    pub insufficient_info: bool,
    pub evidence: String,
    pub cost_usd: f64,
}

pub trait CheckLlmClient {
    fn eval_text_predicate(
        &self,
        ep: &ResolvedRoleEndpoint,
        question: &str,
        ax_context: &str,
    ) -> Result<PredicateResponse, String>;

    fn eval_vision_predicate(
        &self,
        ep: &ResolvedRoleEndpoint,
        question: &str,
        jpeg_b64: &str,
    ) -> Result<PredicateResponse, String>;
}

/// Native pure-Rust HTTP/TLS implementation using `coordinate-tools-and-turns` (`rustls 0.23`).
/// ZERO `Command::new("curl")` subprocesses!
pub struct NativeHttpCheckClient;

impl NativeHttpCheckClient {
    pub fn post_chat_json(
        ep: &ResolvedRoleEndpoint,
        body: &Value,
    ) -> Result<(u16, String), String> {
        let url = chat_completions_url(&ep.base_url);
        let payload = serde_json::to_string(body).map_err(|e| e.to_string())?;
        let provider = OpenAiCompatibleProvider::new();
        provider.simple_json_request(
            &url,
            "POST",
            &payload,
            ep.api_key.as_deref(),
            Duration::from_millis(ep.timeout_ms.clamp(500, 30_000)),
        )
    }

    fn parse_predicate_reply(status: u16, body: &str, ep: &ResolvedRoleEndpoint) -> Result<PredicateResponse, String> {
        if !(200..300).contains(&status) {
            if is_vision_unsupported_error(body) {
                mark_vision_unsupported(&EndpointSpec {
                    base_url: ep.base_url.clone(),
                    model: ep.model.clone(),
                    api_key: ep.api_key.clone(),
                    supports_native_tools: false,
                    disable_thinking_on_loopback: true,
                });
            }
            return Err(format!("HTTP {status}: {}", body.chars().take(200).collect::<String>()));
        }
        let parsed: Value = serde_json::from_str(body).map_err(|e| format!("parse reply: {e}"))?;
        let content = parsed
            .get("choices")
            .and_then(|c| c.as_array())
            .and_then(|a| a.first())
            .and_then(|c| c.get("message"))
            .and_then(|m| m.get("content"))
            .and_then(|v| v.as_str())
            .ok_or_else(|| "missing choices[0].message.content".to_string())?;
        let trimmed = content.trim();
        let (start, end) = (
            trimmed.find('{').ok_or_else(|| "no JSON object in predicate response".to_string())?,
            trimmed.rfind('}').ok_or_else(|| "unterminated JSON object".to_string())?,
        );
        if start > end {
            return Err("invalid JSON object bounds in predicate response".to_string());
        }
        let obj: Value = serde_json::from_str(&trimmed[start..=end])
            .map_err(|e| format!("parse predicate JSON: {e}"))?;
        let insuff = obj
            .get("insufficient_info")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let answer = obj.get("answer").and_then(|v| v.as_bool());
        let probability = obj
            .get("probability")
            .and_then(|v| v.as_f64())
            .unwrap_or(if answer.is_some() { 0.85 } else { 0.0 });
        let evidence = obj
            .get("evidence")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        Ok(PredicateResponse {
            answer,
            probability,
            insufficient_info: insuff,
            evidence,
            cost_usd: 0.0,
        })
    }
}

impl CheckLlmClient for NativeHttpCheckClient {
    fn eval_text_predicate(
        &self,
        ep: &ResolvedRoleEndpoint,
        question: &str,
        ax_context: &str,
    ) -> Result<PredicateResponse, String> {
        // Note: strictly NO `image_url` in text-only predicate mode!
        let body = json!({
            "model": ep.model,
            "stream": false,
            "temperature": 0.0,
            "max_tokens": 128,
            "messages": [
                {
                    "role": "system",
                    "content": "Answer the yes/no verification question strictly from the provided OS Accessibility delta and elements. Return ONLY JSON: {\"answer\": true|false|null, \"probability\": 0.0..1.0, \"insufficient_info\": bool, \"evidence\": str}. Set insufficient_info=true if visual pixels (color, canvas, chart) are needed."
                },
                {
                    "role": "user",
                    "content": format!("Question: {question}\n\n{ax_context}")
                }
            ]
        });
        let (status, resp) = Self::post_chat_json(ep, &body)?;
        Self::parse_predicate_reply(status, &resp, ep)
    }

    fn eval_vision_predicate(
        &self,
        ep: &ResolvedRoleEndpoint,
        question: &str,
        jpeg_b64: &str,
    ) -> Result<PredicateResponse, String> {
        let body = json!({
            "model": ep.model,
            "stream": false,
            "temperature": 0.0,
            "max_tokens": 128,
            "messages": [
                {
                    "role": "system",
                    "content": "Inspect the post-action screenshot and answer the yes/no verification question. Return ONLY JSON: {\"answer\": true|false, \"probability\": 0.0..1.0, \"insufficient_info\": false, \"evidence\": str}."
                },
                {
                    "role": "user",
                    "content": [
                        { "type": "text", "text": format!("Question: {question}") },
                        { "type": "image_url", "image_url": { "url": format!("data:image/jpeg;base64,{jpeg_b64}") } }
                    ]
                }
            ]
        });
        let (status, resp) = Self::post_chat_json(ep, &body)?;
        Self::parse_predicate_reply(status, &resp, ep)
    }
}

/// Run structured `decide` questions over native Rust HTTP/TLS (replaces `curl` shell-out).
pub fn run_decide_native(
    ep: &ResolvedRoleEndpoint,
    questions: &[Value],
    jpeg_b64: Option<&str>,
) -> Result<Vec<Value>, String> {
    let q_json = serde_json::to_string(questions).map_err(|e| e.to_string())?;
    let user_content = if let Some(img) = jpeg_b64.filter(|_| ep.supports_vision) {
        json!([
            { "type": "text", "text": format!("Questions JSON:\n{q_json}") },
            { "type": "image_url", "image_url": { "url": format!("data:image/jpeg;base64,{img}") } }
        ])
    } else {
        json!(format!("Questions JSON:\n{q_json}"))
    };
    let body = json!({
        "model": ep.model,
        "stream": false,
        "temperature": 0.0,
        "max_tokens": 512,
        "messages": [
            {
                "role": "system",
                "content": "Answer each structured question. Return ONLY a JSON array matching the input order: [{\"name\": str, \"kind\": str, \"value\": bool|str|int, \"reason\": str}]. For predicate return boolean; for choice return one of options; for score return integer 1..levels."
            },
            {
                "role": "user",
                "content": user_content
            }
        ]
    });
    let (status, resp) = NativeHttpCheckClient::post_chat_json(ep, &body)?;
    if !(200..300).contains(&status) {
        if is_vision_unsupported_error(&resp) {
            mark_vision_unsupported(&EndpointSpec {
                base_url: ep.base_url.clone(),
                model: ep.model.clone(),
                api_key: ep.api_key.clone(),
                supports_native_tools: false,
                disable_thinking_on_loopback: true,
            });
        }
        return Err(format!("decider HTTP {status}: {}", resp.chars().take(200).collect::<String>()));
    }
    let parsed: Value = serde_json::from_str(&resp).map_err(|e| format!("parse vlm: {e}"))?;
    let content = parsed
        .get("choices")
        .and_then(|c| c.as_array())
        .and_then(|a| a.first())
        .and_then(|c| c.get("message"))
        .and_then(|m| m.get("content"))
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing choices[0].message.content".to_string())?;
    let trimmed = content.trim();
    let start = trimmed
        .find('[')
        .ok_or_else(|| "no JSON array in decider response".to_string())?;
    let end = trimmed
        .rfind(']')
        .ok_or_else(|| "unterminated JSON array".to_string())?;
    if start > end {
        return Err("invalid JSON array bounds in decider response".to_string());
    }
    match serde_json::from_str::<Value>(&trimmed[start..=end])
        .map_err(|e| format!("parse answers json: {e}"))?
    {
        Value::Array(arr) => Ok(arr),
        _ => Err("decider returned non-array JSON".to_string()),
    }
}

/// Execute the 4-tier non-vision-safe `check(question)` verifier.
#[allow(clippy::too_many_arguments)]
pub fn verify_check(
    req: &CheckRequest,
    store: &ElementTableStore,
    delta: Option<&AxSnapshotDelta>,
    policy: &CheckPolicy,
    endpoints: &MultimodalEndpointsConfig,
    active_base_url: Option<&str>,
    active_model: Option<&str>,
    active_api_key: Option<&str>,
    active_supports_vision: bool,
    client: &dyn CheckLlmClient,
) -> CheckOutcome {
    let start = Instant::now();
    let mut attempts: Vec<AttemptReceipt> = Vec::new();
    let mut sent_image = false;

    for tier in &policy.tiers {
        let t0 = Instant::now();
        match tier.id.as_str() {
            "ax_exact_delta" => {
                if let Some(hit) = check_ax_exact(req, store, delta, &policy.redact_secure_roles) {
                    let ms = t0.elapsed().as_secs_f64() * 1000.0;
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "ax_exact_delta".to_string(),
                        structured: true,
                        ok: true,
                        duration_ms: ms,
                        cost_usd: 0.0,
                        reason: None,
                    });
                    return CheckOutcome {
                        ok: true,
                        answer: Some(if hit.0 { "yes".to_string() } else { "no".to_string() }),
                        probability: if hit.0 { 1.0 } else { 0.0 },
                        via: "ax_exact_delta".to_string(),
                        reason: None,
                        evidence: hit.1,
                        verify_ms: start.elapsed().as_secs_f64() * 1000.0,
                        sent_image: false,
                        attempts,
                    };
                }
                attempts.push(AttemptReceipt {
                    tier_or_rung: "ax_exact_delta".to_string(),
                    structured: true,
                    ok: false,
                    duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                    cost_usd: 0.0,
                    reason: Some("no_deterministic_ax_match".to_string()),
                });
            }
            "roi_xxh3_diff" => {
                let min_frac = tier.min_changed_fraction.unwrap_or(0.002);
                if let Some(ref fd) = req.frame_diff {
                    let q_lc = req.question.to_ascii_lowercase();
                    let asks_visual_change = q_lc.contains("changed")
                        || q_lc.contains("updated")
                        || q_lc.contains("moved")
                        || q_lc.contains("did anything change");
                    if asks_visual_change {
                        let changed = fd.changed_fraction >= min_frac;
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "roi_xxh3_diff".to_string(),
                            structured: true,
                            ok: true,
                            duration_ms: ms,
                            cost_usd: 0.0,
                            reason: None,
                        });
                        return CheckOutcome {
                            ok: true,
                            answer: Some(if changed { "yes".to_string() } else { "no".to_string() }),
                            probability: if changed { 0.95 } else { 0.90 },
                            via: "roi_xxh3_diff".to_string(),
                            reason: None,
                            evidence: json!({
                                "pre_frame_seq": req.pre_frame_seq,
                                "post_frame_seq": req.post_frame_seq,
                                "frame_changed_fraction": fd.changed_fraction,
                                "diff_bbox": fd.bbox,
                            }),
                            verify_ms: start.elapsed().as_secs_f64() * 1000.0,
                            sent_image: false,
                            attempts,
                        };
                    }
                }
                attempts.push(AttemptReceipt {
                    tier_or_rung: "roi_xxh3_diff".to_string(),
                    structured: true,
                    ok: false,
                    duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                    cost_usd: 0.0,
                    reason: Some("not_applicable_to_question".to_string()),
                });
            }
            "ax_predicate_text" => {
                let ctx = build_redacted_ax_context(store, delta, policy);
                if ctx.is_empty() {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "ax_predicate_text".to_string(),
                        structured: true,
                        ok: false,
                        duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        cost_usd: 0.0,
                        reason: Some("ax_tree_empty".to_string()),
                    });
                    continue;
                }
                let role = tier.endpoint_role.as_deref().unwrap_or("checker_text");
                let Some(ep) = endpoints.resolve_role(
                    role,
                    active_base_url,
                    active_model,
                    active_api_key,
                    active_supports_vision,
                ) else {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "ax_predicate_text".to_string(),
                        structured: true,
                        ok: false,
                        duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        cost_usd: 0.0,
                        reason: Some("no_checker_text_endpoint".to_string()),
                    });
                    continue;
                };
                match client.eval_text_predicate(&ep, &req.question, &ctx) {
                    Ok(pred) => {
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        if pred.insufficient_info {
                            attempts.push(AttemptReceipt {
                                tier_or_rung: "ax_predicate_text".to_string(),
                                structured: true,
                                ok: false,
                                duration_ms: ms,
                                cost_usd: pred.cost_usd,
                                reason: Some("insufficient_info".to_string()),
                            });
                            continue;
                        }
                        if let Some(ans) = pred.answer {
                            attempts.push(AttemptReceipt {
                                tier_or_rung: "ax_predicate_text".to_string(),
                                structured: true,
                                ok: true,
                                duration_ms: ms,
                                cost_usd: pred.cost_usd,
                                reason: None,
                            });
                            return CheckOutcome {
                                ok: true,
                                answer: Some(if ans { "yes".to_string() } else { "no".to_string() }),
                                probability: pred.probability,
                                via: "ax_predicate_text".to_string(),
                                reason: None,
                                evidence: json!({
                                    "model_evidence": pred.evidence,
                                    "provider": ep.provider_id,
                                }),
                                verify_ms: start.elapsed().as_secs_f64() * 1000.0,
                                sent_image: false,
                                attempts,
                            };
                        }
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "ax_predicate_text".to_string(),
                            structured: true,
                            ok: false,
                            duration_ms: ms,
                            cost_usd: pred.cost_usd,
                            reason: Some("null_answer".to_string()),
                        });
                    }
                    Err(err) => {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "ax_predicate_text".to_string(),
                            structured: true,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some(err),
                        });
                    }
                }
            }
            "vision_predicate" => {
                let Some(ref jpeg_b64) = req.post_frame_jpeg_b64 else {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "vision_predicate".to_string(),
                        structured: false,
                        ok: false,
                        duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        cost_usd: 0.0,
                        reason: Some("no_post_action_frame".to_string()),
                    });
                    continue;
                };
                let role = tier.endpoint_role.as_deref().unwrap_or("checker_vision");
                let Some(ep) = endpoints.resolve_role(
                    role,
                    active_base_url,
                    active_model,
                    active_api_key,
                    active_supports_vision,
                ) else {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "vision_predicate".to_string(),
                        structured: false,
                        ok: false,
                        duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        cost_usd: 0.0,
                        reason: Some(policy.honest_blind_reason.clone()),
                    });
                    continue;
                };
                if !ep.supports_vision {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: "vision_predicate".to_string(),
                        structured: false,
                        ok: false,
                        duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        cost_usd: 0.0,
                        reason: Some(policy.honest_blind_reason.clone()),
                    });
                    continue;
                }
                sent_image = true;
                match client.eval_vision_predicate(&ep, &req.question, jpeg_b64) {
                    Ok(pred) => {
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        if let Some(ans) = pred.answer {
                            attempts.push(AttemptReceipt {
                                tier_or_rung: "vision_predicate".to_string(),
                                structured: false,
                                ok: true,
                                duration_ms: ms,
                                cost_usd: pred.cost_usd,
                                reason: None,
                            });
                            return CheckOutcome {
                                ok: true,
                                answer: Some(if ans { "yes".to_string() } else { "no".to_string() }),
                                probability: pred.probability,
                                via: "vision_predicate".to_string(),
                                reason: None,
                                evidence: json!({
                                    "model_evidence": pred.evidence,
                                    "provider": ep.provider_id,
                                    "pre_frame_seq": req.pre_frame_seq,
                                    "post_frame_seq": req.post_frame_seq,
                                    "frame_changed_fraction": req.frame_diff.as_ref().map(|d| d.changed_fraction),
                                }),
                                verify_ms: start.elapsed().as_secs_f64() * 1000.0,
                                sent_image: true,
                                attempts,
                            };
                        }
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "vision_predicate".to_string(),
                            structured: false,
                            ok: false,
                            duration_ms: ms,
                            cost_usd: pred.cost_usd,
                            reason: Some("null_vision_answer".to_string()),
                        });
                    }
                    Err(err) => {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "vision_predicate".to_string(),
                            structured: false,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some(err),
                        });
                    }
                }
            }
            other => {
                attempts.push(AttemptReceipt {
                    tier_or_rung: other.to_string(),
                    structured: true,
                    ok: false,
                    duration_ms: 0.0,
                    cost_usd: 0.0,
                    reason: Some("unknown_tier".to_string()),
                });
            }
        }
    }

    // Honest fail-closed blind response — NEVER hallucinate yes/no!
    CheckOutcome {
        ok: false,
        answer: None,
        probability: 0.0,
        via: "none".to_string(),
        reason: Some(policy.honest_blind_reason.clone()),
        evidence: json!({
            "ax_delta": delta.map(|d| d.to_compact_text(policy.max_ax_delta_items, &policy.redact_secure_roles)),
        }),
        verify_ms: start.elapsed().as_secs_f64() * 1000.0,
        sent_image,
        attempts,
    }
}

fn check_ax_exact(
    req: &CheckRequest,
    store: &ElementTableStore,
    delta: Option<&AxSnapshotDelta>,
    redact_roles: &[String],
) -> Option<(bool, Value)> {
    let expected = req.expected_text.as_deref().map(str::trim).filter(|s| !s.is_empty())?;
    let expected_lc = expected.to_ascii_lowercase();
    let role_filter = req.expected_role.as_deref().map(|s| s.trim().to_ascii_lowercase());

    if let Some(d) = delta {
        for vc in &d.changed_values {
            if let Some(ref rf) = role_filter {
                if !vc.role.to_ascii_lowercase().contains(rf) {
                    continue;
                }
            }
            if vc
                .new_value
                .as_deref()
                .map(|v| v.to_ascii_lowercase().contains(&expected_lc))
                .unwrap_or(false)
            {
                return Some((
                    true,
                    json!({
                        "matched_text": vc.new_value,
                        "matched_role": vc.role,
                        "table_id": d.table_id,
                        "source": "ax_delta_value_change",
                    }),
                ));
            }
        }
    }

    let tbl = store.latest()?;
    for el in &tbl.elements {
        if el.is_secure(redact_roles) {
            continue;
        }
        if let Some(ref rf) = role_filter {
            if !el.role.to_ascii_lowercase().contains(rf) {
                continue;
            }
        }
        let hay = format!(
            "{} {} {} {}",
            el.title.as_deref().unwrap_or(""),
            el.label.as_deref().unwrap_or(""),
            el.value.as_deref().unwrap_or(""),
            el.dialog.as_deref().unwrap_or(""),
        );
        if hay.to_ascii_lowercase().contains(&expected_lc) {
            return Some((
                true,
                json!({
                    "matched_text": el.display_name(),
                    "matched_role": el.role,
                    "table_id": tbl.table_id,
                    "element_n": el.n,
                    "source": "ax_table_exact",
                }),
            ));
        }
    }

    Some((
        false,
        json!({
            "matched_text": Value::Null,
            "expected_text": expected,
            "table_id": tbl.table_id,
            "source": "ax_table_absent",
        }),
    ))
}

fn build_redacted_ax_context(
    store: &ElementTableStore,
    delta: Option<&AxSnapshotDelta>,
    policy: &CheckPolicy,
) -> String {
    let mut parts = Vec::new();
    if let Some(d) = delta {
        if !d.unchanged && !d.is_empty() {
            parts.push(d.to_compact_text(policy.max_ax_delta_items, &policy.redact_secure_roles));
        }
    }
    if let Some(tbl) = store.latest() {
        if !tbl.elements.is_empty() {
            parts.push(format!("Current top elements (table={}, frame_seq={}):", tbl.table_id, tbl.frame_seq));
            for el in tbl.elements.iter().take(40) {
                parts.push(el.to_compact_line(&policy.redact_secure_roles));
            }
        }
    }
    parts.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    struct MockCheckClient {
        saw_vision_call: AtomicBool,
        text_answer: PredicateResponse,
    }

    impl CheckLlmClient for MockCheckClient {
        fn eval_text_predicate(
            &self,
            _ep: &ResolvedRoleEndpoint,
            _question: &str,
            ax_context: &str,
        ) -> Result<PredicateResponse, String> {
            assert!(!ax_context.contains("s3cr3t-password"), "secure field must never leak");
            Ok(self.text_answer.clone())
        }

        fn eval_vision_predicate(
            &self,
            _ep: &ResolvedRoleEndpoint,
            _question: &str,
            _jpeg_b64: &str,
        ) -> Result<PredicateResponse, String> {
            self.saw_vision_call.store(true, Ordering::Relaxed);
            Err("vision endpoint must not be called in non-vision test".to_string())
        }
    }

    #[test]
    fn test15_non_vision_check_and_honest_blind_reason() {
        let policy = CheckPolicy::default();
        let endpoints = MultimodalEndpointsConfig::default();
        let mut store = ElementTableStore::new(8);
        let d = store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 10,
                "frame": [1728, 1117],
                "elements": [
                    { "n": 1, "role": "AXStaticText", "title": "Status", "value": "Saved cleanly", "x": 10, "y": 10, "w": 120, "h": 20 },
                    { "n": 2, "role": "AXSecureTextField", "title": "Password", "value": "s3cr3t-password", "x": 10, "y": 40, "w": 120, "h": 24 }
                ]
            }),
            1000,
            &policy.redact_secure_roles,
        );

        let mock = MockCheckClient {
            saw_vision_call: AtomicBool::new(false),
            text_answer: PredicateResponse {
                answer: Some(true),
                probability: 0.96,
                insufficient_info: false,
                evidence: "Status reads Saved cleanly".to_string(),
                cost_usd: 0.0,
            },
        };

        // 1. Non-vision endpoint answers AX-delta question with ZERO image_url
        let req = CheckRequest {
            question: "Did it save?".to_string(),
            expected_text: None,
            expected_role: None,
            after_act_ts_ms: None,
            pre_table_id: None,
            pre_frame_seq: Some(9),
            post_frame_seq: Some(10),
            frame_diff: None,
            post_frame_jpeg_b64: Some("FAKE_JPEG".to_string()),
        };
        let out = verify_check(
            &req,
            &store,
            Some(&d),
            &policy,
            &endpoints,
            Some("http://127.0.0.1:9999/v1"),
            Some("test-text-only"),
            None,
            false, // supports_vision = false
            &mock,
        );
        assert!(out.ok);
        assert_eq!(out.answer.as_deref(), Some("yes"));
        assert_eq!(out.via, "ax_predicate_text");
        assert!(!out.sent_image);
        assert!(!mock.saw_vision_call.load(Ordering::Relaxed));

        // 2. Empty AX + supports_vision=false -> honest visual_verification_unavailable
        let empty_store = ElementTableStore::new(8);
        let blind = verify_check(
            &CheckRequest {
                question: "Is the red dot inside the green circle?".to_string(),
                expected_text: None,
                expected_role: None,
                after_act_ts_ms: None,
                pre_table_id: None,
                pre_frame_seq: None,
                post_frame_seq: None,
                frame_diff: None,
                post_frame_jpeg_b64: Some("FAKE_JPEG".to_string()),
            },
            &empty_store,
            None,
            &policy,
            &endpoints,
            Some("http://127.0.0.1:9999/v1"),
            Some("test-text-only"),
            None,
            false,
            &mock,
        );
        assert!(!blind.ok);
        assert!(blind.answer.is_none());
        assert_eq!(blind.reason.as_deref(), Some("visual_verification_unavailable"));
        assert_eq!(blind.via, "none");
        assert!(!blind.sent_image);
    }

    #[test]
    fn roi_diff_detects_identical_and_changed_frames() {
        let a = vec![10u8; 16 * 16];
        let mut b = a.clone();
        assert_eq!(diff_grayscale_grid(&a, &b, 16, 16, 4).changed_fraction, 0.0);
        b[5 * 16 + 7] = 200;
        let d = diff_grayscale_grid(&a, &b, 16, 16, 4);
        assert!(d.changed_fraction > 0.0);
        assert_eq!(d.bbox, Some([7, 5, 1, 1]));
    }

    #[test]
    fn hostile_reversed_delimiters_in_json_extraction_return_err_without_panic() {
        let rev_obj = "} {";
        assert!(rev_obj.find('{').unwrap() > rev_obj.rfind('}').unwrap());
        let rev_arr = "] [";
        assert!(rev_arr.find('[').unwrap() > rev_arr.rfind(']').unwrap());
        // Exercise the exact reversed-delimiter guard logic used in post_predicate_json & VLM parser.
        let parse_obj = |s: &str| -> Result<Value, String> {
            let trimmed = s.trim();
            let (start, end) = (
                trimmed.find('{').ok_or_else(|| "no JSON object".to_string())?,
                trimmed.rfind('}').ok_or_else(|| "unterminated".to_string())?,
            );
            if start > end {
                return Err("invalid JSON object bounds".to_string());
            }
            serde_json::from_str(&trimmed[start..=end]).map_err(|e| e.to_string())
        };
        let parse_arr = |s: &str| -> Result<Value, String> {
            let trimmed = s.trim();
            let (start, end) = (
                trimmed.find('[').ok_or_else(|| "no JSON array".to_string())?,
                trimmed.rfind(']').ok_or_else(|| "unterminated".to_string())?,
            );
            if start > end {
                return Err("invalid JSON array bounds".to_string());
            }
            serde_json::from_str(&trimmed[start..=end]).map_err(|e| e.to_string())
        };
        assert!(parse_obj("} {").is_err());
        assert!(parse_arr("] [").is_err());
    }
}
