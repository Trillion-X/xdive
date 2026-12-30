//! Live open-DATA model catalog HTTP/TLS fetcher, parser, ranker, strict atomic cache,
//! vendor registry, and loopback guard (`catalog.py` + `vendors.py` + `loopback.py` parity).
//!
//! Patterns applied:
//! - Pattern 5: `VendorRegistry` loaded from `read-data/vendors.json` + `validate()`
//! - Pattern 12: Strict cached model validation + 16 MiB streaming `CATALOG_MAX_BYTES` cap + vendor path-traversal guard
//! - Pattern 62: Circuit breaker protection for remote catalog refreshes with stale-cache fallback
//! - Pattern 81: `CatalogParserRegistry` (`BTreeMap<String, Arc<dyn CatalogParser>>`) — zero closed vendor enums!

use crate::circuit_breaker::{CircuitBreakerConfig, CircuitBreakerRegistry};
use crate::errors::{Result, RouterError, RouterErrorCode};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

pub const DEFAULT_VENDORS_JSON: &str = include_str!("../../../read-data/vendors.json");
pub const DEFAULT_TESTED_MODELS_JSON: &str = include_str!("../../../read-data/tested-models.json");
pub const CATALOG_TTL_S: f64 = 24.0 * 3600.0;
pub const CATALOG_MAX_BYTES: usize = 16 * 1024 * 1024;
pub const CATALOG_TIMEOUT_SECS: u64 = 15;
pub const CATALOG_USER_AGENT: &str = "model-catalog/1";

static CAT_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Loopback host verification (`loopback.py` parity, including IPv4-mapped IPv6 `::ffff:127.0.0.1`).
pub fn is_loopback(host: Option<&str>) -> bool {
    let Some(raw) = host else {
        return false;
    };
    let name = raw
        .trim()
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_lowercase();
    let name = name.trim_end_matches('.');
    if name == "localhost" {
        return true;
    }
    let Ok(ip) = name.parse::<IpAddr>() else {
        return false;
    };
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                mapped.is_loopback()
            } else {
                v6.is_loopback()
            }
        }
    }
}

/// Validate a vendor key before using it in cache file paths or lookups (blocks `..`, `/`, `\`, NUL).
pub fn validate_vendor_name(vendor: &str) -> Result<&str> {
    let trimmed = vendor.trim();
    if trimmed.is_empty()
        || trimmed.contains("..")
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains('\0')
        || !trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return Err(RouterError::new(
            RouterErrorCode::UnknownCatalogVendor,
            "invalid_vendor_name",
            format!("invalid vendor identifier '{vendor}'"),
        ));
    }
    Ok(trimmed)
}

/// Format epoch seconds as `"YYYY-MM-DD HH:MM UTC"` (pure Rust Howard Hinnant civil calendar, zero deps).
pub fn format_utc_ymdh_m(unix_seconds: f64) -> String {
    let secs = if unix_seconds.is_finite() {
        unix_seconds.floor() as i64
    } else {
        0
    };
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let hour = sod / 3600;
    let minute = (sod % 3600) / 60;

    // Howard Hinnant's civil_from_days algorithm (exact proleptic Gregorian)
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02} {hour:02}:{minute:02} UTC")
}

