//! Pattern 71 (Secret Isolation Architecture) + full `redact.py` parity + optional PII scrubbing.
//!
//! All secret env access is isolated inside `SecretVaultBoundary::load_from_env()`; zero
//! `std::env::var` calls exist anywhere else in this crate. Scrubs configured secret values,
//! proxy passwords, URL credentials (`scheme://user:pass@host`), auth headers (known and
//! unknown schemes), query/signature params, provider token shapes (`sk-`, `xox*-`, `vck_`,
//! `AIza`, JWT `eyJ...`), high-entropy/base64/masked key-like runs while preserving support
//! trace IDs (`req_...`, `gen-...`, `cf-ray`, `request_id`), and collapses URLs to origins.

use fancy_regex::Regex as FancyRegex;
use regex::{Regex, RegexBuilder};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

pub const MARK: &str = "[redacted]";
pub const MAX_SCAN: usize = 64 * 1024;
pub const MIN_SECRET_LEN: usize = 8;

const SECRET_SUFFIXES: &[&str] = &["_API_KEY", "_KEY", "_TOKEN", "_SECRET"];
const AUTH_SCHEMES: &str = r"(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)";

/// Pattern 71: Single isolated boundary that owns all secret environment loading.
#[derive(Debug, Clone, Default)]
pub struct SecretVaultBoundary {
    key_envs: BTreeMap<String, Vec<String>>,
    extra_env_names: BTreeSet<String>,
    loaded_values: Vec<String>,
    proxy_passwords: Vec<String>,
}

impl SecretVaultBoundary {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_key_envs(&mut self, table: BTreeMap<String, Vec<String>>) {
        self.key_envs = table;
    }

    pub fn remember_env(&mut self, name: impl Into<String>) {
        let n = name.into();
        if !n.is_empty() {
            self.extra_env_names.insert(n);
        }
    }

    /// Explicitly register raw secret values (useful for injected vault values or unit tests
    /// without mutating process environment).
    pub fn register_secret_values(&mut self, values: impl IntoIterator<Item = String>) {
        for v in values {
            if v.len() >= MIN_SECRET_LEN {
                self.loaded_values.push(v);
            }
        }
        self.sort_and_dedup();
    }

    /// Pattern 71: THE ONLY place in `model-router` that reads secret environment variables.
    pub fn load_from_env(&mut self) {
        let mut names: BTreeSet<String> = self
            .key_envs
            .values()
            .flat_map(|v| v.iter().cloned())
            .chain(self.extra_env_names.iter().cloned())
            .collect();

        for (k, v) in std::env::vars() {
            let up = k.to_uppercase();
            if SECRET_SUFFIXES.iter().any(|s| up.ends_with(s)) {
                names.insert(k.clone());
            }
            if up.ends_with("_PROXY") && !v.is_empty() {
                if let Some(pw) = extract_proxy_password(&v) {
                    if pw.len() >= MIN_SECRET_LEN {
                        self.proxy_passwords.push(pw.clone());
                        let decoded = percent_decode(&pw);
                        if decoded.len() >= MIN_SECRET_LEN {
                            self.proxy_passwords.push(decoded);
                        }
                    }
                }
            }
        }

        for name in names {
            if let Ok(val) = std::env::var(&name) {
                if val.len() >= MIN_SECRET_LEN {
                    self.loaded_values.push(val);
                }
            }
        }
        self.sort_and_dedup();
    }

    pub fn configured_secrets(&self) -> &[String] {
        &self.loaded_values
    }

    pub fn proxy_passwords(&self) -> &[String] {
        &self.proxy_passwords
    }

    fn sort_and_dedup(&mut self) {
        let set: BTreeSet<String> = self.loaded_values.drain(..).collect();
        let mut v: Vec<String> = set.into_iter().collect();
        v.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        self.loaded_values = v;

        let pset: BTreeSet<String> = self.proxy_passwords.drain(..).collect();
        let mut pv: Vec<String> = pset.into_iter().collect();
        pv.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        self.proxy_passwords = pv;
    }

