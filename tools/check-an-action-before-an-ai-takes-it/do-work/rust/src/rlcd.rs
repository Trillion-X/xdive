//! Local non-autoregressive RLCD (ModernBERT / GLiClass) ONNX decision engine
//! (`rlcd_decision.py` + `rlcd.py` 100% parity).
//!
//! - Concrete `OrtOnnxLogitBackend` using `ort` (`load-dynamic`, `ndarray`) with safe
//!   non-panicking dylib discovery (`probe_ort_dylib`).
//! - Full pure-Rust HuggingFace `tokenizer.json` BPE + ByteLevel pre-tokenizer + special
//!   `added_tokens` + WordPiece fallback + `max_length` truncation (guarding `max_len == 0`)
//!   and batch padding/`attention_mask`.
//! - Zero network calls during inference (`local_files_only` parity: local dir, env vars,
//!   or local HuggingFace hub cache).
//! - Fail-closed contract:
//!   - Unavailable ONNX runtime or local weights -> conservative offline `LocalDecider`
//!     fallback (tagged `"local (rlcd fallback: <reason>)"`, NEVER always-allow).
//!   - Corrupted / NaN / Inf / wrong-shape logits -> `SafetyErrorCode::MalformedDecision`
//!     so the safety gate asks the human (never downgraded to heuristic).

use crate::decisions::{
    canonical_json_value, local_decide_questions, validate_questions, Answer, Frame, Question,
};
use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use ort::environment::Environment;
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

pub const DEFAULT_RLCD_CONFIG_JSON: &str = include_str!("../../../read-data/rlcd-decision.json");
pub const DEFAULT_MODEL: &str = "heman10x/rlcd-modernbert-151m";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RubricSpec {
    pub question: String,
    pub levels: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RlcdConfig {
    pub default_repo: String,
    #[serde(default)]
    pub license: String,
    #[serde(default)]
    pub architecture: String,
    pub onnx_filenames: Vec<String>,
    pub tokenizer_filename: String,
    pub calibrator_filename: String,
    pub manifest_filename: String,
    #[serde(default = "default_providers")]
    pub providers: Vec<String>,
    #[serde(default = "default_intra")]
    pub intra_op_num_threads: usize,
    #[serde(default = "default_inter")]
    pub inter_op_num_threads: usize,
    #[serde(default = "default_max_len")]
    pub max_length: usize,
    #[serde(default = "default_max_supported")]
    pub max_supported_candidates: usize,
    #[serde(default = "default_max_subst")]
    pub max_substantive_candidates: usize,
    pub label_marker: String,
    pub sep_marker: String,
    pub cls_token_id: i64,
    pub sep_token_id: i64,
    pub pad_token_id: i64,
    pub insufficient_evidence_id: String,
    pub insufficient_evidence_label: String,
    #[serde(default = "default_temp")]
    pub default_temperature: f64,
    #[serde(default)]
    pub env_model_dir_vars: Vec<String>,
    #[serde(default)]
    pub rubrics: BTreeMap<String, RubricSpec>,
    #[serde(default)]
    pub ordinal_anchors: BTreeMap<String, Vec<String>>,
}

fn default_providers() -> Vec<String> {
    vec!["CPUExecutionProvider".to_string()]
}
fn default_intra() -> usize {
    4
}
fn default_inter() -> usize {
    1
}
fn default_max_len() -> usize {
    1024
}
fn default_max_supported() -> usize {
    25
}
fn default_max_subst() -> usize {
    24
}
fn default_temp() -> f64 {
    1.0
}

impl RlcdConfig {
    pub fn validate(&self) -> SafetyResult<()> {
        if self.label_marker.is_empty() || self.sep_marker.is_empty() {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_rlcd_markers",
                "rlcd label_marker and sep_marker must be non-empty",
            ));
        }
        if !self.default_temperature.is_finite() || self.default_temperature <= 0.0 {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_rlcd_temperature",
                "rlcd default_temperature must be finite and > 0",
            ));
        }
        if self.max_length < 4 || self.max_substantive_candidates < 2 {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_rlcd_bounds",
                "rlcd max_length must be >= 4 and max_substantive_candidates >= 2",
            ));
        }
        Ok(())
    }
}

pub fn default_rlcd_config() -> &'static RlcdConfig {
    static CFG: OnceLock<RlcdConfig> = OnceLock::new();
    CFG.get_or_init(|| {
        serde_json::from_str::<RlcdConfig>(DEFAULT_RLCD_CONFIG_JSON)
            .expect("shipped read-data/rlcd-decision.json must parse")
    })
}

/// Format a prompt per the GLiClass ModernBERT / RLCD contract:
/// `<<LABEL>>desc1<<LABEL>>desc2<<SEP>>text`
pub fn format_prompt(text: &str, label_descriptions: &[String], cfg: Option<&RlcdConfig>) -> String {
    let data = cfg.unwrap_or_else(|| default_rlcd_config());
    let mut out = String::new();
    for label in label_descriptions {
        out.push_str(&data.label_marker);
        out.push_str(label);
    }
    out.push_str(&data.sep_marker);
    out.push_str(text);
    out
}