/// Distinguish an absent `key_vendor` field (`None`) from an explicit JSON `null` (`Some(None)`).
fn deserialize_opt_opt<'de, D>(deserializer: D) -> std::result::Result<Option<Option<String>>, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Some(Option::<String>::deserialize(deserializer)?))
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct VendorRow {
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub module: Option<String>,
    #[serde(default)]
    pub key_env: Option<Vec<String>>,
    #[serde(default)]
    pub base_url: Option<String>,
    #[serde(default)]
    pub cli_key: Option<bool>,
    #[serde(default)]
    pub ping_model: Option<String>,
    #[serde(default)]
    pub app_names: Option<Vec<String>>,
    /// `None` => field absent (key_vendor defaults to vendor itself);
    /// `Some(None)` => explicit `"key_vendor": null` (keyless / no key vendor);
    /// `Some(Some(s))` => explicit alias to another vendor's key.
    #[serde(default, deserialize_with = "deserialize_opt_opt")]
    pub key_vendor: Option<Option<String>>,
    #[serde(default)]
    pub catalog: Option<bool>,
    #[serde(default)]
    pub warm: Option<bool>,
    #[serde(default)]
    pub model_optional: Option<bool>,
    #[serde(default)]
    pub keyless: Option<bool>,
    #[serde(default)]
    pub live: Option<String>,
    #[serde(default)]
    pub live_default_model: Option<String>,
    #[serde(default)]
    pub note: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VendorsDocument {
    #[serde(default)]
    pub about: String,
    pub vendors: BTreeMap<String, VendorRow>,
    #[serde(default)]
    pub agent_clis: Vec<Value>,
}

/// Pattern 5 & Pattern 81: Open-DATA vendor table loaded from `read-data/vendors.json`.
#[derive(Debug, Clone)]
pub struct VendorRegistry {
    doc: VendorsDocument,
}

impl VendorRegistry {
    pub fn default_registry() -> Result<Self> {
        let doc: VendorsDocument = serde_json::from_str(DEFAULT_VENDORS_JSON).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "vendors_parse_error",
                format!("failed to parse embedded vendors.json: {e}"),
            )
        })?;
        let reg = Self { doc };
        reg.validate()?;
        Ok(reg)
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
        let doc: VendorsDocument = serde_json::from_str(&raw).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "vendors_parse_error",
                format!("invalid JSON in {}: {e}", p.display()),
            )
        })?;
        let reg = Self { doc };
        reg.validate()?;
        Ok(reg)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = crate::resolve_read_data_file("vendors.json") {
            return Self::from_file(&relative);
        }
        Self::default_registry()
    }

    pub fn validate(&self) -> Result<()> {
        if self.doc.vendors.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "empty_vendors",
                "vendors.json must declare at least one vendor",
            ));
        }
        Ok(())
    }

    pub fn row(&self, vendor: &str) -> Option<&VendorRow> {
        self.doc.vendors.get(vendor)
    }

    pub fn label(&self, vendor: &str) -> String {
        self.row(vendor)
            .and_then(|r| r.label.clone())
            .unwrap_or_else(|| vendor.to_string())
    }

    pub fn warm(&self, vendor: &str) -> bool {
        self.row(vendor).and_then(|r| r.warm) == Some(true)
    }

    pub fn model_optional(&self, vendor: &str) -> bool {
        self.row(vendor).and_then(|r| r.model_optional) == Some(true)
    }

    pub fn keyless(&self, vendor: &str) -> bool {
        self.row(vendor).and_then(|r| r.keyless) == Some(true)
    }

    pub fn base_url(&self, vendor: &str) -> Option<&str> {
        self.row(vendor).and_then(|r| r.base_url.as_deref())
    }

    pub fn base_url_table(&self) -> BTreeMap<String, String> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.base_url.clone().map(|u| (k.clone(), u)))
            .collect()
    }

    /// Returns `Some(key_vendor)` when the vendor uses a key (defaulting to `vendor` itself if
    /// `key_vendor` is omitted), or `None` when the row explicitly sets `"key_vendor": null`.
    pub fn key_vendor_of(&self, vendor: &str) -> Option<String> {
        match self.row(vendor) {
            Some(r) => match &r.key_vendor {
                Some(explicit) => explicit.clone(),
                None => Some(vendor.to_string()),
            },
            None => Some(vendor.to_string()),
        }
    }

    pub fn key_env_table(&self) -> BTreeMap<String, Vec<String>> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.key_env.clone().map(|v| (k.clone(), v)))
            .collect()
    }

    pub fn cli_key_env_table(&self) -> BTreeMap<String, String> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| {
                if r.cli_key == Some(true) {
                    r.key_env
                        .as_ref()
                        .and_then(|envs| envs.first())
                        .map(|first| (k.clone(), first.clone()))
                } else {
                    None
                }
            })
            .collect()
    }

    pub fn ping_table(&self) -> BTreeMap<String, String> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.ping_model.clone().map(|p| (k.clone(), p)))
            .collect()
    }

    pub fn app_name_table(&self) -> BTreeMap<String, String> {
        let mut map = BTreeMap::new();
        for (vendor, r) in &self.doc.vendors {
            if let Some(names) = &r.app_names {
                for n in names {
                    map.insert(n.clone(), vendor.clone());
                }
            }
        }
        map
    }

    pub fn live_modules(&self) -> BTreeMap<String, String> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.live.clone().map(|l| (k.clone(), l)))
            .collect()
    }

    pub fn live_default_model(&self) -> Result<String> {
        let matches: Vec<(&String, &String)> = self
            .doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.live_default_model.as_ref().map(|m| (k, m)))
            .collect();
        if matches.len() != 1 {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_live_default",
                format!(
                    "vendors.json must name exactly one live_default_model, found {}",
                    matches.len()
                ),
            ));
        }
        Ok(matches[0].1.clone())
    }

    pub fn live_default(&self) -> Result<String> {
        let matches: Vec<(&String, &String)> = self
            .doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.live_default_model.as_ref().map(|m| (k, m)))
            .collect();
        if matches.len() != 1 {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_live_default",
                format!(
                    "vendors.json must name exactly one live_default_model, found {}",
                    matches.len()
                ),
            ));
        }
        Ok(format!("{}:{}", matches[0].0, matches[0].1))
    }

    pub fn catalog_vendors(&self) -> Vec<String> {
        self.doc
            .vendors
            .iter()
            .filter(|(_, r)| r.catalog == Some(true))
            .map(|(k, _)| k.clone())
            .collect()
    }

    pub fn planner_modules(&self) -> BTreeMap<String, String> {
        self.doc
            .vendors
            .iter()
            .filter_map(|(k, r)| r.module.clone().map(|m| (k.clone(), m)))
            .collect()
    }

    pub fn catalog_url(&self, vendor: &str, base_url_override: Option<&str>) -> Result<String> {
        validate_vendor_name(vendor)?;
        let is_cat = self.row(vendor).and_then(|r| r.catalog) == Some(true);
        if !is_cat {
            let allowed = self.catalog_vendors().join(", ");
            return Err(RouterError::new(
                RouterErrorCode::UnknownCatalogVendor,
                "unknown_catalog_vendor",
                format!("no public catalog for '{vendor}'; pick one of: {allowed}"),
            ));
        }
        let base = base_url_override
            .or_else(|| self.base_url(vendor))
            .ok_or_else(|| {
                RouterError::new(
                    RouterErrorCode::ConfigValidationError,
                    "missing_base_url",
                    format!("vendor '{vendor}' has no configured base_url"),
                )
            })?;
        Ok(format!("{}/models", base.trim_end_matches('/')))
    }

    pub fn agent_cli_rows(&self) -> &[Value] {
        &self.doc.agent_clis
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelEntry {
    pub id: String,
    pub name: String,
    pub vision: bool,
    pub tools: bool,
    #[serde(default)]
    pub context: u64,
    #[serde(default)]
    pub tested: bool,
}

impl ModelEntry {
    pub fn can_drive(&self) -> bool {
        self.vision && self.tools
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CatalogSnapshot {
    pub vendor: String,
    pub models: Vec<ModelEntry>,
    pub fetched_at: f64,
    pub source: String,
}

impl CatalogSnapshot {
    pub fn date(&self) -> String {
        format_utc_ymdh_m(self.fetched_at)
    }

    pub fn filtered(&self, require_vision: bool, require_tools: bool) -> Vec<ModelEntry> {
        self.models
            .iter()
            .filter(|m| (!require_vision || m.vision) && (!require_tools || m.tools))
            .cloned()
            .collect()
    }

    /// Rank models deterministically: tested first, can_drive first, largest context, then id asc.
    pub fn ranked(&self, require_vision: bool, require_tools: bool) -> Vec<ModelEntry> {
        let mut list = self.filtered(require_vision, require_tools);
        list.sort_by(|a, b| {
            b.tested
                .cmp(&a.tested)
                .then_with(|| b.can_drive().cmp(&a.can_drive()))
                .then_with(|| b.context.cmp(&a.context))
                .then_with(|| a.id.cmp(&b.id))
        });
        list
    }

    /// JSON shape expected by apps (`catalog.py:to_json` parity).
    pub fn to_json(&self, models: &[ModelEntry]) -> Value {
        json!({
            "vendor": self.vendor,
            "fetched_at": self.date(),
            "source": self.source,
            "models": models,
        })
    }
}

// ---------------------------------------------------------------------------
// Real Pure-Rust HTTP/HTTPS Public Catalog Fetcher (zero proxies, zero auth,
// zero redirects, 16 MiB streaming cap)
// ---------------------------------------------------------------------------

fn shared_tls_config() -> Result<Arc<ClientConfig>> {
    static CFG: OnceLock<std::result::Result<Arc<ClientConfig>, String>> = OnceLock::new();
    let res = CFG.get_or_init(|| {
        let mut root_store = RootCertStore::empty();
        let native = rustls_native_certs::load_native_certs();
        for cert in native.certs {
            let _ = root_store.add(cert);
        }
        if root_store.is_empty() {
            return Err("no native TLS root certificates available".to_string());
        }
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("tls protocol config failed: {e}"))?
            .with_root_certificates(root_store)
            .with_no_client_auth();
        Ok(Arc::new(config))
    });
    match res {
        Ok(c) => Ok(c.clone()),
        Err(msg) => Err(RouterError::new(
            RouterErrorCode::AdapterInvocationFailed,
            "tls_init_failed",
            msg.clone(),
        )),
    }
}

enum CatalogStream {
    Plain(TcpStream),
    Tls(Box<StreamOwned<ClientConnection, TcpStream>>),
}

impl Read for CatalogStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.read(buf),
            Self::Tls(s) => s.read(buf),
        }
    }
}