    pub fn redact(&self, text: &str, extra: &[&str]) -> String {
        redact_with_secrets(text, &self.loaded_values, &self.proxy_passwords, extra)
    }

    pub fn redact_provider_text(&self, text: &str, extra: &[&str]) -> String {
        scrub_long_tokens(&self.redact(text, extra))
    }
}

fn extract_proxy_password(url: &str) -> Option<String> {
    let after_scheme = match url.find("://") {
        Some(idx) => &url[idx + 3..],
        None => url.trim_start_matches('/'),
    };
    let authority = after_scheme.split(['/', '?', '#']).next()?;
    let at = authority.rfind('@')?;
    let userinfo = &authority[..at];
    let colon = userinfo.find(':')?;
    let pw = &userinfo[colon + 1..];
    if pw.is_empty() { None } else { Some(pw.to_string()) }
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn truncate_utf8(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn scrub_url_credentials_in_text(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut idx = 0;
    let bytes = text.as_bytes();
    while idx < bytes.len() {
        if bytes[idx].is_ascii_whitespace() {
            let start = idx;
            while idx < bytes.len() && bytes[idx].is_ascii_whitespace() {
                idx += 1;
            }
            out.push_str(&text[start..idx]);
        } else {
            let start = idx;
            while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
                idx += 1;
            }
            let token = &text[start..idx];
            if let Some(scheme_pos) = token.find("://") {
                if let Some(at_pos) = token.rfind('@') {
                    if at_pos >= scheme_pos + 3 {
                        out.push_str(&token[..scheme_pos]);
                        out.push_str("://");
                        out.push_str(MARK);
                        out.push_str(&token[at_pos..]);
                        continue;
                    }
                }
            }
            out.push_str(token);
        }
    }
    out
}

struct CompiledRedactionPatterns {
    bearer_basic: Regex,
    known_auth_scheme: Regex,
    unknown_auth_scheme: FancyRegex,
    query_param: Regex,
    header_key: FancyRegex,
    sig_or_azure: Regex,
    sk_key: Regex,
    slack_key: Regex,
    vercel_key: Regex,
    google_key: Regex,
    jwt_token: Regex,
    keyish_run: FancyRegex,
    support_id: Regex,
    id_label: Regex,
    url_re: Regex,
    email_re: Regex,
    ssn_re: Regex,
}

fn patterns() -> &'static CompiledRedactionPatterns {
    static PATS: OnceLock<CompiledRedactionPatterns> = OnceLock::new();
    PATS.get_or_init(|| CompiledRedactionPatterns {
        bearer_basic: RegexBuilder::new(r"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}")
            .case_insensitive(true)
            .build()
            .unwrap(),
        known_auth_scheme: RegexBuilder::new(&format!(
            r"(authorization\x22?\s*[:=]\s*\x22?{AUTH_SCHEMES}\s+)[^\s\x22',;&\}}]{{6,}}"
        ))
        .case_insensitive(true)
        .build()
        .unwrap(),
        unknown_auth_scheme: FancyRegex::new(&format!(
            r"(?i)(authorization\x22?\s*[:=]\s*\x22?)(?!\s*(?:(?:Bearer|Basic)|{AUTH_SCHEMES})\b)[^\r\n\x22']+"
        ))
        .unwrap(),
        query_param: RegexBuilder::new(
            r"([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret|sig|signature|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature|x-goog-credential)=)[^&\s\x22'<>]+",
        )
        .case_insensitive(true)
        .build()
        .unwrap(),
        header_key: FancyRegex::new(&format!(
            r"(?i)((?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|authorization)\x22?\s*[:=]\s*\x22?)(?!Bearer\b|Basic\b|{AUTH_SCHEMES}\b)[^\s\x22',;&\}}]{{6,}}"
        ))
        .unwrap(),
        sig_or_azure: RegexBuilder::new(
            r"(\b(?:signature|accountkey|sharedaccesskey|sharedaccesssignature)\x22?\s*=\s*\x22?)[^\s\x22',;&\}}]{6,}",
        )
        .case_insensitive(true)
        .build()
        .unwrap(),
        sk_key: Regex::new(r"\bsk-[A-Za-z0-9_\-]{8,}").unwrap(),
        slack_key: Regex::new(r"\bxox[abposr]-[A-Za-z0-9\-]{8,}").unwrap(),
        vercel_key: Regex::new(r"\bvck_[A-Za-z0-9_\-]{16,}").unwrap(),
        google_key: Regex::new(r"\bAIza[0-9A-Za-z_\-]{30,}").unwrap(),
        jwt_token: Regex::new(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}")
            .unwrap(),
        keyish_run: FancyRegex::new(
            r"(?<![A-Za-z0-9_\-*+/=])[A-Za-z0-9_\-*+/=]{12,}(?![A-Za-z0-9_\-*+/=])",
        )
        .unwrap(),
        support_id: RegexBuilder::new(r"^(?:req_|gen-)[A-Za-z0-9]")
            .case_insensitive(true)
            .build()
            .unwrap(),
        id_label: RegexBuilder::new(
            r"\b(?:request[\s_-]?id|cf[\s_-]?ray|trace[\s_-]?id|trace|correlation[\s_-]?id)[\x22']?\s*(?:[:=]|is)?\s*[\x22'`(]?\s*$",
        )
        .case_insensitive(true)
        .build()
        .unwrap(),
        url_re: Regex::new(r"\b[A-Za-z][A-Za-z0-9+.\-]*://[^\s'\x22<>]+").unwrap(),
        email_re: Regex::new(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b").unwrap(),
        ssn_re: Regex::new(r"\b\d{3}-\d{2}-\d{4}\b").unwrap(),
    })
}

/// Core redaction function with explicit secret slices (zero implicit env reads).
pub fn redact_with_secrets(
    text: &str,
    configured: &[String],
    proxy_pws: &[String],
    extra: &[&str],
) -> String {
    if text.is_empty() {
        return String::new();
    }
    let mut out = truncate_utf8(text, MAX_SCAN).to_string();

    // Longest first across ALL sources so short prefix never leaves secret tail exposed.
    let mut all_values: Vec<&str> = configured
        .iter()
        .map(String::as_str)
        .chain(proxy_pws.iter().map(String::as_str))
        .chain(extra.iter().copied())
        .filter(|v| v.len() >= MIN_SECRET_LEN)
        .collect();
    all_values.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
    all_values.dedup();
    for val in all_values {
        if out.contains(val) {
            out = out.replace(val, MARK);
        }
    }

    if out.contains("://") {
        out = scrub_url_credentials_in_text(&out);
    }

    let p = patterns();
    out = p
        .bearer_basic
        .replace_all(&out, format!("$1 {MARK}"))
        .into_owned();
    out = p
        .known_auth_scheme
        .replace_all(&out, format!("$1{MARK}"))
        .into_owned();
    out = p
        .unknown_auth_scheme
        .replace_all(&out, format!("$1{MARK}"))
        .into_owned();
    out = p
        .query_param
        .replace_all(&out, format!("$1{MARK}"))
        .into_owned();
    out = p
        .header_key
        .replace_all(&out, format!("$1{MARK}"))
        .into_owned();
    out = p
        .sig_or_azure
        .replace_all(&out, format!("$1{MARK}"))
        .into_owned();
    out = p.sk_key.replace_all(&out, MARK).into_owned();
    out = p.slack_key.replace_all(&out, MARK).into_owned();
    out = p.vercel_key.replace_all(&out, MARK).into_owned();
    out = p.google_key.replace_all(&out, MARK).into_owned();
    out = p.jwt_token.replace_all(&out, MARK).into_owned();
    out
}

/// Stateless convenience redaction (scrubs URL creds + all known token shapes + `extra`).
pub fn redact(text: &str, extra: &[&str]) -> String {
    redact_with_secrets(text, &[], &[], extra)
}

/// Optional PII scrubber (emails, SSNs) layered cleanly on top of secret redaction.
pub fn redact_pii(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let p = patterns();
    let step1 = p.email_re.replace_all(truncate_utf8(text, MAX_SCAN), "[redacted-email]");
    p.ssn_re.replace_all(&step1, "[redacted-ssn]").into_owned()
}

fn looks_random(piece: &str) -> bool {
    if piece.len() < 16 {
        return false;
    }
    let digits = piece.chars().filter(|c| c.is_ascii_digit()).count();
    let letters = piece.chars().filter(|c| c.is_ascii_alphabetic()).count();
    let distinct: BTreeSet<char> = piece.chars().collect();
    digits >= 2 && letters >= 2 && distinct.len() >= 10
}

fn looks_base64(run: &str) -> bool {
    let compact: Vec<char> = run.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    if compact.len() < 20 {
        return false;
    }
    let compact_str: String = compact.iter().collect();
    if !looks_random(&compact_str) {
        return false;
    }
    let kinds: Vec<u8> = compact
        .iter()
        .map(|c| {
            if c.is_ascii_digit() {
                0
            } else if c.is_ascii_uppercase() {
                1
            } else {
                2
            }
        })
        .collect();
    let switches = kinds.windows(2).filter(|w| w[0] != w[1]).count();
    (switches as f64) >= 0.3 * (compact.len() as f64)
}

/// Scrub high-entropy / base64 / masked (`****`) key-like runs while keeping support trace IDs.
pub fn scrub_long_tokens(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let scanned = truncate_utf8(text, MAX_SCAN);
    let p = patterns();
    let mut out = String::with_capacity(scanned.len());
    let mut last_end = 0;

    for m_res in p.keyish_run.find_iter(scanned) {
        let Ok(m) = m_res else {
            break;
        };
        out.push_str(&scanned[last_end..m.start()]);
        let run = m.as_str();
        let before_start = m.start().saturating_sub(40);
        let mut adj_start = before_start;
        while adj_start < m.start() && !scanned.is_char_boundary(adj_start) {
            adj_start += 1;
        }
        let before = &scanned[adj_start..m.start()];
        let inline_support_kv = run
            .split_once('=')
            .is_some_and(|(lhs, _)| p.id_label.is_match(&format!("{lhs}=")));
        let is_support =
            p.support_id.is_match(run) || p.id_label.is_match(before) || inline_support_kv;

        let should_scrub = if is_support {
            false
        } else if run.contains("****") && run.chars().any(|c| c.is_ascii_alphanumeric()) {
            true
        } else if run.split(['-', '_', '*', '+', '/', '=']).any(looks_random) {
            true
        } else {
            (run.contains('+') || run.contains('/') || run.contains('=')) && looks_base64(run)
        };

        if should_scrub {
            out.push_str(MARK);
        } else {
            out.push_str(run);
        }
        last_end = m.end();
    }
    out.push_str(&scanned[last_end..]);
    out
}

pub fn redact_provider_text(text: &str, extra: &[&str]) -> String {
    scrub_long_tokens(&redact(text, extra))
}

fn url_end(url: &str) -> usize {
    let bytes = url.as_bytes();
    let mut end = bytes.len();
    if let Some(scheme_pos) = url.find("://") {
        let host_start = scheme_pos + 3;
        let host_end = url[host_start..]
            .find(['/', '?', '#'])
            .map(|o| host_start + o)
            .unwrap_or(end);
        if let Some(paren_off) = url[host_start..host_end].find(['(', ')']) {
            end = host_start + paren_off;
        }
    }
    let mut open_at: Vec<usize> = Vec::new();
    for (i, &b) in bytes[..end].iter().enumerate() {
        if b == b'(' {
            open_at.push(i);
        } else if b == b')' {
            if open_at.pop().is_none() {
                end = i;
                break;
            }
        }
    }
    if let Some(&first_open) = open_at.first() {
        if first_open < end {
            end = first_open;
        }
    }
    while end > 0 && matches!(bytes[end - 1], b'.' | b',' | b';' | b':' | b'!' | b'?') {
        end -= 1;
    }
    end
}

/// Collapse URLs to `scheme://host[:port](/…)` while preserving balanced surrounding punctuation.
pub fn redact_url_origins(text: &str) -> String {
    let p = patterns();
    p.url_re
        .replace_all(text, |caps: &regex::Captures<'_>| {
            let whole = caps.get(0).map(|m| m.as_str()).unwrap_or("");
            let end = url_end(whole);
            let url_part = &whole[..end];
            let tail_raw = &whole[end..];
            let tail = if tail_raw.contains("://") {
                redact_url_origins(tail_raw)
            } else {
                tail_raw.to_string()
            };
            let Some(scheme_end) = url_part.find("://") else {
                return format!("[url]{tail}");
            };
            let scheme = &url_part[..scheme_end];
            let after_scheme = &url_part[scheme_end + 3..];
            let (authority_full, rest_part) = match after_scheme.find(['/', '?', '#']) {
                Some(idx) => (&after_scheme[..idx], &after_scheme[idx..]),
                None => (after_scheme, ""),
            };
            let authority = match authority_full.rfind('@') {
                Some(at) => &authority_full[at + 1..],
                None => authority_full,
            };
            if authority.is_empty() {
                return format!("[url]{tail}");
            }
            // Validate host & port strictly (matching Python urlsplit ValueError -> "[url]")
            let (host, port_opt) = if authority.starts_with('[') {
                let Some(end_b) = authority.find(']') else {
                    return format!("[url]{tail}");
                };
                let h = &authority[1..end_b];
                let rem = &authority[end_b + 1..];
                if rem.is_empty() {
                    (h, None)
                } else if let Some(p) = rem.strip_prefix(':') {
                    (h, Some(p))
                } else {
                    return format!("[url]{tail}");
                }
            } else if let Some((h, p)) = authority.rsplit_once(':') {
                (h, Some(p))
            } else {
                (authority, None)
            };
            if host.is_empty() || host.contains(char::is_whitespace) {
                return format!("[url]{tail}");
            }
            let normalized_port: Option<u16> = match port_opt {
                None | Some("") => None,
                Some(ps) => match ps.parse::<u16>() {
                    Ok(p) => Some(p),
                    Err(_) => return format!("[url]{tail}"),
                },
            };
            let host_fmt = if authority.starts_with('[') {
                format!("[{}]", host.to_lowercase())
            } else {
                host.to_lowercase()
            };
            let port_fmt = match normalized_port {
                Some(p) => format!(":{p}"),
                None => String::new(),
            };
            let has_rest = !rest_part.trim_matches('/').is_empty();
            let suffix = if has_rest { "/…" } else { "" };
            format!("{scheme}://{host_fmt}{port_fmt}{suffix}{tail}")
        })
        .into_owned()
}

/// One-line safe error formatter (`error_text` parity).
pub fn error_text(
    error_name: &str,
    detail: &str,
    host: Option<&str>,
    limit: usize,
    vault: Option<&SecretVaultBoundary>,
) -> String {
    let detail_clean = if error_name == "JSONDecodeError" {
        format!("the reply was not valid JSON ({})", detail.trim())
    } else {
        detail.trim().to_string()
    };
    let mut text = if error_name == "ProviderError" && !detail_clean.is_empty() {
        detail_clean.clone()
    } else if !detail_clean.is_empty() {
        format!("{error_name}: {detail_clean}")
    } else {
        error_name.to_string()
    };
    if let Some(h) = host.filter(|h| !h.is_empty() && !detail_clean.contains(h)) {
        text.push_str(&format!(" ({h})"));
    }
    let scrubbed = match vault {
        Some(v) => v.redact(&text, &[]),
        None => redact(&text, &[]),
    };
    let collapsed_urls = redact_url_origins(&scrubbed);
    let one_line: String = collapsed_urls
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    one_line.chars().take(limit).collect()
}
