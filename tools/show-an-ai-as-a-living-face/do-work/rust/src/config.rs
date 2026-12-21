//! Pattern 5: Config extraction with defaults, ranges, and `validate()`.

use crate::error::AvatarError;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::PathBuf;

pub const DEFAULT_FORBIDDEN_KEYS: &[&str] = &[
    "__proto__",
    "constructor",
    "prototype",
    "exec",
    "shell",
    "eval",
];

pub const DEFAULT_BLOCKED_URI_SCHEMES: &[&str] = &["javascript", "vbscript", "data"];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AvatarCatalogConfig {
    /// Maximum local avatar file size in bytes (default: 256 MiB, range: 1 KiB..=2 GiB).
    pub max_import_bytes: u64,
    /// Maximum glTF/VRM binary JSON chunk size in bytes (default: 32 MiB, range: 1 KiB..=256 MiB).
    pub max_glb_json_chunk_bytes: u64,
    /// Maximum JSON nesting depth for catalog/manifest/metadata inspection (default: 32, range: 4..=128).
    pub max_nesting_depth: usize,
    /// Optional canonical directory roots to confine local BYO file imports (Pattern 12).
    pub allowed_import_roots: Option<Vec<PathBuf>>,
    /// Reject any local path containing explicit `..` parent traversal segments (default: true).
    pub reject_parent_traversal: bool,
    /// Forbidden object keys rejected fail-closed.
    pub forbidden_keys: Vec<String>,
    /// Blocked URI schemes rejected fail-closed.
    pub blocked_uri_schemes: Vec<String>,
}

impl Default for AvatarCatalogConfig {
    fn default() -> Self {
        Self {
            max_import_bytes: 256 * 1024 * 1024,
            max_glb_json_chunk_bytes: 32 * 1024 * 1024,
            max_nesting_depth: 32,
            allowed_import_roots: None,
            reject_parent_traversal: true,
            forbidden_keys: DEFAULT_FORBIDDEN_KEYS.iter().map(|s| (*s).to_string()).collect(),
            blocked_uri_schemes: DEFAULT_BLOCKED_URI_SCHEMES
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
        }
    }
}

impl AvatarCatalogConfig {
    pub fn validate(&self) -> Result<(), AvatarError> {
        if self.max_import_bytes < 1024 || self.max_import_bytes > 2 * 1024 * 1024 * 1024 {
            return Err(AvatarError::invalid_config(format!(
                "max_import_bytes must be within 1024..=2GiB (got {})",
                self.max_import_bytes
            )));
        }
        if self.max_glb_json_chunk_bytes < 1024
            || self.max_glb_json_chunk_bytes > 256 * 1024 * 1024
        {
            return Err(AvatarError::invalid_config(format!(
                "max_glb_json_chunk_bytes must be within 1024..=256MiB (got {})",
                self.max_glb_json_chunk_bytes
            )));
        }
        if self.max_nesting_depth < 4 || self.max_nesting_depth > 128 {
            return Err(AvatarError::invalid_config(format!(
                "max_nesting_depth must be within 4..=128 (got {})",
                self.max_nesting_depth
            )));
        }
        Ok(())
    }

    pub fn forbidden_key_set(&self) -> HashSet<String> {
        self.forbidden_keys.iter().cloned().collect()
    }

    pub fn blocked_scheme_set(&self) -> HashSet<String> {
        self.blocked_uri_schemes
            .iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .collect()
    }
}