impl Write for CatalogStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.write(buf),
            Self::Tls(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Plain(s) => s.flush(),
            Self::Tls(s) => s.flush(),
        }
    }
}

struct ParsedCatalogUrl {
    https: bool,
    host: String,
    port: u16,
    path_and_query: String,
    host_header: String,
}

fn parse_catalog_url(url: &str) -> Result<ParsedCatalogUrl> {
    let trimmed = url.trim();
    let (https, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        (false, r)
    } else {
        return Err(RouterError::new(
            RouterErrorCode::OpenSchemeRefused,
            "invalid_catalog_url",
            "catalog URL must use http:// or https://",
        ));
    };
    let (authority, path_raw) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/"),
    };
    if authority.is_empty() || authority.contains('@') {
        return Err(RouterError::new(
            RouterErrorCode::OpenInvalidUrl,
            "invalid_catalog_authority",
            "catalog URL must not contain userinfo or empty host",
        ));
    }
    let default_port = if https { 443 } else { 80 };
    let (host, port) = if authority.starts_with('[') {
        let end = authority.find(']').ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::OpenInvalidUrl,
                "invalid_ipv6_host",
                "malformed IPv6 host in catalog URL",
            )
        })?;
        let h = &authority[1..end];
        let tail = &authority[end + 1..];
        let p = if let Some(ps) = tail.strip_prefix(':') {
            ps.parse::<u16>().map_err(|_| {
                RouterError::new(
                    RouterErrorCode::OpenInvalidUrl,
                    "invalid_port",
                    "invalid port in catalog URL",
                )
            })?
        } else {
            default_port
        };
        (h.to_string(), p)
    } else if let Some((h, ps)) = authority.rsplit_once(':') {
        let p = ps.parse::<u16>().map_err(|_| {
            RouterError::new(
                RouterErrorCode::OpenInvalidUrl,
                "invalid_port",
                "invalid port in catalog URL",
            )
        })?;
        (h.to_string(), p)
    } else {
        (authority.to_string(), default_port)
    };
    if host.is_empty() {
        return Err(RouterError::new(
            RouterErrorCode::OpenInvalidUrl,
            "empty_host",
            "empty host in catalog URL",
        ));
    }
    let host_header = if port == default_port {
        host.clone()
    } else {
        format!("{host}:{port}")
    };
    Ok(ParsedCatalogUrl {
        https,
        host,
        port,
        path_and_query: path_raw.to_string(),
        host_header,
    })
}

