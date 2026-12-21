//! "Build Once, Run Free Forever" — Pure-Rust Routine & Zero-AI Shortcut Compiler.
//!
//! Replaces legacy `src/xdive/tasks/routines.py` and `tools/run-work-later-or-on-a-repeat/do-work/python/routines.py`
//! with 100% parity plus the BUDAG export compiler:
//! - Atomic open-DATA persistence under `~/.xdive/routines.json`
//! - Spec-exact pure-Rust BLAKE3 content IDs (`routine:<16-hex>`)
//! - Compiles verified `keep-a-step-log` rows or session step sequences into parameterized routines
//! - Auto-tags any Send / Pay / Publish / Delete / irreversible step with `requires_confirm: true`
//!   so `$0` LLM replay ALWAYS respects `libaction_gate`
//! - Exports to `"xdive_replay"`, `"trillion_workflow"`, and `"apple_shortcut_script"`
//!
//! Zero extra Cargo dependencies (`std` + `serde` + `serde_json` only).

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

pub const ROUTINES_SCHEMA_VERSION: &str = "1.0.0";
pub const MAX_STEPS: usize = 40;
pub const MAX_ROUTINES: usize = 64;

static TMP_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

const ACTIONABLE_ROLES: &[&str] = &[
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
];

// ------------------------------------------------------------------ Pure-Rust Spec-Exact BLAKE3-256

const BLAKE3_IV: [u32; 8] = [
    0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB,
    0x5BE0CD19,
];
const BLAKE3_MSG_PERM: [usize; 16] = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8];
const BLAKE3_CHUNK_LEN: usize = 1024;
const BLAKE3_BLOCK_LEN: usize = 64;
const BLAKE3_FLAG_CHUNK_START: u32 = 1 << 0;
const BLAKE3_FLAG_CHUNK_END: u32 = 1 << 1;
const BLAKE3_FLAG_PARENT: u32 = 1 << 2;
const BLAKE3_FLAG_ROOT: u32 = 1 << 3;

#[inline]
fn blake3_g(state: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize, mx: u32, my: u32) {
    state[a] = state[a].wrapping_add(state[b]).wrapping_add(mx);
    state[d] = (state[d] ^ state[a]).rotate_right(16);
    state[c] = state[c].wrapping_add(state[d]);
    state[b] = (state[b] ^ state[c]).rotate_right(12);
    state[a] = state[a].wrapping_add(state[b]).wrapping_add(my);
    state[d] = (state[d] ^ state[a]).rotate_right(8);
    state[c] = state[c].wrapping_add(state[d]);
    state[b] = (state[b] ^ state[c]).rotate_right(7);
}

#[inline]
fn blake3_round(state: &mut [u32; 16], m: &[u32; 16]) {
    blake3_g(state, 0, 4, 8, 12, m[0], m[1]);
    blake3_g(state, 1, 5, 9, 13, m[2], m[3]);
    blake3_g(state, 2, 6, 10, 14, m[4], m[5]);
    blake3_g(state, 3, 7, 11, 15, m[6], m[7]);
    blake3_g(state, 0, 5, 10, 15, m[8], m[9]);
    blake3_g(state, 1, 6, 11, 12, m[10], m[11]);
    blake3_g(state, 2, 7, 8, 13, m[12], m[13]);
    blake3_g(state, 3, 4, 9, 14, m[14], m[15]);
}

#[inline]
fn blake3_permute(m: &mut [u32; 16]) {
    let mut permuted = [0u32; 16];
    for i in 0..16 {
        permuted[i] = m[BLAKE3_MSG_PERM[i]];
    }
    *m = permuted;
}

fn blake3_compress(
    chaining_value: &[u32; 8],
    block_words: &[u32; 16],
    counter: u64,
    block_len: u32,
    flags: u32,
) -> [u32; 16] {
    let mut state = [
        chaining_value[0],
        chaining_value[1],
        chaining_value[2],
        chaining_value[3],
        chaining_value[4],
        chaining_value[5],
        chaining_value[6],
        chaining_value[7],
        BLAKE3_IV[0],
        BLAKE3_IV[1],
        BLAKE3_IV[2],
        BLAKE3_IV[3],
        counter as u32,
        (counter >> 32) as u32,
        block_len,
        flags,
    ];
    let mut block = *block_words;
    for r in 0..7 {
        blake3_round(&mut state, &block);
        if r < 6 {
            blake3_permute(&mut block);
        }
    }
    for i in 0..8 {
        state[i] ^= state[i + 8];
        state[i + 8] ^= chaining_value[i];
    }
    state
}

fn blake3_words_from_le_bytes(bytes: &[u8; 64]) -> [u32; 16] {
    let mut out = [0u32; 16];
    for i in 0..16 {
        let base = i * 4;
        out[i] = u32::from_le_bytes([
            bytes[base],
            bytes[base + 1],
            bytes[base + 2],
            bytes[base + 3],
        ]);
    }
    out
}

#[derive(Clone, Copy)]
struct Blake3Output {
    input_cv: [u32; 8],
    block_words: [u32; 16],
    counter: u64,
    block_len: u32,
    flags: u32,
}

impl Blake3Output {
    fn chaining_value(&self) -> [u32; 8] {
        let out = blake3_compress(
            &self.input_cv,
            &self.block_words,
            self.counter,
            self.block_len,
            self.flags,
        );
        let mut cv = [0u32; 8];
        cv.copy_from_slice(&out[..8]);
        cv
    }

