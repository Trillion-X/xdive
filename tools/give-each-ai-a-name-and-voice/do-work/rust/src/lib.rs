//! Native Rust `seat-assigner` for `tools/give-each-ai-a-name-and-voice`.
//!
//! 100% deterministic parity with `seats.py`:
//! - 16-hex BLAKE2b (digest_size=8) `avatar_seed_for`
//! - Open phonetic syllable grammar (BLAKE2b digest_size=24) with zero finite ceiling
//! - Clean hint extraction (rejecting hex IDs, UUIDs, digits, technical stopwords)
//! - Session/client key reconciliation (`session:<uuid>` <-> `client:<name>-<uuid8>` <-> bare <-> `#fragment`)
//! - Least-used live voice balancing with BLAKE2b (digest_size=4) tie-breaker
//! - Atomic JSON persistence

use indexmap::IndexMap;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::Path;
use std::sync::OnceLock;

const ONSETS: &[&str] = &[
    "b", "d", "f", "g", "h", "j", "k", "l", "m", "n",
    "p", "r", "s", "t", "v", "w", "z",
    "ch", "sh", "th", "br", "cr", "dr", "fl", "gr", "kr", "pl", "pr", "tr",
];

const VOWELS: &[&str] = &["a", "e", "i", "o", "u"];

const MEDIALS: &[&str] = &[
    "b", "d", "f", "g", "k", "l", "m", "n", "p", "r", "s", "t", "v", "z",
    "dr", "gr", "ld", "lm", "ln", "lt", "nd", "ns", "nt",
    "rd", "rk", "rl", "rm", "rn", "rt", "st", "tr",
];

const CODAS: &[&str] = &["", "n", "l", "r", "s", "m", "k", "t", "d", "th", "sh"];

const AWKWARD_SUBSTRINGS: &[&str] = &[
    "uu", "ii", "wu", "yi", "ji", "qa", "qe", "qi", "qo", "qu",
    "fuk", "fuc", "shit", "shat", "pis", "dik", "dic", "kok", "coc",
    "kum", "cum", "ass", "tit", "fag", "nig", "kik", "spic", "chink",
    "slut", "whor", "cunt", "bitch", "damn", "hell", "porn", "rape",
    "nazi", "kill", "dead", "suck", "crap", "turd", "fart", "butt",
    "anus", "penis", "vag", "sex", "sod", "piss", "cock", "dick",
    "bast", "scum", "slut", "dumb", "jerk", "puke", "snot",
];

const HINT_STOPWORDS: &[&str] = &[
    "agent", "session", "chat", "thread", "task", "worker", "default", "untitled",
    "new", "main", "tmp", "temp", "test", "bit", "hex", "id", "uuid", "seat",
    "claude", "codex", "gemini", "openai", "anthropic", "unknown", "none",
    "null", "bot", "assistant", "ai", "llm", "model", "run", "job", "proc", "pid",
    "client", "server", "user", "local", "workspace", "project", "window", "tab",
    "pane", "terminal", "shell", "cli", "app", "tool", "code", "dev", "src", "repo",
    "branch", "git", "dir", "path", "file", "home", "root", "system", "process",
    "instance", "slot", "voice", "audio", "mic", "speaker", "room", "space", "board",
    "screen", "cursor", "panel", "view", "mode", "state", "data", "json", "config",
    "log", "logs", "debug", "error", "info", "warn", "true", "false",
    "the", "and", "for", "with", "from", "this", "that", "into", "onto", "over",
    "under", "about", "your", "our", "their",
];

fn stopword_set() -> &'static HashSet<&'static str> {
    static SET: OnceLock<HashSet<&'static str>> = OnceLock::new();
    SET.get_or_init(|| HINT_STOPWORDS.iter().copied().collect())
}

fn uuid_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
            .unwrap()
    })
}

fn session_uuid_prefix_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"^(?:session|agy|t3|claude|codex):([0-9a-fA-F]{8})-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
        )
        .unwrap()
    })
}

fn has_canonical_prefix(s: &str) -> bool {
    s.starts_with("session:")
        || s.starts_with("chat:")
        || s.starts_with("agy:")
        || s.starts_with("t3:")
        || s.starts_with("claude:")
        || s.starts_with("codex:")
        || s.starts_with("peer:")
}

fn client_suffix_hex8_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^(?:client:)?[A-Za-z][A-Za-z0-9._-]*-([0-9a-fA-F]{8})$").unwrap()
    })
}

fn non_alnum_split_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[^A-Za-z0-9]+").unwrap())
}

// ------------------------------------------------------------------ BLAKE3 Helpers

fn blake2b_var(data: &[u8], out: &mut [u8]) {
    let mut hasher = blake3::Hasher::new();
    hasher.update(data);
    hasher.finalize_xof().fill(out);
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn avatar_seed_for(key: &str) -> String {
    let clean = key.trim();
    let effective = if clean.is_empty() { "xdive" } else { clean };
    let msg = format!("seat-avatar:{effective}");
    let mut buf = [0u8; 8];
    blake2b_var(msg.as_bytes(), &mut buf);
    hex_encode(&buf)
}

fn capitalize_ascii_or_unicode(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        None => String::new(),
        Some(first) => {
            let mut out = String::with_capacity(s.len());
            for uc in first.to_uppercase() {
                out.push(uc);
            }
            for rest in chars {
                for lc in rest.to_lowercase() {
                    out.push(lc);
                }
            }
            out
        }
    }
}

fn is_python_islower(s: &str) -> bool {
    let mut has_cased = false;
    for ch in s.chars() {
        if ch.is_uppercase() {
            return false;
        }
        if ch.is_lowercase() {
            has_cased = true;
        }
    }
    has_cased
}

// ------------------------------------------------------------------ Key & Tag Extraction

pub fn extract_session_tag(key: &str) -> Option<String> {
    let trimmed = key.trim();
    let base = trimmed.split('#').next().unwrap_or("");
    if base.is_empty() {
        return None;
    }
    if let Some(caps) = session_uuid_prefix_re().captures(base) {
        return Some(caps[1].to_ascii_lowercase());
    }
    if let Some(caps) = client_suffix_hex8_re().captures(base) {
        return Some(caps[1].to_ascii_lowercase());
    }
    if let Some(rest) = base.strip_prefix("chat:") {
        if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(rest) {
            for val in map.values() {
                if let Some(s) = val.as_str() {
                    let s_trim = s.trim();
                    if uuid_re().is_match(s_trim) {
                        return Some(s_trim[..8].to_ascii_lowercase());
                    }
                }
            }
        }
    }
    None
}

fn is_pure_hex_alpha(s: &str) -> bool {
    s.len() >= 6 && s.bytes().all(|b| matches!(b, b'a'..=b'f' | b'A'..=b'F'))
}