fn decode_chunked(raw: &[u8], max_bytes: usize) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < raw.len() {
        let Some(crlf) = raw[pos..].windows(2).position(|w| w == b"\r\n") else {
            break;
        };
        let size_line = std::str::from_utf8(&raw[pos..pos + crlf]).unwrap_or("");
        let size_hex = size_line.split(';').next().unwrap_or("").trim();
        let chunk_len = usize::from_str_radix(size_hex, 16).map_err(|_| {
            RouterError::new(
                RouterErrorCode::CatalogParseError,
                "invalid_chunked_encoding",
                "malformed chunked HTTP response",
            )
        })?;
        pos += crlf + 2;
        if chunk_len == 0 {
            break;
        }
        if out.len().saturating_add(chunk_len) > max_bytes {
            return Err(RouterError::new(
                RouterErrorCode::CatalogSizeExceeded,
                "catalog_size_exceeded",
                format!("catalog is larger than {} MB", max_bytes / (1024 * 1024)),
            ));
        }
        if pos + chunk_len > raw.len() {
            return Err(RouterError::new(
                RouterErrorCode::CatalogParseError,
                "truncated_chunked_body",
                "truncated chunked HTTP response",
            ));
        }
        out.extend_from_slice(&raw[pos..pos + chunk_len]);
        pos += chunk_len;
        if pos + 2 <= raw.len() && &raw[pos..pos + 2] == b"\r\n" {
            pos += 2;
        }
    }
    Ok(out)
}

/// Pure-Rust HTTP/HTTPS GET of a public model catalog (`catalog.py:fetch` parity).
///
/// Sends ONLY `Host`, `User-Agent: model-catalog/1`, `Accept: application/json`, and
/// `Connection: close`: zero keys, zero cookies, zero env proxies (`trust_env=False`),
/// zero redirects (`follow_redirects=False`), and strict streaming `CATALOG_MAX_BYTES` (16 MiB) cap.
pub fn fetch_catalog_url(url: &str) -> Result<Value> {
    fetch_catalog_url_with_limits(url, CATALOG_MAX_BYTES, Duration::from_secs(CATALOG_TIMEOUT_SECS))
}