    fn root_bytes(&self) -> [u8; 32] {
        let out = blake3_compress(
            &self.input_cv,
            &self.block_words,
            0,
            self.block_len,
            self.flags | BLAKE3_FLAG_ROOT,
        );
        let mut bytes = [0u8; 32];
        for (i, w) in out[..8].iter().enumerate() {
            bytes[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        bytes
    }
}

struct Blake3ChunkState {
    chaining_value: [u32; 8],
    chunk_counter: u64,
    block: [u8; BLAKE3_BLOCK_LEN],
    block_len: u8,
    blocks_compressed: u8,
}

impl Blake3ChunkState {
    fn new(chunk_counter: u64) -> Self {
        Self {
            chaining_value: BLAKE3_IV,
            chunk_counter,
            block: [0u8; BLAKE3_BLOCK_LEN],
            block_len: 0,
            blocks_compressed: 0,
        }
    }

    fn len(&self) -> usize {
        BLAKE3_BLOCK_LEN * (self.blocks_compressed as usize) + (self.block_len as usize)
    }

    fn start_flag(&self) -> u32 {
        if self.blocks_compressed == 0 {
            BLAKE3_FLAG_CHUNK_START
        } else {
            0
        }
    }

    fn update(&mut self, mut input: &[u8]) {
        while !input.is_empty() {
            if self.block_len as usize == BLAKE3_BLOCK_LEN {
                let words = blake3_words_from_le_bytes(&self.block);
                let out = blake3_compress(
                    &self.chaining_value,
                    &words,
                    self.chunk_counter,
                    BLAKE3_BLOCK_LEN as u32,
                    self.start_flag(),
                );
                self.chaining_value.copy_from_slice(&out[..8]);
                self.blocks_compressed += 1;
                self.block = [0u8; BLAKE3_BLOCK_LEN];
                self.block_len = 0;
            }
            let want = BLAKE3_BLOCK_LEN - (self.block_len as usize);
            let take = want.min(input.len());
            self.block[self.block_len as usize..self.block_len as usize + take]
                .copy_from_slice(&input[..take]);
            self.block_len += take as u8;
            input = &input[take..];
        }
    }

    fn output(&self) -> Blake3Output {
        Blake3Output {
            input_cv: self.chaining_value,
            block_words: blake3_words_from_le_bytes(&self.block),
            counter: self.chunk_counter,
            block_len: self.block_len as u32,
            flags: self.start_flag() | BLAKE3_FLAG_CHUNK_END,
        }
    }
}

fn blake3_parent_output(left_cv: [u32; 8], right_cv: [u32; 8]) -> Blake3Output {
    let mut words = [0u32; 16];
    words[..8].copy_from_slice(&left_cv);
    words[8..].copy_from_slice(&right_cv);
    Blake3Output {
        input_cv: BLAKE3_IV,
        block_words: words,
        counter: 0,
        block_len: BLAKE3_BLOCK_LEN as u32,
        flags: BLAKE3_FLAG_PARENT,
    }
}

/// Pure-Rust spec-exact BLAKE3-256 returning lowercase 64-char hex digest.
pub fn blake3_hex(mut input: &[u8]) -> String {
    let mut chunk_state = Blake3ChunkState::new(0);
    let mut cv_stack: Vec<[u32; 8]> = Vec::new();

    while !input.is_empty() {
        if chunk_state.len() == BLAKE3_CHUNK_LEN {
            let mut new_cv = chunk_state.output().chaining_value();
            let mut total_chunks = chunk_state.chunk_counter + 1;
            while total_chunks & 1 == 0 {
                if let Some(left_cv) = cv_stack.pop() {
                    new_cv = blake3_parent_output(left_cv, new_cv).chaining_value();
                }
                total_chunks >>= 1;
            }
            cv_stack.push(new_cv);
            chunk_state = Blake3ChunkState::new(chunk_state.chunk_counter + 1);
        }
        let want = BLAKE3_CHUNK_LEN - chunk_state.len();
        let take = want.min(input.len());
        chunk_state.update(&input[..take]);
        input = &input[take..];
    }

    let mut output = chunk_state.output();
    while let Some(left_cv) = cv_stack.pop() {
        output = blake3_parent_output(left_cv, output.chaining_value());
    }
    let digest = output.root_bytes();
    let mut hex = String::with_capacity(64);
    for b in digest {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

// ------------------------------------------------------------------ Time, Normalization & Canonical JSON

fn now_iso_utc() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = dur.as_secs() as i64;
    let micros = dur.subsec_micros();
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3_600;
    let minute = (rem % 3_600) / 60;
    let second = rem % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}.{micros:06}Z")
}

fn canonicalize_value(val: &Value) -> Value {
    match val {
        Value::Object(map) => {
            let mut sorted: BTreeMap<&String, &Value> = BTreeMap::new();
            for (k, v) in map {
                sorted.insert(k, v);
            }
            let mut out = Map::new();
            for (k, v) in sorted {
                out.insert(k.clone(), canonicalize_value(v));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(arr.iter().map(canonicalize_value).collect()),
        other => other.clone(),
    }
}

fn canonical_json_string(val: &Value) -> String {
    serde_json::to_string(&canonicalize_value(val)).unwrap_or_default()
}

fn normalize_name_key(name: &str) -> String {
    name.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn slugify(value: &str, max_len: usize) -> String {
    let lower = value.trim().to_ascii_lowercase();
    let mut out = String::with_capacity(lower.len());
    let mut prev_dash = false;
    for ch in lower.chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let s: String = out.trim_matches('-').chars().take(max_len).collect();
    if s.is_empty() {
        "routine".to_string()
    } else {
        s
    }
}

fn strip_invisible(text: &str) -> String {
    text.chars()
        .filter(|&c| {
            !matches!(
                c as u32,
                0x00AD
                    | 0x034F
                    | 0x061C
                    | 0x115F..=0x1160
                    | 0x17B4..=0x17B5
                    | 0x180B..=0x180F
                    | 0x200B..=0x200F
                    | 0x202A..=0x202E
                    | 0x2060..=0x206F
                    | 0xFE00..=0xFE0F
                    | 0xFEFF
            )
        })
        .collect()
}

fn tokenize_words(text: &str) -> Vec<String> {
    let cleaned = strip_invisible(text).to_lowercase();
    let mut tokens = Vec::new();
    let mut cur = String::new();
    for ch in cleaned.chars() {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            tokens.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    tokens
}

fn is_printable_public_line(s: &str, max_len: usize) -> bool {
    let trimmed = s.trim();
    !trimmed.is_empty()
        && trimmed.chars().count() <= max_len
        && !s.chars().any(|c| c.is_control())
}

// ------------------------------------------------------------------ Secret & Confirm-Gate Rules (libaction_gate parity)

const SENSITIVE_WORDS: &[&str] = &[
    "password",
    "passwords",
    "passcode",
    "passcodes",
    "passphrase",
    "passphrases",
    "pin",
    "secret",
    "secrets",
    "token",
    "tokens",
    "cvv",
    "cvc",
    "ssn",
    "otp",
    "2fa",
    "mfa",
    "mnemonic",
    "credential",
    "credentials",
];

const SENSITIVE_PHRASES: &[&str] = &[
    "api key",
    "api keys",
    "secret key",
    "private key",
    "credit card",
    "seed phrase",
    "social security",
];

pub fn is_sensitive_text(text: &str) -> bool {
    let tokens = tokenize_words(text);
    if tokens.iter().any(|t| SENSITIVE_WORDS.contains(&t.as_str())) {
        return true;
    }
    let joined = tokens.join(" ");
    SENSITIVE_PHRASES.iter().any(|p| joined.contains(p))
}

/// Risky irreversible action keywords mirrored from `tools/check-an-action-before-an-ai-takes-it/do-work/check_an_action/local.py`.
/// Exact word forms prevent false positives on benign words like "postcard", "payload", or "spending".
const RISKY_WORDS: &[&str] = &[
    // Send / Submit / Reply / Forward
    "send",
    "sends",
    "sending",
    "sent",
    "submit",
    "submits",
    "submitting",
    "submission",
    "submissions",
    "reply",
    "replies",
    "replying",
    "forward",
    "forwards",
    "forwarding",
    "resend",
    "resends",
    "resending",
    // Publish / Post / Tweet
    "publish",
    "publishes",
    "publishing",
    "post",
    "posts",
    "posting",
    "tweet",
    "tweets",
    "tweeting",
    // Delete / Remove / Erase / Trash / Uninstall / Format
    "delete",
    "deletes",
    "deleting",
    "deletion",
    "deletions",
    "remove",
    "removes",
    "removing",
    "removal",
    "erase",
    "erases",
    "erasing",
    "erasure",
    "trash",
    "trashes",
    "trashing",
    "permanently",
    "uninstall",
    "uninstalls",
    "uninstalling",
    "format",
    // Pay / Buy / Purchase / Checkout / Transfer / Wire
    "pay",
    "pays",
    "paying",
    "payment",
    "payments",
    "buy",
    "buys",
    "buying",
    "purchase",
    "purchases",
    "purchasing",
    "checkout",
    "transfer",
    "transfers",
    "transferring",
    "wire",
    "wires",
    // Account / Auth / Unsubscribe
    "unsubscribe",
    "unsubscribes",
    "unsubscribing",
    "login",
    "logins",
];

const RISKY_PHRASES: &[&str] = &[
    "empty trash",
    "empty the trash",
    "rm rf",
    "drop table",
    "place order",
    "place an order",
    "place your order",
    "place the order",
    "order now",
    "sign in",
    "log in",
    "cancel subscription",
    "cancel my subscription",
    "cancel membership",
    "cancel plan",
    "cancel account",
    "cancel order",
];

fn normalize_key_name(k: &str) -> String {
    let low = k.trim().to_ascii_lowercase();
    let stripped = if low.starts_with("right") && low != "right" {
        low.trim_start_matches("right")
    } else if low.starts_with("left") && low != "left" {
        low.trim_start_matches("left")
    } else {
        low.as_str()
    };
    match stripped {
        "command" | "meta" | "super" => "cmd".to_string(),
        "ctrl" => "control".to_string(),
        "alt" | "opt" => "option".to_string(),
        "enter" => "return".to_string(),
        "backspace" | "del" => "delete".to_string(),
        other => other.to_string(),
    }
}

fn check_risky_combo(keys: &[String]) -> Option<String> {
    if keys.is_empty() {
        return None;
    }
    let set: BTreeSet<String> = keys.iter().map(|k| normalize_key_name(k)).collect();
    let has = |k: &str| set.contains(k);
    if has("cmd") && has("delete") {
        return Some("risky key combo: cmd+delete (delete)".to_string());
    }
    if has("shift") && has("forwarddelete") {
        return Some("risky key combo: shift+forwarddelete (delete)".to_string());
    }
    if (has("cmd") && has("return"))
        || (has("cmd") && has("shift") && has("d"))
        || (has("control") && has("return"))
    {
        return Some("risky key combo: send shortcut".to_string());
    }
    if (has("cmd") && has("q")) || (has("cmd") && has("w")) {
        return Some("risky key combo: quit or close".to_string());
    }
    None
}

/// Evaluate whether a routine step requires `libaction_gate` confirmation on replay.
/// Returns `Some(reason)` if the step touches Send / Pay / Publish / Delete / irreversible actions.
pub fn assess_confirm_reason(
    action: &str,
    label: &str,
    text: Option<&str>,
    command_line: &str,
    keys: &[String],
) -> Option<String> {
    if let Some(combo_reason) = check_risky_combo(keys) {
        return Some(combo_reason);
    }
    let mut combined = String::new();
    for part in [Some(action), Some(label), text, Some(command_line)]
        .into_iter()
        .flatten()
    {
        if !part.is_empty() {
            combined.push(' ');
            combined.push_str(part);
        }
    }
    let tokens = tokenize_words(&combined);
    for tok in &tokens {
        if RISKY_WORDS.contains(&tok.as_str()) {
            return Some(format!("libaction_gate confirm: risky keyword \"{tok}\""));
        }
    }
    let joined = tokens.join(" ");
    for phrase in RISKY_PHRASES {
        if joined.contains(phrase) {
            return Some(format!("libaction_gate confirm: risky phrase \"{phrase}\""));
        }
    }
    // Check inline hotkey text inside command_line (e.g. "hotkey cmd+return" or "press cmd+delete")
    let lower_cmd = command_line.to_ascii_lowercase();
    for word in lower_cmd.split_whitespace() {
        if word.contains('+') {
            let parts: Vec<String> = word.split('+').map(String::from).collect();
            if let Some(combo_reason) = check_risky_combo(&parts) {
                return Some(combo_reason);
            }
        }
    }
    None
}

// ------------------------------------------------------------------ Data Model

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RoutineParameter {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_value: Option<String>,
    #[serde(default = "default_true")]
    pub required: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RoutineStep {
    pub index: usize,
    pub action: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub word: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub param_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub keys: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub point: Option<[f64; 2]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    pub command_line: String,
    pub requires_confirm: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confirm_reason: Option<String>,
    pub gate_policy: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RoutineRecord {
    pub id: String,
    pub content_blake3: String,
    pub name: String,
    pub request: String,
    pub target: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub source: String,
    pub zero_ai_replay: bool,
    pub estimated_llm_cost_usd: f64,
    pub confirm_step_count: usize,
    pub parameters: Vec<RoutineParameter>,
    pub steps: Vec<RoutineStep>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RoutineStoreFile {
    schema_version: String,
    kind: String,
    updated_at: String,
    routines: Vec<RoutineRecord>,
}

impl Default for RoutineStoreFile {
    fn default() -> Self {
        Self {
            schema_version: ROUTINES_SCHEMA_VERSION.to_string(),
            kind: "xdive-routines-store".to_string(),
            updated_at: now_iso_utc(),
            routines: Vec::new(),
        }
    }
}

// ------------------------------------------------------------------ Atomic Persistence (`~/.xdive/routines.json`)

pub fn default_routines_path() -> PathBuf {
    if let Ok(env_path) = std::env::var("XDIVE_ROUTINES_PATH") {
        let trimmed = env_path.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    let home = std::env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join(".xdive").join("routines.json")
}

fn resolve_store_path(store_path: Option<&Path>) -> PathBuf {
    match store_path {
        Some(p) => p.to_path_buf(),
        None => default_routines_path(),
    }
}

fn load_store(path: &Path) -> Result<RoutineStoreFile, String> {
    if !path.is_file() {
        return Ok(RoutineStoreFile::default());
    }
    let raw = fs::read_to_string(path)
        .map_err(|e| format!("failed to read routines store {}: {e}", path.display()))?;
    if raw.trim().is_empty() {
        return Ok(RoutineStoreFile::default());
    }
    serde_json::from_str::<RoutineStoreFile>(&raw)
        .map_err(|e| format!("invalid routines store JSON {}: {e}", path.display()))
}

fn save_store_atomic(path: &Path, store: &RoutineStoreFile) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| {
                format!("failed to create routines directory {}: {e}", parent.display())
            })?;
        }
    }
    let encoded = serde_json::to_string_pretty(store)
        .map_err(|e| format!("failed to serialize routines store: {e}"))?;
    let seq = TMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(
        ".{}.tmp.{}.{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("routines.json"),
        std::process::id(),
        seq
    );
    let tmp_path = path.with_file_name(tmp_name);
    {
        let mut f = fs::File::create(&tmp_path)
            .map_err(|e| format!("failed to create temp routines file {}: {e}", tmp_path.display()))?;
        f.write_all(encoded.as_bytes())
            .and_then(|_| f.write_all(b"\n"))
            .and_then(|_| f.sync_all())
            .map_err(|e| format!("failed to write temp routines file {}: {e}", tmp_path.display()))?;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("failed to atomically replace {}: {e}", path.display())
    })
}

// ------------------------------------------------------------------ Content BLAKE3 ID Computation

fn compute_routine_blake3(
    name: &str,
    request: &str,
    target: &str,
    parameters: &[RoutineParameter],
    steps: &[RoutineStep],
) -> String {
    let semantic = json!({
        "schema_version": ROUTINES_SCHEMA_VERSION,
        "name": name.trim(),
        "request": request.trim(),
        "target": target.trim(),
        "parameters": parameters,
        "steps": steps,
    });
    let canonical = canonical_json_string(&semantic);
    blake3_hex(canonical.as_bytes())
}

// ------------------------------------------------------------------ Step Parsing (keep-a-step-log + Session Steps)

fn extract_template_params(s: &str, out: &mut BTreeSet<String>) {
    let bytes = s.as_bytes();
    let mut i = 0;
    while i + 3 < bytes.len() {
        if bytes[i] == b'{' && bytes[i + 1] == b'{' {
            if let Some(rel_end) = s[i + 2..].find("}}") {
                let raw_name = s[i + 2..i + 2 + rel_end].trim();
                if !raw_name.is_empty()
                    && raw_name
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
                {
                    out.insert(raw_name.to_string());
                }
                i = i + 2 + rel_end + 2;
                continue;
            }
        }
        i += 1;
    }
}

fn quote_line_text(text: &str) -> String {
    let escaped = text
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\t', "\\t");
    format!("\"{escaped}\"")
}

fn unquote_token(s: &str) -> String {
    let t = s.trim();
    if t.len() >= 2 && ((t.starts_with('"') && t.ends_with('"')) || (t.starts_with('\'') && t.ends_with('\''))) {
        t[1..t.len() - 1]
            .replace("\\\"", "\"")
            .replace("\\\\", "\\")
    } else {
        t.to_string()
    }
}

fn parse_point(val: Option<&Value>) -> Option<[f64; 2]> {
    let arr = val?.as_array()?;
    if arr.len() < 2 {
        return None;
    }
    let x = arr[0].as_f64()?;
    let y = arr[1].as_f64()?;
    if x.is_finite() && y.is_finite() {
        Some([x, y])
    } else {
        None
    }
}

fn build_command_line(
    action: &str,
    label: &str,
    text: Option<&str>,
    keys: &[String],
    point: Option<[f64; 2]>,
    app: Option<&str>,
) -> String {
    match action {
        "press" | "click" | "double" | "focus" => {
            if !label.is_empty() {
                format!("{action} {}", quote_line_text(label))
            } else if let Some([x, y]) = point {
                format!("{action} ({x:.0}, {y:.0})")
            } else {
                action.to_string()
            }
        }
        "type" => {
            let txt = text.unwrap_or("");
            if !label.is_empty() {
                format!("type {} {}", quote_line_text(label), quote_line_text(txt))
            } else {
                format!("type {}", quote_line_text(txt))
            }
        }
        "hotkey" | "key" => {
            if !keys.is_empty() {
                format!("hotkey {}", keys.join("+"))
            } else if !label.is_empty() {
                format!("hotkey {label}")
            } else {
                "hotkey".to_string()
            }
        }
        "open" => {
            let tgt = if !label.is_empty() {
                label
            } else {
                app.unwrap_or("")
            };
            if !tgt.is_empty() {
                format!("open {}", quote_line_text(tgt))
            } else {
                "open".to_string()
            }
        }
        "plan" => "plan".to_string(),
        other => {
            if !label.is_empty() {
                format!("{other} {}", quote_line_text(label))
            } else {
                other.to_string()
            }
        }
    }
}

fn parse_step_log_line(
    raw_step_str: &str,
    point: Option<[f64; 2]>,
    default_app: Option<&str>,
    index: usize,
) -> Result<RoutineStep, String> {
    let trimmed = raw_step_str.trim();
    if trimmed.is_empty() {
        return Err(format!("step {index}: empty step-log command"));
    }
    if is_sensitive_text(trimmed) {
        return Err(format!(
            "step {index}: sensitive/secret text detected and refused from routine storage"
        ));
    }

    let mut parts = trimmed.splitn(2, char::is_whitespace);
    let raw_verb = parts.next().unwrap_or("").trim().to_ascii_lowercase();
    let rest = parts.next().unwrap_or("").trim();

    let action = match raw_verb.as_str() {
        "el_press" | "press" => "press",
        "el_focus" | "focus" => "focus",
        "el_type" | "type" => "type",
        "click" => "click",
        "double" | "double_click" => "double",
        "hotkey" | "key" | "shortcut" => "hotkey",
        "open" => "open",
        "scroll" => "scroll",
        "wait" => "wait",
        "plan" => "plan",
        _ => "press",
    }
    .to_string();

    let mut role = String::new();
    let mut label = String::new();
    let mut text: Option<String> = None;
    let mut keys: Vec<String> = Vec::new();

    if action == "hotkey" {
        if !rest.is_empty() {
            keys = rest
                .split(['+', ' '])
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(normalize_key_name)
                .collect();
            label = keys.join("+");
        }
    } else if action == "type" {
        // Formats: `type #2 "quarterly"` or `type "Search" "quarterly"` or `type "quarterly"`
        let after_ref = if rest.starts_with('#') {
            rest.splitn(2, char::is_whitespace)
                .nth(1)
                .unwrap_or("")
                .trim()
        } else {
            rest
        };
        role = "AXSearchField".to_string();
        if let Some(first_q) = after_ref.find('"') {
            let tail = &after_ref[first_q + 1..];
            if let Some(end_q) = tail.find('"') {
                let first_str = tail[..end_q].to_string();
                let rem = tail[end_q + 1..].trim();
                if rem.starts_with('"') {
                    label = first_str;
                    text = Some(unquote_token(rem));
                } else {
                    text = Some(first_str);
                }
            } else {
                text = Some(unquote_token(after_ref));
            }
        } else if !after_ref.is_empty() {
            text = Some(after_ref.to_string());
        }
    } else if action == "open" {
        label = unquote_token(rest);
    } else if action != "plan" {
        // e.g. `el_press #4 "Send"` or `press "Publish"` or `click (120, 44)`
        let cleaned_rest = if rest.starts_with('#') {
            rest.splitn(2, char::is_whitespace)
                .nth(1)
                .unwrap_or("")
                .trim()
        } else {
            rest
        };
        if !cleaned_rest.is_empty() && !cleaned_rest.starts_with('(') {
            label = unquote_token(cleaned_rest);
            role = "AXButton".to_string();
        }
    }

    let command_line = build_command_line(
        &action,
        &label,
        text.as_deref(),
        &keys,
        point,
        default_app,
    );
    let confirm_reason =
        assess_confirm_reason(&action, &label, text.as_deref(), &command_line, &keys);
    let requires_confirm = confirm_reason.is_some();
    let gate_policy = if requires_confirm {
        "libaction_gate:confirm".to_string()
    } else {
        "libaction_gate:allow".to_string()
    };

    Ok(RoutineStep {
        index,
        action,
        role,
        label,
        text,
        word: None,
        param_ref: None,
        keys,
        point,
        app: default_app.map(String::from),
        command_line,
        requires_confirm,
        confirm_reason,
        gate_policy,
    })
}

fn compile_single_step(
    raw: &Value,
    index: usize,
    request: &str,
    default_app: Option<&str>,
) -> Result<Option<RoutineStep>, String> {
    // Support plain string step lines directly
    if let Some(s) = raw.as_str() {
        return parse_step_log_line(s, None, default_app, index).map(Some);
    }

    let Some(obj) = raw.as_object() else {
        return Err(format!("step {index}: expected object or command string"));
    };

    // Case 1: `keep-a-step-log` row shape (`{ at, agent, step, point?, outcome?, error?, reason? }`)
    if let Some(step_str) = obj.get("step").and_then(|v| v.as_str()) {
        let err_str = obj
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let outcome = obj
            .get("outcome")
            .and_then(|v| v.as_str())
            .unwrap_or("done")
            .trim()
            .to_ascii_lowercase();
        let verified = err_str.is_empty()
            && matches!(
                outcome.as_str(),
                "" | "done" | "ok" | "allow" | "allowed" | "success" | "completed"
            );
        if !verified {
            // Skip unverified / failed / denied step-log rows cleanly
            return Ok(None);
        }
        let point = parse_point(obj.get("point"));
        let step_app = obj
            .get("app")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(default_app);
        let mut compiled = parse_step_log_line(step_str, point, step_app, index)?;
        if obj.get("requires_confirm").and_then(|v| v.as_bool()) == Some(true)
            && !compiled.requires_confirm
        {
            compiled.requires_confirm = true;
            compiled.confirm_reason = Some("explicitly flagged requires_confirm".to_string());
            compiled.gate_policy = "libaction_gate:confirm".to_string();
        }
        return Ok(Some(compiled));
    }

    // Case 2: Structured session step (`{ action, role, label, text?, word?, keys?, point?, app?, param? }`)
    let raw_action = obj
        .get("action")
        .or_else(|| obj.get("verb"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let action = raw_action.strip_prefix("el_").unwrap_or(&raw_action).to_string();
    if !matches!(
        action.as_str(),
        "press" | "focus" | "type" | "click" | "double" | "hotkey" | "key" | "open" | "scroll" | "wait" | "plan"
    ) {
        return Err(format!(
            "step {index}: unknown action \"{action}\"; expected press, focus, type, click, double, hotkey, open, scroll, wait, or plan"
        ));
    }

    let role = obj
        .get("role")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if !role.is_empty() && !ACTIONABLE_ROLES.contains(&role.as_str()) {
        return Err(format!(
            "step {index}: role \"{role}\" is not an actionable AX role"
        ));
    }

    let label = obj
        .get("label")
        .or_else(|| obj.get("title"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if !label.is_empty() {
        if !is_printable_public_line(&label, 200) {
            return Err(format!(
                "step {index}: label must be 1-200 printable characters"
            ));
        }
        if is_sensitive_text(&label) {
            return Err(format!(
                "step {index}: label names a sensitive field and is refused from routines"
            ));
        }
    }

    let param_ref = obj
        .get("param")
        .or_else(|| obj.get("param_ref"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);

    let word = obj
        .get("word")
        .and_then(|v| v.as_u64())
        .map(|n| n as usize);

    if let Some(w) = word {
        let req_words: Vec<&str> = request.split_whitespace().collect();
        if w == 0 || w > req_words.len() {
            return Err(format!(
                "step {index}: word index {w} out of bounds for request"
            ));
        }
        let chosen = req_words[w - 1];
        if chosen.chars().count() > 40 || is_sensitive_text(chosen) {
            return Err(format!("step {index}: word {w} is not a safe search term"));
        }
    }

    let mut text = obj
        .get("text")
        .or_else(|| obj.get("value"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    if text.is_none() {
        if let Some(ref p) = param_ref {
            text = Some(format!("{{{{{p}}}}}"));
        }
    }
    if let Some(ref t) = text {
        if is_sensitive_text(t) {
            return Err(format!(
                "step {index}: step text appears to contain a secret and is refused"
            ));
        }
    }

    let keys: Vec<String> = obj
        .get("keys")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().map(normalize_key_name))
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default();

    let point = parse_point(obj.get("point"));
    let app = obj
        .get("app")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| default_app.map(String::from));

    let command_line = obj
        .get("command_line")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| {
            build_command_line(
                &action,
                &label,
                text.as_deref(),
                &keys,
                point,
                app.as_deref(),
            )
        });

    let explicit_confirm = obj
        .get("requires_confirm")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let auto_reason =
        assess_confirm_reason(&action, &label, text.as_deref(), &command_line, &keys);
    let requires_confirm = explicit_confirm || auto_reason.is_some();
    let confirm_reason = auto_reason.or_else(|| {
        if explicit_confirm {
            Some("explicitly flagged requires_confirm".to_string())
        } else {
            None
        }
    });
    let gate_policy = if requires_confirm {
        "libaction_gate:confirm".to_string()
    } else {
        "libaction_gate:allow".to_string()
    };

    Ok(Some(RoutineStep {
        index,
        action,
        role,
        label,
        text,
        word,
        param_ref,
        keys,
        point,
        app,
        command_line,
        requires_confirm,
        confirm_reason,
        gate_policy,
    }))
}

// ------------------------------------------------------------------ Public Routine Operations

/// Compile verified `keep-a-step-log` rows or a session step sequence into a parameterized,
/// confirm-gated routine with a deterministic BLAKE3 content ID, persisted atomically to `~/.xdive/routines.json`.
pub fn routine_save_from_steps(req: &Value, store_path: Option<&Path>) -> Result<Value, String> {
    let Some(obj) = req.as_object() else {
        return Err("routine_save_from_steps requires a JSON object".to_string());
    };

    let name = obj
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if !is_printable_public_line(&name, 80) {
        return Err("routine name must be 1-80 printable characters".to_string());
    }
    if is_sensitive_text(&name) {
        return Err("routine name appears to contain sensitive text and is refused".to_string());
    }

    let request = obj
        .get("request")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&name)
        .to_string();
    if !is_printable_public_line(&request, 512) {
        return Err("routine request must be 1-512 printable characters".to_string());
    }
    if is_sensitive_text(&request) {
        return Err("routine request reads like it holds a secret and is never saved".to_string());
    }

    let target = obj
        .get("target")
        .or_else(|| obj.get("app"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("desktop")
        .to_string();
    if !is_printable_public_line(&target, 256) {
        return Err("routine target must be 1-256 printable characters".to_string());
    }

    let description = obj
        .get("description")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(400).collect::<String>());

    let (source, raw_steps) = if let Some(arr) = obj.get("step_log_rows").and_then(|v| v.as_array())
    {
        ("step_log".to_string(), arr.as_slice())
    } else if let Some(arr) = obj.get("steps").and_then(|v| v.as_array()) {
        let inferred_source = obj
            .get("source")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                if arr.iter().any(|r| r.get("step").and_then(|v| v.as_str()).is_some()) {
                    "step_log".to_string()
                } else {
                    "session".to_string()
                }
            });
        (inferred_source, arr.as_slice())
    } else {
        return Err("routine_save_from_steps requires non-empty steps or step_log_rows".to_string());
    };

    let default_app = if target == "desktop" {
        None
    } else {
        Some(target.as_str())
    };

    let mut compiled_steps: Vec<RoutineStep> = Vec::new();
    for raw_step in raw_steps {
        let next_idx = compiled_steps.len() + 1;
        if let Some(step) = compile_single_step(raw_step, next_idx, &request, default_app)? {
            compiled_steps.push(step);
            if compiled_steps.len() > MAX_STEPS {
                return Err(format!("routine exceeds maximum of {MAX_STEPS} steps"));
            }
        }
    }
    if compiled_steps.is_empty() {
        return Err("routine requires at least 1 verified step".to_string());
    }

    // Collect explicit parameters + auto-discovered `{{param}}` placeholders
    let mut param_map: BTreeMap<String, RoutineParameter> = BTreeMap::new();
    if let Some(raw_params) = obj.get("parameters").and_then(|v| v.as_array()) {
        for p in raw_params {
            if let Some(po) = p.as_object() {
                let pname = po
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_string();
                if pname.is_empty() || is_sensitive_text(&pname) {
                    continue;
                }
                param_map.insert(
                    pname.clone(),
                    RoutineParameter {
                        name: pname,
                        description: po
                            .get("description")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(String::from),
                        default_value: po
                            .get("default_value")
                            .or_else(|| po.get("default"))
                            .and_then(|v| v.as_str())
                            .map(String::from),
                        required: po
                            .get("required")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(true),
                    },
                );
            } else if let Some(s) = p.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                if !is_sensitive_text(s) {
                    param_map.insert(
                        s.to_string(),
                        RoutineParameter {
                            name: s.to_string(),
                            description: None,
                            default_value: None,
                            required: true,
                        },
                    );
                }
            }
        }
    }

    let mut discovered_params: BTreeSet<String> = BTreeSet::new();
    for step in &compiled_steps {
        extract_template_params(&step.label, &mut discovered_params);
        extract_template_params(&step.command_line, &mut discovered_params);
        if let Some(ref t) = step.text {
            extract_template_params(t, &mut discovered_params);
        }
        if let Some(ref pr) = step.param_ref {
            discovered_params.insert(pr.clone());
        }
    }
    for pname in discovered_params {
        param_map.entry(pname.clone()).or_insert(RoutineParameter {
            name: pname,
            description: None,
            default_value: None,
            required: true,
        });
    }
    let parameters: Vec<RoutineParameter> = param_map.into_values().collect();

    let confirm_step_count = compiled_steps.iter().filter(|s| s.requires_confirm).count();
    let content_blake3 =
        compute_routine_blake3(&name, &request, &target, &parameters, &compiled_steps);
    let id = format!("routine:{}", &content_blake3[..16]);

    let path = resolve_store_path(store_path);
    let mut store = load_store(&path)?;
    let now = now_iso_utc();
    let name_key = normalize_name_key(&name);

    let existing_created = store
        .routines
        .iter()
        .find(|r| r.id == id || normalize_name_key(&r.name) == name_key)
        .map(|r| r.created_at.clone());
    let created = existing_created.is_none();

    let record = RoutineRecord {
        id: id.clone(),
        content_blake3,
        name,
        request,
        target,
        description,
        source,
        zero_ai_replay: true,
        estimated_llm_cost_usd: 0.0,
        confirm_step_count,
        parameters,
        steps: compiled_steps,
        created_at: existing_created.unwrap_or_else(|| now.clone()),
        updated_at: now.clone(),
    };

    // Replace existing routine with same ID or same normalized name; enforce MAX_ROUTINES
    store
        .routines
        .retain(|r| r.id != record.id && normalize_name_key(&r.name) != name_key);
    if store.routines.len() >= MAX_ROUTINES {
        return Err(format!(
            "routines store full: maximum {MAX_ROUTINES} routines reached"
        ));
    }
    store.routines.push(record.clone());
    store.updated_at = now;
    save_store_atomic(&path, &store)?;

    Ok(json!({
        "ok": true,
        "created": created,
        "id": record.id,
        "content_blake3": record.content_blake3,
        "confirm_step_count": record.confirm_step_count,
        "routine": record,
        "path": path.to_string_lossy(),
    }))
}

pub fn routine_list(store_path: Option<&Path>) -> Result<Value, String> {
    let path = resolve_store_path(store_path);
    let store = load_store(&path)?;
    Ok(json!({
        "ok": true,
        "count": store.routines.len(),
        "routines": store.routines,
        "path": path.to_string_lossy(),
    }))
}

fn find_routine<'a>(store: &'a RoutineStoreFile, id_or_name: &str) -> Option<&'a RoutineRecord> {
    let raw = id_or_name.trim();
    if raw.is_empty() {
        return None;
    }
    // 1. Exact id or full content_blake3
    if let Some(r) = store
        .routines
        .iter()
        .find(|r| r.id == raw || r.content_blake3 == raw)
    {
        return Some(r);
    }
    // 2. Normalized name or legacy "run <name>" utterance match
    let norm = normalize_name_key(raw);
    let stripped_run = norm
        .strip_prefix("run ")
        .map(|s| s.trim_end_matches('.').trim())
        .unwrap_or(norm.trim_end_matches('.').trim());
    store
        .routines
        .iter()
        .find(|r| normalize_name_key(&r.name) == norm || normalize_name_key(&r.name) == stripped_run)
}

pub fn routine_get(id_or_name: &str, store_path: Option<&Path>) -> Result<Value, String> {
    let path = resolve_store_path(store_path);
    let store = load_store(&path)?;
    let Some(routine) = find_routine(&store, id_or_name) else {
        return Err(format!("routine not found: {id_or_name}"));
    };
    Ok(json!({
        "ok": true,
        "routine": routine,
    }))
}

pub fn routine_match_utterance(text: &str, store_path: Option<&Path>) -> Result<Value, String> {
    let norm = normalize_name_key(text);
    let Some(rest) = norm.strip_prefix("run ") else {
        return Ok(json!({ "ok": true, "matched": false, "routine": Value::Null }));
    };
    let name_clean = rest.trim_end_matches('.').trim();
    let path = resolve_store_path(store_path);
    let store = load_store(&path)?;
    if let Some(r) = store
        .routines
        .iter()
        .find(|r| normalize_name_key(&r.name) == name_clean)
    {
        Ok(json!({ "ok": true, "matched": true, "routine": r }))
    } else {
        Ok(json!({ "ok": true, "matched": false, "routine": Value::Null }))
    }
}

pub fn routine_delete(id_or_name: &str, store_path: Option<&Path>) -> Result<Value, String> {
    let path = resolve_store_path(store_path);
    let mut store = load_store(&path)?;
    let target_id = find_routine(&store, id_or_name)
        .map(|r| r.id.clone())
        .ok_or_else(|| format!("routine not found: {id_or_name}"))?;
    store.routines.retain(|r| r.id != target_id);
    store.updated_at = now_iso_utc();
    save_store_atomic(&path, &store)?;
    Ok(json!({
        "ok": true,
        "deleted": true,
        "id": target_id,
        "remaining": store.routines.len(),
    }))
}

// ------------------------------------------------------------------ Deterministic $0 Replay Preparation

fn resolve_param_values(
    routine: &RoutineRecord,
    params: Option<&Value>,
) -> Result<BTreeMap<String, String>, String> {
    let mut values: BTreeMap<String, String> = BTreeMap::new();
    for p in &routine.parameters {
        if let Some(ref def) = p.default_value {
            values.insert(p.name.clone(), def.clone());
        }
    }
    if let Some(pmap) = params.and_then(|v| v.as_object()) {
        for (k, v) in pmap {
            let s = match v {
                Value::String(s) => s.clone(),
                Value::Number(n) => n.to_string(),
                Value::Bool(b) => b.to_string(),
                Value::Null => continue,
                other => other.to_string(),
            };
            if is_sensitive_text(&s) {
                return Err(format!(
                    "parameter \"{k}\" appears to contain sensitive/secret data and is refused"
                ));
            }
            if s.chars().any(|c| c.is_control()) {
                return Err(format!(
                    "parameter \"{k}\" contains forbidden control characters"
                ));
            }
            values.insert(k.clone(), s);
        }
    }
    for p in &routine.parameters {
        if p.required && !values.contains_key(&p.name) {
            return Err(format!("missing required routine parameter \"{}\"", p.name));
        }
    }
    Ok(values)
}

fn substitute_templates(input: &str, values: &BTreeMap<String, String>) -> String {
    let mut out = input.to_string();
    for (k, v) in values {
        let needle = format!("{{{{{k}}}}}");
        if out.contains(&needle) {
            out = out.replace(&needle, v);
        }
    }
    out
}

fn materialize_replay_steps(
    routine: &RoutineRecord,
    params: Option<&Value>,
) -> Result<(BTreeMap<String, String>, Vec<Value>), String> {
    let values = resolve_param_values(routine, params)?;
    let req_words: Vec<&str> = routine.request.split_whitespace().collect();
    let mut steps_out: Vec<Value> = Vec::with_capacity(routine.steps.len());

    for step in &routine.steps {
        let label = substitute_templates(&step.label, &values);
        let text = if let Some(ref t) = step.text {
            Some(substitute_templates(t, &values))
        } else if let Some(w) = step.word {
            req_words.get(w.saturating_sub(1)).map(|s| (*s).to_string())
        } else {
            None
        };
        let act_line = build_command_line(
            &step.action,
            &label,
            text.as_deref(),
            &step.keys,
            step.point,
            step.app.as_deref(),
        );
        // Defense-in-depth: re-evaluate libaction_gate confirm rules AFTER parameter substitution!
        let runtime_reason = assess_confirm_reason(
            &step.action,
            &label,
            text.as_deref(),
            &act_line,
            &step.keys,
        );
        let requires_confirm = step.requires_confirm || runtime_reason.is_some();
        let confirm_reason = step.confirm_reason.clone().or(runtime_reason);
        let gate_policy = if requires_confirm {
            "libaction_gate:confirm"
        } else {
            "libaction_gate:allow"
        };

        steps_out.push(json!({
            "index": step.index,
            "action": step.action,
            "role": step.role,
            "label": label,
            "text": text,
            "keys": step.keys,
            "point": step.point,
            "app": step.app,
            "act_line": act_line,
            "requires_confirm": requires_confirm,
            "confirm_reason": confirm_reason,
            "gate_policy": gate_policy,
            "llm_calls": 0,
        }));
    }

    Ok((values, steps_out))
}

/// Prepare a deterministic `$0` LLM spend replay step list for a saved routine.
/// Every Send / Pay / Publish / Delete step is tagged `requires_confirm: true` for `libaction_gate`.
pub fn routine_prepare_replay(
    id_or_name: &str,
    params: Option<&Value>,
    store_path: Option<&Path>,
) -> Result<Value, String> {
    let path = resolve_store_path(store_path);
    let store = load_store(&path)?;
    let routine = find_routine(&store, id_or_name)
        .ok_or_else(|| format!("routine not found: {id_or_name}"))?;
    let (resolved_params, steps) = materialize_replay_steps(routine, params)?;
    let confirm_indices: Vec<usize> = steps
        .iter()
        .filter(|s| s.get("requires_confirm").and_then(|v| v.as_bool()) == Some(true))
        .filter_map(|s| s.get("index").and_then(|v| v.as_u64()).map(|n| n as usize))
        .collect();
    let act_lines: Vec<String> = steps
        .iter()
        .filter_map(|s| s.get("act_line").and_then(|v| v.as_str()).map(String::from))
        .collect();

    Ok(json!({
        "ok": true,
        "routine_id": routine.id,
        "content_blake3": routine.content_blake3,
        "name": routine.name,
        "target": routine.target,
        "deterministic": true,
        "zero_ai_replay": true,
        "llm_calls": 0,
        "estimated_llm_cost_usd": 0.0,
        "replay_engine": "rust:xdive-routines",
        "respects_action_gate": true,
        "gate_contract": "libaction_gate",
        "requires_confirm_indices": confirm_indices,
        "resolved_params": resolved_params,
        "act_lines": act_lines,
        "steps": steps,
    }))
}

// ------------------------------------------------------------------ BUDAG Export Compiler (3 Formats)

fn escape_applescript_str(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace(['\n', '\r'], " ")
}

fn escape_shell_single_quoted(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

fn compile_apple_shortcut_script(
    routine: &RoutineRecord,
    steps: &[Value],
) -> (String, String, Vec<usize>) {
    let mut as_lines: Vec<String> = Vec::new();
    let mut confirm_guarded_steps: Vec<usize> = Vec::new();

    as_lines.push(format!(
        "-- xdive Routine: {} ({})",
        escape_applescript_str(&routine.name),
        routine.id
    ));
    as_lines.push("-- Build Once, Run Free Forever ($0 LLM spend, deterministic replay)".to_string());
    as_lines.push(format!("-- Content BLAKE3: {}", routine.content_blake3));
    as_lines.push(String::new());

    if routine.target != "desktop" && !routine.target.is_empty() {
        as_lines.push(format!(
            "tell application \"{}\" to activate",
            escape_applescript_str(&routine.target)
        ));
        as_lines.push("delay 0.2".to_string());
    }

    for step in steps {
        let idx = step.get("index").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
        let action = step.get("action").and_then(|v| v.as_str()).unwrap_or("press");
        let label = step.get("label").and_then(|v| v.as_str()).unwrap_or("");
        let text = step.get("text").and_then(|v| v.as_str()).unwrap_or("");
        let app = step
            .get("app")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&routine.target);
        let requires_confirm = step
            .get("requires_confirm")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let confirm_reason = step
            .get("confirm_reason")
            .and_then(|v| v.as_str())
            .unwrap_or("irreversible action");

        as_lines.push(format!("-- Step {idx}: {action} {}", escape_applescript_str(label)));
        if requires_confirm {
            confirm_guarded_steps.push(idx);
            let prompt = escape_applescript_str(&format!(
                "Confirm Step {idx} ({action} {label})? Guard: {confirm_reason}"
            ));
            as_lines.push(format!(
                "set confirmResult to display dialog \"{prompt}\" buttons {{\"Cancel\", \"Continue\"}} default button \"Cancel\" with icon caution"
            ));
            as_lines.push("if button returned of confirmResult is not \"Continue\" then error number -128".to_string());
        }

        match action {
            "open" => {
                let target_app = if !label.is_empty() { label } else { app };
                as_lines.push(format!(
                    "tell application \"{}\" to activate",
                    escape_applescript_str(target_app)
                ));
            }
            "type" => {
                as_lines.push("tell application \"System Events\"".to_string());
                as_lines.push(format!("    keystroke \"{}\"", escape_applescript_str(text)));
                as_lines.push("end tell".to_string());
            }
            "hotkey" | "key" => {
                let keys: Vec<String> = step
                    .get("keys")
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|x| x.as_str().map(String::from))
                            .collect()
                    })
                    .unwrap_or_default();
                let mut mods: Vec<&str> = Vec::new();
                let mut main_key = String::new();
                for k in &keys {
                    match k.as_str() {
                        "cmd" => mods.push("command down"),
                        "shift" => mods.push("shift down"),
                        "option" => mods.push("option down"),
                        "control" => mods.push("control down"),
                        other => main_key = other.to_string(),
                    }
                }
                as_lines.push("tell application \"System Events\"".to_string());
                if main_key == "return" {
                    if mods.is_empty() {
                        as_lines.push("    key code 36".to_string());
                    } else {
                        as_lines.push(format!("    key code 36 using {{{}}}", mods.join(", ")));
                    }
                } else if main_key == "delete" {
                    if mods.is_empty() {
                        as_lines.push("    key code 51".to_string());
                    } else {
                        as_lines.push(format!("    key code 51 using {{{}}}", mods.join(", ")));
                    }
                } else if !main_key.is_empty() {
                    if mods.is_empty() {
                        as_lines.push(format!(
                            "    keystroke \"{}\"",
                            escape_applescript_str(&main_key)
                        ));
                    } else {
                        as_lines.push(format!(
                            "    keystroke \"{}\" using {{{}}}",
                            escape_applescript_str(&main_key),
                            mods.join(", ")
                        ));
                    }
                }
                as_lines.push("end tell".to_string());
            }
            "wait" => {
                as_lines.push("delay 0.5".to_string());
            }
            _ => {
                // AX press / click / focus via System Events UI scripting
                as_lines.push("tell application \"System Events\"".to_string());
                if !label.is_empty() {
                    as_lines.push(format!(
                        "    tell (first application process whose frontmost is true) to click button \"{}\"",
                        escape_applescript_str(label)
                    ));
                } else if let Some(pt) = step.get("point").and_then(|v| v.as_array()) {
                    let x = pt.first().and_then(|v| v.as_f64()).unwrap_or(0.0);
                    let y = pt.get(1).and_then(|v| v.as_f64()).unwrap_or(0.0);
                    as_lines.push(format!("    click at {{{x:.0}, {y:.0}}}"));
                }
                as_lines.push("end tell".to_string());
            }
        }
    }

    let applescript = as_lines.join("\n") + "\n";
    let shell_script = format!(
        "#!/usr/bin/env bash\nset -euo pipefail\n# xdive Zero-AI Shortcut: {name} ({id})\n# Content BLAKE3: {hash}\nosascript - <<'XDIVE_APPLESCRIPT_EOF'\n{applescript}XDIVE_APPLESCRIPT_EOF\n",
        name = routine.name.replace(['\n', '\r'], " "),
        id = routine.id,
        hash = routine.content_blake3,
        applescript = applescript,
    );
    (applescript, shell_script, confirm_guarded_steps)
}

/// Export a saved routine into one of 3 zero-AI portable formats:
/// - `"xdive_replay"`: native `$0` deterministic replay JSON
/// - `"trillion_workflow"`: standard Trillion workflow JSON definition
/// - `"apple_shortcut_script"`: macOS AppleScript + Shortcuts-importable shell script with confirmation guards
pub fn routine_export(
    id_or_name: &str,
    format: &str,
    params: Option<&Value>,
    store_path: Option<&Path>,
) -> Result<Value, String> {
    let path = resolve_store_path(store_path);
    let store = load_store(&path)?;
    let routine = find_routine(&store, id_or_name)
        .ok_or_else(|| format!("routine not found: {id_or_name}"))?;
    let fmt = format.trim().to_ascii_lowercase();
    let (_, steps) = materialize_replay_steps(routine, params)?;
    let slug = slugify(&routine.name, 48);

    match fmt.as_str() {
        "xdive_replay" => {
            let confirm_indices: Vec<usize> = steps
                .iter()
                .filter(|s| s.get("requires_confirm").and_then(|v| v.as_bool()) == Some(true))
                .filter_map(|s| s.get("index").and_then(|v| v.as_u64()).map(|n| n as usize))
                .collect();
            let payload = json!({
                "kind": "xdive-deterministic-replay",
                "schema_version": ROUTINES_SCHEMA_VERSION,
                "routine_id": routine.id,
                "content_blake3": routine.content_blake3,
                "name": routine.name,
                "target": routine.target,
                "zero_ai_replay": true,
                "llm_calls": 0,
                "estimated_llm_cost_usd": 0.0,
                "respects_action_gate": true,
                "gate_contract": "libaction_gate",
                "requires_confirm_indices": confirm_indices,
                "parameters": routine.parameters,
                "steps": steps,
            });
            Ok(json!({
                "ok": true,
                "format": "xdive_replay",
                "filename": format!("{slug}.xdive-replay.json"),
                "routine_id": routine.id,
                "content_blake3": routine.content_blake3,
                "export": payload,
            }))
        }
        "trillion_workflow" => {
            let mut props = Map::new();
            let mut required: Vec<Value> = Vec::new();
            for p in &routine.parameters {
                let mut prop = Map::new();
                prop.insert("type".to_string(), Value::String("string".to_string()));
                if let Some(ref d) = p.description {
                    prop.insert("description".to_string(), Value::String(d.clone()));
                }
                if let Some(ref dv) = p.default_value {
                    prop.insert("default".to_string(), Value::String(dv.clone()));
                }
                props.insert(p.name.clone(), Value::Object(prop));
                if p.required {
                    required.push(Value::String(p.name.clone()));
                }
            }
            let wf_steps: Vec<Value> = steps
                .iter()
                .map(|s| {
                    let idx = s.get("index").and_then(|v| v.as_u64()).unwrap_or(0);
                    let req_c = s
                        .get("requires_confirm")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    json!({
                        "id": format!("step-{idx}"),
                        "kind": "tool-call",
                        "tool": "tool:xdive-act",
                        "requires_confirm": req_c,
                        "confirm_reason": s.get("confirm_reason").cloned().unwrap_or(Value::Null),
                        "approval_gate": "libaction_gate",
                        "input": {
                            "line": s.get("act_line").cloned().unwrap_or(Value::Null),
                            "action": s.get("action").cloned().unwrap_or(Value::Null),
                            "role": s.get("role").cloned().unwrap_or(Value::Null),
                            "label": s.get("label").cloned().unwrap_or(Value::Null),
                            "target_app": s.get("app").cloned().unwrap_or_else(|| json!(routine.target)),
                            "requires_confirm": req_c,
                        },
                    })
                })
                .collect();

            let wf_def = json!({
                "kind": "workflow-definition",
                "schema_version": ROUTINES_SCHEMA_VERSION,
                "id": format!("workflow:routine-{slug}"),
                "routine_id": routine.id,
                "content_blake3": routine.content_blake3,
                "title": routine.name,
                "description": routine.description.clone().unwrap_or_else(|| routine.request.clone()),
                "deterministic": true,
                "llm_cost_usd": 0.0,
                "respects_action_gate": true,
                "inputs_schema": {
                    "type": "object",
                    "properties": Value::Object(props),
                    "required": required,
                },
                "steps": wf_steps,
            });
            Ok(json!({
                "ok": true,
                "format": "trillion_workflow",
                "filename": format!("{slug}.workflow.json"),
                "routine_id": routine.id,
                "content_blake3": routine.content_blake3,
                "workflow": wf_def,
                "export": wf_def,
            }))
        }
        "apple_shortcut_script" => {
            let (applescript, shell_script, confirm_guarded_steps) =
                compile_apple_shortcut_script(routine, &steps);
            let escaped_cmd = escape_shell_single_quoted(&format!("{slug}.sh"));
            Ok(json!({
                "ok": true,
                "format": "apple_shortcut_script",
                "filename": format!("{slug}.applescript"),
                "shell_filename": format!("{slug}.sh"),
                "routine_id": routine.id,
                "content_blake3": routine.content_blake3,
                "applescript": applescript,
                "shell_script": shell_script,
                "confirm_guarded_steps": confirm_guarded_steps,
                "shortcut_import_hint": format!(
                    "Open Apple Shortcuts -> New Shortcut -> add 'Run AppleScript' (or 'Run Shell Script' with {escaped_cmd}) -> paste script. Runs locally at $0 LLM cost."
                ),
            }))
        }
        other => Err(format!(
            "unsupported routine export format \"{other}\"; allowed: xdive_replay, trillion_workflow, apple_shortcut_script"
        )),
    }
}

// ------------------------------------------------------------------ Socket & HTTP Dispatchers

pub fn dispatch_routines_op(op: &str, req: &Value) -> Option<Value> {
    let store_path = req
        .get("store_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let path_ref = store_path.as_deref();
    let id_or_name = req
        .get("id")
        .or_else(|| req.get("routine_id"))
        .or_else(|| req.get("name"))
        .and_then(|v| v.as_str())
        .unwrap_or("");

    let result = match op {
        "routine_save_from_steps" => routine_save_from_steps(req, path_ref),
        "routine_list" => routine_list(path_ref),
        "routine_get" => routine_get(id_or_name, path_ref),
        "routine_delete" => routine_delete(id_or_name, path_ref),
        "routine_prepare_replay" => {
            let params = req.get("params").filter(|v| !v.is_null());
            routine_prepare_replay(id_or_name, params, path_ref)
        }
        "routine_export" => {
            let format = req
                .get("format")
                .and_then(|v| v.as_str())
                .unwrap_or("xdive_replay");
            let params = req.get("params").filter(|v| !v.is_null());
            routine_export(id_or_name, format, params, path_ref)
        }
        "routine_match" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            routine_match_utterance(text, path_ref)
        }
        _ => return None,
    };

    match result {
        Ok(v) => Some(v),
        Err(e) => Some(json!({ "ok": false, "error": e })),
    }
}

pub fn dispatch_routines_http(
    method: &str,
    path: &str,
    query: &HashMap<String, String>,
    body: &[u8],
) -> Option<(u16, Value)> {
    let sub = path
        .strip_prefix("/v1/routines")
        .or_else(|| path.strip_prefix("/api/routines"))?;
    let parsed_body = if body.is_empty() {
        json!({})
    } else {
        match serde_json::from_slice::<Value>(body) {
            Ok(v) => v,
            Err(_) => return Some((400, json!({ "ok": false, "error": "invalid JSON body" }))),
        }
    };

    let to_http = |res: Result<Value, String>| match res {
        Ok(v) => (200, v),
        Err(e) => {
            let code = if e.starts_with("routine not found") {
                404
            } else {
                400
            };
            (code, json!({ "ok": false, "error": e }))
        }
    };

    match (method, sub) {
        ("GET", "") | ("GET", "/") => Some(to_http(routine_list(None))),
        ("POST", "") | ("POST", "/") | ("POST", "/save") => {
            Some(to_http(routine_save_from_steps(&parsed_body, None)))
        }
        ("POST", "/replay") => {
            let id = parsed_body
                .get("id")
                .or_else(|| parsed_body.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            Some(to_http(routine_prepare_replay(
                id,
                parsed_body.get("params"),
                None,
            )))
        }
        ("POST", "/export") => {
            let id = parsed_body
                .get("id")
                .or_else(|| parsed_body.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let fmt = parsed_body
                .get("format")
                .and_then(|v| v.as_str())
                .unwrap_or("xdive_replay");
            Some(to_http(routine_export(
                id,
                fmt,
                parsed_body.get("params"),
                None,
            )))
        }
        ("GET", rest) if rest.starts_with('/') => {
            let trimmed = rest.trim_start_matches('/');
            if let Some((id, tail)) = trimmed.split_once('/') {
                if tail == "export" {
                    let fmt = query
                        .get("format")
                        .map(String::as_str)
                        .unwrap_or("xdive_replay");
                    return Some(to_http(routine_export(id, fmt, None, None)));
                }
                if tail == "replay" {
                    return Some(to_http(routine_prepare_replay(id, None, None)));
                }
            }
            Some(to_http(routine_get(trimmed, None)))
        }
        ("DELETE", rest) if rest.starts_with('/') => {
            let id = rest.trim_start_matches('/');
            Some(to_http(routine_delete(id, None)))
        }
        ("POST", rest) if rest.starts_with('/') => {
            let trimmed = rest.trim_start_matches('/');
            if let Some((id, tail)) = trimmed.split_once('/') {
                if tail == "replay" {
                    return Some(to_http(routine_prepare_replay(
                        id,
                        parsed_body.get("params"),
                        None,
                    )));
                }
                if tail == "export" {
                    let fmt = parsed_body
                        .get("format")
                        .and_then(|v| v.as_str())
                        .or_else(|| query.get("format").map(String::as_str))
                        .unwrap_or("xdive_replay");
                    return Some(to_http(routine_export(
                        id,
                        fmt,
                        parsed_body.get("params"),
                        None,
                    )));
                }
            }
            Some((
                405,
                json!({ "ok": false, "error": format!("method {method} not allowed for {path}") }),
            ))
        }
        _ => Some((
            405,
            json!({ "ok": false, "error": format!("method {method} not allowed for {path}") }),
        )),
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_store_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdive-routines-test-{}-{}-{}",
            tag,
            std::process::id(),
            TMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::create_dir_all(&dir);
        dir.join("routines.json")
    }

    #[test]
    fn blake3_matches_official_reference_test_vectors() {
        assert_eq!(
            blake3_hex(b""),
            "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
        );
        assert_eq!(
            blake3_hex(b"abc"),
            "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85"
        );
        // Multi-chunk (>1024 bytes) deterministic stability check
        let buf: Vec<u8> = (0..2500).map(|i| (i % 251) as u8).collect();
        let h1 = blake3_hex(&buf);
        let h2 = blake3_hex(&buf);
        assert_eq!(h1.len(), 64);
        assert_eq!(h1, h2);
        let mut buf_mod = buf.clone();
        buf_mod[2047] ^= 1;
        assert_ne!(h1, blake3_hex(&buf_mod));
    }

    #[test]
    fn routine_save_blake3_id_stability_crud_and_secret_rejection() {
        let path = temp_store_path("crud");

        let spec = json!({
            "name": "Search Quarterly Invoices",
            "request": "search invoices in Finder",
            "target": "com.apple.finder",
            "steps": [
                { "action": "focus", "role": "AXSearchField", "label": "Search" },
                { "action": "type", "role": "AXSearchField", "label": "Search", "text": "{{query}}" },
                { "action": "press", "role": "AXButton", "label": "Open" }
            ]
        });

        let saved1 = routine_save_from_steps(&spec, Some(&path)).unwrap();
        assert_eq!(saved1["ok"], true);
        assert_eq!(saved1["created"], true);
        let id1 = saved1["id"].as_str().unwrap().to_string();
        let hash1 = saved1["content_blake3"].as_str().unwrap().to_string();
        assert!(id1.starts_with("routine:"));
        assert_eq!(hash1.len(), 64);
        assert_eq!(id1, format!("routine:{}", &hash1[..16]));
        assert_eq!(saved1["confirm_step_count"], 0);
        assert!(path.is_file());

        // Saving identical semantic content again yields identical BLAKE3 content ID
        let saved2 = routine_save_from_steps(&spec, Some(&path)).unwrap();
        assert_eq!(saved2["created"], false);
        assert_eq!(saved2["id"], id1);
        assert_eq!(saved2["content_blake3"], hash1);

        // List & Get (by id, by name, and by "run <name>")
        let listed = routine_list(Some(&path)).unwrap();
        assert_eq!(listed["count"], 1);
        let fetched_id = routine_get(&id1, Some(&path)).unwrap();
        assert_eq!(fetched_id["routine"]["name"], "Search Quarterly Invoices");
        let fetched_run = routine_get("run search quarterly invoices.", Some(&path)).unwrap();
        assert_eq!(fetched_run["routine"]["id"], id1);
        let matched = routine_match_utterance("run search quarterly invoices", Some(&path)).unwrap();
        assert_eq!(matched["matched"], true);

        // Secret rejection parity with legacy routines.py
        let secret_err = routine_save_from_steps(
            &json!({
                "name": "Enter Password",
                "request": "enter my password in Login",
                "steps": [{ "action": "press", "role": "AXButton", "label": "Continue" }]
            }),
            Some(&path),
        );
        assert!(secret_err.is_err());

        // Delete removes atomically
        let del = routine_delete(&id1, Some(&path)).unwrap();
        assert_eq!(del["deleted"], true);
        assert_eq!(del["remaining"], 0);
        assert!(routine_get(&id1, Some(&path)).is_err());

        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn confirm_gate_auto_tags_send_pay_publish_delete_and_step_log_ingestion() {
        let path = temp_store_path("confirm-gate");

        // Compile directly from verified keep-a-step-log rows (including 1 failed row that must be skipped)
        let saved = routine_save_from_steps(
            &json!({
                "name": "Invoice Dispatch And Cleanup",
                "target": "Mail",
                "step_log_rows": [
                    { "at": "2026-12-20T10:00:00Z", "agent": "neon", "step": "el_press #1 \"New Message\"", "outcome": "done", "error": "" },
                    { "at": "2026-12-20T10:00:01Z", "agent": "neon", "step": "el_press #9 \"Broken\"", "outcome": "error", "error": "stale_target" },
                    { "at": "2026-12-20T10:00:02Z", "agent": "neon", "step": "el_press #2 \"Send Email\"", "outcome": "done", "error": "" },
                    { "at": "2026-12-20T10:00:03Z", "agent": "neon", "step": "el_press #3 \"Pay Invoice\"", "outcome": "done", "error": "" },
                    { "at": "2026-12-20T10:00:04Z", "agent": "neon", "step": "el_press #4 \"Publish Receipt\"", "outcome": "done", "error": "" },
                    { "at": "2026-12-20T10:00:05Z", "agent": "neon", "step": "el_press #5 \"Delete Draft\"", "outcome": "done", "error": "" },
                    { "at": "2026-12-20T10:00:06Z", "agent": "neon", "step": "el_press #6 \"Postcard Archive\"", "outcome": "done", "error": "" }
                ]
            }),
            Some(&path),
        )
        .unwrap();

        let steps = saved["routine"]["steps"].as_array().unwrap();
        // Errored row skipped -> 6 verified steps kept
        assert_eq!(steps.len(), 6);
        // Step 1 ("New Message"): safe
        assert_eq!(steps[0]["requires_confirm"], false);
        // Step 2 ("Send Email"): confirm-gated
        assert_eq!(steps[1]["requires_confirm"], true);
        assert_eq!(steps[1]["gate_policy"], "libaction_gate:confirm");
        // Step 3 ("Pay Invoice"): confirm-gated
        assert_eq!(steps[2]["requires_confirm"], true);
        // Step 4 ("Publish Receipt"): confirm-gated
        assert_eq!(steps[3]["requires_confirm"], true);
        // Step 5 ("Delete Draft"): confirm-gated
        assert_eq!(steps[4]["requires_confirm"], true);
        // Step 6 ("Postcard Archive"): benign word boundary -> NOT false-positive
        assert_eq!(steps[5]["requires_confirm"], false);
        assert_eq!(saved["confirm_step_count"], 4);

        // Prepare $0 LLM replay and confirm gate tags persist on replay
        let id = saved["id"].as_str().unwrap();
        let replay = routine_prepare_replay(id, None, Some(&path)).unwrap();
        assert_eq!(replay["llm_calls"], 0);
        assert_eq!(replay["estimated_llm_cost_usd"], 0.0);
        assert_eq!(replay["deterministic"], true);
        assert_eq!(replay["respects_action_gate"], true);
        assert_eq!(replay["requires_confirm_indices"], json!([2, 3, 4, 5]));

        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn routine_export_supports_all_three_zero_ai_formats_with_confirm_guards() {
        let path = temp_store_path("exports");

        let saved = routine_save_from_steps(
            &json!({
                "name": "Publish Weekly Update",
                "request": "publish weekly update in Slack",
                "target": "Slack",
                "steps": [
                    { "action": "focus", "role": "AXTextArea", "label": "Message Box" },
                    { "action": "type", "role": "AXTextArea", "label": "Message Box", "text": "{{summary}}" },
                    { "action": "press", "role": "AXButton", "label": "Publish" }
                ]
            }),
            Some(&path),
        )
        .unwrap();
        let id = saved["id"].as_str().unwrap();
        let params = json!({ "summary": "Shipped pure-Rust routines" });

        // 1. Native xdive_replay ($0 deterministic JSON)
        let exp_xdive =
            routine_export(id, "xdive_replay", Some(&params), Some(&path)).unwrap();
        assert_eq!(exp_xdive["format"], "xdive_replay");
        assert_eq!(exp_xdive["export"]["kind"], "xdive-deterministic-replay");
        assert_eq!(exp_xdive["export"]["llm_calls"], 0);
        assert_eq!(exp_xdive["export"]["estimated_llm_cost_usd"], 0.0);
        assert_eq!(exp_xdive["export"]["respects_action_gate"], true);
        assert_eq!(
            exp_xdive["export"]["steps"][1]["text"],
            "Shipped pure-Rust routines"
        );
        assert_eq!(exp_xdive["export"]["steps"][2]["requires_confirm"], true);

        // 2. Standard Trillion workflow JSON definition
        let exp_wf =
            routine_export(id, "trillion_workflow", Some(&params), Some(&path)).unwrap();
        assert_eq!(exp_wf["format"], "trillion_workflow");
        assert_eq!(exp_wf["workflow"]["kind"], "workflow-definition");
        assert_eq!(exp_wf["workflow"]["id"], "workflow:routine-publish-weekly-update");
        assert_eq!(exp_wf["workflow"]["llm_cost_usd"], 0.0);
        assert_eq!(exp_wf["workflow"]["steps"][2]["tool"], "tool:xdive-act");
        assert_eq!(exp_wf["workflow"]["steps"][2]["requires_confirm"], true);
        assert_eq!(exp_wf["workflow"]["steps"][2]["approval_gate"], "libaction_gate");

        // 3. Apple Shortcuts / AppleScript + shell script with confirmation guard
        let exp_apple =
            routine_export(id, "apple_shortcut_script", Some(&params), Some(&path)).unwrap();
        assert_eq!(exp_apple["format"], "apple_shortcut_script");
        assert_eq!(exp_apple["confirm_guarded_steps"], json!([3]));
        let as_src = exp_apple["applescript"].as_str().unwrap();
        assert!(as_src.contains("tell application \"Slack\" to activate"));
        assert!(as_src.contains("keystroke \"Shipped pure-Rust routines\""));
        assert!(as_src.contains("display dialog \"Confirm Step 3"));
        assert!(as_src.contains("error number -128"));
        let sh_src = exp_apple["shell_script"].as_str().unwrap();
        assert!(sh_src.contains("set -euo pipefail"));
        assert!(sh_src.contains("osascript - <<'XDIVE_APPLESCRIPT_EOF'"));

        // Unknown export format refused cleanly
        assert!(routine_export(id, "invalid_fmt", Some(&params), Some(&path)).is_err());

        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn dispatch_ops_http_and_runtime_param_confirm_gate_defense_in_depth() {
        let path = temp_store_path("dispatch");
        let path_str = path.to_string_lossy().to_string();

        // Save via JSON op dispatcher
        let saved = dispatch_routines_op(
            "routine_save_from_steps",
            &json!({
                "store_path": path_str,
                "name": "Click Dynamic Button",
                "target": "Notes",
                "steps": [
                    { "action": "press", "role": "AXButton", "label": "{{btn_name}}" }
                ]
            }),
        )
        .unwrap();
        assert_eq!(saved["ok"], true);
        let id = saved["id"].as_str().unwrap().to_string();
        assert_eq!(saved["confirm_step_count"], 0);

        // Runtime parameter injection of risky word ("Delete") dynamically flips requires_confirm=true!
        let replay = dispatch_routines_op(
            "routine_prepare_replay",
            &json!({
                "store_path": path_str,
                "id": id,
                "params": { "btn_name": "Delete Note" }
            }),
        )
        .unwrap();
        assert_eq!(replay["ok"], true);
        assert_eq!(replay["steps"][0]["requires_confirm"], true);
        assert_eq!(replay["steps"][0]["gate_policy"], "libaction_gate:confirm");
        assert_eq!(replay["requires_confirm_indices"], json!([1]));

        // Export via JSON op dispatcher
        let exp = dispatch_routines_op(
            "routine_export",
            &json!({
                "store_path": path_str,
                "id": id,
                "format": "trillion_workflow",
                "params": { "btn_name": "Save Copy" }
            }),
        )
        .unwrap();
        assert_eq!(exp["ok"], true);
        assert_eq!(exp["workflow"]["kind"], "workflow-definition");

        // HTTP dispatcher returns None for unrelated paths and 400 on malformed JSON
        let empty_q = HashMap::new();
        assert!(dispatch_routines_http("GET", "/v1/other", &empty_q, b"").is_none());
        let (status, bad) = dispatch_routines_http("POST", "/v1/routines", &empty_q, b"not-json").unwrap();
        assert_eq!(status, 400);
        assert_eq!(bad["ok"], false);

        // Cleanup via op dispatcher
        let deleted = dispatch_routines_op(
            "routine_delete",
            &json!({ "store_path": path_str, "id": id }),
        )
        .unwrap();
        assert_eq!(deleted["ok"], true);
        assert_eq!(deleted["deleted"], true);

        let _ = fs::remove_dir_all(path.parent().unwrap());
    }
}
