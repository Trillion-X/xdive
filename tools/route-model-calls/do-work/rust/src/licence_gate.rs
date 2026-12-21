//! V75-A Durable open-DATA video-model licence, weights-terms, and no-download gate.
//!
//! Full Rust parity + L101 upgrade for `do-work/video_model_licence_gate.py`:
//! - Pattern 5: `VideoModelCatalogue` loaded from `read-data/video-model-catalogue.json` + `validate()`
//! - Pattern 12: Canonical SHA-256 catalogue digest + fail-closed missing-field & no-download invariants
//! - Pattern 81: Zero closed licence/backend enums — permissive licences, blocked licence tokens
//!   (`CC-BY-NC`, `GPL`, `AGPL`, `NOASSERTION`, research-only), jurisdictions, and hardware backends
//!   are all evaluated from open DATA strings.

use crate::errors::{canonical_json_bytes, Result, RouterError, RouterErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

pub const DEFAULT_VIDEO_MODEL_CATALOGUE_JSON: &str = r#"{
  "schema_version": 1,
  "policy_id": "video-model-catalogue",
  "recorded_at": "2026-12-18T11:15:00Z",
  "allow_weight_download": false,
  "permissive_code_licences": [
    "Apache-2.0",
    "MIT"
  ],
  "blocked_licence_tokens": [
    "CC-BY-NC",
    "GPL",
    "AGPL",
    "NOASSERTION",
    "RESEARCH-ONLY",
    "NON-COMMERCIAL"
  ],
  "required_entry_fields": [
    "model_id",
    "code_licence",
    "weights_terms",
    "local_accelerator_status",
    "weights_downloaded",
    "recorded_at"
  ],
  "reason_codes": {
    "weight_download_blocked": "Policy forbids downloading video model weights automatically.",
    "unknown_model_id": "Video model identifier is not present in the durable open-DATA catalogue.",
    "missing_entry_field": "Video model record is missing required licence or hardware fields.",
    "weights_downloaded_violation": "Catalogue entry cannot claim weights_downloaded=true while downloads are forbidden.",
    "jurisdiction_excluded": "Model weights licence excludes the requested deployment jurisdiction.",
    "revenue_threshold_exceeded": "Annual revenue exceeds the model community weights licence threshold.",
    "hardware_unsupported": "Model does not declare support for the requested local hardware backend.",
    "unverified_licence": "Model code or weights licence is NOASSERTION or unverified for commercial shipping."
  },
  "models": [
    {
      "model_id": "wan-2.1",
      "repo_ref": "Wan-Video/Wan2.1",
      "code_licence": "Apache-2.0",
      "weights_terms": "Apache-2.0",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "hunyuan-video",
      "repo_ref": "tencent/HunyuanVideo",
      "code_licence": "NOASSERTION",
      "weights_terms": "Tencent Hunyuan Community License (excludes EU, UK, South Korea)",
      "weights_commercial_ok": false,
      "excluded_jurisdictions": ["EU", "UK", "KR"],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "ltx-video-2x",
      "repo_ref": "Lightricks/LTX-2",
      "code_licence": "Apache-2.0",
      "weights_terms": "LTX-2.x Community License ($10M annual revenue threshold)",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": 10000000,
      "local_accelerator_status": "mps_and_macos_documented",
      "supported_backends": ["mps", "cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "framepack",
      "repo_ref": "lllyasviel/FramePack",
      "code_licence": "Apache-2.0",
      "weights_terms": "Apache-2.0 (upstream base weights separate)",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "nvidia_cuda_only",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "open-sora",
      "repo_ref": "hpcaitech/Open-Sora",
      "code_licence": "Apache-2.0",
      "weights_terms": "Apache-2.0",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "cogvideox-5b",
      "repo_ref": "THUDM/CogVideo",
      "code_licence": "Apache-2.0",
      "weights_terms": "CogVideoX LICENSE (separate weights terms)",
      "weights_commercial_ok": false,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "wangp",
      "repo_ref": "deepbeepmeep/Wan2GP",
      "code_licence": "NOASSERTION",
      "weights_terms": "Free locally; code licence unasserted",
      "weights_commercial_ok": false,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "local_wrapper_cuda_primary",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "animatediff",
      "repo_ref": "guoyww/AnimateDiff",
      "code_licence": "Apache-2.0",
      "weights_terms": "Apache-2.0",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda", "mps"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "open-sora-plan",
      "repo_ref": "PKU-YuanGroup/Open-Sora-Plan",
      "code_licence": "MIT",
      "weights_terms": "MIT",
      "weights_commercial_ok": true,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": null,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    },
    {
      "model_id": "stability-generative-models",
      "repo_ref": "Stability-AI/generative-models",
      "code_licence": "MIT",
      "weights_terms": "Separate per-model weights licences",
      "weights_commercial_ok": false,
      "excluded_jurisdictions": [],
      "revenue_threshold_usd": 1000000,
      "local_accelerator_status": "unverified_on_unified_memory_mac",
      "supported_backends": ["cuda"],
      "weights_downloaded": false,
      "recorded_at": "2026-12-18T11:15:00Z"
    }
  ]
}"#;

fn default_blocked_licence_tokens() -> Vec<String> {
    vec![
        "CC-BY-NC".into(),
        "GPL".into(),
        "AGPL".into(),
        "NOASSERTION".into(),
        "RESEARCH-ONLY".into(),
        "NON-COMMERCIAL".into(),
    ]
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoModelCatalogue {
    pub schema_version: u32,
    pub policy_id: String,
    #[serde(default)]
    pub recorded_at: String,
    #[serde(default)]
    pub allow_weight_download: bool,
    pub permissive_code_licences: Vec<String>,
    #[serde(default = "default_blocked_licence_tokens")]
    pub blocked_licence_tokens: Vec<String>,
    pub required_entry_fields: Vec<String>,
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub models: Vec<Value>,
}

impl VideoModelCatalogue {
    pub fn default_catalogue() -> Result<Self> {
        let cat: Self = serde_json::from_str(DEFAULT_VIDEO_MODEL_CATALOGUE_JSON).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded video-model-catalogue: {e}"),
            )
        })?;
        cat.validate()?;
        Ok(cat)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read {}: {e}", p.display()),
            )
        })?;
        let cat: Self = serde_json::from_str(&raw).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "config_parse_error",
                format!("invalid JSON in {}: {e}", p.display()),
            )
        })?;
        cat.validate()?;
        Ok(cat)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = crate::resolve_read_data_file("video-model-catalogue.json") {
            return Self::from_file(&relative);
        }
        Self::default_catalogue()
    }

    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 || self.policy_id.trim().is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_catalogue_header",
                "schema_version must be >= 1 and policy_id non-empty",
            ));
        }
        if self.permissive_code_licences.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "empty_permissive_licences",
                "permissive_code_licences must not be empty",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| key.to_string())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NormalizedVideoModel {
    pub model_id: String,
    pub repo_ref: String,
    pub code_licence: String,
    pub weights_terms: String,
    pub weights_commercial_ok: bool,
    pub excluded_jurisdictions: Vec<String>,
    pub revenue_threshold_usd: Option<u64>,
    pub local_accelerator_status: String,
    pub supported_backends: Vec<String>,
    pub weights_downloaded: bool,
    pub recorded_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LicenceEvalRequest {
    pub model_id: String,
    pub target_backend: String,
    #[serde(default = "default_us")]
    pub jurisdiction: String,
    #[serde(default)]
    pub annual_revenue_usd: u64,
    #[serde(default)]
    pub request_weight_download: bool,
    #[serde(default = "default_true")]
    pub require_commercial_clear: bool,
}

fn default_us() -> String {
    "US".to_string()
}
fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LicenceEvaluation {
    pub eligible: bool,
    pub model_id: String,
    pub code_licence: String,
    pub weights_terms: String,
    pub target_backend: String,
    pub weights_downloaded: bool,
    pub catalogue_digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NoDownloadAudit {
    pub ok: bool,
    pub model_count: usize,
    pub weights_downloaded_count: usize,
    pub catalogue_digest: String,
}

#[derive(Debug, Clone)]
pub struct VideoModelLicenceGate {
    catalogue: VideoModelCatalogue,
    permissive: BTreeSet<String>,
    blocked_tokens_upper: Vec<String>,
    by_id: BTreeMap<String, NormalizedVideoModel>,
    by_backend: BTreeMap<String, Vec<String>>,
    catalogue_digest: String,
}

impl VideoModelLicenceGate {
    pub fn new(catalogue_path: Option<&Path>) -> Result<Self> {
        let cat = VideoModelCatalogue::load_default_or_path(catalogue_path)?;
        Self::from_catalogue(cat)
    }

    pub fn from_catalogue(catalogue: VideoModelCatalogue) -> Result<Self> {
        catalogue.validate()?;
        let permissive: BTreeSet<String> = catalogue
            .permissive_code_licences
            .iter()
            .map(|s| s.trim().to_string())
            .collect();
        let blocked_tokens_upper: Vec<String> = catalogue
            .blocked_licence_tokens
            .iter()
            .map(|s| s.trim().to_uppercase())
            .filter(|s| !s.is_empty())
            .collect();

        let mut by_id = BTreeMap::new();
        let mut by_backend: BTreeMap<String, Vec<String>> = BTreeMap::new();

        for entry in &catalogue.models {
            let obj = entry.as_object().ok_or_else(|| {
                RouterError::new(
                    RouterErrorCode::MissingEntryField,
                    "missing_entry_field",
                    catalogue.reason("missing_entry_field"),
                )
            })?;
            for req in &catalogue.required_entry_fields {
                let val = obj.get(req);
                let missing = match val {
                    None | Some(Value::Null) => true,
                    Some(Value::String(s)) => s.trim().is_empty(),
                    _ => false,
                };
                if missing {
                    return Err(RouterError::new(
                        RouterErrorCode::MissingEntryField,
                        "missing_entry_field",
                        catalogue.reason("missing_entry_field"),
                    )
                    .with_context(json!({
                        "missing_field": req,
                        "model_id": obj.get("model_id"),
                    })));
                }
            }

            let weights_downloaded = obj
                .get("weights_downloaded")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if !catalogue.allow_weight_download && weights_downloaded {
                return Err(RouterError::new(
                    RouterErrorCode::WeightsDownloadedViolation,
                    "weights_downloaded_violation",
                    catalogue.reason("weights_downloaded_violation"),
                )
                .with_context(json!({ "model_id": obj.get("model_id") })));
            }

            let required_str = |field: &str| -> Result<String> {
                obj.get(field)
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| {
                        RouterError::new(
                            RouterErrorCode::MissingEntryField,
                            "missing_entry_field",
                            catalogue.reason("missing_entry_field"),
                        )
                        .with_context(json!({
                            "missing_field": field,
                            "model_id": obj.get("model_id"),
                        }))
                    })
            };

            let mid = required_str("model_id")?.to_lowercase();
            let code_licence = required_str("code_licence")?;
            let weights_terms = required_str("weights_terms")?;
            let local_accelerator_status = required_str("local_accelerator_status")?;
            let recorded_at = required_str("recorded_at")?;

            let mut excl: Vec<String> = obj
                .get("excluded_jurisdictions")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(|s| s.trim().to_uppercase()))
                        .collect()
                })
                .unwrap_or_default();
            excl.sort();
            excl.dedup();

            let mut backends: Vec<String> = obj
                .get("supported_backends")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(|s| s.trim().to_lowercase()))
                        .collect()
                })
                .unwrap_or_default();
            backends.sort();
            backends.dedup();

            let normalized = NormalizedVideoModel {
                model_id: mid.clone(),
                repo_ref: obj
                    .get("repo_ref")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                code_licence,
                weights_terms,
                weights_commercial_ok: obj
                    .get("weights_commercial_ok")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
                excluded_jurisdictions: excl,
                revenue_threshold_usd: obj.get("revenue_threshold_usd").and_then(|v| v.as_u64()),
                local_accelerator_status,
                supported_backends: backends.clone(),
                weights_downloaded,
                recorded_at,
            };
            for b in backends {
                by_backend.entry(b).or_default().push(mid.clone());
            }
            by_id.insert(mid, normalized);
        }

        for list in by_backend.values_mut() {
            list.sort();
            list.dedup();
        }

        let ordered: Vec<&NormalizedVideoModel> = by_id.values().collect();
        let bytes = canonical_json_bytes(&serde_json::to_value(&ordered).unwrap_or(Value::Null));
        let mut hasher = Sha256::new();
        hasher.update(&bytes);
        let catalogue_digest = format!("{:x}", hasher.finalize());

        Ok(Self {
            catalogue,
            permissive,
            blocked_tokens_upper,
            by_id,
            by_backend,
            catalogue_digest,
        })
    }

    pub fn model_count(&self) -> usize {
        self.by_id.len()
    }

    pub fn catalogue_digest(&self) -> &str {
        &self.catalogue_digest
    }

    pub fn assert_no_weights_downloaded(&self) -> Result<NoDownloadAudit> {
        let downloaded: Vec<String> = self
            .by_id
            .values()
            .filter(|m| m.weights_downloaded)
            .map(|m| m.model_id.clone())
            .collect();
        if !downloaded.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::WeightsDownloadedViolation,
                "weights_downloaded_violation",
                self.catalogue.reason("weights_downloaded_violation"),
            )
            .with_context(json!({ "downloaded_models": downloaded })));
        }
        Ok(NoDownloadAudit {
            ok: true,
            model_count: self.by_id.len(),
            weights_downloaded_count: 0,
            catalogue_digest: self.catalogue_digest.clone(),
        })
    }

    fn contains_blocked_licence_token(&self, text: &str) -> bool {
        let upper = text.to_uppercase();
        self.blocked_tokens_upper
            .iter()
            .any(|tok| upper.contains(tok))
    }

    /// Evaluate licence, weights terms, jurisdiction, revenue cap, hardware backend,
    /// and no-download policy in O(1).
    pub fn evaluate_candidate(&self, req: &LicenceEvalRequest) -> Result<LicenceEvaluation> {
        if req.request_weight_download && !self.catalogue.allow_weight_download {
            return Err(RouterError::new(
                RouterErrorCode::WeightDownloadBlocked,
                "weight_download_blocked",
                self.catalogue.reason("weight_download_blocked"),
            )
            .with_context(json!({ "model_id": req.model_id })));
        }
        let mid = req.model_id.trim().to_lowercase();
        let row = self.by_id.get(&mid).ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::UnknownModelId,
                "unknown_model_id",
                self.catalogue.reason("unknown_model_id"),
            )
            .with_context(json!({ "model_id": mid }))
        })?;

        let jur = req.jurisdiction.trim().to_uppercase();
        if row.excluded_jurisdictions.iter().any(|j| j == &jur) {
            return Err(RouterError::new(
                RouterErrorCode::JurisdictionExcluded,
                "jurisdiction_excluded",
                self.catalogue.reason("jurisdiction_excluded"),
            )
            .with_context(json!({ "model_id": mid, "jurisdiction": jur })));
        }

        if let Some(cap) = row.revenue_threshold_usd {
            if req.annual_revenue_usd > cap {
                return Err(RouterError::new(
                    RouterErrorCode::RevenueThresholdExceeded,
                    "revenue_threshold_exceeded",
                    self.catalogue.reason("revenue_threshold_exceeded"),
                )
                .with_context(json!({
                    "model_id": mid,
                    "annual_revenue_usd": req.annual_revenue_usd,
                    "threshold_usd": cap,
                })));
            }
        }

        if req.require_commercial_clear {
            let blocked_code = self.contains_blocked_licence_token(&row.code_licence);
            let blocked_weights = self.contains_blocked_licence_token(&row.weights_terms);
            if blocked_code
                || blocked_weights
                || !self.permissive.contains(&row.code_licence)
                || !row.weights_commercial_ok
            {
                return Err(RouterError::new(
                    RouterErrorCode::UnverifiedLicence,
                    "unverified_licence",
                    self.catalogue.reason("unverified_licence"),
                )
                .with_context(json!({
                    "model_id": mid,
                    "code_licence": row.code_licence,
                    "weights_terms": row.weights_terms,
                })));
            }
        }

        let backend = req.target_backend.trim().to_lowercase();
        if !row.supported_backends.iter().any(|b| b == &backend) {
            return Err(RouterError::new(
                RouterErrorCode::HardwareUnsupported,
                "hardware_unsupported",
                self.catalogue.reason("hardware_unsupported"),
            )
            .with_context(json!({
                "model_id": mid,
                "target_backend": backend,
                "supported_backends": row.supported_backends,
            })));
        }

        Ok(LicenceEvaluation {
            eligible: true,
            model_id: mid,
            code_licence: row.code_licence.clone(),
            weights_terms: row.weights_terms.clone(),
            target_backend: backend,
            weights_downloaded: false,
            catalogue_digest: self.catalogue_digest.clone(),
        })
    }

    pub fn list_models_for_backend(&self, backend: &str) -> Vec<String> {
        self.by_backend
            .get(&backend.trim().to_lowercase())
            .cloned()
            .unwrap_or_default()
    }
}