pub fn fetch_catalog_url_with_limits(url: &str, max_bytes: usize, timeout: Duration) -> Result<Value> {
    let parsed = parse_catalog_url(url)?;
    let addr = (parsed.host.as_str(), parsed.port)
        .to_socket_addrs()
        .map_err(|e| {
            RouterError::new(
                RouterErrorCode::AdapterInvocationFailed,
                "dns_resolution_failed",
                format!("could not resolve {}: {e}", parsed.host),
            )
        })?
        .next()
        .ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::AdapterInvocationFailed,
                "dns_empty",
                format!("no addresses resolved for {}", parsed.host),
            )
        })?;

    let tcp = TcpStream::connect_timeout(&addr, timeout).map_err(|e| {
        RouterError::new(
            RouterErrorCode::AdapterInvocationFailed,
            "connect_failed",
            format!("connect to {} failed: {e}", parsed.host),
        )
    })?;
    let _ = tcp.set_read_timeout(Some(timeout));
    let _ = tcp.set_write_timeout(Some(timeout));

    let mut stream = if parsed.https {
        let cfg = shared_tls_config()?;
        let server_name = ServerName::try_from(parsed.host.clone()).map_err(|e| {
            RouterError::new(
                RouterErrorCode::OpenInvalidUrl,
                "invalid_tls_server_name",
                format!("invalid TLS host '{}': {e}", parsed.host),
            )
        })?;
        let conn = ClientConnection::new(cfg, server_name).map_err(|e| {
            RouterError::new(
                RouterErrorCode::AdapterInvocationFailed,
                "tls_handshake_init_failed",
                format!("TLS connection init to {} failed: {e}", parsed.host),
            )
        })?;
        CatalogStream::Tls(Box::new(StreamOwned::new(conn, tcp)))
    } else {
        CatalogStream::Plain(tcp)
    };

    let req = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: {}\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
        parsed.path_and_query, parsed.host_header, CATALOG_USER_AGENT
    );
    stream.write_all(req.as_bytes()).map_err(|e| {
        RouterError::new(
            RouterErrorCode::AdapterInvocationFailed,
            "http_write_failed",
            format!("failed sending catalog request to {}: {e}", parsed.host),
        )
    })?;
    let _ = stream.flush();

    // Stream response up to header + max_bytes + small framing overhead
    let hard_cap = max_bytes.saturating_add(64 * 1024);
    let mut raw = Vec::new();
    let mut buf = [0u8; 8192];
    let mut header_end: Option<usize> = None;
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                raw.extend_from_slice(&buf[..n]);
                if header_end.is_none() {
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                    } else if raw.len() > 64 * 1024 {
                        return Err(RouterError::new(
                            RouterErrorCode::CatalogSizeExceeded,
                            "headers_too_large",
                            format!("HTTP headers from {} exceeded 64 KB", parsed.host),
                        ));
                    }
                }
                if let Some(h_end) = header_end {
                    if raw.len().saturating_sub(h_end) > max_bytes {
                        return Err(RouterError::new(
                            RouterErrorCode::CatalogSizeExceeded,
                            "catalog_size_exceeded",
                            format!(
                                "catalog from {} is larger than {} bytes",
                                parsed.host, max_bytes
                            ),
                        ));
                    }
                } else if raw.len() > hard_cap {
                    return Err(RouterError::new(
                        RouterErrorCode::CatalogSizeExceeded,
                        "catalog_size_exceeded",
                        format!("catalog from {} exceeded size cap", parsed.host),
                    ));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => {
                return Err(RouterError::new(
                    RouterErrorCode::AdapterInvocationFailed,
                    "http_read_failed",
                    format!("error reading catalog from {}: {e}", parsed.host),
                ));
            }
        }
    }

    let h_end = header_end.ok_or_else(|| {
        RouterError::new(
            RouterErrorCode::CatalogParseError,
            "invalid_http_response",
            format!("malformed HTTP response from {}", parsed.host),
        )
    })?;
    let head_str = std::str::from_utf8(&raw[..h_end - 4]).unwrap_or("");
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status_code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);

    if (300..400).contains(&status_code) {
        return Err(RouterError::new(
            RouterErrorCode::CatalogParseError,
            "redirect_refused",
            format!(
                "HTTP {status_code} redirect from {} refused (follow_redirects=false)",
                parsed.host
            ),
        ));
    }
    if status_code == 0 || status_code >= 400 {
        let code = if status_code >= 500 || status_code == 429 || status_code == 0 {
            RouterErrorCode::AdapterInvocationFailed
        } else {
            RouterErrorCode::CatalogParseError
        };
        return Err(RouterError::new(
            code,
            "http_error_status",
            format!("HTTP {status_code} from {}", parsed.host),
        ));
    }

    let mut is_chunked = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("transfer-encoding")
                && v.to_lowercase().contains("chunked")
            {
                is_chunked = true;
            }
        }
    }

    let body_raw = &raw[h_end..];
    let body_bytes = if is_chunked {
        decode_chunked(body_raw, max_bytes)?
    } else {
        body_raw.to_vec()
    };

    if body_bytes.len() > max_bytes {
        return Err(RouterError::new(
            RouterErrorCode::CatalogSizeExceeded,
            "catalog_size_exceeded",
            format!("catalog from {} is larger than {} bytes", parsed.host, max_bytes),
        ));
    }

    serde_json::from_slice(&body_bytes).map_err(|_| {
        RouterError::new(
            RouterErrorCode::CatalogParseError,
            "catalog_not_json",
            format!("catalog from {} is not JSON", parsed.host),
        )
    })
}

