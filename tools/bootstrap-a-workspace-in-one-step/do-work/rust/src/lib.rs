//! `bootstrap_workspace` — Pure-Rust transactional workspace bootstrapper.
//!
//! Driven exclusively by open DATA:
//! - `read-data/bootstrap-manifest.json` (`schema: "trillion.bootstrap-manifest.v1"`)
//! - `read-data/ai-clients.json` (`schema: "trillion.bootstrap-ai-clients.v1"`)
//! - `route-model-calls/read-data/agent-harnesses.json` (canonical harness catalog)
//!
//! Implements `--plan`, `--apply`, `--verify`, and `--rollback` with atomic pre-state
//! backups, all-or-nothing partial-failure recovery, BLAKE3 content verification,
//! read-only context pointer discovery (zero copying), atomic `~/.local/bin/xdive` shim
//! installation, native 34-tool pure-Rust `xdive-service mcp` registration across all
//! detected harnesses (including multi-target paths), and atomic `bootstrap-receipt.json`
//! for 0-click in-app onboarding handoff.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const EMBEDDED_MANIFEST_JSON: &str =
    include_str!("../../../read-data/bootstrap-manifest.json");
pub const EMBEDDED_AI_CLIENTS_JSON: &str =
    include_str!("../../../read-data/ai-clients.json");

pub const RECEIPT_SCHEMA: &str = "trillion.bootstrap-receipt.v1";
pub const BACKUP_SCHEMA: &str = "trillion.bootstrap-backup.v1";
pub const DEFAULT_SERVICE_PATH: &str = "/Applications/xdive.app/Contents/MacOS/xdive-service";
pub const FALLBACK_CLI_COMMAND: &str = "xdive";
pub const SERVER_NAME: &str = "xdive";

static NEXT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