pub fn extract_fragment_name(key: &str) -> String {
    let raw = key.trim();
    let Some((_, frag_raw)) = raw.split_once('#') else {
        return String::new();
    };
    let frag = frag_raw.trim();
    if frag.is_empty()
        || frag.chars().all(|c| c.is_ascii_digit())
        || is_pure_hex_alpha(frag)
        || uuid_re().is_match(frag)
    {
        return String::new();
    }
    if is_python_islower(frag) {
        capitalize_ascii_or_unicode(frag)
    } else {
        frag.to_string()
    }
}

pub fn resolve_key(seats: &IndexMap<String, Map<String, Value>>, key: &str) -> Option<String> {
    if seats.contains_key(key) {
        return Some(key.to_string());
    }
    let base = key.split('#').next().unwrap_or("");
    if base != key && seats.contains_key(base) {
        return Some(base.to_string());
    }
    if let Some(bare) = base.strip_prefix("client:") {
        if seats.contains_key(bare) {
            return Some(bare.to_string());
        }
    } else if !base.is_empty() && !has_canonical_prefix(base) {
        let prefixed = format!("client:{base}");
        if seats.contains_key(&prefixed) {
            return Some(prefixed);
        }
    }
    // Cross-prefix exact UUID match between session:/agy:/t3:/claude:/codex:
    if let Some((_, suffix)) = base.split_once(':') {
        if uuid_re().is_match(suffix) {
            for pfx in ["session", "agy", "t3", "claude", "codex"] {
                let candidate = format!("{pfx}:{suffix}");
                if seats.contains_key(&candidate) {
                    return Some(candidate);
                }
            }
        }
    }
    if let Some(tag) = extract_session_tag(base) {
        let mut session_match: Option<String> = None;
        let mut first_match: Option<String> = None;
        for existing_key in seats.keys() {
            if extract_session_tag(existing_key).as_deref() == Some(tag.as_str()) {
                if first_match.is_none() {
                    first_match = Some(existing_key.clone());
                }
                if has_canonical_prefix(existing_key) {
                    session_match = Some(existing_key.clone());
                    break;
                }
            }
        }
        if session_match.is_some() {
            return session_match;
        }
        if first_match.is_some() {
            return first_match;
        }
    }
    None
}

// ------------------------------------------------------------------ Call-Name Generation

pub fn is_clean_spoken_name(word: &str) -> bool {
    if word.is_empty() || !word.bytes().all(|b| b.is_ascii_alphabetic()) {
        return false;
    }
    let low = word.to_ascii_lowercase();
    if low.len() < 3 || low.len() > 14 {
        return false;
    }
    if is_pure_hex_alpha(&low) {
        return false;
    }
    if !low.bytes().any(|b| matches!(b, b'a' | b'e' | b'i' | b'o' | b'u' | b'y')) {
        return false;
    }
    // Reject 4+ consecutive non-vowels
    let mut cons_run = 0usize;
    for b in low.bytes() {
        if matches!(b, b'a' | b'e' | b'i' | b'o' | b'u' | b'y') {
            cons_run = 0;
        } else {
            cons_run += 1;
            if cons_run >= 4 {
                return false;
            }
        }
    }
    // Reject triple repeated char
    let bytes = low.as_bytes();
    for i in 0..bytes.len().saturating_sub(2) {
        if bytes[i] == bytes[i + 1] && bytes[i + 1] == bytes[i + 2] {
            return false;
        }
    }
    for &bad in AWKWARD_SUBSTRINGS {
        if low.contains(bad) {
            return false;
        }
    }
    true
}

pub fn extract_hint_name(hint: &str, taken_folded: &HashSet<String>) -> Option<String> {
    let raw = hint.trim();
    if raw.is_empty() || uuid_re().is_match(raw) {
        return None;
    }
    let stops = stopword_set();
    for token in non_alnum_split_re().split(raw) {
        if token.is_empty() {
            continue;
        }
        if !token.bytes().all(|b| b.is_ascii_alphabetic()) {
            continue;
        }
        let low = token.to_ascii_lowercase();
        if low.len() < 3 || low.len() > 12 {
            continue;
        }
        if stops.contains(low.as_str()) {
            continue;
        }
        if !is_clean_spoken_name(&low) {
            continue;
        }
        let candidate = capitalize_ascii_or_unicode(&low);
        if !taken_folded.contains(&candidate.to_lowercase()) {
            return Some(candidate);
        }
    }
    None
}

pub fn synthesize_phonetic_candidate(key: &str, probe: usize) -> String {
    let input = format!("{key}\0{probe}");
    let mut digest = [0u8; 24];
    blake2b_var(input.as_bytes(), &mut digest);

    let extra_syllables = if probe < 256 {
        0
    } else if probe < 1024 {
        1
    } else {
        2
    };

    let o1 = ONSETS[(digest[0] as usize) % ONSETS.len()];
    let v1 = VOWELS[(digest[1] as usize) % VOWELS.len()];
    let m1 = MEDIALS[(digest[2] as usize) % MEDIALS.len()];
    let mut v2 = VOWELS[(digest[3] as usize) % VOWELS.len()];

    if o1 == m1 && v1 == v2 {
        v2 = VOWELS[((digest[3] as usize) + 1) % VOWELS.len()];
    }

    let mut parts: Vec<&str> = Vec::with_capacity(5 + extra_syllables * 2);
    parts.push(o1);
    parts.push(v1);
    parts.push(m1);
    parts.push(v2);

    let mut offset = 4usize;
    for _ in 0..extra_syllables {
        let m_extra = MEDIALS[(digest[offset] as usize) % MEDIALS.len()];
        let v_extra = VOWELS[(digest[offset + 1] as usize) % VOWELS.len()];
        parts.push(m_extra);
        parts.push(v_extra);
        offset += 2;
    }

    let mut coda = CODAS[(digest[offset] as usize) % CODAS.len()];
    if !coda.is_empty() && parts.last().unwrap().ends_with(coda) {
        coda = "";
    }
    parts.push(coda);

    let joined: String = parts.concat();
    capitalize_ascii_or_unicode(&joined)
}

pub fn generate_call_name(key: &str, taken_folded: &HashSet<String>, hint: &str) -> String {
    let ctx = NamingContext {
        key,
        hint,
        ..NamingContext::default()
    };
    let (name, _, _) = resolve_styled_name(&ctx, taken_folded, &[], default_naming_styles());
    name
}

// ------------------------------------------------------------------ DATA-Driven Naming Styles

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(untagged)]
pub enum HumanNameEntry {
    Detailed(NameFavorite),
    Plain(String),
}