// ---------------------------------------------------------------------------
// Open-DATA Catalog Parsers (Pattern 81)
// ---------------------------------------------------------------------------

pub trait CatalogParser: Send + Sync {
    fn parser_id(&self) -> &str;
    fn parse_entry(&self, entry: &serde_json::Map<String, Value>) -> Option<ModelEntry>;
}

pub struct OpenRouterCatalogParser;
impl CatalogParser for OpenRouterCatalogParser {
    fn parser_id(&self) -> &str {
        "openrouter"
    }
    fn parse_entry(&self, entry: &serde_json::Map<String, Value>) -> Option<ModelEntry> {
        let id = entry.get("id")?.as_str()?.trim();
        if id.is_empty() {
            return None;
        }
        let arch = entry.get("architecture").and_then(|v| v.as_object());
        let outputs: Vec<&str> = arch
            .and_then(|a| a.get("output_modalities"))
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_else(|| vec!["text"]);
        if !outputs.contains(&"text") {
            return None;
        }
        let inputs: Vec<&str> = arch
            .and_then(|a| a.get("input_modalities"))
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let params: Vec<&str> = entry
            .get("supported_parameters")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let name = entry
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(id);
        let context = entry
            .get("context_length")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        Some(ModelEntry {
            id: id.to_string(),
            name: name.to_string(),
            vision: inputs.contains(&"image"),
            tools: params.contains(&"tools"),
            context,
            tested: false,
        })
    }
}

pub struct VercelCatalogParser;
impl CatalogParser for VercelCatalogParser {
    fn parser_id(&self) -> &str {
        "vercel"
    }
    fn parse_entry(&self, entry: &serde_json::Map<String, Value>) -> Option<ModelEntry> {
        let id = entry.get("id")?.as_str()?.trim();
        if id.is_empty() {
            return None;
        }
        let kind = entry
            .get("type")
            .and_then(|v| v.as_str())
            .unwrap_or("language");
        if kind != "language" {
            return None;
        }
        let mods = entry.get("modalities").and_then(|v| v.as_object());
        let outputs: Vec<&str> = mods
            .and_then(|m| m.get("output"))
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_else(|| vec!["text"]);
        if !outputs.contains(&"text") {
            return None;
        }
        let tags: Vec<&str> = entry
            .get("tags")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let inputs: Vec<&str> = mods
            .and_then(|m| m.get("input"))
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let params: Vec<&str> = entry
            .get("supported_parameters")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let name = entry
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(id);
        let context = entry
            .get("context_window")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        Some(ModelEntry {
            id: id.to_string(),
            name: name.to_string(),
            vision: tags.contains(&"vision") || inputs.contains(&"image"),
            tools: tags.contains(&"tool-use") || params.contains(&"tools"),
            context,
            tested: false,
        })
    }
}

/// Explicit OpenAI-compatible local endpoint catalog parser (Ollama / LM Studio / vLLM).
pub struct OpenAiCompatibleCatalogParser;
impl CatalogParser for OpenAiCompatibleCatalogParser {
    fn parser_id(&self) -> &str {
        "openai-compatible"
    }
    fn parse_entry(&self, entry: &serde_json::Map<String, Value>) -> Option<ModelEntry> {
        let id = entry.get("id")?.as_str()?.trim();
        if id.is_empty() {
            return None;
        }
        let name = entry
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(id);
        let vision = entry
            .get("vision")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let tools = entry
            .get("tools")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let context = entry
            .get("context_length")
            .or_else(|| entry.get("context_window"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        Some(ModelEntry {
            id: id.to_string(),
            name: name.to_string(),
            vision,
            tools,
            context,
            tested: false,
        })
    }
}

pub struct CatalogParserRegistry {
    parsers: BTreeMap<String, Arc<dyn CatalogParser>>,
}

impl Default for CatalogParserRegistry {
    fn default() -> Self {
        let mut reg = Self {
            parsers: BTreeMap::new(),
        };
        reg.register(Arc::new(OpenRouterCatalogParser));
        reg.register(Arc::new(VercelCatalogParser));
        reg.register(Arc::new(OpenAiCompatibleCatalogParser));
        reg
    }
}

impl CatalogParserRegistry {
    pub fn register(&mut self, parser: Arc<dyn CatalogParser>) {
        self.parsers
            .insert(parser.parser_id().to_string(), parser);
    }

    /// Parse catalog JSON strictly using the registered parser for `vendor` — NEVER falls back
    /// silently to another vendor's schema.
    pub fn parse(&self, vendor: &str, body: &Value) -> Result<Vec<ModelEntry>> {
        validate_vendor_name(vendor)?;
        let parser = self.parsers.get(vendor).ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::UnknownCatalogVendor,
                "unknown_catalog_parser",
                format!("no catalog parser registered for vendor '{vendor}'"),
            )
        })?;
        let data = body
            .get("data")
            .and_then(|v| v.as_array())
            .ok_or_else(|| {
                RouterError::new(
                    RouterErrorCode::CatalogParseError,
                    "catalog_missing_data",
                    format!("{vendor} catalog: no model list in the answer"),
                )
            })?;
        let mut out = Vec::with_capacity(data.len());
        for item in data {
            let Some(obj) = item.as_object() else {
                continue;
            };
            if let Some(model) = parser.parse_entry(obj) {
                out.push(model);
            }
        }
        out.sort_by(|a, b| a.id.cmp(&b.id));
        Ok(out)
    }
}