// ------------------------------------------------------------------ Manifest & Options

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapManifest {
    pub schema: String,
    pub version: String,
    pub app: AppSpec,
    pub ai_setup_prompt: String,
    pub cli_shim: CliShimSpec,
    pub mcp: McpSpec,
    pub context_discovery: ContextDiscoverySpec,
    pub receipt: ReceiptSpec,
    pub verification: VerificationSpec,
    pub express_onboarding: ExpressOnboardingSpec,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppSpec {
    pub name: String,
    pub bundle_id: String,
    pub setup_url: String,
    pub skill_url: String,
    pub repo_url: String,
    pub releases_api_url: String,
    pub dmg_download_url: String,
    pub install_paths: Vec<String>,
    #[serde(alias = "service_relpath")]
    pub service_relpath: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CliShimSpec {
    pub install_path: String,
    pub target_candidates: Vec<String>,
    pub fallback_command: String,
    pub mode: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct McpSpec {
    pub server_name: String,
    pub transport: String,
    pub command_candidates: Vec<String>,
    pub fallback_command: String,
    pub args: Vec<String>,
    pub tool_count_min: usize,
    #[serde(default)]
    pub forbid_legacy_substrings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextDiscoverySpec {
    pub mode: String,
    pub max_discovery_ms: u64,
    pub max_dir_depth: usize,
    pub max_source_bytes: usize,
    #[serde(default)]
    pub deny_globs: Vec<String>,
    #[serde(default)]
    pub sources: Vec<ContextSourceSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextSourceSpec {
    pub id: String,
    pub kind: String,
    pub path: String,
    pub trust_tier: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReceiptSpec {
    pub schema: String,
    pub path: String,
    pub backups_dir: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerificationSpec {
    pub checksum_file: String,
    pub require_codesign_verify: bool,
    pub require_spctl_assess: bool,
    pub allow_quarantine_bypass: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExpressOnboardingSpec {
    pub cta_title: String,
    pub handoff_badge: String,
    pub disclosure_summary: String,
}

#[derive(Debug, Clone)]
pub struct BootstrapOptions {
    pub home: PathBuf,
    pub workspace: Option<PathBuf>,
    pub data_dir: Option<PathBuf>,
    pub apps_dirs: Vec<PathBuf>,
    pub path_env: Option<String>,
    pub service_binary_override: Option<PathBuf>,
    pub catalog_path: Option<PathBuf>,
    pub manifest_path: Option<PathBuf>,
    pub harnesses: Option<Vec<String>>,
    pub plan_hash: Option<String>,
    pub dry_run: bool,
}

impl Default for BootstrapOptions {
    fn default() -> Self {
        let home = env::var_os("HOME")
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let workspace = env::current_dir().ok();
        let apps_dirs = vec![PathBuf::from("/Applications"), home.join("Applications")];
        Self {
            home,
            workspace,
            data_dir: None,
            apps_dirs,
            path_env: env::var("PATH").ok(),
            service_binary_override: None,
            catalog_path: None,
            manifest_path: None,
            harnesses: None,
            plan_hash: None,
            dry_run: false,
        }
    }
}

impl BootstrapOptions {
    pub fn resolved_data_dir(&self) -> PathBuf {
        self.data_dir
            .clone()
            .unwrap_or_else(|| self.home.join(".xdive"))
    }
}

// ------------------------------------------------------------------ Public Result Types

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShimPlan {
    pub install_path: String,
    pub target_path: String,
    pub current_target: Option<String>,
    pub action: String, // "already_linked" | "install" | "update"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextPointer {
    pub id: String,
    pub kind: String,
    pub path: String,
    pub trust_tier: String,
    pub disposition: String, // "mounted_pointer" | "excluded_denied_glob" | "excluded_non_regular" | "excluded_oversize" | "excluded_cycle" | "missing"
    pub blake3: Option<String>,
    pub bytes: Option<u64>,
    pub item_count: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HarnessTargetPlan {
    pub harness_id: String,
    pub harness_name: String,
    pub config_path: String,
    pub format: String,
    pub servers_key: String,
    pub entry_style: String,
    pub installed: bool,
    pub auto_attach: bool,
    pub action: String, // "already_attached" | "attach" | "upgrade_from_legacy" | "skip_not_installed" | "skip_invalid"
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapPlan {
    pub ok: bool,
    pub schema: String,
    pub manifest_blake3: String,
    pub plan_blake3: String,
    pub discovery_ms: u64,
    pub service_binary: String,
    pub service_executable_present: bool,
    pub mcp_command: String,
    pub mcp_args: Vec<String>,
    pub cli_shim: ShimPlan,
    pub harnesses: Vec<HarnessTargetPlan>,
    pub context_pointers: Vec<ContextPointer>,
    pub existing_receipt_matches: bool,
    pub ai_setup_prompt: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BackupFileEntry {
    pub path: String,
    pub kind: String, // "file" | "symlink"
    pub existed: bool,
    pub pre_blake3: Option<String>,
    pub pre_symlink_target: Option<String>,
    pub backup_relpath: Option<String>,
    pub post_blake3: Option<String>,
    pub post_symlink_target: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BackupManifest {
    pub schema: String,
    pub txn_id: String,
    #[serde(rename = "created_at_epoch_ms")] // Stored backup manifest, read by older versions on rollback.
    pub created_at_unix_ms: u64,
    pub plan_blake3: String,
    pub entries: Vec<BackupFileEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HarnessApplyOutcome {
    pub harness_id: String,
    pub config_path: String,
    pub status: String, // "attached" | "already_attached" | "upgraded" | "skipped" | "failed"
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapReceipt {
    pub schema: String,
    pub txn_id: String,
    #[serde(rename = "applied_at_epoch_ms")] // Stored receipt, read by older versions on rollback.
    pub applied_at_unix_ms: u64,
    pub manifest_blake3: String,
    pub plan_blake3: String,
    #[serde(rename = "service_binary")] // Stored receipt, read by older versions on rollback.
    pub service_binary: String,
    pub cli_shim_path: String,
    pub mcp_command: String,
    pub mcp_args: Vec<String>,
    pub attached_harnesses: Vec<HarnessApplyOutcome>,
    pub mounted_context_pointers: Vec<ContextPointer>,
    pub backup_manifest_path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapApplyResult {
    pub ok: bool,
    pub dry_run: bool,
    pub txn_id: String,
    pub receipt_path: String,
    pub receipt: BootstrapReceipt,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyCheck {
    pub name: String,
    pub ok: bool,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapVerifyResult {
    pub ok: bool,
    pub receipt_present: bool,
    pub legacy_python_mcp_count: usize,
    pub checks: Vec<VerifyCheck>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootstrapRollbackResult {
    pub ok: bool,
    pub txn_id: String,
    pub restored: Vec<String>,
    pub removed: Vec<String>,
    pub skipped_modified: Vec<String>,
}

// ------------------------------------------------------------------ Helpers

pub fn load_manifest(path: Option<&Path>) -> Result<(BootstrapManifest, String), String> {
    let raw = if let Some(p) = path {
        fs::read_to_string(p).map_err(|e| format!("failed to read manifest {}: {e}", p.display()))?
    } else {
        EMBEDDED_MANIFEST_JSON.to_string()
    };
    let manifest: BootstrapManifest =
        serde_json::from_str(&raw).map_err(|e| format!("invalid bootstrap manifest json: {e}"))?;
    let hash = blake3_hex(raw.as_bytes());
    Ok((manifest, hash))
}

pub fn load_ai_clients_json() -> Result<Value, String> {
    serde_json::from_str(EMBEDDED_AI_CLIENTS_JSON)
        .map_err(|e| format!("invalid embedded ai-clients.json: {e}"))
}

pub fn blake3_hex(bytes: &[u8]) -> String {
    blake3::hash(bytes).to_hex().to_string()
}

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn expand_tokens(template: &str, opts: &BootstrapOptions) -> PathBuf {
    let home_str = opts.home.to_string_lossy();
    let data_dir = opts.resolved_data_dir();
    let data_str = data_dir.to_string_lossy();
    let xdg = env::var("XDG_CONFIG_HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| opts.home.join(".config").to_string_lossy().into_owned());
    let app_support = opts
        .home
        .join("Library")
        .join("Application Support")
        .to_string_lossy()
        .into_owned();
    let ws = opts
        .workspace
        .as_ref()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();

    let expanded = template
        .replace("{home}", &home_str)
        .replace("{data_dir}", &data_str)
        .replace("{xdg_config}", &xdg)
        .replace("{app_support}", &app_support)
        .replace("{workspace}", &ws);
    PathBuf::from(expanded)
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (meta.permissions().mode() & 0o111 != 0)
}

fn glob_matches(pattern: &str, name: &str) -> bool {
    let p = pattern.to_ascii_lowercase();
    let n = name.to_ascii_lowercase();
    let parts: Vec<&str> = p.split('*').collect();
    if parts.len() == 1 {
        return n == p;
    }
    let mut pos = 0usize;
    for (idx, part) in parts.iter().enumerate() {
        if part.is_empty() {
            continue;
        }
        if idx == 0 {
            if !n.starts_with(part) {
                return false;
            }
            pos = part.len();
        } else if idx == parts.len() - 1 {
            if !n[pos..].ends_with(part) {
                return false;
            }
            pos = n.len();
        } else if let Some(found) = n[pos..].find(part) {
            pos += found + part.len();
        } else {
            return false;
        }
    }
    true
}

fn is_denied_path(path: &Path, deny_globs: &[String]) -> bool {
    for comp in path.components() {
        let s = comp.as_os_str().to_string_lossy();
        for pat in deny_globs {
            if glob_matches(pat, &s) {
                return true;
            }
        }
    }
    false
}

fn resolve_service_binary(manifest: &BootstrapManifest, opts: &BootstrapOptions) -> (String, bool) {
    if let Some(ref explicit) = opts.service_binary_override {
        let present = is_executable_file(explicit);
        return (explicit.to_string_lossy().into_owned(), present);
    }
    for cand in &manifest.mcp.command_candidates {
        let p = expand_tokens(cand, opts);
        if is_executable_file(&p) {
            return (p.to_string_lossy().into_owned(), true);
        }
    }
    // Check installed app bundles in custom apps_dirs (useful for tests & non-admin installs)
    for app_dir in &opts.apps_dirs {
        let p = app_dir
            .join(format!("{}.app", manifest.app.name))
            .join(&manifest.app.service_relpath);
        if is_executable_file(&p) {
            return (p.to_string_lossy().into_owned(), true);
        }
    }
    // Fallback to preferred canonical path or CLI shim name
    let preferred = manifest
        .mcp
        .command_candidates
        .first()
        .map(|c| expand_tokens(c, opts).to_string_lossy().into_owned())
        .unwrap_or_else(|| DEFAULT_SERVICE_PATH.to_string());
    (preferred, false)
}

fn resolve_mcp_invocation(manifest: &BootstrapManifest, opts: &BootstrapOptions) -> (String, Vec<String>, bool) {
    let (service, present) = resolve_service_binary(manifest, opts);
    let args = manifest.mcp.args.clone();
    if present || opts.service_binary_override.is_some() {
        (service, args, present)
    } else {
        (manifest.mcp.fallback_command.clone(), args, false)
    }
}

fn find_catalog_path(opts: &BootstrapOptions) -> Result<PathBuf, String> {
    if let Some(ref explicit) = opts.catalog_path {
        if explicit.is_file() {
            return Ok(explicit.clone());
        }
        return Err(format!("catalog path not found: {}", explicit.display()));
    }
    if let Ok(env_cat) = env::var("XDIVE_HARNESS_CATALOG") {
        let p = PathBuf::from(env_cat.trim());
        if p.is_file() {
            return Ok(p);
        }
    }
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(reg) = env::var("XDIVE_TOOL_REGISTRY") {
        if !reg.trim().is_empty() {
            roots.push(PathBuf::from(reg.trim()).join("tools"));
        }
    }
    if let Ok(exe) = env::current_exe() {
        for anc in exe.ancestors().take(8) {
            roots.push(anc.join("tools"));
            roots.push(anc.join("Contents/Resources/brain/tools"));
            roots.push(anc.to_path_buf());
        }
    }
    if let Ok(cwd) = env::current_dir() {
        for anc in cwd.ancestors().take(8) {
            roots.push(anc.join("tools"));
            roots.push(anc.to_path_buf());
        }
    }
    for app_dir in &opts.apps_dirs {
        roots.push(app_dir.join("xdive.app/Contents/Resources/brain/tools"));
    }
    for root in roots {
        let cand = root.join("route-model-calls/read-data/agent-harnesses.json");
        if cand.is_file() {
            return Ok(cand);
        }
    }
    Err("canonical route-model-calls/read-data/agent-harnesses.json not found".to_string())
}

fn load_catalog_harnesses(opts: &BootstrapOptions) -> Result<Vec<Value>, String> {
    let path = find_catalog_path(opts)?;
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read catalog {}: {e}", path.display()))?;
    let parsed: Value = serde_json::from_str(&raw)
        .map_err(|e| format!("invalid catalog json {}: {e}", path.display()))?;
    let items = parsed
        .get("harnesses")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    Ok(items)
}

fn which_in_path(binary: &str, search_path: &str) -> bool {
    if binary.is_empty() {
        return false;
    }
    if binary.contains('/') {
        return is_executable_file(Path::new(binary));
    }
    for dir in search_path.split(':') {
        if dir.is_empty() {
            continue;
        }
        if is_executable_file(&Path::new(dir).join(binary)) {
            return true;
        }
    }
    false
}

fn effective_path_env(opts: &BootstrapOptions) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(ref p) = opts.path_env {
        if !p.is_empty() {
            parts.push(p.clone());
        }
    }
    parts.push(opts.home.join(".local/bin").to_string_lossy().into_owned());
    parts.push("/opt/homebrew/bin".to_string());
    parts.push("/usr/local/bin".to_string());
    parts.join(":")
}

fn has_installed_app(bundles: &[String], apps_dirs: &[PathBuf]) -> bool {
    for dir in apps_dirs {
        for b in bundles {
            if !b.is_empty() && dir.join(b).exists() {
                return true;
            }
        }
    }
    false
}

// ------------------------------------------------------------------ Atomic File & Symlink Writers

pub fn atomic_write_bytes(path: &Path, bytes: &[u8], default_mode: u32) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed to create dir {}: {e}", parent.display()))?;
        }
    }
    let mode = fs::metadata(path)
        .map(|m| m.permissions().mode() & 0o777)
        .unwrap_or(default_mode);
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let fname = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("bootstrap");
    let tmp = path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!(".{fname}.{pid}.{seq}.tmp"));

    let res = (|| -> Result<(), String> {
        let mut fh = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(&tmp)
            .map_err(|e| format!("failed to create temp file {}: {e}", tmp.display()))?;
        fh.write_all(bytes)
            .map_err(|e| format!("failed to write temp file {}: {e}", tmp.display()))?;
        fh.flush()
            .map_err(|e| format!("failed to flush temp file {}: {e}", tmp.display()))?;
        let _ = fh.sync_all();
        drop(fh);
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(mode));
        fs::rename(&tmp, path)
            .map_err(|e| format!("failed to atomically rename into {}: {e}", path.display()))?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

fn atomic_install_symlink(link_path: &Path, target: &Path) -> Result<(), String> {
    if let Some(parent) = link_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create shim dir {}: {e}", parent.display()))?;
    }
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let fname = link_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("xdive");
    let tmp = link_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!(".{fname}.{pid}.{seq}.link"));
    let _ = fs::remove_file(&tmp);
    std::os::unix::fs::symlink(target, &tmp)
        .map_err(|e| format!("failed to create symlink {}: {e}", tmp.display()))?;
    if let Err(e) = fs::rename(&tmp, link_path) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("failed to replace shim {}: {e}", link_path.display()));
    }
    Ok(())
}

// ------------------------------------------------------------------ Context Pointer Discovery

fn scan_regular_file_bounded(path: &Path, max_bytes: usize) -> Result<(String, u64), String> {
    let meta = fs::symlink_metadata(path).map_err(|e| format!("lstat failed: {e}"))?;
    let ft = meta.file_type();
    if ft.is_fifo() || ft.is_socket() || ft.is_char_device() || ft.is_block_device() {
        return Err("non_regular".to_string());
    }
    if ft.is_symlink() {
        // Resolve safely once and check target is regular
        let real = fs::canonicalize(path).map_err(|_| "cycle_or_dangling".to_string())?;
        let rmeta = fs::metadata(&real).map_err(|_| "non_regular".to_string())?;
        if !rmeta.is_file() {
            return Err("non_regular".to_string());
        }
        if rmeta.len() as usize > max_bytes {
            return Err("oversize".to_string());
        }
    } else if !ft.is_file() {
        return Err("non_regular".to_string());
    } else if meta.len() as usize > max_bytes {
        return Err("oversize".to_string());
    }

    let mut fh = fs::File::open(path).map_err(|e| format!("open failed: {e}"))?;
    let mut buf = Vec::with_capacity(meta.len().min(max_bytes as u64) as usize);
    let mut limited = Read::by_ref(&mut fh).take((max_bytes + 1) as u64);
    limited
        .read_to_end(&mut buf)
        .map_err(|e| format!("read failed: {e}"))?;
    if buf.len() > max_bytes {
        return Err("oversize".to_string());
    }
    if buf.iter().take(8192).any(|&b| b == 0) {
        return Err("binary_non_text".to_string());
    }
    let hash = blake3_hex(&buf);
    Ok((hash, buf.len() as u64))
}

fn discover_context_pointers(
    manifest: &BootstrapManifest,
    opts: &BootstrapOptions,
) -> Vec<ContextPointer> {
    let start = Instant::now();
    let budget_ms = manifest.context_discovery.max_discovery_ms;
    let max_bytes = manifest.context_discovery.max_source_bytes;
    let deny_globs = &manifest.context_discovery.deny_globs;
    let mut out = Vec::new();
    let mut seen_canon: HashSet<PathBuf> = HashSet::new();

    for src in &manifest.context_discovery.sources {
        if src.path.contains("{workspace}") && opts.workspace.is_none() {
            continue;
        }
        if start.elapsed().as_millis() as u64 > budget_ms && !out.is_empty() {
            break;
        }
        let path = expand_tokens(&src.path, opts);
        let path_str = path.to_string_lossy().into_owned();
        if is_denied_path(&path, deny_globs) {
            out.push(ContextPointer {
                id: src.id.clone(),
                kind: src.kind.clone(),
                path: path_str,
                trust_tier: src.trust_tier.clone(),
                disposition: "excluded_denied_glob".to_string(),
                blake3: None,
                bytes: None,
                item_count: None,
            });
            continue;
        }
        let Ok(lmeta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if src.kind == "skills_dir" {
            if !lmeta.is_dir() && !path.is_dir() {
                continue;
            }
            let Ok(canon) = fs::canonicalize(&path) else {
                out.push(ContextPointer {
                    id: src.id.clone(),
                    kind: src.kind.clone(),
                    path: path_str,
                    trust_tier: src.trust_tier.clone(),
                    disposition: "excluded_cycle".to_string(),
                    blake3: None,
                    bytes: None,
                    item_count: None,
                });
                continue;
            };
            if !seen_canon.insert(canon.clone()) {
                continue;
            }
            let count = fs::read_dir(&canon)
                .map(|rd| {
                    rd.flatten()
                        .filter(|e| !is_denied_path(&e.path(), deny_globs))
                        .count()
                })
                .unwrap_or(0);
            out.push(ContextPointer {
                id: src.id.clone(),
                kind: src.kind.clone(),
                path: path_str,
                trust_tier: src.trust_tier.clone(),
                disposition: "mounted_pointer".to_string(),
                blake3: None,
                bytes: None,
                item_count: Some(count),
            });
            continue;
        }

        // Regular rules file
        match scan_regular_file_bounded(&path, max_bytes) {
            Ok((hash, bytes)) => {
                if let Ok(canon) = fs::canonicalize(&path) {
                    if !seen_canon.insert(canon) {
                        continue;
                    }
                }
                out.push(ContextPointer {
                    id: src.id.clone(),
                    kind: src.kind.clone(),
                    path: path_str,
                    trust_tier: src.trust_tier.clone(),
                    disposition: "mounted_pointer".to_string(),
                    blake3: Some(format!("blake3:{hash}")),
                    bytes: Some(bytes),
                    item_count: None,
                });
            }
            Err(code) => {
                let disp = match code.as_str() {
                    "non_regular" | "binary_non_text" => "excluded_non_regular",
                    "oversize" => "excluded_oversize",
                    "cycle_or_dangling" => "excluded_cycle",
                    _ => "missing",
                };
                out.push(ContextPointer {
                    id: src.id.clone(),
                    kind: src.kind.clone(),
                    path: path_str,
                    trust_tier: src.trust_tier.clone(),
                    disposition: disp.to_string(),
                    blake3: None,
                    bytes: None,
                    item_count: None,
                });
            }
        }
    }
    out
}

// ------------------------------------------------------------------ Config Codecs (JSON / TOML / YAML)

fn contains_legacy_mcp(text: &str, forbid: &[String]) -> bool {
    for needle in forbid {
        if !needle.is_empty() && text.contains(needle) {
            return true;
        }
    }
    text.contains("-m xdive.cli mcp") || text.contains("\"xdive.cli\"")
}

fn json_entry_matches(
    existing: Option<&Value>,
    entry_style: &str,
    command: &str,
    args: &[String],
) -> bool {
    let Some(obj) = existing.and_then(|v| v.as_object()) else {
        return false;
    };
    let expected_args: Vec<Value> = args.iter().map(|s| Value::String(s.clone())).collect();
    if entry_style == "opencode_local" {
        let mut expected_cmd = Vec::with_capacity(args.len() + 1);
        expected_cmd.push(Value::String(command.to_string()));
        expected_cmd.extend(expected_args);
        return obj.get("type").and_then(|v| v.as_str()) == Some("local")
            && obj.get("command").and_then(|v| v.as_array()) == Some(&expected_cmd)
            && obj.get("enabled") != Some(&Value::Bool(false));
    }
    if entry_style == "t3_transport" {
        let Some(transport) = obj.get("transport").and_then(|v| v.as_object()) else {
            return false;
        };
        return transport.get("type").and_then(|v| v.as_str()) == Some("stdio")
            && transport.get("command").and_then(|v| v.as_str()) == Some(command)
            && transport.get("args").and_then(|v| v.as_array()) == Some(&expected_args)
            && obj.get("enabled") != Some(&Value::Bool(false));
    }
    let base_ok = obj.get("command").and_then(|v| v.as_str()) == Some(command)
        && obj.get("args").and_then(|v| v.as_array()) == Some(&expected_args)
        && obj.get("disabled") != Some(&Value::Bool(true))
        && obj.get("enabled") != Some(&Value::Bool(false));
    if !base_ok {
        return false;
    }
    if entry_style == "stdio_type" {
        match obj.get("type") {
            None => true,
            Some(Value::String(s)) => s == "stdio",
            Some(_) => false,
        }
    } else {
        true
    }
}

fn build_json_entry(
    existing: Option<&Value>,
    entry_style: &str,
    command: &str,
    args: &[String],
) -> Value {
    let mut entry: Map<String, Value> = existing
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let args_val: Vec<Value> = args.iter().map(|s| Value::String(s.clone())).collect();
    if entry_style == "opencode_local" {
        let mut cmd_arr = Vec::with_capacity(args.len() + 1);
        cmd_arr.push(Value::String(command.to_string()));
        cmd_arr.extend(args_val);
        entry.insert("type".to_string(), Value::String("local".to_string()));
        entry.insert("command".to_string(), Value::Array(cmd_arr));
        entry.insert("enabled".to_string(), Value::Bool(true));
        entry.remove("environment");
        return Value::Object(entry);
    }
    if entry_style == "t3_transport" {
        entry.insert("enabled".to_string(), Value::Bool(true));
        entry.insert(
            "transport".to_string(),
            json!({
                "type": "stdio",
                "command": command,
                "args": args_val,
                "env": [],
            }),
        );
        return Value::Object(entry);
    }
    if entry_style == "stdio_type" {
        entry.insert("type".to_string(), Value::String("stdio".to_string()));
    }
    entry.insert("command".to_string(), Value::String(command.to_string()));
    entry.insert("args".to_string(), Value::Array(args_val));
    if entry.get("disabled") == Some(&Value::Bool(true)) {
        entry.remove("disabled");
    }
    if entry.get("enabled") == Some(&Value::Bool(false)) {
        entry.insert("enabled".to_string(), Value::Bool(true));
    }
    Value::Object(entry)
}

fn inspect_config_state(
    path: &Path,
    format: &str,
    servers_key: &str,
    entry_style: &str,
    command: &str,
    args: &[String],
    forbid: &[String],
) -> Result<&'static str, String> {
    if !path.is_file() {
        return Ok("attach");
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("read error: {e}"))?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok("attach");
    }
    match format {
        "toml" => {
            let header = format!("[{servers_key}.{SERVER_NAME}]");
            let cmd_line = format!(
                "command = {}",
                serde_json::to_string(command).unwrap_or_else(|_| "\"\"".to_string())
            );
            let args_line = format!(
                "args = {}",
                serde_json::to_string(args).unwrap_or_else(|_| "[]".to_string())
            );
            if raw.contains(&header) && raw.contains(&cmd_line) && raw.contains(&args_line) && !contains_legacy_mcp(&raw, forbid) {
                Ok("already_attached")
            } else if raw.contains(&header) && contains_legacy_mcp(&raw, forbid) {
                Ok("upgrade_from_legacy")
            } else {
                Ok("attach")
            }
        }
        "yaml" => {
            let cmd_yaml = format!(
                "command: {}",
                serde_json::to_string(command).unwrap_or_else(|_| "\"\"".to_string())
            );
            let args_yaml = format!(
                "args: {}",
                serde_json::to_string(args).unwrap_or_else(|_| "[]".to_string())
            );
            if raw.contains(&format!("{servers_key}:"))
                && raw.contains(&format!("{SERVER_NAME}:"))
                && raw.contains(&cmd_yaml)
                && raw.contains(&args_yaml)
                && !contains_legacy_mcp(&raw, forbid)
            {
                Ok("already_attached")
            } else if raw.contains(&format!("{SERVER_NAME}:")) && contains_legacy_mcp(&raw, forbid) {
                Ok("upgrade_from_legacy")
            } else {
                Ok("attach")
            }
        }
        _ => {
            let parsed: Value =
                serde_json::from_str(trimmed).map_err(|e| format!("invalid json: {e}"))?;
            let Some(root) = parsed.as_object() else {
                return Err("json root is not an object".to_string());
            };
            let existing = root
                .get(servers_key)
                .and_then(|v| v.as_object())
                .and_then(|m| m.get(SERVER_NAME));
            if json_entry_matches(existing, entry_style, command, args) {
                Ok("already_attached")
            } else if existing.is_some()
                && existing
                    .map(|v| contains_legacy_mcp(&v.to_string(), forbid))
                    .unwrap_or(false)
            {
                Ok("upgrade_from_legacy")
            } else {
                Ok("attach")
            }
        }
    }
}

fn render_updated_toml(raw: &str, servers_key: &str, command: &str, args: &[String]) -> String {
    let cmd_line = format!(
        "command = {}",
        serde_json::to_string(command).unwrap_or_else(|_| "\"\"".to_string())
    );
    let args_line = format!(
        "args = {}",
        serde_json::to_string(args).unwrap_or_else(|_| "[]".to_string())
    );
    let header = format!("[{servers_key}.{SERVER_NAME}]");
    let lines: Vec<&str> = raw.lines().collect();
    let header_idx = lines.iter().position(|l| l.trim() == header);
    let Some(h_idx) = header_idx else {
        let block = format!("{header}\n{cmd_line}\n{args_line}\n");
        if raw.trim().is_empty() {
            return block;
        }
        let sep = if raw.ends_with("\n\n") {
            ""
        } else if raw.ends_with('\n') {
            "\n"
        } else {
            "\n\n"
        };
        return format!("{raw}{sep}{block}");
    };
    let mut end_idx = lines.len();
    for (idx, line) in lines.iter().enumerate().skip(h_idx + 1) {
        if line.trim_start().starts_with('[') {
            end_idx = idx;
            break;
        }
    }
    let mut kept = Vec::new();
    let mut replaced_cmd = false;
    let mut replaced_args = false;
    for &line in &lines[h_idx + 1..end_idx] {
        let s = line.trim();
        if s.starts_with("command") && s["command".len()..].trim_start().starts_with('=') {
            if !replaced_cmd {
                kept.push(cmd_line.clone());
                replaced_cmd = true;
            }
            continue;
        }
        if s.starts_with("args") && s["args".len()..].trim_start().starts_with('=') {
            if !replaced_args {
                kept.push(args_line.clone());
                replaced_args = true;
            }
            continue;
        }
        if s.starts_with("enabled") && s.contains("false") {
            kept.push("enabled = true".to_string());
            continue;
        }
        kept.push(line.to_string());
    }
    if !replaced_cmd {
        kept.insert(0, cmd_line.clone());
    }
    if !replaced_args {
        kept.insert(1.min(kept.len()), args_line);
    }
    let mut rebuilt = Vec::new();
    rebuilt.extend(lines[..=h_idx].iter().map(|s| (*s).to_string()));
    rebuilt.extend(kept);
    rebuilt.extend(lines[end_idx..].iter().map(|s| (*s).to_string()));
    let mut out = rebuilt.join("\n");
    while out.ends_with('\n') {
        out.pop();
    }
    out.push('\n');
    out
}

fn render_updated_yaml(raw: &str, servers_key: &str, command: &str, args: &[String]) -> String {
    let cmd_yaml = serde_json::to_string(command).unwrap_or_else(|_| "\"\"".to_string());
    let args_yaml = serde_json::to_string(args).unwrap_or_else(|_| "[]".to_string());
    let lines: Vec<String> = raw.lines().map(String::from).collect();
    let block = |indent: usize| -> Vec<String> {
        let pad = " ".repeat(indent);
        let inner = " ".repeat(indent + 2);
        vec![
            format!("{pad}{SERVER_NAME}:"),
            format!("{inner}command: {cmd_yaml}"),
            format!("{inner}args: {args_yaml}"),
        ]
    };
    let mcp_idx = lines.iter().position(|line| {
        line.strip_prefix(servers_key)
            .map(|r| r.trim_start().starts_with(':'))
            .unwrap_or(false)
    });
    if let Some(m_idx) = mcp_idx {
        let mut end_idx = lines.len();
        for (idx, line) in lines.iter().enumerate().skip(m_idx + 1) {
            if !line.is_empty() && !line.starts_with(' ') && line.contains(':') {
                end_idx = idx;
                break;
            }
        }
        let mut xdive_start = None;
        let mut xdive_end = None;
        let mut child_indent = 2usize;
        for idx in (m_idx + 1)..end_idx {
            let line = &lines[idx];
            let s = line.trim();
            if s.is_empty() || s.starts_with('#') {
                continue;
            }
            let indent = line.len() - line.trim_start_matches(' ').len();
            if indent > 0 && s.starts_with(&format!("{SERVER_NAME}:")) {
                child_indent = indent;
                xdive_start = Some(idx);
                let mut x_end = end_idx;
                for j in (idx + 1)..end_idx {
                    let js = lines[j].trim();
                    if js.is_empty() || js.starts_with('#') {
                        continue;
                    }
                    let j_indent = lines[j].len() - lines[j].trim_start_matches(' ').len();
                    if j_indent <= indent {
                        x_end = j;
                        break;
                    }
                }
                xdive_end = Some(x_end);
                break;
            }
        }
        let mut rebuilt = Vec::new();
        if let (Some(xs), Some(xe)) = (xdive_start, xdive_end) {
            rebuilt.extend_from_slice(&lines[..xs]);
            rebuilt.extend(block(child_indent));
            rebuilt.extend_from_slice(&lines[xe..]);
        } else {
            rebuilt.extend_from_slice(&lines[..end_idx]);
            rebuilt.extend(block(2));
            rebuilt.extend_from_slice(&lines[end_idx..]);
        }
        let mut out = rebuilt.join("\n");
        while out.ends_with('\n') {
            out.pop();
        }
        out.push('\n');
        out
    } else {
        let mut new_block = vec![format!("{servers_key}:")];
        new_block.extend(block(2));
        if raw.trim().is_empty() {
            format!("{}\n", new_block.join("\n"))
        } else {
            let sep = if raw.ends_with("\n\n") {
                ""
            } else if raw.ends_with('\n') {
                "\n"
            } else {
                "\n\n"
            };
            format!("{raw}{sep}{}\n", new_block.join("\n"))
        }
    }
}

fn render_updated_config(
    path: &Path,
    format: &str,
    servers_key: &str,
    entry_style: &str,
    command: &str,
    args: &[String],
) -> Result<String, String> {
    let raw = if path.is_file() {
        fs::read_to_string(path).map_err(|e| format!("read error: {e}"))?
    } else {
        String::new()
    };
    match format {
        "toml" => Ok(render_updated_toml(&raw, servers_key, command, args)),
        "yaml" => Ok(render_updated_yaml(&raw, servers_key, command, args)),
        _ => {
            let mut data: Map<String, Value> = if raw.trim().is_empty() {
                Map::new()
            } else {
                let v: Value = serde_json::from_str(raw.trim())
                    .map_err(|e| format!("invalid json: {e}"))?;
                v.as_object()
                    .cloned()
                    .ok_or_else(|| "json root is not an object".to_string())?
            };
            if let Some(existing_servers) = data.get(servers_key) {
                if !existing_servers.is_object() {
                    return Err(format!("{servers_key} is not an object"));
                }
            } else {
                data.insert(servers_key.to_string(), Value::Object(Map::new()));
            }
            let servers = data
                .get_mut(servers_key)
                .and_then(|v| v.as_object_mut())
                .expect("verified object");
            let existing = servers.get(SERVER_NAME).cloned();
            let entry = build_json_entry(existing.as_ref(), entry_style, command, args);
            servers.insert(SERVER_NAME.to_string(), entry);
            let mut rendered = serde_json::to_string_pretty(&Value::Object(data))
                .map_err(|e| format!("serialize error: {e}"))?;
            rendered.push('\n');
            Ok(rendered)
        }
    }
}

// ------------------------------------------------------------------ Plan

pub fn plan(opts: &BootstrapOptions) -> Result<BootstrapPlan, String> {
    let start = Instant::now();
    let (manifest, manifest_blake3) = load_manifest(opts.manifest_path.as_deref())?;
    let (service_binary, service_present) = resolve_service_binary(&manifest, opts);
    let (mcp_command, mcp_args, _) = resolve_mcp_invocation(&manifest, opts);

    // 1. CLI shim plan
    let shim_install = expand_tokens(&manifest.cli_shim.install_path, opts);
    let current_target = fs::read_link(&shim_install)
        .ok()
        .map(|p| p.to_string_lossy().into_owned());
    let shim_action = if current_target.as_deref() == Some(service_binary.as_str()) {
        "already_linked"
    } else if shim_install.exists() || fs::symlink_metadata(&shim_install).is_ok() {
        "update"
    } else {
        "install"
    };
    let cli_shim = ShimPlan {
        install_path: shim_install.to_string_lossy().into_owned(),
        target_path: service_binary.clone(),
        current_target,
        action: shim_action.to_string(),
    };

    // 2. Harness catalog & multi-target discovery
    let catalog = load_catalog_harnesses(opts)?;
    let search_path = effective_path_env(opts);
    let only: Option<HashSet<String>> = opts.harnesses.as_ref().and_then(|list| {
        let set: HashSet<String> = list
            .iter()
            .map(|h| h.trim().to_ascii_lowercase())
            .filter(|h| !h.is_empty())
            .collect();
        if set.is_empty() {
            None
        } else {
            Some(set)
        }
    });

    let mut harness_plans = Vec::new();
    for item in catalog {
        let Some(spec) = item.get("mcp_config").and_then(|v| v.as_object()) else {
            continue;
        };
        let harness_id = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if harness_id.is_empty() {
            continue;
        }
        let harness_name = item
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or(&harness_id)
            .to_string();
        let aliases: HashSet<String> = item
            .get("aliases")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(|s| s.trim().to_ascii_lowercase()))
                    .collect()
            })
            .unwrap_or_default();
        let auto_attach = spec
            .get("auto_attach")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        if let Some(ref only_set) = only {
            if !only_set.contains(&harness_id) && aliases.is_disjoint(only_set) {
                continue;
            }
        } else if !auto_attach {
            continue;
        }

        // Collect all target paths (supports both `targets[]` and single `config_path`)
        let mut rel_targets: Vec<String> = Vec::new();
        if let Some(arr) = spec.get("targets").and_then(|v| v.as_array()) {
            for t in arr {
                if let Some(s) = t.as_str().filter(|s| !s.is_empty()) {
                    if !rel_targets.iter().any(|x| x == s) {
                        rel_targets.push(s.to_string());
                    }
                }
            }
        }
        if let Some(cp) = spec.get("config_path").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if !rel_targets.iter().any(|x| x == cp) {
                rel_targets.insert(0, cp.to_string());
            }
        }
        if rel_targets.is_empty() {
            continue;
        }

        let detect_dirs: Vec<PathBuf> = spec
            .get("detect_dirs")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(|s| opts.home.join(s)))
                    .collect()
            })
            .unwrap_or_default();
        let binaries: Vec<String> = item
            .get("binaries")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let app_bundles: Vec<String> = item
            .get("app_bundles")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let require_file = spec
            .get("require_config_file")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let bin_found = binaries.iter().any(|b| which_in_path(b, &search_path));
        let app_found = has_installed_app(&app_bundles, &opts.apps_dirs);
        let dir_found = detect_dirs.iter().any(|d| d.is_dir());

        let fmt = spec
            .get("format")
            .and_then(|v| v.as_str())
            .unwrap_or("json")
            .to_ascii_lowercase();
        let default_key = if matches!(fmt.as_str(), "toml" | "yaml") {
            "mcp_servers"
        } else {
            "mcpServers"
        };
        let servers_key = spec
            .get("servers_key")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(default_key)
            .to_string();
        let entry_style = spec
            .get("entry_style")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("standard")
            .to_string();

        for rel in rel_targets {
            let cfg_path = opts.home.join(&rel);
            let installed = if require_file {
                cfg_path.is_file()
            } else {
                cfg_path.is_file() || dir_found || bin_found || app_found
            };
            let (action, reason) = if !installed {
                ("skip_not_installed".to_string(), Some("not installed".to_string()))
            } else {
                match inspect_config_state(
                    &cfg_path,
                    &fmt,
                    &servers_key,
                    &entry_style,
                    &mcp_command,
                    &mcp_args,
                    &manifest.mcp.forbid_legacy_substrings,
                ) {
                    Ok(act) => (act.to_string(), None),
                    Err(e) => ("skip_invalid".to_string(), Some(e)),
                }
            };
            harness_plans.push(HarnessTargetPlan {
                harness_id: harness_id.clone(),
                harness_name: harness_name.clone(),
                config_path: cfg_path.to_string_lossy().into_owned(),
                format: fmt.clone(),
                servers_key: servers_key.clone(),
                entry_style: entry_style.clone(),
                installed,
                auto_attach,
                action,
                reason,
            });
        }
    }

    // 3. Context pointer auto-discovery
    let context_pointers = discover_context_pointers(&manifest, opts);

    // 4. Deterministic plan_blake3 (excluding volatile discovery_ms)
    let canonical_plan_payload = json!({
        "manifest_blake3": manifest_blake3,
        "service_binary": service_binary,
        "mcp_command": mcp_command,
        "mcp_args": mcp_args,
        "cli_shim": cli_shim,
        "harnesses": harness_plans,
        "context_pointers": context_pointers,
    });
    let plan_blake3 = blake3_hex(
        serde_json::to_string(&canonical_plan_payload)
            .unwrap_or_default()
            .as_bytes(),
    );

    // 5. Check existing receipt for 0-click handoff
    let receipt_path = expand_tokens(&manifest.receipt.path, opts);
    let existing_receipt_matches = fs::read_to_string(&receipt_path)
        .ok()
        .and_then(|s| serde_json::from_str::<BootstrapReceipt>(&s).ok())
        .map(|r| {
            r.schema == RECEIPT_SCHEMA
                && r.manifest_blake3 == manifest_blake3
                && r.mcp_command == mcp_command
                && r.mcp_args == mcp_args
        })
        .unwrap_or(false);

    Ok(BootstrapPlan {
        ok: true,
        schema: manifest.schema,
        manifest_blake3,
        plan_blake3,
        discovery_ms: start.elapsed().as_millis() as u64,
        service_binary,
        service_executable_present: service_present,
        mcp_command,
        mcp_args,
        cli_shim,
        harnesses: harness_plans,
        context_pointers,
        existing_receipt_matches,
        ai_setup_prompt: manifest.ai_setup_prompt,
    })
}

// ------------------------------------------------------------------ Apply (Atomic + Rollback-on-Error)

fn restore_entries_in_reverse(entries: &[BackupFileEntry], backup_dir: &Path) {
    for entry in entries.iter().rev() {
        let p = PathBuf::from(&entry.path);
        if !entry.existed {
            let _ = fs::remove_file(&p);
            continue;
        }
        if entry.kind == "symlink" {
            if let Some(ref target) = entry.pre_symlink_target {
                let _ = atomic_install_symlink(&p, Path::new(target));
            }
        } else if let Some(ref rel) = entry.backup_relpath {
            if let Ok(bytes) = fs::read(backup_dir.join(rel)) {
                let _ = atomic_write_bytes(&p, &bytes, 0o600);
            }
        }
    }
}

pub fn apply(opts: &BootstrapOptions) -> Result<BootstrapApplyResult, String> {
    let (manifest, _) = load_manifest(opts.manifest_path.as_deref())?;
    let planned = plan(opts)?;

    if let Some(ref expected_hash) = opts.plan_hash {
        if expected_hash != &planned.plan_blake3 {
            return Err(format!(
                "plan_hash mismatch (CAS aborted): expected {expected_hash}, got {}",
                planned.plan_blake3
            ));
        }
    }

    let now_ms = now_unix_ms();
    let txn_id = format!("bs-{now_ms}-{}", std::process::id());
    let backups_root = expand_tokens(&manifest.receipt.backups_dir, opts);
    let backup_dir = backups_root.join(&txn_id);
    let backup_manifest_path = backup_dir.join("manifest.json");
    let receipt_path = expand_tokens(&manifest.receipt.path, opts);

    if opts.dry_run {
        let outcomes: Vec<HarnessApplyOutcome> = planned
            .harnesses
            .iter()
            .map(|h| HarnessApplyOutcome {
                harness_id: h.harness_id.clone(),
                config_path: h.config_path.clone(),
                status: match h.action.as_str() {
                    "already_attached" => "already_attached".to_string(),
                    "attach" => "attached".to_string(),
                    "upgrade_from_legacy" => "upgraded".to_string(),
                    _ => "skipped".to_string(),
                },
                reason: h.reason.clone(),
            })
            .collect();
        let receipt = BootstrapReceipt {
            schema: RECEIPT_SCHEMA.to_string(),
            txn_id: txn_id.clone(),
            applied_at_unix_ms: now_ms,
            manifest_blake3: planned.manifest_blake3,
            plan_blake3: planned.plan_blake3,
            service_binary: planned.service_binary,
            cli_shim_path: planned.cli_shim.install_path,
            mcp_command: planned.mcp_command,
            mcp_args: planned.mcp_args,
            attached_harnesses: outcomes,
            mounted_context_pointers: planned.context_pointers,
            backup_manifest_path: backup_manifest_path.to_string_lossy().into_owned(),
        };
        return Ok(BootstrapApplyResult {
            ok: true,
            dry_run: true,
            txn_id,
            receipt_path: receipt_path.to_string_lossy().into_owned(),
            receipt,
        });
    }

    fs::create_dir_all(&backup_dir)
        .map_err(|e| format!("failed to create backup dir {}: {e}", backup_dir.display()))?;

    let mut applied_backups: Vec<BackupFileEntry> = Vec::new();
    let mut backup_idx = 0usize;

    // Step 1: Install/update ~/.local/bin/xdive symlink atomically
    let shim_path = PathBuf::from(&planned.cli_shim.install_path);
    if planned.cli_shim.action != "already_linked" {
        let existed = fs::symlink_metadata(&shim_path).is_ok();
        let pre_link = fs::read_link(&shim_path)
            .ok()
            .map(|p| p.to_string_lossy().into_owned());
        let mut pre_hash = None;
        let mut backup_rel = None;
        let kind = if pre_link.is_some() || !existed {
            "symlink"
        } else {
            if let Ok(bytes) = fs::read(&shim_path) {
                backup_idx += 1;
                let rel = format!("file-{backup_idx}.bak");
                fs::write(backup_dir.join(&rel), &bytes)
                    .map_err(|e| format!("backup write failed: {e}"))?;
                pre_hash = Some(blake3_hex(&bytes));
                backup_rel = Some(rel);
            }
            "file"
        };
        if let Err(e) = atomic_install_symlink(&shim_path, Path::new(&planned.cli_shim.target_path)) {
            restore_entries_in_reverse(&applied_backups, &backup_dir);
            return Err(format!("failed to install CLI shim: {e}"));
        }
        applied_backups.push(BackupFileEntry {
            path: planned.cli_shim.install_path.clone(),
            kind: kind.to_string(),
            existed,
            pre_blake3: pre_hash,
            pre_symlink_target: pre_link,
            backup_relpath: backup_rel,
            post_blake3: None,
            post_symlink_target: Some(planned.cli_shim.target_path.clone()),
        });
    }

    // Step 2: Patch every detected auto-attach harness config (all-or-nothing)
    let mut outcomes: Vec<HarnessApplyOutcome> = Vec::new();
    for h in &planned.harnesses {
        if matches!(h.action.as_str(), "skip_not_installed" | "skip_invalid") {
            outcomes.push(HarnessApplyOutcome {
                harness_id: h.harness_id.clone(),
                config_path: h.config_path.clone(),
                status: "skipped".to_string(),
                reason: h.reason.clone(),
            });
            continue;
        }
        if h.action == "already_attached" {
            outcomes.push(HarnessApplyOutcome {
                harness_id: h.harness_id.clone(),
                config_path: h.config_path.clone(),
                status: "already_attached".to_string(),
                reason: None,
            });
            continue;
        }

        let cfg_path = PathBuf::from(&h.config_path);
        let existed = cfg_path.is_file();
        let mut pre_blake3 = None;
        let mut backup_rel = None;
        if existed {
            let bytes = match fs::read(&cfg_path) {
                Ok(b) => b,
                Err(e) => {
                    restore_entries_in_reverse(&applied_backups, &backup_dir);
                    return Err(format!("failed to read {} for backup: {e}", cfg_path.display()));
                }
            };
            backup_idx += 1;
            let rel = format!("file-{backup_idx}.bak");
            if let Err(e) = fs::write(backup_dir.join(&rel), &bytes) {
                restore_entries_in_reverse(&applied_backups, &backup_dir);
                return Err(format!("failed to save backup for {}: {e}", cfg_path.display()));
            }
            pre_blake3 = Some(blake3_hex(&bytes));
            backup_rel = Some(rel);
        }

        // Refuse writing to read-only file directly (check write permission / parent dir)
        if existed {
            if let Ok(meta) = fs::metadata(&cfg_path) {
                if meta.permissions().mode() & 0o200 == 0 {
                    restore_entries_in_reverse(&applied_backups, &backup_dir);
                    return Err(format!(
                        "target config {} is read-only (mode {:o}); rolled back transaction",
                        cfg_path.display(),
                        meta.permissions().mode() & 0o777
                    ));
                }
            }
        }

        let rendered = match render_updated_config(
            &cfg_path,
            &h.format,
            &h.servers_key,
            &h.entry_style,
            &planned.mcp_command,
            &planned.mcp_args,
        ) {
            Ok(text) => text,
            Err(e) => {
                restore_entries_in_reverse(&applied_backups, &backup_dir);
                return Err(format!("failed to render {}: {e}", cfg_path.display()));
            }
        };

        if let Err(e) = atomic_write_bytes(&cfg_path, rendered.as_bytes(), 0o600) {
            restore_entries_in_reverse(&applied_backups, &backup_dir);
            return Err(format!("failed to write {}: {e}", cfg_path.display()));
        }

        applied_backups.push(BackupFileEntry {
            path: h.config_path.clone(),
            kind: "file".to_string(),
            existed,
            pre_blake3,
            pre_symlink_target: None,
            backup_relpath: backup_rel,
            post_blake3: Some(blake3_hex(rendered.as_bytes())),
            post_symlink_target: None,
        });

        outcomes.push(HarnessApplyOutcome {
            harness_id: h.harness_id.clone(),
            config_path: h.config_path.clone(),
            status: if h.action == "upgrade_from_legacy" {
                "upgraded".to_string()
            } else {
                "attached".to_string()
            },
            reason: None,
        });
    }

    // Step 3: Persist backup manifest atomically
    let backup_manifest = BackupManifest {
        schema: BACKUP_SCHEMA.to_string(),
        txn_id: txn_id.clone(),
        created_at_unix_ms: now_ms,
        plan_blake3: planned.plan_blake3.clone(),
        entries: applied_backups,
    };
    let backup_json = serde_json::to_string_pretty(&backup_manifest)
        .map_err(|e| format!("failed to serialize backup manifest: {e}"))?;
    atomic_write_bytes(&backup_manifest_path, format!("{backup_json}\n").as_bytes(), 0o600)?;

    // Step 4: Persist atomic bootstrap-receipt.json (0600) for 0-click in-app handoff
    let receipt = BootstrapReceipt {
        schema: RECEIPT_SCHEMA.to_string(),
        txn_id: txn_id.clone(),
        applied_at_unix_ms: now_ms,
        manifest_blake3: planned.manifest_blake3,
        plan_blake3: planned.plan_blake3,
        service_binary: planned.service_binary,
        cli_shim_path: planned.cli_shim.install_path,
        mcp_command: planned.mcp_command,
        mcp_args: planned.mcp_args,
        attached_harnesses: outcomes,
        mounted_context_pointers: planned.context_pointers,
        backup_manifest_path: backup_manifest_path.to_string_lossy().into_owned(),
    };
    let receipt_json = serde_json::to_string_pretty(&receipt)
        .map_err(|e| format!("failed to serialize receipt: {e}"))?;
    atomic_write_bytes(&receipt_path, format!("{receipt_json}\n").as_bytes(), 0o600)?;

    Ok(BootstrapApplyResult {
        ok: true,
        dry_run: false,
        txn_id,
        receipt_path: receipt_path.to_string_lossy().into_owned(),
        receipt,
    })
}

// ------------------------------------------------------------------ Verify

pub fn verify(opts: &BootstrapOptions) -> Result<BootstrapVerifyResult, String> {
    let (manifest, manifest_blake3) = load_manifest(opts.manifest_path.as_deref())?;
    let receipt_path = expand_tokens(&manifest.receipt.path, opts);
    let mut checks = Vec::new();
    let mut legacy_count = 0usize;

    let receipt: Option<BootstrapReceipt> = fs::read_to_string(&receipt_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok());
    let receipt_present = receipt.is_some();
    checks.push(VerifyCheck {
        name: "bootstrap_receipt".to_string(),
        ok: receipt
            .as_ref()
            .map(|r| r.schema == RECEIPT_SCHEMA && r.manifest_blake3 == manifest_blake3)
            .unwrap_or(false),
        detail: if receipt_present {
            format!("receipt verified at {}", receipt_path.display())
        } else {
            format!("missing receipt at {}", receipt_path.display())
        },
    });

    // Check CLI shim
    let shim_path = expand_tokens(&manifest.cli_shim.install_path, opts);
    let shim_target = fs::read_link(&shim_path).ok();
    checks.push(VerifyCheck {
        name: "cli_shim".to_string(),
        ok: shim_target.is_some(),
        detail: match shim_target {
            Some(t) => format!("{} -> {}", shim_path.display(), t.display()),
            None => format!("shim missing at {}", shim_path.display()),
        },
    });

    // Check attached harness configs for native Rust MCP & 0 legacy Python refs
    if let Some(ref rec) = receipt {
        let mut seen_paths = BTreeMap::new();
        for h in &rec.attached_harnesses {
            if h.status == "skipped" {
                continue;
            }
            seen_paths.insert(h.config_path.clone(), h.harness_id.clone());
        }
        for (path_str, hid) in seen_paths {
            let p = Path::new(&path_str);
            let raw = fs::read_to_string(p).unwrap_or_default();
            let has_legacy = contains_legacy_mcp(&raw, &manifest.mcp.forbid_legacy_substrings);
            if has_legacy {
                legacy_count += 1;
            }
            let has_native = raw.contains(&rec.mcp_command) && raw.contains("mcp");
            checks.push(VerifyCheck {
                name: format!("harness:{hid}"),
                ok: p.is_file() && has_native && !has_legacy,
                detail: if has_legacy {
                    format!("legacy Python MCP found in {path_str}")
                } else if has_native {
                    format!("native Rust MCP verified in {path_str}")
                } else {
                    format!("missing native MCP entry in {path_str}")
                },
            });
        }
    }

    let all_ok = checks.iter().all(|c| c.ok) && legacy_count == 0;
    Ok(BootstrapVerifyResult {
        ok: all_ok,
        receipt_present,
        legacy_python_mcp_count: legacy_count,
        checks,
    })
}

// ------------------------------------------------------------------ Rollback

pub fn rollback(
    opts: &BootstrapOptions,
    txn_id: Option<&str>,
    force: bool,
) -> Result<BootstrapRollbackResult, String> {
    let (manifest, _) = load_manifest(opts.manifest_path.as_deref())?;
    let receipt_path = expand_tokens(&manifest.receipt.path, opts);
    let backups_root = expand_tokens(&manifest.receipt.backups_dir, opts);

    let resolved_txn = if let Some(t) = txn_id.filter(|s| !s.trim().is_empty()) {
        t.trim().to_string()
    } else {
        let raw = fs::read_to_string(&receipt_path).map_err(|e| {
            format!(
                "no --txn given and cannot read receipt {}: {e}",
                receipt_path.display()
            )
        })?;
        let rec: BootstrapReceipt =
            serde_json::from_str(&raw).map_err(|e| format!("invalid receipt json: {e}"))?;
        rec.txn_id
    };

    let backup_dir = backups_root.join(&resolved_txn);
    let bmanifest_path = backup_dir.join("manifest.json");
    let raw_bm = fs::read_to_string(&bmanifest_path)
        .map_err(|e| format!("cannot read backup manifest {}: {e}", bmanifest_path.display()))?;
    let bm: BackupManifest =
        serde_json::from_str(&raw_bm).map_err(|e| format!("invalid backup manifest: {e}"))?;

    let mut restored = Vec::new();
    let mut removed = Vec::new();
    let mut skipped_modified = Vec::new();

    for entry in bm.entries.iter().rev() {
        let p = PathBuf::from(&entry.path);
        // Check for subsequent manual user edits before overwriting
        if !force {
            if entry.kind == "symlink" {
                let cur = fs::read_link(&p).ok().map(|x| x.to_string_lossy().into_owned());
                if cur != entry.post_symlink_target {
                    skipped_modified.push(entry.path.clone());
                    continue;
                }
            } else if let Some(ref expected_post) = entry.post_blake3 {
                let cur_hash = fs::read(&p).ok().map(|b| blake3_hex(&b));
                if cur_hash.as_deref() != Some(expected_post.as_str()) {
                    skipped_modified.push(entry.path.clone());
                    continue;
                }
            }
        }

        if !entry.existed {
            if fs::symlink_metadata(&p).is_ok() {
                fs::remove_file(&p)
                    .map_err(|e| format!("failed to remove {}: {e}", p.display()))?;
                removed.push(entry.path.clone());
            }
            continue;
        }

        if entry.kind == "symlink" {
            if let Some(ref pre_target) = entry.pre_symlink_target {
                atomic_install_symlink(&p, Path::new(pre_target))?;
                restored.push(entry.path.clone());
            }
        } else if let Some(ref rel) = entry.backup_relpath {
            let bytes = fs::read(backup_dir.join(rel))
                .map_err(|e| format!("missing backup blob {}: {e}", rel))?;
            if let Some(ref expected_pre) = entry.pre_blake3 {
                let actual = blake3_hex(&bytes);
                if &actual != expected_pre {
                    return Err(format!(
                        "backup integrity mismatch for {}: expected {expected_pre}, got {actual}",
                        entry.path
                    ));
                }
            }
            atomic_write_bytes(&p, &bytes, 0o600)?;
            restored.push(entry.path.clone());
        }
    }

    if skipped_modified.is_empty() && receipt_path.is_file() {
        let _ = fs::remove_file(&receipt_path);
    }

    Ok(BootstrapRollbackResult {
        ok: skipped_modified.is_empty(),
        txn_id: resolved_txn,
        restored,
        removed,
        skipped_modified,
    })
}

// ------------------------------------------------------------------ Tests (Hostile Gates)

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = env::temp_dir().join(format!(
            "xdive-bootstrap-test-{}-{tag}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_exec(path: &Path) {
        if let Some(p) = path.parent() {
            fs::create_dir_all(p).unwrap();
        }
        fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn write_test_catalog(dir: &Path) -> PathBuf {
        let cat = dir.join("agent-harnesses.json");
        fs::write(
            &cat,
            serde_json::to_string_pretty(&json!({
                "harnesses": [
                    {
                        "id": "claude-code",
                        "name": "Claude Code",
                        "binaries": ["claude"],
                        "mcp_config": {
                            "config_path": ".claude.json",
                            "detect_dirs": [".claude"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "stdio_type",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "codex",
                        "name": "Codex",
                        "binaries": ["codex"],
                        "mcp_config": {
                            "config_path": ".codex/config.toml",
                            "detect_dirs": [".codex"],
                            "format": "toml",
                            "servers_key": "mcp_servers",
                            "entry_style": "toml_table",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "antigravity",
                        "name": "Antigravity",
                        "binaries": ["agy"],
                        "app_bundles": ["Antigravity.app"],
                        "mcp_config": {
                            "config_path": ".gemini/config/mcp_config.json",
                            "targets": [
                                ".gemini/config/mcp_config.json",
                                ".gemini/antigravity/mcp_config.json"
                            ],
                            "detect_dirs": [".gemini", ".gemini/antigravity"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "standard",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "claude-desktop",
                        "name": "Claude Desktop",
                        "app_bundles": ["Claude.app"],
                        "mcp_config": {
                            "config_path": "Library/Application Support/Claude/claude_desktop_config.json",
                            "detect_dirs": ["Library/Application Support/Claude"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "standard",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "opencode",
                        "name": "OpenCode",
                        "binaries": ["opencode"],
                        "mcp_config": {
                            "config_path": ".config/opencode/opencode.json",
                            "detect_dirs": [".config/opencode"],
                            "require_config_file": false,
                            "format": "json",
                            "servers_key": "mcp",
                            "entry_style": "opencode_local",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "gemini-cli",
                        "name": "Gemini CLI",
                        "binaries": ["gemini"],
                        "mcp_config": {
                            "config_path": ".gemini/settings.json",
                            "detect_dirs": [".gemini"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "standard",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "hermes",
                        "name": "Hermes",
                        "binaries": ["hermes"],
                        "mcp_config": {
                            "config_path": ".hermes/config.yaml",
                            "detect_dirs": [".hermes"],
                            "format": "yaml",
                            "servers_key": "mcp_servers",
                            "entry_style": "yaml_map",
                            "auto_attach": true
                        }
                    }
                ]
            }))
            .unwrap(),
        )
        .unwrap();
        cat
    }

    #[test]
    fn full_plan_apply_verify_rollback_lifecycle_and_legacy_python_upgrade() {
        let tmp = temp_root("lifecycle");
        let home = tmp.join("home");
        let ws = tmp.join("workspace");
        let apps = tmp.join("Applications");
        let fake_bin = tmp.join("bin");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&ws).unwrap();
        fs::create_dir_all(&apps).unwrap();
        fs::create_dir_all(&fake_bin).unwrap();

        let service = apps.join("xdive.app/Contents/MacOS/xdive-service");
        make_exec(&service);
        fs::create_dir_all(apps.join("Claude.app")).unwrap();
        make_exec(&fake_bin.join("opencode"));

        // Seed existing harnesses, including legacy Python MCP entry in Codex & Claude Code
        fs::create_dir_all(home.join(".claude")).unwrap();
        fs::write(
            home.join(".claude.json"),
            r#"{"mcpServers":{"xdive":{"type":"stdio","command":"/Applications/xdive.app/Contents/Resources/brain/python/bin/python3","args":["-I","-B","-m","xdive.cli","mcp"]},"other":{"command":"echo","args":["ok"]}}}"#,
        )
        .unwrap();
        fs::create_dir_all(home.join(".codex")).unwrap();
        fs::write(
            home.join(".codex/config.toml"),
            "[mcp_servers.xdive]\ncommand = \"python3\"\nargs = [\"-I\", \"-B\", \"-m\", \"xdive.cli\", \"mcp\"]\n",
        )
        .unwrap();
        fs::create_dir_all(home.join(".gemini/antigravity")).unwrap();
        fs::create_dir_all(home.join(".hermes")).unwrap();

        // Seed user rules/skills to verify read-only pointer auto-discovery
        fs::write(home.join(".claude/CLAUDE.md"), "# User Claude Rules\nBe concise.\n").unwrap();
        fs::write(ws.join("AGENTS.md"), "# Repo Agents\nDo tests.\n").unwrap();

        let catalog = write_test_catalog(&tmp);
        let opts = BootstrapOptions {
            home: home.clone(),
            workspace: Some(ws.clone()),
            data_dir: None,
            apps_dirs: vec![apps.clone()],
            path_env: Some(fake_bin.to_string_lossy().into_owned()),
            service_binary_override: Some(service.clone()),
            catalog_path: Some(catalog),
            manifest_path: None,
            harnesses: None,
            plan_hash: None,
            dry_run: false,
        };

        // 1. Plan
        let p = plan(&opts).unwrap();
        assert!(p.ok);
        assert_eq!(p.mcp_command, service.to_string_lossy());
        assert_eq!(p.mcp_args, vec!["mcp"]);
        assert_eq!(p.cli_shim.action, "install");
        assert!(p
            .harnesses
            .iter()
            .any(|h| h.harness_id == "claude-code" && h.action == "upgrade_from_legacy"));
        assert!(p
            .harnesses
            .iter()
            .any(|h| h.harness_id == "codex" && h.action == "upgrade_from_legacy"));
        // Antigravity dual-target
        let agy_targets: Vec<&str> = p
            .harnesses
            .iter()
            .filter(|h| h.harness_id == "antigravity")
            .map(|h| h.config_path.as_str())
            .collect();
        assert_eq!(agy_targets.len(), 2);
        // Claude Desktop + OpenCode clean install + Gemini CLI
        assert!(p
            .harnesses
            .iter()
            .any(|h| h.harness_id == "claude-desktop" && h.action == "attach"));
        assert!(p
            .harnesses
            .iter()
            .any(|h| h.harness_id == "opencode" && h.action == "attach"));
        assert!(p
            .harnesses
            .iter()
            .any(|h| h.harness_id == "gemini-cli" && h.action == "attach"));
        // Context pointers discovered read-only with trust tiers
        assert!(p
            .context_pointers
            .iter()
            .any(|c| c.id == "claude-global-rules" && c.trust_tier == "owner_trusted"));
        assert!(p
            .context_pointers
            .iter()
            .any(|c| c.id == "workspace-agents-md" && c.trust_tier == "workspace_untrusted"));

        // 2. Apply with CAS plan_hash
        let mut apply_opts = opts.clone();
        apply_opts.plan_hash = Some(p.plan_blake3.clone());
        let applied = apply(&apply_opts).unwrap();
        assert!(applied.ok);
        assert!(Path::new(&applied.receipt_path).is_file());

        // Verify ~/.local/bin/xdive symlink points to service
        assert_eq!(fs::read_link(home.join(".local/bin/xdive")).unwrap(), service);

        // Verify zero legacy Python MCP remains across all upgraded/created configs
        let claude_after = fs::read_to_string(home.join(".claude.json")).unwrap();
        assert!(!claude_after.contains("xdive.cli"));
        assert!(claude_after.contains("xdive-service"));
        assert!(claude_after.contains("\"other\""));

        let codex_after = fs::read_to_string(home.join(".codex/config.toml")).unwrap();
        assert!(!codex_after.contains("xdive.cli"));
        assert!(codex_after.contains("args = [\"mcp\"]"));

        assert!(home.join(".gemini/config/mcp_config.json").is_file());
        assert!(home.join(".gemini/antigravity/mcp_config.json").is_file());
        assert!(home
            .join("Library/Application Support/Claude/claude_desktop_config.json")
            .is_file());
        assert!(home.join(".config/opencode/opencode.json").is_file());
        assert!(home.join(".gemini/settings.json").is_file());
        assert!(home.join(".hermes/config.yaml").is_file());

        // 3. Verify passes with 0 legacy python MCP
        let ver = verify(&opts).unwrap();
        assert!(ver.ok, "verify checks failed: {:?}", ver.checks);
        assert_eq!(ver.legacy_python_mcp_count, 0);

        // 4. Subsequent plan recognizes 0-click receipt match & idempotency
        let p2 = plan(&opts).unwrap();
        assert!(p2.existing_receipt_matches);
        assert_eq!(p2.cli_shim.action, "already_linked");
        assert!(p2
            .harnesses
            .iter()
            .all(|h| h.action == "already_attached"));

        // 5. Rollback refuses to clobber manual user edit without force
        let claude_path = home.join(".claude.json");
        let modified = format!("{claude_after}\n");
        fs::write(&claude_path, &modified).unwrap();
        let rb_safe = rollback(&opts, None, false).unwrap();
        assert!(!rb_safe.ok);
        assert!(rb_safe
            .skipped_modified
            .iter()
            .any(|s| s.ends_with(".claude.json")));

        // 6. Force rollback restores exact pre-state
        let rb_force = rollback(&opts, Some(&applied.txn_id), true).unwrap();
        assert!(rb_force.ok);
        assert!(fs::read_to_string(&claude_path).unwrap().contains("xdive.cli"));
        assert!(fs::symlink_metadata(home.join(".local/bin/xdive")).is_err());
        assert!(!home.join(".config/opencode/opencode.json").exists());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn partial_failure_on_readonly_target_rolls_back_all_prior_writes() {
        let tmp = temp_root("readonly-rollback");
        let home = tmp.join("home");
        fs::create_dir_all(home.join(".claude")).unwrap();
        fs::create_dir_all(home.join(".codex")).unwrap();
        let claude_path = home.join(".claude.json");
        let codex_path = home.join(".codex/config.toml");
        let orig_claude = "{\"mcpServers\":{}}\n";
        let orig_codex = "model = \"gpt-5\"\n";
        fs::write(&claude_path, orig_claude).unwrap();
        fs::write(&codex_path, orig_codex).unwrap();
        // Make codex config read-only (0444) to trigger mid-transaction failure
        fs::set_permissions(&codex_path, fs::Permissions::from_mode(0o444)).unwrap();

        let service = tmp.join("xdive-service");
        make_exec(&service);
        let catalog = write_test_catalog(&tmp);
        let opts = BootstrapOptions {
            home: home.clone(),
            workspace: None,
            data_dir: None,
            apps_dirs: vec![],
            path_env: Some(String::new()),
            service_binary_override: Some(service),
            catalog_path: Some(catalog),
            manifest_path: None,
            harnesses: Some(vec!["claude-code".into(), "codex".into()]),
            plan_hash: None,
            dry_run: false,
        };

        let err = apply(&opts).unwrap_err();
        assert!(err.contains("read-only"));

        // Restore write bit so cleanup works, then verify atomic rollback
        fs::set_permissions(&codex_path, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(fs::read_to_string(&claude_path).unwrap(), orig_claude);
        assert!(fs::symlink_metadata(home.join(".local/bin/xdive")).is_err());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn manifest_and_ai_clients_have_zero_home_leaks_and_zero_legacy_python() {
        assert!(!EMBEDDED_MANIFEST_JSON.contains("/Users/"));
        assert!(!EMBEDDED_AI_CLIENTS_JSON.contains("/Users/"));
        let (manifest, _) = load_manifest(None).unwrap();
        assert_eq!(manifest.schema, "trillion.bootstrap-manifest.v1");
        assert!(!manifest.verification.allow_quarantine_bypass);
        assert_eq!(manifest.mcp.args, vec!["mcp"]);
        let clients = load_ai_clients_json().unwrap();
        let arr = clients["clients"].as_array().unwrap();
        assert!(arr.iter().any(|c| c["id"] == "chatgpt-web"));
        assert!(arr.iter().any(|c| c["id"] == "claude-web"));
        assert!(arr.iter().any(|c| c["id"] == "claude-code"));
        assert!(arr.iter().any(|c| c["id"] == "codex"));
        assert!(arr.iter().any(|c| c["id"] == "cursor"));
    }
}
