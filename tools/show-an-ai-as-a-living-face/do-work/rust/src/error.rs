//! Pattern 1: Structured Error Taxonomy for `living-face-catalog`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fmt;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AvatarError {
    pub code: String,
    pub message: String,
    pub details: Value,
    pub retryable: bool,
    pub fatal: bool,
    pub remediation: String,
}

impl AvatarError {
    pub fn new(
        code: impl Into<String>,
        message: impl Into<String>,
        details: Value,
        retryable: bool,
        fatal: bool,
        remediation: impl Into<String>,
    ) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            details,
            retryable,
            fatal,
            remediation: remediation.into(),
        }
    }

    pub fn code_string(&self) -> &str {
        &self.code
    }

    pub fn is_retryable(&self) -> bool {
        self.retryable
    }

    pub fn is_fatal(&self) -> bool {
        self.fatal
    }

    pub fn remediation(&self) -> &str {
        &self.remediation
    }

    pub fn forbidden_key(key: &str, path: &str) -> Self {
        Self::new(
            "AVATAR_FORBIDDEN_KEY",
            format!("forbidden key '{key}' at {path}"),
            json!({ "key": key, "path": path }),
            false,
            true,
            "Remove prototype/code-execution keys from avatar metadata or catalog DATA.",
        )
    }

    pub fn blocked_uri_scheme(scheme: &str, field: &str) -> Self {
        Self::new(
            "AVATAR_BLOCKED_URI_SCHEME",
            format!("blocked URI scheme in {field}: '{scheme}'"),
            json!({ "scheme": scheme, "field": field }),
            false,
            true,
            "Use a safe local file path or http(s) URL; javascript/vbscript/data URIs are refused.",
        )
    }

    pub fn unsupported_uri_scheme(scheme: &str) -> Self {
        Self::new(
            "AVATAR_UNSUPPORTED_URI_SCHEME",
            format!("unsupported URI scheme: '{scheme}'"),
            json!({ "scheme": scheme }),
            false,
            true,
            "Use a local file path, file:// URI, or http(s):// URL.",
        )
    }

    pub fn path_traversal(path: &str, reason: &str) -> Self {
        Self::new(
            "AVATAR_PATH_TRAVERSAL",
            format!("unsafe avatar import path refused ({reason}): {path}"),
            json!({ "path": path, "reason": reason }),
            false,
            true,
            "Supply a normalized path without '..' traversal segments inside allowed roots.",
        )
    }

    pub fn asset_too_large(actual_bytes: u64, max_bytes: u64) -> Self {
        Self::new(
            "AVATAR_ASSET_TOO_LARGE",
            format!("avatar asset exceeds max size ({actual_bytes} > {max_bytes} bytes)"),
            json!({ "actual_bytes": actual_bytes, "max_bytes": max_bytes }),
            false,
            true,
            "Compress the asset or raise max_import_bytes in AvatarCatalogConfig.",
        )
    }

    pub fn empty_asset(path: &str) -> Self {
        Self::new(
            "AVATAR_EMPTY_ASSET",
            format!("avatar asset file is empty: {path}"),
            json!({ "path": path }),
            false,
            true,
            "Provide a non-empty avatar asset file.",
        )
    }

    pub fn invalid_glb(reason: impl Into<String>, details: Value) -> Self {
        Self::new(
            "AVATAR_INVALID_GLB",
            reason,
            details,
            false,
            true,
            "Export a valid binary glTF 2.0 (.glb/.vrm) container with a well-formed JSON chunk.",
        )
    }

    pub fn file_not_found(path: &str) -> Self {
        Self::new(
            "AVATAR_FILE_NOT_FOUND",
            format!("avatar asset file not found: {path}"),
            json!({ "path": path }),
            true,
            false,
            "Verify the file exists on disk and retry.",
        )
    }

    pub fn unknown_preset(preset_id: &str) -> Self {
        Self::new(
            "AVATAR_UNKNOWN_PRESET",
            format!("unknown preset_id: '{preset_id}'"),
            json!({ "preset_id": preset_id }),
            false,
            false,
            "Choose a preset ID listed in styles.json or catalog extra_presets.",
        )
    }

    pub fn invalid_input(message: impl Into<String>) -> Self {
        Self::new(
            "AVATAR_INVALID_INPUT",
            message,
            json!({}),
            false,
            false,
            "Check required non-empty input fields and retry.",
        )
    }

    pub fn invalid_config(reason: impl Into<String>) -> Self {
        Self::new(
            "AVATAR_INVALID_CONFIG",
            format!("invalid config: {}", reason.into()),
            json!({}),
            false,
            true,
            "Correct AvatarCatalogConfig bounds and re-run validate().",
        )
    }

    pub fn gate_error(code: &str, message: impl Into<String>, details: Value) -> Self {
        Self::new(
            code,
            message,
            details,
            false,
            true,
            "Supply a VRM 1.0 (VRMC_vrm) or VRM 0.x (VRM) asset with all required humanoid bones, or convert GLB via the configured conversion_bridge.",
        )
    }

    pub fn io(err: std::io::Error) -> Self {
        Self::new(
            "AVATAR_IO_ERROR",
            format!("I/O error: {err}"),
            json!({}),
            true,
            false,
            "Check file permissions and storage availability, then retry.",
        )
    }

    pub fn json(err: serde_json::Error) -> Self {
        Self::new(
            "AVATAR_JSON_ERROR",
            format!("JSON error: {err}"),
            json!({}),
            false,
            false,
            "Provide valid UTF-8 JSON.",
        )
    }
}

impl fmt::Display for AvatarError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] {}", self.code, self.message)
    }
}

impl std::error::Error for AvatarError {}

impl From<std::io::Error> for AvatarError {
    fn from(err: std::io::Error) -> Self {
        Self::io(err)
    }
}

impl From<serde_json::Error> for AvatarError {
    fn from(err: serde_json::Error) -> Self {
        Self::json(err)
    }
}