/// Read verified tested model IDs from `read-data/tested-models.json` or explicit path.
pub fn tested_ids(vendor: &str, path: Option<&Path>) -> BTreeSet<String> {
    let raw = match path {
        Some(p) => match fs::read_to_string(p) {
            Ok(s) => s,
            Err(_) => return BTreeSet::new(),
        },
        None => {
            if let Some(relative) = crate::resolve_read_data_file("tested-models.json") {
                fs::read_to_string(&relative)
                    .unwrap_or_else(|_| DEFAULT_TESTED_MODELS_JSON.to_string())
            } else {
                DEFAULT_TESTED_MODELS_JSON.to_string()
            }
        }
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return BTreeSet::new();
    };
    val.get("models")
        .and_then(|m| m.get(vendor))
        .and_then(|arr| arr.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

/// Pattern 12: Strict cached model validation (rejects string booleans like `"false"`, empty IDs, negative context).
fn valid_cached_model(row: &Value) -> Option<ModelEntry> {
    let obj = row.as_object()?;
    let id = obj.get("id")?.as_str()?;
    if id.trim().is_empty() {
        return None;
    }
    let name = obj.get("name")?.as_str()?;
    let vision = obj.get("vision")?.as_bool()?;
    let tools = obj.get("tools")?.as_bool()?;
    let ctx_val = obj.get("context")?;
    if ctx_val.is_boolean() {
        return None;
    }
    let context = ctx_val.as_u64()?;
    Some(ModelEntry {
        id: id.to_string(),
        name: name.to_string(),
        vision,
        tools,
        context,
        tested: false,
    })
}

pub fn read_catalog_cache(path: &Path) -> Option<(f64, Vec<ModelEntry>)> {
    let raw = fs::read_to_string(path).ok()?;
    let data: Value = serde_json::from_str(&raw).ok()?;
    let fetched_at = data.get("fetched_at")?.as_f64()?;
    if !fetched_at.is_finite() {
        return None;
    }
    let arr = data.get("models")?.as_array()?;
    let mut models = Vec::with_capacity(arr.len());
    for row in arr {
        models.push(valid_cached_model(row)?);
    }
    Some((fetched_at, models))
}

pub fn write_catalog_cache(path: &Path, fetched_at: f64, models: &[ModelEntry]) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| {
            RouterError::new(
                RouterErrorCode::StoreIoError,
                "cache_dir_error",
                format!("failed to create cache dir {}: {e}", parent.display()),
            )
        })?;
    }
    let rows: Vec<Value> = models
        .iter()
        .map(|m| {
            json!({
                "id": m.id,
                "name": m.name,
                "vision": m.vision,
                "tools": m.tools,
                "context": m.context,
            })
        })
        .collect();
    let payload = json!({
        "fetched_at": fetched_at,
        "models": rows,
    });
    let raw = serde_json::to_string(&payload).map_err(|e| {
        RouterError::new(
            RouterErrorCode::StoreIoError,
            "cache_serialize_error",
            format!("failed to serialize catalog cache: {e}"),
        )
    })?;
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let seq = CAT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".cat-{}-{}.tmp", std::process::id(), seq));
    let res = (|| -> std::io::Result<()> {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(raw.as_bytes())?;
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        Ok(())
    })();
    if let Err(e) = res {
        let _ = fs::remove_file(&tmp);
        return Err(RouterError::new(
            RouterErrorCode::StoreIoError,
            "cache_write_error",
            format!("failed atomic catalog cache write to {}: {e}", path.display()),
        ));
    }
    Ok(())
}