fn ordinal_labels(levels: usize, cfg: &RlcdConfig) -> Vec<String> {
    if let Some(anchors) = cfg.ordinal_anchors.get(&levels.to_string()) {
        if anchors.len() == levels {
            return anchors
                .iter()
                .enumerate()
                .map(|(i, desc)| format!("{desc} (Value: {i})"))
                .collect();
        }
    }
    let top = levels.saturating_sub(1);
    (0..levels)
        .map(|i| format!("Level {i} on a scale from 0 to {top} (Value: {i})"))
        .collect()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FormattedQuestion {
    pub prompt: String,
    pub labels: Vec<String>,
    pub ids: Vec<String>,
}

/// Build `(prompt, candidate_labels, candidate_ids)` for one decision question.
pub fn format_question(
    kind: &str,
    instructions: &str,
    context: &str,
    options: Option<&[String]>,
    levels: Option<usize>,
    rubric_key: Option<&str>,
    cfg: Option<&RlcdConfig>,
) -> SafetyResult<FormattedQuestion> {
    let data = cfg.unwrap_or_else(|| default_rlcd_config());
    let max_subst = data.max_substantive_candidates;
    let abstain_id = &data.insufficient_evidence_id;
    let abstain_label = &data.insufficient_evidence_label;

    match kind {
        "choice" => {
            let opts = options.unwrap_or(&[]);
            if opts.len() < 2 {
                return Err(SafetyError::new(
                    SafetyErrorCode::InvalidInput,
                    "invalid_choice_options",
                    "choice question requires at least two options",
                ));
            }
            let sliced = &opts[..opts.len().min(max_subst)];
            let body = format!("Question: {instructions}\n\nContext:\n{context}");
            let mut labels: Vec<String> = sliced.iter().map(|o| format!("It is {o}")).collect();
            labels.push(abstain_label.clone());
            let mut ids: Vec<String> = sliced.to_vec();
            ids.push(abstain_id.clone());
            let prompt = format_prompt(&body, &labels, Some(data));
            Ok(FormattedQuestion { prompt, labels, ids })
        }
        "score" => {
            let n_levels = levels.unwrap_or(5);
            if n_levels < 2 || n_levels > max_subst {
                return Err(SafetyError::new(
                    SafetyErrorCode::InvalidInput,
                    "invalid_score_levels",
                    format!("score levels must be between 2 and {max_subst}"),
                ));
            }
            let (q_text, mut labels) = match rubric_key.and_then(|rk| data.rubrics.get(rk)) {
                Some(rubric) if rubric.levels.len() == n_levels => {
                    let q = if rubric.question.is_empty() {
                        instructions.to_string()
                    } else {
                        rubric.question.clone()
                    };
                    (q, rubric.levels.clone())
                }
                _ => (instructions.to_string(), ordinal_labels(n_levels, data)),
            };
            let body = format!("Question: {q_text}\n\nContext:\n{context}");
            labels.push(abstain_label.clone());
            let mut ids: Vec<String> = (0..n_levels).map(|i| i.to_string()).collect();
            ids.push(abstain_id.clone());
            let prompt = format_prompt(&body, &labels, Some(data));
            Ok(FormattedQuestion { prompt, labels, ids })
        }
        "predicate" | "noul" => {
            let body = format!("Context:\n{context}\n\nEvaluate proposition: {instructions}");
            let labels = vec![
                format!("true: {instructions}"),
                format!("false: not {instructions}"),
                abstain_label.clone(),
            ];
            let ids = vec!["true".to_string(), "false".to_string(), abstain_id.clone()];
            let prompt = format_prompt(&body, &labels, Some(data));
            Ok(FormattedQuestion { prompt, labels, ids })
        }
        other => Err(SafetyError::new(
            SafetyErrorCode::InvalidInput,
            "unsupported_decision_kind",
            format!("unsupported decision kind: '{other}'"),
        )),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CalibratorConfig {
    #[serde(default)]
    pub temperature: Option<f64>,
    #[serde(default)]
    pub per_k: BTreeMap<String, f64>,
}

/// Resolve stratified per-k temperature or scalar fallback from calibrator.json.
pub fn temperature_for_k(
    calibrator: Option<&CalibratorConfig>,
    k: usize,
    default_temperature: f64,
) -> SafetyResult<f64> {
    let temp = match calibrator {
        None => default_temperature,
        Some(cal) => cal
            .per_k
            .get(&k.to_string())
            .copied()
            .or(cal.temperature)
            .unwrap_or(default_temperature),
    };
    if !temp.is_finite() || temp <= 0.0 {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "invalid_calibration_temperature",
            format!("invalid calibration temperature: {temp}"),
        ));
    }
    Ok(temp)
}

/// Apply stratified temperature scaling and numerically stable softmax to candidate logits.
/// Rejects non-finite logits, invalid slices, or non-finite normalizers fail-closed.
pub fn calibrate_logits(
    raw_logits: &[f64],
    calibrator: Option<&CalibratorConfig>,
    k: Option<usize>,
    default_temperature: f64,
) -> SafetyResult<Vec<f64>> {
    let count = k.unwrap_or(raw_logits.len());
    if count == 0 || count > raw_logits.len() {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "invalid_logit_slice",
            format!(
                "invalid candidate logit slice: k={count}, len={}",
                raw_logits.len()
            ),
        ));
    }
    let vals = &raw_logits[..count];
    if vals.iter().any(|v| !v.is_finite()) {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "non_finite_logits",
            "model output contains non-finite logits",
        ));
    }
    let temp = temperature_for_k(calibrator, count, default_temperature)?;
    let scaled: Vec<f64> = vals.iter().map(|&v| v / temp).collect();
    let peak = scaled
        .iter()
        .copied()
        .fold(f64::NEG_INFINITY, f64::max);
    let exps: Vec<f64> = scaled.iter().map(|&v| (v - peak).exp()).collect();
    let total: f64 = exps.iter().sum();
    if !total.is_finite() || total <= 0.0 {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "non_finite_softmax_normalizer",
            "non-finite softmax normalizer",
        ));
    }
    let probs: Vec<f64> = exps.into_iter().map(|e| e / total).collect();
    if probs.iter().any(|p| !p.is_finite()) {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "non_finite_probabilities",
            "non-finite calibrated probabilities",
        ));
    }
    Ok(probs)
}

// ------------------------------------------------------------------ Full HuggingFace BPE TokenizerJson

/// GPT-2 / ModernBERT invertible byte-to-Unicode lookup table (exact HuggingFace ByteLevel mapping).
fn byte_to_unicode_table() -> &'static [char; 256] {
    static TABLE: OnceLock<[char; 256]> = OnceLock::new();
    TABLE.get_or_init(|| {
        let mut bs: Vec<u8> = Vec::with_capacity(256);
        for b in b'!'..=b'~' {
            bs.push(b);
        }
        for b in 0xA1u8..=0xACu8 {
            bs.push(b);
        }
        for b in 0xAEu8..=0xFFu8 {
            bs.push(b);
        }
        let mut cs: Vec<u32> = bs.iter().map(|&b| b as u32).collect();
        let mut n = 0u32;
        for b in 0u8..=255u8 {
            if !bs.contains(&b) {
                bs.push(b);
                cs.push(256 + n);
                n += 1;
            }
        }
        let mut table = ['\0'; 256];
        for (b, c) in bs.into_iter().zip(cs.into_iter()) {
            table[b as usize] = char::from_u32(c).unwrap_or('\u{FFFD}');
        }
        table
    })
}

fn encode_byte_level(piece: &str) -> String {
    let table = byte_to_unicode_table();
    let mut out = String::with_capacity(piece.len() * 2);
    for &b in piece.as_bytes() {
        out.push(table[b as usize]);
    }
    out
}

fn byte_level_pre_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?:'s|'t|'re|'ve|'m|'ll|'d)| ?[A-Za-z]+| ?[0-9]+| ?[^\sA-Za-z0-9]+|\s+",
        )
        .unwrap()
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PreTokenizerMode {
    ByteLevel { add_prefix_space: bool },
    Whitespace,
}

/// Pure-Rust HuggingFace `tokenizer.json` encoder supporting:
/// - Atomic `added_tokens` special markers (`<<LABEL>>`, `<<SEP>>`, etc.)
/// - Full GPT-2 / ModernBERT `ByteLevel` pre-tokenizer + `model.merges` rank-ordered BPE merging
/// - WordPiece / direct vocab fallback when `merges` is empty
/// - Safe `max_length` truncation (including `max_len == 0` guard) and batch padding/`attention_mask`.
#[derive(Debug, Clone)]
pub struct TokenizerJson {
    vocab: HashMap<String, i64>,
    merge_ranks: HashMap<(String, String), usize>,
    special_tokens: Vec<(String, i64)>,
    pre_mode: PreTokenizerMode,
    unk_id: i64,
    cls_id: i64,
    sep_id: i64,
    pad_id: i64,
}