impl HumanNameEntry {
    pub fn as_favorite(&self) -> NameFavorite {
        match self {
            HumanNameEntry::Detailed(f) => f.clone(),
            HumanNameEntry::Plain(s) => NameFavorite {
                name: s.clone(),
                sex: None,
            },
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct NamingStyleRule {
    pub order: Vec<String>,
    pub max_words: usize,
    pub max_chars: usize,
}

impl Default for NamingStyleRule {
    fn default() -> Self {
        Self {
            order: vec![
                "custom_aliases".to_string(),
                "role_topic".to_string(),
                "favorites".to_string(),
                "hint_topic".to_string(),
                "human_names".to_string(),
                "phonetic_fallback".to_string(),
            ],
            max_words: 2,
            max_chars: 22,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct RoleTopicRules {
    pub max_words: usize,
    pub max_chars: usize,
    pub short_topic_words: Vec<String>,
    pub acronyms: Vec<String>,
    pub role_stopwords: Vec<String>,
}

impl Default for RoleTopicRules {
    fn default() -> Self {
        Self {
            max_words: 2,
            max_chars: 22,
            short_topic_words: vec!["ui", "ux", "db", "qa", "ci", "cd", "rf", "os", "io", "ml"]
                .into_iter()
                .map(String::from)
                .collect(),
            acronyms: vec!["ui", "ux", "db", "qa", "ci", "cd", "api", "sql", "tts", "stt", "cli"]
                .into_iter()
                .map(String::from)
                .collect(),
            role_stopwords: HINT_STOPWORDS.iter().map(|s| s.to_string()).collect(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct NamingStylesConfig {
    pub default_style: String,
    pub styles: HashMap<String, NamingStyleRule>,
    pub human_names: Vec<HumanNameEntry>,
    pub custom_aliases: HashMap<String, String>,
    pub role_topic_rules: RoleTopicRules,
}

impl Default for NamingStylesConfig {
    fn default() -> Self {
        Self {
            default_style: "human_names".to_string(),
            styles: HashMap::new(),
            human_names: Vec::new(),
            custom_aliases: HashMap::new(),
            role_topic_rules: RoleTopicRules::default(),
        }
    }
}

pub fn default_naming_styles() -> &'static NamingStylesConfig {
    static CFG: OnceLock<NamingStylesConfig> = OnceLock::new();
    CFG.get_or_init(|| {
        serde_json::from_str(include_str!("../../../read-data/naming-styles.json"))
            .unwrap_or_default()
    })
}

#[derive(Debug, Clone, Default)]
pub struct NamingContext<'a> {
    pub key: &'a str,
    pub role: &'a str,
    pub working_on: &'a str,
    pub workspace_name: &'a str,
    pub hint: &'a str,
    pub naming_style: Option<&'a str>,
    pub custom_aliases: Option<&'a HashMap<String, String>>,
}

fn split_camel_and_delim(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    for part in non_alnum_split_re().split(raw) {
        if part.is_empty() {
            continue;
        }
        // Keep tokens with digits intact so the alpha check rejects hex/id tokens like `15bit` or `v80`.
        if !part.bytes().all(|b| b.is_ascii_alphabetic()) {
            out.push(part.to_string());
            continue;
        }
        let mut cur = String::new();
        let chars: Vec<char> = part.chars().collect();
        for (i, &ch) in chars.iter().enumerate() {
            let prev_is_lower = i > 0 && chars[i - 1].is_ascii_lowercase();
            let next_is_lower = i + 1 < chars.len() && chars[i + 1].is_ascii_lowercase();
            let prev_is_upper = i > 0 && chars[i - 1].is_ascii_uppercase();
            if ch.is_ascii_uppercase() && !cur.is_empty() && (prev_is_lower || (prev_is_upper && next_is_lower)) {
                out.push(std::mem::take(&mut cur));
            }
            cur.push(ch);
        }
        if !cur.is_empty() {
            out.push(cur);
        }
    }
    out
}

fn is_valid_role_token(
    low: &str,
    short_words: &HashSet<String>,
    acronyms: &HashSet<String>,
    stopwords: &HashSet<String>,
) -> bool {
    if low.is_empty() || low.len() > 14 {
        return false;
    }
    if stopwords.contains(low) {
        return false;
    }
    if is_pure_hex_alpha(low) {
        return false;
    }
    if low.len() < 3 && !short_words.contains(low) && !acronyms.contains(low) {
        return false;
    }
    for &bad in AWKWARD_SUBSTRINGS {
        if low.contains(bad) {
            return false;
        }
    }
    if acronyms.contains(low) || short_words.contains(low) {
        return true;
    }
    if !low.bytes().any(|b| matches!(b, b'a' | b'e' | b'i' | b'o' | b'u' | b'y')) {
        return false;
    }
    let bytes = low.as_bytes();
    for i in 0..bytes.len().saturating_sub(2) {
        if bytes[i] == bytes[i + 1] && bytes[i + 1] == bytes[i + 2] {
            return false;
        }
    }
    true
}

pub fn extract_role_topic(
    raw_text: &str,
    taken_folded: &HashSet<String>,
    rules: &RoleTopicRules,
    max_words_override: usize,
    max_chars_override: usize,
) -> Option<String> {
    let trimmed = raw_text.trim();
    if trimmed.is_empty() || uuid_re().is_match(trimmed) {
        return None;
    }
    let max_words = if max_words_override > 0 {
        max_words_override
    } else {
        rules.max_words.max(1)
    };
    let max_chars = if max_chars_override > 0 {
        max_chars_override
    } else {
        rules.max_chars.max(12)
    };

    let short_words: HashSet<String> = rules
        .short_topic_words
        .iter()
        .map(|s| s.to_ascii_lowercase())
        .collect();
    let acronyms: HashSet<String> = rules
        .acronyms
        .iter()
        .map(|s| s.to_ascii_lowercase())
        .collect();
    let stopwords: HashSet<String> = rules
        .role_stopwords
        .iter()
        .map(|s| s.to_ascii_lowercase())
        .collect();

    let mut clean_tokens: Vec<String> = Vec::new();
    for tok in split_camel_and_delim(trimmed) {
        if !tok.bytes().all(|b| b.is_ascii_alphabetic()) {
            continue;
        }
        let low = tok.to_ascii_lowercase();
        if !is_valid_role_token(&low, &short_words, &acronyms, &stopwords) {
            continue;
        }
        let formatted = if acronyms.contains(&low) {
            low.to_ascii_uppercase()
        } else {
            capitalize_ascii_or_unicode(&low)
        };
        if clean_tokens
            .last()
            .map(|prev| prev.eq_ignore_ascii_case(&formatted))
            .unwrap_or(false)
        {
            continue;
        }
        clean_tokens.push(formatted);
        if clean_tokens.len() >= 4 {
            break;
        }
    }

    if clean_tokens.is_empty() {
        return None;
    }

    let mut candidates: Vec<String> = Vec::new();
    if max_words >= 2 && clean_tokens.len() >= 2 {
        let pair = format!("{} {}", clean_tokens[0], clean_tokens[1]);
        if pair.chars().count() <= max_chars {
            candidates.push(pair);
        }
    }
    for tok in &clean_tokens {
        if tok.chars().count() <= max_chars {
            candidates.push(tok.clone());
        }
    }
    if max_words >= 2 && clean_tokens.len() >= 3 {
        let alt = format!("{} {}", clean_tokens[0], clean_tokens[2]);
        if alt.chars().count() <= max_chars {
            candidates.push(alt);
        }
    }

    for cand in candidates {
        if !taken_folded.contains(&cand.to_lowercase()) {
            return Some(cand);
        }
    }
    None
}

fn lookup_alias_ci<'a>(map: &'a HashMap<String, String>, needle: &str) -> Option<&'a str> {
    let clean = needle.trim();
    if clean.is_empty() {
        return None;
    }
    if let Some(v) = map.get(clean) {
        let trimmed = v.trim();
        if !trimmed.is_empty() {
            return Some(trimmed);
        }
    }
    let low = clean.to_lowercase();
    for (k, v) in map {
        if k.trim().to_lowercase() == low {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                return Some(trimmed);
            }
        }
    }
    None
}

fn resolve_custom_alias(
    ctx: &NamingContext<'_>,
    cfg_aliases: &HashMap<String, String>,
    taken_folded: &HashSet<String>,
) -> Option<String> {
    let base_key = ctx.key.trim().split('#').next().unwrap_or("");
    let lookups = [
        ctx.key,
        base_key,
        ctx.role,
        ctx.workspace_name,
        ctx.working_on,
        ctx.hint,
    ];
    for map in [ctx.custom_aliases, Some(cfg_aliases)].into_iter().flatten() {
        if map.is_empty() {
            continue;
        }
        for needle in lookups {
            if let Some(alias) = lookup_alias_ci(map, needle) {
                if !taken_folded.contains(&alias.to_lowercase()) {
                    return Some(alias.to_string());
                }
            }
        }
    }
    None
}

pub fn pick_human_name(
    key: &str,
    human_names: &[HumanNameEntry],
    taken_folded: &HashSet<String>,
) -> Option<(String, Option<String>)> {
    if human_names.is_empty() {
        return None;
    }
    let n = human_names.len();
    let start_offset = if !key.trim().is_empty() {
        let mut buf = [0u8; 4];
        let seed = format!("human-name:{}", key.trim());
        blake2b_var(seed.as_bytes(), &mut buf);
        (u32::from_be_bytes(buf) as usize) % n
    } else {
        0
    };
    for i in 0..n {
        let entry = human_names[(start_offset + i) % n].as_favorite();
        let raw = entry.name.trim();
        if !raw.is_empty() && !taken_folded.contains(&raw.to_lowercase()) {
            return Some((raw.to_string(), entry.sex));
        }
    }
    None
}

fn synthesize_phonetic_unique(key: &str, taken_folded: &HashSet<String>) -> String {
    let mut probe = 0usize;
    loop {
        let candidate = synthesize_phonetic_candidate(key, probe);
        if is_clean_spoken_name(&candidate) && !taken_folded.contains(&candidate.to_lowercase()) {
            return candidate;
        }
        probe += 1;
    }
}

fn resolve_style_rule<'a>(
    cfg: &'a NamingStylesConfig,
    requested_style: Option<&str>,
) -> NamingStyleRule {
    let style_name = requested_style
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if cfg.default_style.trim().is_empty() {
                "human_names"
            } else {
                cfg.default_style.trim()
            }
        });
    if let Some(rule) = cfg.styles.get(style_name) {
        return rule.clone();
    }
    let low = style_name.to_ascii_lowercase();
    for (k, v) in &cfg.styles {
        if k.to_ascii_lowercase() == low {
            return v.clone();
        }
    }
    if let Some(default_rule) = default_naming_styles().styles.get(&low) {
        return default_rule.clone();
    }
    NamingStyleRule::default()
}

pub fn resolve_styled_name(
    ctx: &NamingContext<'_>,
    taken_folded: &HashSet<String>,
    favorites: &[NameFavorite],
    cfg: &NamingStylesConfig,
) -> (String, Option<String>, &'static str) {
    let rule = resolve_style_rule(cfg, ctx.naming_style);
    let human_pool = if !cfg.human_names.is_empty() {
        cfg.human_names.as_slice()
    } else {
        default_naming_styles().human_names.as_slice()
    };

    for step in &rule.order {
        match step.trim().to_ascii_lowercase().as_str() {
            "custom_aliases" | "custom_alias" => {
                if let Some(alias) = resolve_custom_alias(ctx, &cfg.custom_aliases, taken_folded) {
                    return (alias, None, "custom_alias");
                }
            }
            "role_topic" => {
                for src in [ctx.role, ctx.working_on, ctx.workspace_name] {
                    if let Some(topic) = extract_role_topic(
                        src,
                        taken_folded,
                        &cfg.role_topic_rules,
                        rule.max_words,
                        rule.max_chars,
                    ) {
                        return (topic, None, "role");
                    }
                }
            }
            "favorites" => {
                for entry in favorites {
                    let raw_name = entry.name.trim();
                    if !raw_name.is_empty() && !taken_folded.contains(&raw_name.to_lowercase()) {
                        return (raw_name.to_string(), entry.sex.clone(), "favorite");
                    }
                }
            }
            "hint_topic" => {
                if let Some(topic) = extract_role_topic(
                    ctx.hint,
                    taken_folded,
                    &cfg.role_topic_rules,
                    rule.max_words,
                    rule.max_chars,
                ) {
                    return (topic, None, "role");
                }
            }
            "hint_single" | "hint" => {
                if let Some(from_hint) = extract_hint_name(ctx.hint, taken_folded) {
                    return (from_hint, None, "hint");
                }
            }
            "human_names" => {
                if let Some((human, sex)) = pick_human_name(ctx.key, human_pool, taken_folded) {
                    return (human, sex, "human");
                }
            }
            "phonetic_fallback" | "call_signs" => {
                return (synthesize_phonetic_unique(ctx.key, taken_folded), None, "generated");
            }
            _ => {}
        }
    }

    if let Some((human, sex)) = pick_human_name(ctx.key, human_pool, taken_folded) {
        return (human, sex, "human");
    }
    (synthesize_phonetic_unique(ctx.key, taken_folded), None, "generated")
}

// ------------------------------------------------------------------ Reconciliation & Assignment

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct NameFavorite {
    pub name: String,
    #[serde(default)]
    pub sex: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct VoiceSpec {
    pub id: String,
    #[serde(default)]
    pub sex: Option<String>,
}

fn get_nonempty_str(row: &Map<String, Value>, k: &str) -> Option<String> {
    row.get(k)
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn is_explicit_or_renamed(row: &Map<String, Value>) -> bool {
    if row.get("name_locked").and_then(|v| v.as_bool()).unwrap_or(false)
        || row.get("name_locked").and_then(|v| v.as_i64()).unwrap_or(0) != 0
    {
        return true;
    }
    matches!(
        row.get("name_source").and_then(|v| v.as_str()),
        Some("explicit") | Some("renamed") | Some("user_renamed") | Some("agent_claimed")
    )
}

pub fn reconcile_seats(
    mut raw: IndexMap<String, Map<String, Value>>,
) -> (IndexMap<String, Map<String, Value>>, bool) {
    let mut changed = false;
    let mut by_tag: IndexMap<String, Vec<String>> = IndexMap::new();
    for k in raw.keys() {
        if let Some(tag) = extract_session_tag(k) {
            by_tag.entry(tag).or_default().push(k.clone());
        }
    }

    let mut skip_keys: HashSet<String> = HashSet::new();
    for (_tag, keys) in by_tag {
        if keys.len() <= 1 {
            continue;
        }
        let canonical = keys
            .iter()
            .find(|k| k.starts_with("session:"))
            .cloned()
            .unwrap_or_else(|| keys[0].clone());
        let mut merged = raw.get(&canonical).cloned().unwrap_or_default();
        for other in &keys {
            if other == &canonical {
                continue;
            }
            if let Some(other_row) = raw.get(other) {
                if is_explicit_or_renamed(other_row) && !is_explicit_or_renamed(&merged) {
                    if let Some(name) = other_row.get("name").cloned() {
                        merged.insert("name".to_string(), name);
                    }
                    if let Some(ns) = other_row.get("name_source").cloned() {
                        merged.insert("name_source".to_string(), ns);
                    }
                }
                if get_nonempty_str(&merged, "voice").is_none() {
                    if let Some(v) = other_row.get("voice").filter(|v| !v.is_null()) {
                        if v.as_str().map(|s| !s.is_empty()).unwrap_or(true) {
                            merged.insert("voice".to_string(), v.clone());
                        }
                    }
                }
                if get_nonempty_str(&merged, "provider").is_none() {
                    if let Some(p) = other_row.get("provider").filter(|v| !v.is_null()) {
                        if p.as_str().map(|s| !s.is_empty()).unwrap_or(true) {
                            merged.insert("provider".to_string(), p.clone());
                        }
                    }
                }
                if get_nonempty_str(&merged, "avatar_seed").is_none() {
                    if let Some(s) = other_row.get("avatar_seed").filter(|v| !v.is_null()) {
                        if s.as_str().map(|x| !x.is_empty()).unwrap_or(true) {
                            merged.insert("avatar_seed".to_string(), s.clone());
                        }
                    }
                }
            }
            skip_keys.insert(other.clone());
        }
        raw.insert(canonical, merged);
        changed = true;
    }

    let mut out: IndexMap<String, Map<String, Value>> = IndexMap::new();
    for (k, mut entry) in raw {
        if skip_keys.contains(&k) {
            continue;
        }
        if get_nonempty_str(&entry, "avatar_seed").is_none() {
            entry.insert("avatar_seed".to_string(), Value::String(avatar_seed_for(&k)));
            changed = true;
        }
        out.insert(k, entry);
    }
    (out, changed)
}

pub fn pick_voice(
    seats: &IndexMap<String, Map<String, Value>>,
    voices: &[VoiceSpec],
    live: &[String],
    preferred_sex: Option<&str>,
    key: &str,
) -> String {
    if voices.is_empty() {
        return String::new();
    }
    let mut live_keys: HashSet<String> = HashSet::new();
    for k in live {
        if let Some(resolved) = resolve_key(seats, k) {
            live_keys.insert(resolved);
        }
    }
    let mut live_counts: HashMap<String, usize> = HashMap::new();
    for k in &live_keys {
        if let Some(seat) = seats.get(k) {
            if let Some(v) = get_nonempty_str(seat, "voice") {
                *live_counts.entry(v).or_insert(0) += 1;
            }
        }
    }
    let mut total_counts: HashMap<String, usize> = HashMap::new();
    for seat in seats.values() {
        if let Some(v) = get_nonempty_str(seat, "voice") {
            *total_counts.entry(v).or_insert(0) += 1;
        }
    }
    let n = voices.len();
    let start_offset = if !key.is_empty() {
        let mut buf = [0u8; 4];
        blake2b_var(key.as_bytes(), &mut buf);
        (u32::from_be_bytes(buf) as usize) % n
    } else {
        0
    };

    let mut best_idx = 0usize;
    let mut best_rank: Option<(usize, usize, usize, usize)> = None;
    for (idx, voice) in voices.iter().enumerate() {
        let lc = *live_counts.get(&voice.id).unwrap_or(&0);
        let sex_mismatch = match (preferred_sex, voice.sex.as_deref()) {
            (Some(ps), Some(vs)) if !ps.is_empty() && ps == vs => 0usize,
            _ => 1usize,
        };
        let tc = *total_counts.get(&voice.id).unwrap_or(&0);
        let tie = (idx + n - start_offset) % n;
        let rank = (sex_mismatch, lc, tc, tie);
        if best_rank.map(|br| rank < br).unwrap_or(true) {
            best_rank = Some(rank);
            best_idx = idx;
        }
    }
    voices[best_idx].id.clone()
}

pub fn save_seats_atomic(store: &Path, seats: &IndexMap<String, Map<String, Value>>) -> Result<(), String> {
    if let Some(parent) = store.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
    }
    let tmp = store.with_extension("tmp");
    let mut serialized =
        serde_json::to_string_pretty(seats).map_err(|e| format!("serialize failed: {e}"))?;
    serialized.push('\n');
    fs::write(&tmp, serialized).map_err(|e| format!("write tmp failed: {e}"))?;
    fs::rename(&tmp, store).map_err(|e| format!("atomic rename failed: {e}"))?;
    Ok(())
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct AssignRequest {
    pub key: String,
    #[serde(default)]
    pub seats: IndexMap<String, Map<String, Value>>,
    #[serde(default)]
    pub names: Vec<NameFavorite>,
    #[serde(default)]
    pub voices: Vec<VoiceSpec>,
    #[serde(default)]
    pub live: Vec<String>,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub hint: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub working_on: String,
    #[serde(default)]
    pub workspace_name: String,
    #[serde(default)]
    pub naming_style: Option<String>,
    #[serde(default)]
    pub custom_aliases: HashMap<String, String>,
    #[serde(default)]
    pub naming_config: Option<NamingStylesConfig>,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub explicit_name: String,
    #[serde(default)]
    pub avatar_seed: String,
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub now_ms: Option<i64>,
    #[serde(default)]
    pub recent_window_days: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AssignResponse {
    pub canonical_key: String,
    pub seat: Map<String, Value>,
    pub dirty: bool,
    pub is_new: bool,
}

pub fn assign_seat(mut req: AssignRequest) -> AssignResponse {
    let clean_provider = req.provider.trim().to_string();
    let mut clean_explicit = if !req.explicit_name.trim().is_empty() {
        req.explicit_name.trim().to_string()
    } else {
        req.name.trim().to_string()
    };
    if clean_explicit.is_empty() {
        clean_explicit = extract_fragment_name(&req.key);
    }

    if let Some(resolved_key) = resolve_key(&req.seats, &req.key) {
        let mut existing = req.seats.get(&resolved_key).cloned().unwrap_or_default();
        let mut dirty = false;
        if !clean_provider.is_empty() && get_nonempty_str(&existing, "provider").is_none() {
            existing.insert("provider".to_string(), Value::String(clean_provider));
            dirty = true;
        }
        if get_nonempty_str(&existing, "avatar_seed").is_none() {
            let seed = if !req.avatar_seed.trim().is_empty() {
                req.avatar_seed.trim().to_string()
            } else {
                avatar_seed_for(&resolved_key)
            };
            existing.insert("avatar_seed".to_string(), Value::String(seed));
            dirty = true;
        }
        if get_nonempty_str(&existing, "voice").is_none() {
            let picked = pick_voice(&req.seats, &req.voices, &req.live, None, &resolved_key);
            if !picked.is_empty() {
                existing.insert("voice".to_string(), Value::String(picked));
                dirty = true;
            }
        }
        let existing_name = get_nonempty_str(&existing, "name").unwrap_or_default();
        if !clean_explicit.is_empty()
            && !is_explicit_or_renamed(&existing)
            && existing_name != clean_explicit
        {
            existing.insert("name".to_string(), Value::String(clean_explicit));
            existing.insert("name_source".to_string(), Value::String("explicit".to_string()));
            dirty = true;
        }
        if dirty {
            req.seats.insert(resolved_key.clone(), existing.clone());
            if let Some(ref sp) = req.store_path {
                let _ = save_seats_atomic(Path::new(sp), &req.seats);
            }
        }
        return AssignResponse {
            canonical_key: resolved_key,
            seat: existing,
            dirty,
            is_new: false,
        };
    }

    let store_key = req.key.trim().split('#').next().unwrap_or("").to_string();
    let live_resolved: HashSet<String> = req
        .live
        .iter()
        .filter_map(|k| resolve_key(&req.seats, k))
        .collect();
    let now_ms = req.now_ms.unwrap_or_else(|| {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0)
    });
    let recent_window_ms = (req.recent_window_days.unwrap_or(14) as i64) * 86_400_000;
    let cutoff_ms = now_ms.saturating_sub(recent_window_ms);

    let taken_folded: HashSet<String> = req
        .seats
        .iter()
        .filter(|(k, s)| {
            if live_resolved.contains(*k) {
                return true;
            }
            if is_explicit_or_renamed(s)
                || s.get("pinned").and_then(|v| v.as_bool()).unwrap_or(false)
            {
                return true;
            }
            if let Some(last_seen) = s.get("last_seen_at_ms").and_then(|v| v.as_i64()) {
                return last_seen >= cutoff_ms;
            }
            true
        })
        .filter_map(|(_, s)| get_nonempty_str(s, "name"))
        .map(|n| n.to_lowercase())
        .collect();

    let mut chosen_name: Option<String> = None;
    let mut preferred_sex: Option<String> = None;
    let mut name_source: Option<&'static str> = None;

    if !clean_explicit.is_empty() {
        chosen_name = Some(clean_explicit);
        name_source = Some("explicit");
    }

    if chosen_name.is_none() {
        let effective_cfg = req
            .naming_config
            .as_ref()
            .unwrap_or_else(|| default_naming_styles());
        let ctx = NamingContext {
            key: &store_key,
            role: &req.role,
            working_on: &req.working_on,
            workspace_name: &req.workspace_name,
            hint: &req.hint,
            naming_style: req.naming_style.as_deref(),
            custom_aliases: if req.custom_aliases.is_empty() {
                None
            } else {
                Some(&req.custom_aliases)
            },
        };
        let (nm, sex, src) = resolve_styled_name(&ctx, &taken_folded, &req.names, effective_cfg);
        chosen_name = Some(nm);
        preferred_sex = sex;
        name_source = Some(src);
    }

    let voice = pick_voice(
        &req.seats,
        &req.voices,
        &req.live,
        preferred_sex.as_deref(),
        &store_key,
    );
    let seed = if !req.avatar_seed.trim().is_empty() {
        req.avatar_seed.trim().to_string()
    } else {
        avatar_seed_for(&store_key)
    };

    let mut seat = Map::new();
    seat.insert("name".to_string(), Value::String(chosen_name.unwrap()));
    seat.insert("voice".to_string(), Value::String(voice));
    seat.insert("avatar_seed".to_string(), Value::String(seed));
    if matches!(name_source, Some("explicit") | Some("custom_alias")) {
        seat.insert(
            "name_source".to_string(),
            Value::String(name_source.unwrap().to_string()),
        );
    }
    if !clean_provider.is_empty() {
        seat.insert("provider".to_string(), Value::String(clean_provider));
    }
    req.seats.insert(store_key.clone(), seat.clone());
    if let Some(ref sp) = req.store_path {
        let _ = save_seats_atomic(Path::new(sp), &req.seats);
    }

    AssignResponse {
        canonical_key: store_key,
        seat,
        dirty: true,
        is_new: true,
    }
}

// ------------------------------------------------------------------ C ABI JSON FFI

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

#[derive(Deserialize)]
struct ReconcileReq {
    seats: IndexMap<String, Map<String, Value>>,
    #[serde(default)]
    store_path: Option<String>,
}

#[derive(Serialize)]
struct ReconcileResp {
    seats: IndexMap<String, Map<String, Value>>,
    changed: bool,
}

#[derive(Deserialize)]
struct GenerateNameReq {
    key: String,
    #[serde(default)]
    taken_folded: Vec<String>,
    #[serde(default)]
    hint: String,
    #[serde(default)]
    role: String,
    #[serde(default)]
    working_on: String,
    #[serde(default)]
    workspace_name: String,
    #[serde(default)]
    naming_style: Option<String>,
    #[serde(default)]
    custom_aliases: HashMap<String, String>,
    #[serde(default)]
    naming_config: Option<NamingStylesConfig>,
}

#[derive(Deserialize)]
struct AvatarSeedReq {
    key: String,
}

#[derive(Deserialize)]
struct ResolveKeyReq {
    seats: IndexMap<String, Map<String, Value>>,
    key: String,
}

#[derive(Deserialize)]
struct PickVoiceReq {
    seats: IndexMap<String, Map<String, Value>>,
    voices: Vec<VoiceSpec>,
    #[serde(default)]
    live: Vec<String>,
    #[serde(default)]
    preferred_sex: Option<String>,
    #[serde(default)]
    key: String,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_assign_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<AssignRequest>(raw) {
        Ok(req) => to_c_string(serde_json::to_string(&assign_seat(req)).unwrap_or_else(|_| "{}".to_string())),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_reconcile_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<ReconcileReq>(raw) {
        Ok(req) => {
            let (seats, changed) = reconcile_seats(req.seats);
            if changed {
                if let Some(ref sp) = req.store_path {
                    let _ = save_seats_atomic(Path::new(sp), &seats);
                }
            }
            to_c_string(
                serde_json::to_string(&ReconcileResp { seats, changed })
                    .unwrap_or_else(|_| "{}".to_string()),
            )
        }
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_generate_name_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<GenerateNameReq>(raw) {
        Ok(req) => {
            let taken: HashSet<String> = req.taken_folded.into_iter().map(|s| s.to_lowercase()).collect();
            let effective_cfg = req
                .naming_config
                .as_ref()
                .unwrap_or_else(|| default_naming_styles());
            let ctx = NamingContext {
                key: &req.key,
                role: &req.role,
                working_on: &req.working_on,
                workspace_name: &req.workspace_name,
                hint: &req.hint,
                naming_style: req.naming_style.as_deref(),
                custom_aliases: if req.custom_aliases.is_empty() {
                    None
                } else {
                    Some(&req.custom_aliases)
                },
            };
            let (name, sex, source) = resolve_styled_name(&ctx, &taken, &[], effective_cfg);
            to_c_string(
                serde_json::json!({ "name": name, "sex": sex, "name_source": source }).to_string(),
            )
        }
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_avatar_seed_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<AvatarSeedReq>(raw) {
        Ok(req) => to_c_string(serde_json::json!({ "avatar_seed": avatar_seed_for(&req.key) }).to_string()),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_resolve_key_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<ResolveKeyReq>(raw) {
        Ok(req) => to_c_string(
            serde_json::json!({ "resolved": resolve_key(&req.seats, &req.key) }).to_string(),
        ),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `seat_assigner_free_string`.
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_pick_voice_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<PickVoiceReq>(raw) {
        Ok(req) => {
            let v = pick_voice(
                &req.seats,
                &req.voices,
                &req.live,
                req.preferred_sex.as_deref(),
                &req.key,
            );
            to_c_string(serde_json::json!({ "voice": v }).to_string())
        }
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `ptr` must be a pointer returned by a `seat_assigner_*_json` function (or null).
#[no_mangle]
pub unsafe extern "C" fn seat_assigner_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

// ------------------------------------------------------------------ Tests

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn sample_voices() -> Vec<VoiceSpec> {
        vec![
            VoiceSpec { id: "record:voice:kokoro-af_alloy".into(), sex: Some("female".into()) },
            VoiceSpec { id: "record:voice:kokoro-af_aoede".into(), sex: Some("female".into()) },
            VoiceSpec { id: "record:voice:kokoro-af_bella".into(), sex: Some("female".into()) },
            VoiceSpec { id: "record:voice:clive".into(), sex: Some("male".into()) },
            VoiceSpec { id: "record:voice:am_adam".into(), sex: Some("male".into()) },
        ]
    }

    fn sample_favorites() -> Vec<NameFavorite> {
        vec![
            NameFavorite { name: "Lisa".into(), sex: Some("female".into()) },
            NameFavorite { name: "Cassandra".into(), sex: Some("female".into()) },
            NameFavorite { name: "Jennifer".into(), sex: Some("female".into()) },
            NameFavorite { name: "Robbie".into(), sex: Some("male".into()) },
        ]
    }

    #[test]
    fn avatar_seed_is_16_hex_and_deterministic() {
        let s1 = avatar_seed_for("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d");
        let s2 = avatar_seed_for("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d");
        assert_eq!(s1, s2);
        assert_eq!(s1.len(), 16);
        assert!(s1.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!(avatar_seed_for(""), avatar_seed_for("xdive"));
    }

    #[test]
    fn reconciles_legacy_split_session_and_client_entries_to_one_seat() {
        let dir = tempdir().unwrap();
        let store = dir.path().join("seats.json");
        let mut raw: IndexMap<String, Map<String, Value>> = IndexMap::new();
        raw.insert(
            "client:mcp_1".into(),
            serde_json::json!({"name": "Lisa", "voice": "record:voice:kokoro-af_alloy"})
                .as_object()
                .unwrap()
                .clone(),
        );
        raw.insert(
            "session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d".into(),
            serde_json::json!({"name": "Jennifer", "voice": "record:voice:kokoro-af_bella"})
                .as_object()
                .unwrap()
                .clone(),
        );
        raw.insert(
            "client:t3-neon-5bab9ceb".into(),
            serde_json::json!({"name": "Robbie", "voice": "record:voice:clive"})
                .as_object()
                .unwrap()
                .clone(),
        );

        let (reconciled, changed) = reconcile_seats(raw);
        assert!(changed);
        assert_eq!(reconciled.len(), 2);
        assert!(!reconciled.contains_key("client:t3-neon-5bab9ceb"));
        assert_eq!(
            resolve_key(&reconciled, "client:t3-neon-5bab9ceb").as_deref(),
            Some("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
        );
        assert_eq!(
            resolve_key(&reconciled, "t3-neon-5bab9ceb").as_deref(),
            Some("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
        );

        save_seats_atomic(&store, &reconciled).unwrap();
        let disk: Value = serde_json::from_str(&fs::read_to_string(&store).unwrap()).unwrap();
        assert_eq!(
            disk["session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d"]["voice"],
            "record:voice:kokoro-af_bella"
        );
    }

    #[test]
    fn explicit_name_and_fragment_name_override_favorites() {
        let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();
        let r1 = assign_seat(AssignRequest {
            key: "client:t3-neon-5bab9ceb".into(),
            seats: seats.clone(),
            names: sample_favorites(),
            voices: sample_voices(),
            provider: "t3-code".into(),
            name: "Neon".into(),
            ..AssignRequest::default()
        });
        assert_eq!(r1.seat["name"], "Neon");
        assert_eq!(r1.seat["name_source"], "explicit");
        seats.insert(r1.canonical_key.clone(), r1.seat.clone());

        // Reconnect via session UUID -> exact same seat & voice & seed!
        let r2 = assign_seat(AssignRequest {
            key: "session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d".into(),
            seats: seats.clone(),
            names: sample_favorites(),
            voices: sample_voices(),
            ..AssignRequest::default()
        });
        assert_eq!(r2.seat["name"], "Neon");
        assert_eq!(r2.seat["voice"], r1.seat["voice"]);
        assert_eq!(r2.seat["avatar_seed"], r1.seat["avatar_seed"]);
        assert!(!r2.is_new);
    }

    #[test]
    fn unlimited_collision_free_generation_over_300_seats() {
        let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();
        let mut seen_names: HashSet<String> = HashSet::new();
        let mut seen_seeds: HashSet<String> = HashSet::new();
        let voices = sample_voices();
        let favorites = sample_favorites();

        for i in 0..300 {
            let res = assign_seat(AssignRequest {
                key: format!("session:actor-{i:04}"),
                seats: seats.clone(),
                names: favorites.clone(),
                voices: voices.clone(),
                hint: format!("agent session {i:04x}bit"),
                ..AssignRequest::default()
            });
            let nm = res.seat["name"].as_str().unwrap().to_string();
            let sd = res.seat["avatar_seed"].as_str().unwrap().to_string();
            assert!(nm.bytes().all(|b| b.is_ascii_alphabetic()), "non-alpha: {nm}");
            assert!(seen_names.insert(nm.to_lowercase()), "duplicate name: {nm}");
            assert!(seen_seeds.insert(sd), "duplicate seed");
            seats.insert(res.canonical_key, res.seat);
        }
        assert_eq!(seen_names.len(), 300);
        assert_eq!(seen_seeds.len(), 300);
    }

    #[test]
    fn role_first_derives_crisp_topics_and_falls_back_to_clean_human_names() {
        let voices = sample_voices();
        let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();

        // 1. Crisp 1-word topics from role / working_on / workspace_name when role_first is requested
        let r_voice = assign_seat(AssignRequest {
            key: "session:v-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            role: "Voice".into(),
            naming_style: Some("role_first".into()),
            ..AssignRequest::default()
        });
        assert_eq!(r_voice.seat["name"], "Voice");
        seats.insert(r_voice.canonical_key, r_voice.seat);

        let r_git = assign_seat(AssignRequest {
            key: "session:g-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            working_on: "Fix git".into(),
            naming_style: Some("role_first".into()),
            ..AssignRequest::default()
        });
        assert_eq!(r_git.seat["name"], "Git");
        seats.insert(r_git.canonical_key, r_git.seat);

        let r_surf = assign_seat(AssignRequest {
            key: "session:s-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            workspace_name: "surfaces".into(),
            naming_style: Some("role_first".into()),
            ..AssignRequest::default()
        });
        assert_eq!(r_surf.seat["name"], "Surfaces");
        seats.insert(r_surf.canonical_key, r_surf.seat);

        let r_rust = assign_seat(AssignRequest {
            key: "session:r-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            working_on: "Build rust".into(),
            naming_style: Some("role_first".into()),
            ..AssignRequest::default()
        });
        assert_eq!(r_rust.seat["name"], "Rust");
        seats.insert(r_rust.canonical_key, r_rust.seat);

        // 2. Crisp 2-word topic
        let r_vg = assign_seat(AssignRequest {
            key: "session:vg-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            role: "Voice Gate Fixer".into(),
            naming_style: Some("role_first".into()),
            ..AssignRequest::default()
        });
        assert_eq!(r_vg.seat["name"], "Voice Gate");
        seats.insert(r_vg.canonical_key, r_vg.seat);

        // 3. No role/working_on/workspace -> falls back to clean human names (NOT alien syllables!)
        let human_set: HashSet<String> = default_naming_styles()
            .human_names
            .iter()
            .map(|h| h.as_favorite().name.to_lowercase())
            .collect();
        let r_human = assign_seat(AssignRequest {
            key: "session:unnamed-001".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            ..AssignRequest::default()
        });
        let hname = r_human.seat["name"].as_str().unwrap();
        assert!(
            human_set.contains(&hname.to_lowercase()),
            "expected clean human name from DATA pool, got {hname}"
        );
        seats.insert(r_human.canonical_key, r_human.seat);

        // 4. Explicit call_signs style uses phonetic synthesis
        let r_callsign = assign_seat(AssignRequest {
            key: "session:callsign-001".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            naming_style: Some("call_signs".into()),
            ..AssignRequest::default()
        });
        let cs = r_callsign.seat["name"].as_str().unwrap();
        assert!(is_clean_spoken_name(cs));
        assert!(!human_set.contains(&cs.to_lowercase()));

        // 5. Custom aliases style / map wins over topic & human names
        let mut aliases = HashMap::new();
        aliases.insert("session:custom-1".to_string(), "Captain".to_string());
        let r_alias = assign_seat(AssignRequest {
            key: "session:custom-1".into(),
            seats: seats.clone(),
            voices: voices.clone(),
            role: "Voice".into(),
            naming_style: Some("custom_aliases".into()),
            custom_aliases: aliases,
            ..AssignRequest::default()
        });
        assert_eq!(r_alias.seat["name"], "Captain");
        assert_eq!(r_alias.seat["name_source"], "custom_alias");
    }

    #[test]
    fn default_style_is_human_names_and_sex_mismatch_ranks_first() {
        assert_eq!(default_naming_styles().default_style, "human_names");
        let voices = sample_voices();
        let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();
        for (i, v) in [
            "record:voice:kokoro-af_alloy",
            "record:voice:kokoro-af_aoede",
            "record:voice:kokoro-af_bella",
        ]
        .iter()
        .enumerate()
        {
            seats.insert(
                format!("agy:0000000{i}-1111-2222-3333-444444444444"),
                serde_json::json!({"name": format!("User{i}"), "voice": v})
                    .as_object()
                    .unwrap()
                    .clone(),
            );
        }
        let live: Vec<String> = seats.keys().cloned().collect();
        let picked = pick_voice(&seats, &voices, &live, Some("female"), "agy:emma");
        let picked_spec = voices.iter().find(|v| v.id == picked).unwrap();
        assert_eq!(
            picked_spec.sex.as_deref(),
            Some("female"),
            "female name MUST get female voice even when male voices have lc=0, got {picked}"
        );

        let r = assign_seat(AssignRequest {
            key: "agy:790f292d-1111-2222-3333-444444444444".into(),
            seats: IndexMap::new(),
            names: vec![NameFavorite { name: "Emma".into(), sex: Some("female".into()) }],
            voices: voices.clone(),
            working_on: "What raw hands".into(),
            ..AssignRequest::default()
        });
        assert_eq!(r.seat["name"], "Emma");
    }

    #[test]
    fn active_scoped_taken_folded_unblocks_favorites_from_stale_seats_and_resolves_harness_prefixes() {
        let now_ms: i64 = 1_766_400_000_000;
        let stale_ms: i64 = now_ms - 30 * 86_400_000;
        let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();
        seats.insert(
            "session:aaaaaaaa-1111-2222-3333-444444444444".into(),
            serde_json::json!({
                "name": "Lisa",
                "voice": "record:voice:kokoro-af_alloy",
                "last_seen_at_ms": stale_ms
            })
            .as_object()
            .unwrap()
            .clone(),
        );
        seats.insert(
            "t3:bbbbbbbb-1111-2222-3333-444444444444".into(),
            serde_json::json!({
                "name": "Cassandra",
                "voice": "record:voice:kokoro-af_aoede",
                "name_locked": true,
                "last_seen_at_ms": stale_ms
            })
            .as_object()
            .unwrap()
            .clone(),
        );

        let res = assign_seat(AssignRequest {
            key: "claude:cccccccc-1111-2222-3333-444444444444".into(),
            seats: seats.clone(),
            names: vec![
                NameFavorite { name: "Cassandra".into(), sex: Some("female".into()) },
                NameFavorite { name: "Lisa".into(), sex: Some("female".into()) },
            ],
            voices: sample_voices(),
            now_ms: Some(now_ms),
            ..AssignRequest::default()
        });
        assert_eq!(res.seat["name"], "Lisa");

        assert_eq!(
            resolve_key(&seats, "agy:aaaaaaaa-1111-2222-3333-444444444444").as_deref(),
            Some("session:aaaaaaaa-1111-2222-3333-444444444444")
        );
        assert_eq!(
            resolve_key(&seats, "codex:bbbbbbbb-1111-2222-3333-444444444444").as_deref(),
            Some("t3:bbbbbbbb-1111-2222-3333-444444444444")
        );
    }
}