/// Catalog loader combining live HTTP/TLS fetch, 24h TTL cache, stale-cache fallback,
/// tested-model tagging, and Pattern 62 Circuit Breaker protection.
pub struct CatalogManager {
    pub parsers: CatalogParserRegistry,
    pub breakers: CircuitBreakerRegistry,
    pub data_dir: PathBuf,
    pub ttl_s: f64,
}

impl CatalogManager {
    pub fn new(data_dir: PathBuf, breaker_cfg: CircuitBreakerConfig) -> Result<Self> {
        Ok(Self {
            parsers: CatalogParserRegistry::default(),
            breakers: CircuitBreakerRegistry::new(breaker_cfg)?,
            data_dir,
            ttl_s: CATALOG_TTL_S,
        })
    }

    pub fn cache_path(&self, vendor: &str) -> Result<PathBuf> {
        let safe = validate_vendor_name(vendor)?;
        Ok(self.data_dir.join("catalog").join(format!("{safe}.json")))
    }

    /// Live catalog loader using `VendorRegistry` + real HTTP/TLS `fetch_catalog_url`.
    pub fn load(
        &mut self,
        vendor: &str,
        vendors: &VendorRegistry,
        base_url_override: Option<&str>,
        refresh: bool,
        now_s: f64,
        tested_path: Option<&Path>,
    ) -> Result<CatalogSnapshot> {
        let url = vendors.catalog_url(vendor, base_url_override)?;
        self.load_with_fetcher(vendor, refresh, now_s, tested_path, || fetch_catalog_url(&url))
    }

    /// Load catalog from fresh cache, else call `fetcher` guarded by CircuitBreaker, else
    /// fall back gracefully to stale cache.
    pub fn load_with_fetcher<F>(
        &mut self,
        vendor: &str,
        refresh: bool,
        now_s: f64,
        tested_path: Option<&Path>,
        fetcher: F,
    ) -> Result<CatalogSnapshot>
    where
        F: FnOnce() -> Result<Value>,
    {
        let path = self.cache_path(vendor)?;
        let cached = read_catalog_cache(&path);
        let now_ms = (now_s.max(0.0) * 1000.0) as u64;

        let mut snap = if let Some((fetched_at, models)) = &cached {
            if !refresh && (now_s - *fetched_at) >= 0.0 && (now_s - *fetched_at) < self.ttl_s {
                CatalogSnapshot {
                    vendor: vendor.to_string(),
                    models: models.clone(),
                    fetched_at: *fetched_at,
                    source: "cache".to_string(),
                }
            } else {
                self.fetch_or_stale(vendor, &path, cached, now_s, now_ms, fetcher)?
            }
        } else {
            self.fetch_or_stale(vendor, &path, None, now_s, now_ms, fetcher)?
        };

        let tested = tested_ids(vendor, tested_path);
        for m in &mut snap.models {
            m.tested = tested.contains(&m.id);
        }
        Ok(snap)
    }

    fn fetch_or_stale<F>(
        &mut self,
        vendor: &str,
        path: &Path,
        cached: Option<(f64, Vec<ModelEntry>)>,
        now_s: f64,
        now_ms: u64,
        fetcher: F,
    ) -> Result<CatalogSnapshot>
    where
        F: FnOnce() -> Result<Value>,
    {
        if let Err(cb_err) = self.breakers.allow_request(vendor, now_ms) {
            if let Some((ts, models)) = cached {
                return Ok(CatalogSnapshot {
                    vendor: vendor.to_string(),
                    models,
                    fetched_at: ts,
                    source: format!("stale cache (circuit breaker open: {})", cb_err.message),
                });
            }
            return Err(cb_err);
        }

        match fetcher().and_then(|body| self.parsers.parse(vendor, &body)) {
            Ok(models) => {
                self.breakers.record_success(vendor);
                let source = match write_catalog_cache(path, now_s, &models) {
                    Ok(()) => "network".to_string(),
                    Err(_) => "network (cache write failed)".to_string(),
                };
                Ok(CatalogSnapshot {
                    vendor: vendor.to_string(),
                    models,
                    fetched_at: now_s,
                    source,
                })
            }
            Err(err) => {
                self.breakers
                    .record_failure(vendor, now_ms, !err.is_retryable());
                if let Some((ts, models)) = cached {
                    Ok(CatalogSnapshot {
                        vendor: vendor.to_string(),
                        models,
                        fetched_at: ts,
                        source: format!("stale cache (network failed: {})", err.message),
                    })
                } else {
                    Err(RouterError::new(
                        err.code,
                        err.policy_code,
                        format!(
                            "could not fetch the {vendor} catalog ({}) and there is no cached copy",
                            err.message
                        ),
                    ))
                }
            }
        }
    }
}