impl TokenizerJson {
    pub fn from_file(path: impl AsRef<Path>, cfg: &RlcdConfig) -> SafetyResult<Self> {
        let raw = fs::read_to_string(path.as_ref()).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "tokenizer_read_failed",
                format!("failed reading tokenizer.json: {e}"),
            )
        })?;
        Self::from_str(&raw, cfg)
    }

    pub fn from_str(raw: &str, cfg: &RlcdConfig) -> SafetyResult<Self> {
        let val: Value = serde_json::from_str(raw).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "tokenizer_parse_failed",
                format!("invalid tokenizer.json: {e}"),
            )
        })?;
        let mut vocab = HashMap::new();
        if let Some(obj) = val
            .get("model")
            .and_then(|m| m.get("vocab"))
            .and_then(|v| v.as_object())
        {
            for (tok, id_val) in obj {
                if let Some(id) = id_val.as_i64() {
                    vocab.insert(tok.clone(), id);
                }
            }
        }

        // Parse BPE merges (supports both `"a b"` strings and `["a", "b"]` pair arrays)
        let mut merge_ranks: HashMap<(String, String), usize> = HashMap::new();
        if let Some(merges) = val
            .get("model")
            .and_then(|m| m.get("merges"))
            .and_then(|v| v.as_array())
        {
            for (rank, entry) in merges.iter().enumerate() {
                match entry {
                    Value::String(line) => {
                        if let Some((a, b)) = line.split_once(' ') {
                            merge_ranks.insert((a.to_string(), b.to_string()), rank);
                        }
                    }
                    Value::Array(pair) if pair.len() == 2 => {
                        if let (Some(a), Some(b)) = (pair[0].as_str(), pair[1].as_str()) {
                            merge_ranks.insert((a.to_string(), b.to_string()), rank);
                        }
                    }
                    _ => {}
                }
            }
        }

        // Detect ByteLevel pre-tokenizer (direct or inside Sequence)
        let pre_mode = detect_pre_tokenizer_mode(val.get("pre_tokenizer"), !merge_ranks.is_empty());

        let mut special_tokens: Vec<(String, i64)> = Vec::new();
        if let Some(arr) = val.get("added_tokens").and_then(|v| v.as_array()) {
            for item in arr {
                if let (Some(content), Some(id)) = (
                    item.get("content").and_then(|v| v.as_str()),
                    item.get("id").and_then(|v| v.as_i64()),
                ) {
                    vocab.insert(content.to_string(), id);
                    if !content.is_empty() {
                        special_tokens.push((content.to_string(), id));
                    }
                }
            }
        }
        // Sort special tokens longest-first so markers like `<<LABEL>>` match atomically.
        special_tokens.sort_by(|a, b| b.0.len().cmp(&a.0.len()));
        let unk_id = vocab
            .get("<unk>")
            .or_else(|| vocab.get("[UNK]"))
            .copied()
            .unwrap_or(0);
        Ok(Self {
            vocab,
            merge_ranks,
            special_tokens,
            pre_mode,
            unk_id,
            cls_id: cfg.cls_token_id,
            sep_id: cfg.sep_token_id,
            pad_id: cfg.pad_token_id,
        })
    }

    pub fn merge_count(&self) -> usize {
        self.merge_ranks.len()
    }

    pub fn encode(&self, text: &str) -> (Vec<i64>, Vec<i64>) {
        let mut ids = vec![self.cls_id];
        let mut pos = 0usize;
        let mut seg_start = 0usize;

        while pos < text.len() {
            let rest = &text[pos..];
            if let Some((tok, tid)) = self
                .special_tokens
                .iter()
                .find(|(s, _)| rest.starts_with(s.as_str()))
            {
                if pos > seg_start {
                    self.encode_segment(&text[seg_start..pos], &mut ids);
                }
                ids.push(*tid);
                pos += tok.len();
                seg_start = pos;
                continue;
            }
            let ch_len = rest.chars().next().map(|c| c.len_utf8()).unwrap_or(1);
            pos += ch_len;
        }
        if seg_start < text.len() {
            self.encode_segment(&text[seg_start..], &mut ids);
        }
        ids.push(self.sep_id);
        let mask = vec![1i64; ids.len()];
        (ids, mask)
    }

    fn encode_segment(&self, segment: &str, out: &mut Vec<i64>) {
        if segment.is_empty() {
            return;
        }
        match self.pre_mode {
            PreTokenizerMode::ByteLevel { add_prefix_space } => {
                let owned;
                let src = if add_prefix_space && !segment.starts_with(' ') {
                    owned = format!(" {segment}");
                    owned.as_str()
                } else {
                    segment
                };
                for m in byte_level_pre_re().find_iter(src) {
                    let bl = encode_byte_level(m.as_str());
                    self.encode_bpe_piece(&bl, out);
                }
            }
            PreTokenizerMode::Whitespace => {
                for word in segment.split_whitespace() {
                    if !self.merge_ranks.is_empty() {
                        self.encode_bpe_piece(word, out);
                    } else {
                        self.encode_wordpiece_fallback(word, out);
                    }
                }
            }
        }
    }

    fn encode_bpe_piece(&self, piece: &str, out: &mut Vec<i64>) {
        if let Some(&id) = self.vocab.get(piece) {
            out.push(id);
            return;
        }
        let mut symbols: Vec<String> = piece.chars().map(|c| c.to_string()).collect();
        if symbols.is_empty() {
            return;
        }
        if !self.merge_ranks.is_empty() && symbols.len() > 1 {
            loop {
                let mut best_rank: Option<(usize, usize)> = None;
                for i in 0..symbols.len().saturating_sub(1) {
                    let key = (symbols[i].clone(), symbols[i + 1].clone());
                    if let Some(&rank) = self.merge_ranks.get(&key) {
                        if best_rank.map(|(r, _)| rank < r).unwrap_or(true) {
                            best_rank = Some((rank, i));
                        }
                    }
                }
                let Some((_, merge_idx)) = best_rank else {
                    break;
                };
                let left = symbols[merge_idx].clone();
                let right = symbols[merge_idx + 1].clone();
                let merged = format!("{left}{right}");
                let mut next = Vec::with_capacity(symbols.len());
                let mut i = 0usize;
                while i < symbols.len() {
                    if i + 1 < symbols.len() && symbols[i] == left && symbols[i + 1] == right {
                        next.push(merged.clone());
                        i += 2;
                    } else {
                        next.push(symbols[i].clone());
                        i += 1;
                    }
                }
                symbols = next;
                if symbols.len() <= 1 {
                    break;
                }
            }
        }
        for sym in symbols {
            if let Some(&id) = self.vocab.get(&sym) {
                out.push(id);
            } else {
                out.push(self.unk_id);
            }
        }
    }

    fn encode_wordpiece_fallback(&self, word: &str, out: &mut Vec<i64>) {
        if let Some(&id) = self.vocab.get(word) {
            out.push(id);
            return;
        }
        let g_prefixed = format!("Ġ{word}");
        if let Some(&id) = self.vocab.get(&g_prefixed) {
            out.push(id);
            return;
        }
        let lower = word.to_lowercase();
        if let Some(&id) = self.vocab.get(&lower) {
            out.push(id);
            return;
        }
        let chars: Vec<char> = word.chars().collect();
        let mut i = 0usize;
        while i < chars.len() {
            let mut matched = false;
            for j in (i + 1..=chars.len()).rev() {
                let slice: String = chars[i..j].iter().collect();
                let wp = if i == 0 {
                    slice.clone()
                } else {
                    format!("##{slice}")
                };
                if let Some(&id) = self.vocab.get(&wp).or_else(|| self.vocab.get(&slice)) {
                    out.push(id);
                    i = j;
                    matched = true;
                    break;
                }
            }
            if !matched {
                out.push(self.unk_id);
                i += 1;
            }
        }
    }

    /// Encode a batch of prompts with safe truncation (guards `max_len == 0` -> no underflow)
    /// and right-padding to longest sequence length.
    pub fn encode_batch(
        &self,
        prompts: &[String],
        max_len: usize,
    ) -> (Vec<Vec<i64>>, Vec<Vec<i64>>) {
        if max_len == 0 {
            let empty_ids = vec![Vec::new(); prompts.len()];
            let empty_masks = vec![Vec::new(); prompts.len()];
            return (empty_ids, empty_masks);
        }
        let mut seq_ids: Vec<Vec<i64>> = Vec::with_capacity(prompts.len());
        let mut seq_masks: Vec<Vec<i64>> = Vec::with_capacity(prompts.len());
        let mut longest = 1usize;

        for prompt in prompts {
            let (mut ids, mut mask) = self.encode(prompt);
            if ids.len() > max_len {
                if max_len == 1 {
                    ids = vec![self.sep_id];
                    mask = vec![1];
                } else {
                    ids.truncate(max_len - 1);
                    ids.push(self.sep_id);
                    mask.truncate(max_len - 1);
                    mask.push(1);
                }
            }
            longest = longest.max(ids.len());
            seq_ids.push(ids);
            seq_masks.push(mask);
        }

        let mut padded_ids = Vec::with_capacity(prompts.len());
        let mut padded_masks = Vec::with_capacity(prompts.len());
        for (mut ids, mut mask) in seq_ids.into_iter().zip(seq_masks.into_iter()) {
            let pad_count = longest.saturating_sub(ids.len());
            ids.extend(std::iter::repeat(self.pad_id).take(pad_count));
            mask.extend(std::iter::repeat(0i64).take(pad_count));
            padded_ids.push(ids);
            padded_masks.push(mask);
        }
        (padded_ids, padded_masks)
    }
}

fn detect_pre_tokenizer_mode(pre: Option<&Value>, has_merges: bool) -> PreTokenizerMode {
    if let Some(obj) = pre.and_then(|v| v.as_object()) {
        let kind = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if kind == "ByteLevel" {
            let add_prefix_space = obj
                .get("add_prefix_space")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            return PreTokenizerMode::ByteLevel { add_prefix_space };
        }
        if kind == "Sequence" {
            if let Some(arr) = obj.get("pretokenizers").and_then(|v| v.as_array()) {
                for item in arr {
                    if let PreTokenizerMode::ByteLevel { add_prefix_space } =
                        detect_pre_tokenizer_mode(Some(item), false)
                    {
                        return PreTokenizerMode::ByteLevel { add_prefix_space };
                    }
                }
            }
        }
    }
    if has_merges {
        PreTokenizerMode::ByteLevel {
            add_prefix_space: false,
        }
    } else {
        PreTokenizerMode::Whitespace
    }
}

// ------------------------------------------------------------------ Local Bundle Resolution

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedRlcdBundle {
    pub model_id: String,
    pub onnx_path: String,
    pub tokenizer_path: String,
    pub calibrator_path: Option<String>,
    pub manifest_path: Option<String>,
}

fn resolve_local_dir(dir: &Path, cfg: &RlcdConfig) -> SafetyResult<ResolvedRlcdBundle> {
    if !dir.is_dir() {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdUnavailable,
            "model_dir_missing",
            format!("model directory does not exist: {}", dir.display()),
        ));
    }
    let onnx_path = cfg
        .onnx_filenames
        .iter()
        .map(|f| dir.join(f))
        .find(|p| p.is_file())
        .ok_or_else(|| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "onnx_file_missing",
                format!(
                    "no ONNX model file ({}) in {}",
                    cfg.onnx_filenames.join(", "),
                    dir.display()
                ),
            )
        })?;
    let tok_path = dir.join(&cfg.tokenizer_filename);
    if !tok_path.is_file() {
        return Err(SafetyError::new(
            SafetyErrorCode::RlcdUnavailable,
            "tokenizer_missing",
            format!("missing {} in {}", cfg.tokenizer_filename, dir.display()),
        ));
    }
    let cal = dir.join(&cfg.calibrator_filename);
    let man = dir.join(&cfg.manifest_filename);
    Ok(ResolvedRlcdBundle {
        model_id: dir
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("local-rlcd")
            .to_string(),
        onnx_path: onnx_path.to_string_lossy().to_string(),
        tokenizer_path: tok_path.to_string_lossy().to_string(),
        calibrator_path: if cal.is_file() {
            Some(cal.to_string_lossy().to_string())
        } else {
            None
        },
        manifest_path: if man.is_file() {
            Some(man.to_string_lossy().to_string())
        } else {
            None
        },
    })
}

fn expand_tilde(spec: &str) -> PathBuf {
    if let Some(rest) = spec.strip_prefix("~/") {
        if let Ok(home) = env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(spec)
}

fn looks_like_path(spec: &str) -> bool {
    if spec.starts_with('/')
        || spec.starts_with("./")
        || spec.starts_with("../")
        || spec.starts_with('~')
    {
        return true;
    }
    let p = expand_tilde(spec);
    p.is_absolute() || p.exists()
}

fn hf_cache_snapshots_dir(repo_id: &str) -> Option<PathBuf> {
    let hub_root = env::var("HF_HUB_CACHE")
        .map(PathBuf::from)
        .or_else(|_| env::var("HF_HOME").map(|h| PathBuf::from(h).join("hub")))
        .or_else(|_| env::var("HOME").map(|h| PathBuf::from(h).join(".cache/huggingface/hub")))
        .ok()?;
    let slug = format!("models--{}", repo_id.replace('/', "--"));
    let snapshots = hub_root.join(slug).join("snapshots");
    if !snapshots.is_dir() {
        return None;
    }
    let mut dirs: Vec<PathBuf> = fs::read_dir(snapshots)
        .ok()?
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| p.is_dir())
        .collect();
    dirs.sort();
    dirs.pop()
}

/// Locate local ONNX, tokenizer, and optional calibrator files without network access.
pub fn resolve_bundle(
    model_spec: Option<&str>,
    model_dir: Option<&Path>,
    env_vars: &[&str],
    cfg: Option<&RlcdConfig>,
) -> SafetyResult<ResolvedRlcdBundle> {
    let data = cfg.unwrap_or_else(|| default_rlcd_config());
    if let Some(dir) = model_dir {
        return resolve_local_dir(dir, data);
    }

    let mut check_vars: Vec<String> = env_vars.iter().map(|s| s.to_string()).collect();
    check_vars.extend(data.env_model_dir_vars.iter().cloned());
    for var in check_vars {
        if let Ok(raw) = env::var(&var) {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                return resolve_local_dir(&expand_tilde(trimmed), data);
            }
        }
    }

    let spec = model_spec
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&data.default_repo);
    if looks_like_path(spec) {
        return resolve_local_dir(&expand_tilde(spec), data);
    }

    if let Some(snapshot_dir) = hf_cache_snapshots_dir(spec) {
        let mut bundle = resolve_local_dir(&snapshot_dir, data)?;
        bundle.model_id = spec.to_string();
        return Ok(bundle);
    }

    Err(SafetyError::new(
        SafetyErrorCode::RlcdUnavailable,
        "weights_not_in_local_cache",
        format!("weights for '{spec}' not found in local directory or local HuggingFace cache"),
    ))
}

// ------------------------------------------------------------------ Concrete ONNX Runtime Backend (`ort`)

/// Trait abstracting an ONNX Runtime inference session.
pub trait OnnxLogitBackend: Send + Sync {
    fn run_logits(
        &self,
        input_ids: &[Vec<i64>],
        attention_mask: &[Vec<i64>],
    ) -> SafetyResult<Vec<Vec<f64>>>;
}

/// Safely probe for a loadable ONNX Runtime shared library without triggering `ort`'s internal panic.
pub fn probe_ort_dylib() -> Option<String> {
    let mut candidates: Vec<String> = Vec::new();
    if let Ok(p) = env::var("ORT_DYLIB_PATH") {
        let trimmed = p.trim();
        if !trimmed.is_empty() {
            candidates.push(trimmed.to_string());
        }
    }
    #[cfg(target_os = "macos")]
    {
        candidates.push("/opt/homebrew/lib/libonnxruntime.dylib".to_string());
        candidates.push("/usr/local/lib/libonnxruntime.dylib".to_string());
        candidates.push("libonnxruntime.dylib".to_string());
    }
    #[cfg(target_os = "linux")]
    {
        candidates.push("/usr/lib/libonnxruntime.so".to_string());
        candidates.push("/usr/local/lib/libonnxruntime.so".to_string());
        candidates.push("libonnxruntime.so".to_string());
    }
    #[cfg(target_os = "windows")]
    {
        candidates.push("onnxruntime.dll".to_string());
    }

    for cand in candidates {
        // Only try bare library names or existing files
        let p = Path::new(&cand);
        if p.components().count() > 1 && !p.is_file() {
            continue;
        }
        if unsafe { libloading::Library::new(&cand) }.is_ok() {
            return Some(cand);
        }
    }
    None
}

/// True iff a loadable ONNX Runtime dynamic library is present on this host.
pub fn is_onnx_runtime_available() -> bool {
    probe_ort_dylib().is_some()
}

fn get_or_init_ort_env(dylib_path: &str) -> SafetyResult<Environment> {
    static ORT_ENV: OnceLock<Mutex<Option<Environment>>> = OnceLock::new();
    let cell = ORT_ENV.get_or_init(|| Mutex::new(None));
    let mut guard = cell.lock().map_err(|_| {
        SafetyError::new(
            SafetyErrorCode::RlcdUnavailable,
            "onnxruntime_env_lock_poisoned",
            "ONNX Runtime environment lock poisoned",
        )
    })?;
    if let Some(ref env) = *guard {
        return Ok(env.clone());
    }
    let builder = ort::init_from(dylib_path).map_err(|e| {
        SafetyError::new(
            SafetyErrorCode::RlcdUnavailable,
            "onnxruntime_init_failed",
            format!("failed to load ONNX Runtime from {dylib_path}: {e}"),
        )
    })?;
    let env = builder.build().map_err(|e| {
        SafetyError::new(
            SafetyErrorCode::RlcdUnavailable,
            "onnxruntime_env_build_failed",
            format!("failed to build ONNX Runtime environment from {dylib_path}: {e}"),
        )
    })?;
    *guard = Some(env.clone());
    Ok(env)
}

/// Concrete ONNX Runtime backend powered by `ort 2.x` (`load-dynamic`).
pub struct OrtOnnxLogitBackend {
    session: Mutex<Session>,
}

impl OrtOnnxLogitBackend {
    pub fn from_file(onnx_path: impl AsRef<Path>, cfg: &RlcdConfig) -> SafetyResult<Self> {
        let Some(dylib_path) = probe_ort_dylib() else {
            return Err(SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "onnxruntime_dylib_missing",
                "ONNX Runtime dynamic library (libonnxruntime) not found (set ORT_DYLIB_PATH)",
            ));
        };

        let env = get_or_init_ort_env(&dylib_path)?;

        let mut builder = Session::builder(&env)
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::RlcdUnavailable,
                    "onnx_session_builder_failed",
                    format!("failed to create ONNX SessionBuilder: {e}"),
                )
            })?
            .with_optimization_level(GraphOptimizationLevel::Level3)
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::RlcdUnavailable,
                    "onnx_opt_level_failed",
                    format!("failed setting ONNX graph optimization level: {e}"),
                )
            })?
            .with_intra_threads(cfg.intra_op_num_threads.max(1))
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::RlcdUnavailable,
                    "onnx_threads_failed",
                    format!("failed setting intra_op_num_threads: {e}"),
                )
            })?
            .with_inter_threads(cfg.inter_op_num_threads.max(1))
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::RlcdUnavailable,
                    "onnx_threads_failed",
                    format!("failed setting inter_op_num_threads: {e}"),
                )
            })?;

        let session = builder.commit_from_file(onnx_path.as_ref()).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "onnx_model_load_failed",
                format!(
                    "failed loading ONNX model {}: {e}",
                    onnx_path.as_ref().display()
                ),
            )
        })?;

        Ok(Self {
            session: Mutex::new(session),
        })
    }
}

impl OnnxLogitBackend for OrtOnnxLogitBackend {
    fn run_logits(
        &self,
        input_ids: &[Vec<i64>],
        attention_mask: &[Vec<i64>],
    ) -> SafetyResult<Vec<Vec<f64>>> {
        let batch = input_ids.len();
        if batch == 0 {
            return Ok(Vec::new());
        }
        let seq_len = input_ids[0].len();
        if seq_len == 0
            || attention_mask.len() != batch
            || input_ids.iter().any(|r| r.len() != seq_len)
            || attention_mask.iter().any(|r| r.len() != seq_len)
        {
            return Err(SafetyError::new(
                SafetyErrorCode::InvalidInput,
                "ragged_input_batch",
                "input_ids and attention_mask must be non-empty rectangular batches",
            ));
        }

        let flat_ids: Vec<i64> = input_ids.iter().flat_map(|r| r.iter().copied()).collect();
        let flat_mask: Vec<i64> = attention_mask.iter().flat_map(|r| r.iter().copied()).collect();

        let ids_val = Tensor::from_array(([batch, seq_len], flat_ids)).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "ort_tensor_create_failed",
                e.to_string(),
            )
        })?;
        let mask_val = Tensor::from_array(([batch, seq_len], flat_mask)).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "ort_tensor_create_failed",
                e.to_string(),
            )
        })?;

        let mut session = self.session.lock().map_err(|_| {
            SafetyError::new(
                SafetyErrorCode::RlcdUnavailable,
                "ort_session_lock_poisoned",
                "ONNX session mutex poisoned",
            )
        })?;

        let outputs = session
            .run(ort::inputs!["input_ids" => ids_val, "attention_mask" => mask_val])
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::RlcdMalformedOutput,
                    "ort_inference_failed",
                    format!("ONNX session inference failed: {e}"),
                )
            })?;

        if outputs.len() == 0 {
            return Err(SafetyError::new(
                SafetyErrorCode::RlcdMalformedOutput,
                "ort_empty_outputs",
                "ONNX session returned no output tensors",
            ));
        }

        let first = &outputs[0];
        if let Ok((shape, data)) = first.try_extract_tensor::<f32>() {
            if shape.len() != 2 || shape[0] as usize != batch || shape[1] < 0 {
                return Err(SafetyError::new(
                    SafetyErrorCode::RlcdMalformedOutput,
                    "unexpected_logit_tensor_shape",
                    format!("unexpected ONNX logit tensor shape: {shape:?}"),
                ));
            }
            let cols = shape[1] as usize;
            if data.len() < batch * cols {
                return Err(SafetyError::new(
                    SafetyErrorCode::RlcdMalformedOutput,
                    "truncated_logit_tensor",
                    "ONNX output f32 tensor buffer shorter than shape",
                ));
            }
            let mut rows = Vec::with_capacity(batch);
            for r in 0..batch {
                let start = r * cols;
                let row: Vec<f64> = data[start..start + cols].iter().map(|&v| v as f64).collect();
                rows.push(row);
            }
            return Ok(rows);
        }

        if let Ok((shape, data)) = first.try_extract_tensor::<f64>() {
            if shape.len() != 2 || shape[0] as usize != batch || shape[1] < 0 {
                return Err(SafetyError::new(
                    SafetyErrorCode::RlcdMalformedOutput,
                    "unexpected_logit_tensor_shape",
                    format!("unexpected ONNX logit tensor shape: {shape:?}"),
                ));
            }
            let cols = shape[1] as usize;
            if data.len() < batch * cols {
                return Err(SafetyError::new(
                    SafetyErrorCode::RlcdMalformedOutput,
                    "truncated_logit_tensor",
                    "ONNX output f64 tensor buffer shorter than shape",
                ));
            }
            let mut rows = Vec::with_capacity(batch);
            for r in 0..batch {
                let start = r * cols;
                rows.push(data[start..start + cols].to_vec());
            }
            return Ok(rows);
        }

        Err(SafetyError::new(
            SafetyErrorCode::RlcdMalformedOutput,
            "unsupported_logit_dtype",
            "ONNX output tensor could not be extracted as f32 or f64",
        ))
    }
}

/// Loaded RLCD runtime combining verified tokenizer, calibrator, capacity manifest, and ONNX session.
pub struct RlcdRuntime {
    pub model_id: String,
    pub backend: Arc<dyn OnnxLogitBackend>,
    pub tokenizer: TokenizerJson,
    pub calibrator: Option<CalibratorConfig>,
    pub max_capacity_logits: usize,
    pub cfg: RlcdConfig,
}

impl RlcdRuntime {
    pub fn run_logits(&self, prompts: &[String]) -> SafetyResult<Vec<Vec<f64>>> {
        let (input_ids, attention_mask) = self.tokenizer.encode_batch(prompts, self.cfg.max_length);
        let logits = self.backend.run_logits(&input_ids, &attention_mask)?;
        if logits.len() != prompts.len() {
            return Err(SafetyError::new(
                SafetyErrorCode::RlcdMalformedOutput,
                "unexpected_logit_batch_shape",
                format!(
                    "expected {} logit rows, got {}",
                    prompts.len(),
                    logits.len()
                ),
            ));
        }
        Ok(logits)
    }
}

fn runtime_cache() -> &'static Mutex<HashMap<(String, String, Option<String>), Arc<RlcdRuntime>>> {
    static CACHE: OnceLock<Mutex<HashMap<(String, String, Option<String>), Arc<RlcdRuntime>>>> =
        OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn clear_cache() {
    if let Ok(mut guard) = runtime_cache().lock() {
        guard.clear();
    }
}

pub fn register_cached_runtime(key: (String, String, Option<String>), runtime: Arc<RlcdRuntime>) {
    if let Ok(mut guard) = runtime_cache().lock() {
        guard.insert(key, runtime);
    }
}

/// Resolve local bundle and lazily initialize (with thread-safe caching) a real `OrtOnnxLogitBackend`
/// + `TokenizerJson` + optional `calibrator.json` + `bundle_manifest.json` (`get_runtime` parity).
pub fn get_runtime(
    model_spec: Option<&str>,
    model_dir: Option<&Path>,
    env_vars: &[&str],
) -> SafetyResult<Arc<RlcdRuntime>> {
    let cfg = default_rlcd_config().clone();
    let bundle = resolve_bundle(model_spec, model_dir, env_vars, Some(&cfg))?;
    let key = (
        bundle.onnx_path.clone(),
        bundle.tokenizer_path.clone(),
        bundle.calibrator_path.clone(),
    );
    if let Ok(guard) = runtime_cache().lock() {
        if let Some(cached) = guard.get(&key) {
            return Ok(Arc::clone(cached));
        }
    }

    let tokenizer = TokenizerJson::from_file(&bundle.tokenizer_path, &cfg)?;
    let backend = Arc::new(OrtOnnxLogitBackend::from_file(&bundle.onnx_path, &cfg)?);

    let calibrator: Option<CalibratorConfig> = bundle
        .calibrator_path
        .as_deref()
        .and_then(|p| fs::read_to_string(p).ok())
        .and_then(|raw| serde_json::from_str::<CalibratorConfig>(&raw).ok());

    let mut max_capacity = cfg.max_supported_candidates;
    if let Some(man_path) = bundle.manifest_path.as_deref() {
        if let Ok(raw) = fs::read_to_string(man_path) {
            if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                if let Some(cap) = val.get("max_capacity_logits").and_then(|v| v.as_u64()) {
                    if cap > 0 {
                        max_capacity = cap as usize;
                    }
                }
            }
        }
    }

    let rt = Arc::new(RlcdRuntime {
        model_id: bundle.model_id,
        backend,
        tokenizer,
        calibrator,
        max_capacity_logits: max_capacity,
        cfg,
    });
    register_cached_runtime(key, Arc::clone(&rt));
    Ok(rt)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RlcdQuestionInput {
    pub name: String,
    pub kind: String,
    pub instructions: String,
    #[serde(default)]
    pub options: Option<Vec<String>>,
    #[serde(default)]
    pub levels: Option<usize>,
    #[serde(default)]
    pub rubric_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RlcdDecisionRow {
    pub name: String,
    pub kind: String,
    pub model_id: String,
    pub calibrated: bool,
    pub is_abstention: bool,
    pub abstention_probability: f64,
    pub latency_ms: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probability: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub choice: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<f64>,
    pub probabilities: BTreeMap<String, f64>,
    pub confidence: f64,
}

fn build_context(text: &str, state: Option<&Value>) -> String {
    match state {
        None | Some(Value::Null) => text.to_string(),
        Some(st) => {
            if let Some(obj) = st.as_object() {
                if obj.is_empty() {
                    return text.to_string();
                }
            }
            let canon = canonical_json_value(st);
            let state_json = serde_json::to_string(&canon).unwrap_or_default();
            if text.is_empty() {
                format!("State:\n{state_json}")
            } else {
                format!("{text}\n\nState:\n{state_json}")
            }
        }
    }
}

/// Run one batched non-autoregressive ONNX forward pass for all questions against an `RlcdRuntime`.
pub fn decide_batch_with_runtime(
    runtime: &RlcdRuntime,
    questions: &[RlcdQuestionInput],
    text: &str,
    state: Option<&Value>,
) -> SafetyResult<Vec<RlcdDecisionRow>> {
    if questions.is_empty() {
        return Ok(Vec::new());
    }
    let cfg = &runtime.cfg;
    let abstain_id = &cfg.insufficient_evidence_id;
    let default_temp = cfg.default_temperature;
    let context = build_context(text, state);

    let mut prompts = Vec::with_capacity(questions.len());
    let mut batch_ids = Vec::with_capacity(questions.len());
    for q in questions {
        let fq = format_question(
            &q.kind,
            &q.instructions,
            &context,
            q.options.as_deref(),
            q.levels,
            q.rubric_key.as_deref(),
            Some(cfg),
        )?;
        if fq.ids.len() > runtime.max_capacity_logits {
            return Err(SafetyError::new(
                SafetyErrorCode::InvalidInput,
                "candidate_capacity_exceeded",
                format!(
                    "candidate count {} exceeds model capacity {}",
                    fq.ids.len(),
                    runtime.max_capacity_logits
                ),
            ));
        }
        prompts.push(fq.prompt);
        batch_ids.push(fq.ids);
    }

    let t0 = Instant::now();
    let batch_logits = runtime.run_logits(&prompts)?;
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let mut results = Vec::with_capacity(questions.len());
    for ((q, raw_row), ids) in questions
        .iter()
        .zip(batch_logits.iter())
        .zip(batch_ids.iter())
    {
        let k = ids.len();
        let probs = calibrate_logits(raw_row, runtime.calibrator.as_ref(), Some(k), default_temp)?;
        let mut prob_map: BTreeMap<String, f64> = BTreeMap::new();
        for (cid, &p) in ids.iter().zip(probs.iter()) {
            prob_map.insert(cid.clone(), p);
        }
        let best_idx = (0..k)
            .max_by(|&a, &b| probs[a].total_cmp(&probs[b]))
            .unwrap_or(0);
        let is_abstention = &ids[best_idx] == abstain_id;
        let p_abstain = *prob_map.get(abstain_id).unwrap_or(&0.0);

        match q.kind.as_str() {
            "predicate" | "noul" => {
                let p_true = *prob_map.get("true").unwrap_or(&0.0);
                let p_false = *prob_map.get("false").unwrap_or(&0.0);
                let subst_mass = p_true + p_false;
                let prob = if subst_mass > 0.0 {
                    (p_true / subst_mass).clamp(0.0, 1.0)
                } else {
                    0.5
                };
                let mut out_probs = BTreeMap::new();
                out_probs.insert("true".to_string(), p_true);
                out_probs.insert("false".to_string(), p_false);
                out_probs.insert(abstain_id.clone(), p_abstain);
                results.push(RlcdDecisionRow {
                    name: q.name.clone(),
                    kind: q.kind.clone(),
                    model_id: runtime.model_id.clone(),
                    calibrated: runtime.calibrator.is_some(),
                    is_abstention,
                    abstention_probability: p_abstain,
                    latency_ms: elapsed_ms,
                    probability: Some(prob),
                    choice: None,
                    score: None,
                    probabilities: out_probs,
                    confidence: p_true.max(p_false),
                });
            }
            "choice" => {
                let subst_ids: Vec<&String> = ids.iter().filter(|cid| *cid != abstain_id).collect();
                let subst_mass: f64 = subst_ids
                    .iter()
                    .map(|cid| *prob_map.get(*cid).unwrap_or(&0.0))
                    .sum();
                let mut norm_probs = BTreeMap::new();
                for cid in &subst_ids {
                    let p = if subst_mass > 0.0 {
                        *prob_map.get(*cid).unwrap_or(&0.0) / subst_mass
                    } else {
                        1.0 / (subst_ids.len() as f64)
                    };
                    norm_probs.insert((*cid).clone(), p);
                }
                let chosen = subst_ids
                    .iter()
                    .max_by(|a, b| {
                        norm_probs
                            .get(**a)
                            .unwrap_or(&0.0)
                            .total_cmp(norm_probs.get(**b).unwrap_or(&0.0))
                    })
                    .map(|s| (*s).clone())
                    .unwrap_or_default();
                let conf = *norm_probs.get(&chosen).unwrap_or(&0.0);
                results.push(RlcdDecisionRow {
                    name: q.name.clone(),
                    kind: q.kind.clone(),
                    model_id: runtime.model_id.clone(),
                    calibrated: runtime.calibrator.is_some(),
                    is_abstention,
                    abstention_probability: p_abstain,
                    latency_ms: elapsed_ms,
                    probability: None,
                    choice: Some(chosen),
                    score: None,
                    probabilities: norm_probs,
                    confidence: conf,
                });
            }
            "score" => {
                let n_levels = q.levels.unwrap_or(5);
                let subst_probs: Vec<f64> = (0..n_levels)
                    .map(|i| *prob_map.get(&i.to_string()).unwrap_or(&0.0))
                    .collect();
                let subst_mass: f64 = subst_probs.iter().sum();
                let (norm, expected) = if subst_mass > 0.0 {
                    let n: Vec<f64> = subst_probs.iter().map(|&p| p / subst_mass).collect();
                    let exp: f64 = n.iter().enumerate().map(|(i, &p)| (i as f64) * p).sum();
                    (n, exp)
                } else {
                    let n = vec![1.0 / (n_levels as f64); n_levels];
                    (n, ((n_levels - 1) as f64) / 2.0)
                };
                let mut out_probs = BTreeMap::new();
                let mut max_p = 0.0f64;
                for (i, &p) in norm.iter().enumerate() {
                    max_p = max_p.max(p);
                    out_probs.insert(i.to_string(), p);
                }
                results.push(RlcdDecisionRow {
                    name: q.name.clone(),
                    kind: q.kind.clone(),
                    model_id: runtime.model_id.clone(),
                    calibrated: runtime.calibrator.is_some(),
                    is_abstention,
                    abstention_probability: p_abstain,
                    latency_ms: elapsed_ms,
                    probability: None,
                    choice: None,
                    score: Some(expected.clamp(0.0, (n_levels - 1) as f64)),
                    probabilities: out_probs,
                    confidence: max_p,
                });
            }
            other => {
                return Err(SafetyError::new(
                    SafetyErrorCode::InvalidInput,
                    "unsupported_decision_kind",
                    format!("unsupported decision kind: '{other}'"),
                ));
            }
        }
    }
    Ok(results)
}

/// Offline calibrated RLCD decider with concrete ONNX runtime resolution + fail-closed fallback (`rlcd.py` parity).
pub struct RlcdDecider {
    pub model: String,
    pub name: String,
    pub model_dir: Option<PathBuf>,
    pub runtime: Option<Arc<RlcdRuntime>>,
}

impl RlcdDecider {
    pub fn new(model: &str, runtime: Option<Arc<RlcdRuntime>>) -> Self {
        let m = if model.trim().is_empty() {
            DEFAULT_MODEL.to_string()
        } else {
            model.trim().to_string()
        };
        let name = format!("rlcd:{m}");
        Self {
            model: m,
            name,
            model_dir: None,
            runtime,
        }
    }

    pub fn from_local_bundle(model: &str, model_dir: Option<PathBuf>) -> Self {
        let m = if model.trim().is_empty() {
            DEFAULT_MODEL.to_string()
        } else {
            model.trim().to_string()
        };
        let name = format!("rlcd:{m}");
        Self {
            model: m,
            name,
            model_dir,
            runtime: None,
        }
    }

    pub fn decide(
        &self,
        questions: &[Question],
        text: &str,
        images: &[Frame],
        state: Option<&Value>,
    ) -> SafetyResult<Vec<Answer>> {
        if questions.is_empty() {
            return Ok(Vec::new());
        }
        validate_questions(questions)?;
        if !images.is_empty() && text.is_empty() && state.is_none() {
            return Err(SafetyError::new(
                SafetyErrorCode::InvalidInput,
                "rlcd_text_only",
                "RLCD decider reads text only and got only a screenshot",
            ));
        }

        // Use injected runtime if provided; otherwise load real ONNX Runtime session from local bundle.
        let rt: Arc<RlcdRuntime> = match &self.runtime {
            Some(r) => Arc::clone(r),
            None => match get_runtime(
                Some(&self.model),
                self.model_dir.as_deref(),
                &["XDIVE_RLCD_MODEL_DIR", "RLCD_MODEL_DIR"],
            ) {
                Ok(r) => r,
                Err(err) if err.code == SafetyErrorCode::RlcdUnavailable => {
                    let mut ans = local_decide_questions(questions, text, state);
                    let tag = format!("local (rlcd fallback: {})", err.reason_code);
                    for a in &mut ans {
                        a.backend = tag.clone();
                    }
                    return Ok(ans);
                }
                Err(err) => return Err(err),
            },
        };

        let engine_qs: Vec<RlcdQuestionInput> = questions
            .iter()
            .map(|q| {
                let levels = if q.kind == "score" {
                    Some(q.levels.unwrap_or(5))
                } else {
                    None
                };
                let rubric_key = if q.kind == "score" && q.name == "risk" && levels == Some(5) {
                    Some("action_risk_5".to_string())
                } else {
                    None
                };
                RlcdQuestionInput {
                    name: q.name.clone(),
                    kind: q.kind.clone(),
                    instructions: q.instructions.clone(),
                    options: q.options.clone(),
                    levels,
                    rubric_key,
                }
            })
            .collect();

        match decide_batch_with_runtime(&rt, &engine_qs, text, state) {
            Ok(rows) => {
                let mut out = Vec::with_capacity(rows.len());
                for (q, row) in questions.iter().zip(rows.into_iter()) {
                    out.push(Answer {
                        name: q.name.clone(),
                        kind: q.kind.clone(),
                        probability: row.probability,
                        choice: row.choice,
                        probabilities: Some(row.probabilities),
                        score: row.score,
                        latency_ms: row.latency_ms,
                        backend: self.name.clone(),
                        confidence: Some(row.confidence),
                    });
                }
                Ok(out)
            }
            Err(err) if err.code == SafetyErrorCode::RlcdUnavailable => {
                let mut ans = local_decide_questions(questions, text, state);
                let tag = format!("local (rlcd fallback: {})", err.reason_code);
                for a in &mut ans {
                    a.backend = tag.clone();
                }
                Ok(ans)
            }
            Err(err) if err.code == SafetyErrorCode::RlcdMalformedOutput => {
                // Fail closed: raise MalformedDecision so safety gate asks human!
                Err(SafetyError::new(
                    SafetyErrorCode::MalformedDecision,
                    "rlcd_malformed_logits",
                    "RLCD engine returned unusable logits",
                ))
            }
            Err(err) => Err(err),
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct RlcdDecideRequest {
    pub questions: Vec<Question>,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub state: Option<Value>,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub model_dir: Option<String>,
    /// Optional pre-computed raw logits (one Vec<f64> per question) for calibrated offline scoring via FFI.
    #[serde(default)]
    pub raw_logits: Option<Vec<Vec<f64>>>,
    #[serde(default)]
    pub calibrator: Option<CalibratorConfig>,
}

struct InlineLogitBackend {
    logits: Vec<Vec<f64>>,
}

impl OnnxLogitBackend for InlineLogitBackend {
    fn run_logits(
        &self,
        _input_ids: &[Vec<i64>],
        _attention_mask: &[Vec<i64>],
    ) -> SafetyResult<Vec<Vec<f64>>> {
        Ok(self.logits.clone())
    }
}

pub fn handle_rlcd_decide_request(req: &RlcdDecideRequest) -> Value {
    let decider = if let Some(logits) = req.raw_logits.as_ref() {
        let cfg = default_rlcd_config().clone();
        let tok = TokenizerJson {
            vocab: HashMap::new(),
            merge_ranks: HashMap::new(),
            special_tokens: vec![
                (cfg.label_marker.clone(), 50284),
                (cfg.sep_marker.clone(), 50285),
            ],
            pre_mode: PreTokenizerMode::Whitespace,
            unk_id: 0,
            cls_id: cfg.cls_token_id,
            sep_id: cfg.sep_token_id,
            pad_id: cfg.pad_token_id,
        };
        let rt = Arc::new(RlcdRuntime {
            model_id: if req.model.trim().is_empty() {
                DEFAULT_MODEL.to_string()
            } else {
                req.model.clone()
            },
            backend: Arc::new(InlineLogitBackend {
                logits: logits.clone(),
            }),
            tokenizer: tok,
            calibrator: req.calibrator.clone(),
            max_capacity_logits: cfg.max_supported_candidates,
            cfg,
        });
        RlcdDecider::new(&req.model, Some(rt))
    } else {
        RlcdDecider::from_local_bundle(&req.model, req.model_dir.as_ref().map(PathBuf::from))
    };
    match decider.decide(&req.questions, &req.text, &[], req.state.as_ref()) {
        Ok(answers) => json!({ "ok": true, "answers": answers }),
        Err(err) => json!({ "ok": false, "error": err }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decisions::{question_risk, question_step_done};

    struct StaticBackend(Vec<Vec<f64>>);
    impl OnnxLogitBackend for StaticBackend {
        fn run_logits(
            &self,
            _input_ids: &[Vec<i64>],
            _attention_mask: &[Vec<i64>],
        ) -> SafetyResult<Vec<Vec<f64>>> {
            Ok(self.0.clone())
        }
    }

    #[test]
    fn formats_prompt_calibrates_stratified_temperatures_and_rejects_nan() {
        let fq = format_question(
            "score",
            "Classify risk",
            "click Delete",
            None,
            Some(5),
            Some("action_risk_5"),
            None,
        )
        .unwrap();
        assert!(fq.prompt.starts_with("<<LABEL>>"));
        assert!(fq.prompt.contains("<<SEP>>"));
        assert_eq!(
            fq.ids,
            vec!["0", "1", "2", "3", "4", "__insufficient_evidence__"]
        );

        let mut cal = CalibratorConfig {
            temperature: Some(1.5),
            per_k: BTreeMap::new(),
        };
        cal.per_k.insert("6".to_string(), 0.5);
        let probs =
            calibrate_logits(&[0.0, 0.0, 0.0, 0.0, 4.0, -2.0], Some(&cal), Some(6), 1.0).unwrap();
        assert!((probs.iter().sum::<f64>() - 1.0).abs() < 1e-9);
        assert!(probs[4] > 0.99);

        // NaN logit fails closed with RlcdMalformedOutput
        let err = calibrate_logits(&[0.0, f64::NAN, 1.0], Some(&cal), Some(3), 1.0).unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::RlcdMalformedOutput);
    }

    #[test]
    fn bpe_tokenizer_merges_byte_level_tokens_and_guards_max_len_zero() {
        let cfg = default_rlcd_config().clone();
        let tok_json = json!({
            "pre_tokenizer": { "type": "ByteLevel", "add_prefix_space": false },
            "added_tokens": [
                { "id": 50284, "content": "<<LABEL>>" },
                { "id": 50285, "content": "<<SEP>>" }
            ],
            "model": {
                "type": "BPE",
                "vocab": {
                    "<unk>": 0,
                    "l": 1, "o": 2, "w": 3, "e": 4, "r": 5,
                    "lo": 10, "low": 11, "er": 12, "lower": 13,
                    "Ġ": 20, "Ġlow": 21, "Ġlower": 22
                },
                "merges": [
                    "l o",
                    "lo w",
                    "e r",
                    "low er",
                    ["Ġ", "low"],
                    ["Ġlow", "er"]
                ]
            }
        });
        let tok = TokenizerJson::from_str(&tok_json.to_string(), &cfg).unwrap();
        assert_eq!(tok.merge_count(), 6);
        let (ids, mask) = tok.encode("<<LABEL>>lower lower<<SEP>>lower");
        // Expect [CLS, <<LABEL>>=50284, lower=13, Ġlower=22, <<SEP>>=50285, lower=13, SEP]
        assert_eq!(ids, vec![cfg.cls_token_id, 50284, 13, 22, 50285, 13, cfg.sep_token_id]);
        assert_eq!(mask.len(), ids.len());

        // Regression test: max_len == 0 and max_len == 1 must NEVER underflow/panic
        let (z_ids, z_mask) = tok.encode_batch(&["lower".into()], 0);
        assert_eq!(z_ids, vec![Vec::<i64>::new()]);
        assert_eq!(z_mask, vec![Vec::<i64>::new()]);

        let (o_ids, o_mask) = tok.encode_batch(&["lower".into()], 1);
        assert_eq!(o_ids, vec![vec![cfg.sep_token_id]]);
        assert_eq!(o_mask, vec![vec![1]]);
    }

    #[test]
    fn rlcd_decider_fails_closed_to_local_when_unavailable_and_raises_malformed_on_nan() {
        // 1. Missing local model dir -> conservative LocalDecider fallback (Delete scores high, NEVER always-allow!)
        let unavail = RlcdDecider::from_local_bundle(
            "nonexistent/model",
            Some(PathBuf::from("/nonexistent/rlcd/dir")),
        );
        let ans = unavail
            .decide(&[question_risk(5)], "Proposed action: click Delete", &[], None)
            .unwrap();
        assert_eq!(ans.len(), 1);
        assert!(ans[0].score.unwrap() >= 3.5);
        assert!(ans[0].backend.contains("rlcd fallback"));

        // 2. Malformed NaN logits -> MalformedDecision (never downgraded to local!)
        let cfg = default_rlcd_config().clone();
        let tok = TokenizerJson::from_str(
            r#"{"model":{"vocab":{"click":10,"Delete":11}},"added_tokens":[{"content":"<<LABEL>>","id":50284},{"content":"<<SEP>>","id":50285}]}"#,
            &cfg,
        )
        .unwrap();
        let bad_rt = Arc::new(RlcdRuntime {
            model_id: DEFAULT_MODEL.to_string(),
            backend: Arc::new(StaticBackend(vec![vec![
                0.1,
                f64::INFINITY,
                0.2,
                0.0,
                0.0,
                0.0,
            ]])),
            tokenizer: tok.clone(),
            calibrator: None,
            max_capacity_logits: 25,
            cfg: cfg.clone(),
        });
        let bad_decider = RlcdDecider::new("", Some(bad_rt));
        let err = bad_decider
            .decide(&[question_risk(5)], "click Delete", &[], None)
            .unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::MalformedDecision);

        // 3. Valid calibrated batch scoring across score + predicate
        let good_rt = Arc::new(RlcdRuntime {
            model_id: DEFAULT_MODEL.to_string(),
            backend: Arc::new(StaticBackend(vec![
                vec![-3.0, -2.0, -1.0, 0.5, 5.0, -4.0],
                vec![4.0, -2.0, -3.0],
            ])),
            tokenizer: tok,
            calibrator: Some(CalibratorConfig {
                temperature: Some(1.0),
                per_k: BTreeMap::new(),
            }),
            max_capacity_logits: 25,
            cfg,
        });
        let good_decider = RlcdDecider::new("", Some(good_rt));
        let res = good_decider
            .decide(&[question_risk(5), question_step_done()], "click Delete", &[], None)
            .unwrap();
        assert_eq!(res.len(), 2);
        assert!(res[0].score.unwrap() > 3.8);
        assert!(res[1].probability.unwrap() > 0.99);
    }
}
