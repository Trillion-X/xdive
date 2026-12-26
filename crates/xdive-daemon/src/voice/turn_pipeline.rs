//! Native Rust sub-1ms Turn Pipeline:
//! - `potion32m_pure_turn.onnx` (`ort` CPU EP) backed by zero-copy `memmap2` of
//!   `minishlab/potion-retrieval-32M/model.safetensors` + pure-Rust WordPiece tokenizer
//! - `libturn_router.dylib` (`DaemonState::route_turn`)
//! - `turn-routing.json` (`default_profile: "snappy"`, `coalesce_grace_ms: 0`,
//!   `fast_tier_policy: "ack_and_deliver"`, dual-clock `early_pause_ticks_ms: [200, 350, 500, 700]`
//!   + patient `turn_release_silence_floor_ms: 600` / `turn_release_hangover_ms: 950`)

use crate::state::DaemonState;
use crate::voice::audio_capture::PauseVerdict;
use crate::voice::clause_fsm::{
    contains_phrase, ClauseCompleteness, SideEffectClass, DEFAULT_CLAUSE_SMART_TURN_THRESHOLD,
    DEFAULT_EARLY_PAUSE_TICKS_MS, DEFAULT_HANGOVER_MS, DEFAULT_SILENCE_FLOOR_MS,
    DEFAULT_TURN_RELEASE_SMART_TURN_THRESHOLD,
};
use memmap2::Mmap;
use ort::session::Session;
use ort::value::Tensor;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

/// Open-DATA AI mid-sentence interruption mode loaded from `turn-routing.json`.
/// Zero closed enums: new modes (e.g. `"coach_strict"`) can be added purely in JSON DATA.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AiInterruptionModePolicy {
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub allow_mid_sentence_interjection: bool,
    #[serde(default)]
    pub min_pause_ms: u64,
    #[serde(default)]
    pub max_interjection_words: usize,
    #[serde(default)]
    pub trigger_kinds: Vec<String>,
}

impl Default for AiInterruptionModePolicy {
    fn default() -> Self {
        Self::watchful_fallback()
    }
}

impl AiInterruptionModePolicy {
    pub fn polite_fallback() -> Self {
        Self {
            id: "polite".to_string(),
            label: "Polite (wait till I finish)".to_string(),
            description: "Never talks over you; waits until you stop speaking.".to_string(),
            allow_mid_sentence_interjection: false,
            min_pause_ms: 0,
            max_interjection_words: 0,
            trigger_kinds: Vec::new(),
        }
    }

    pub fn watchful_fallback() -> Self {
        Self {
            id: "watchful".to_string(),
            label: "Watchful (warn me if needed)".to_string(),
            description: "Only jumps in mid-sentence if you're about to make a mistake or ask something urgent.".to_string(),
            allow_mid_sentence_interjection: true,
            min_pause_ms: 350,
            max_interjection_words: 12,
            trigger_kinds: vec![
                "mistake_warning".to_string(),
                "safety_alert".to_string(),
                "urgent_correction".to_string(),
            ],
        }
    }

    pub fn banter_fallback() -> Self {
        Self {
            id: "banter".to_string(),
            label: "Banter (natural back-and-forth)".to_string(),
            description: "Real human back-and-forth — can playfully jump in mid-sentence while keeping your mic live so you can cut back too.".to_string(),
            allow_mid_sentence_interjection: true,
            min_pause_ms: 200,
            max_interjection_words: 10,
            trigger_kinds: vec![
                "mistake_warning".to_string(),
                "safety_alert".to_string(),
                "urgent_correction".to_string(),
                "conversational_banter".to_string(),
                "direct_pushback".to_string(),
            ],
        }
    }
}

pub fn default_ai_interruption_modes() -> Vec<AiInterruptionModePolicy> {
    vec![
        AiInterruptionModePolicy::polite_fallback(),
        AiInterruptionModePolicy::watchful_fallback(),
        AiInterruptionModePolicy::banter_fallback(),
    ]
}

/// Load open-DATA `ai_interruption_modes` (supporting BOTH array and map JSON shapes)
/// and `default_ai_interruption_mode` from `turn-routing.json`.
pub fn load_ai_interruption_modes(discovery_roots: &[PathBuf]) -> (String, Vec<AiInterruptionModePolicy>) {
    let fallback_default = "watchful".to_string();
    let Some(path) = find_turn_routing_json(discovery_roots) else {
        return (fallback_default, default_ai_interruption_modes());
    };
    let Ok(raw) = fs::read_to_string(&path) else {
        return (fallback_default, default_ai_interruption_modes());
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return (fallback_default, default_ai_interruption_modes());
    };
    parse_ai_interruption_modes_json(&val)
}

pub fn parse_ai_interruption_modes_json(val: &Value) -> (String, Vec<AiInterruptionModePolicy>) {
    let mut modes = Vec::new();
    match val.get("ai_interruption_modes") {
        Some(Value::Array(arr)) => {
            for item in arr {
                if let Ok(mut policy) = serde_json::from_value::<AiInterruptionModePolicy>(item.clone()) {
                    policy.id = policy.id.trim().to_string();
                    if !policy.id.is_empty() {
                        if policy.label.trim().is_empty() {
                            policy.label = policy.id.clone();
                        }
                        modes.push(policy);
                    }
                }
            }
        }
        Some(Value::Object(map)) => {
            for (k, item) in map {
                let mut cloned = item.clone();
                if let Some(obj) = cloned.as_object_mut() {
                    obj.entry("id".to_string()).or_insert_with(|| Value::String(k.clone()));
                }
                if let Ok(mut policy) = serde_json::from_value::<AiInterruptionModePolicy>(cloned) {
                    policy.id = policy.id.trim().to_string();
                    if !policy.id.is_empty() {
                        if policy.label.trim().is_empty() {
                            policy.label = policy.id.clone();
                        }
                        modes.push(policy);
                    }
                }
            }
        }
        _ => {}
    }
    if modes.is_empty() {
        modes = default_ai_interruption_modes();
    }
    let default_id = val
        .get("default_ai_interruption_mode")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && modes.iter().any(|m| m.id == *s))
        .map(String::from)
        .unwrap_or_else(|| modes[0].id.clone());
    (default_id, modes)
}

/// Resolve an open-DATA AI interruption mode by ID, falling back to `default_ai_interruption_mode`.
pub fn resolve_ai_interruption_mode(
    discovery_roots: &[PathBuf],
    requested_id: Option<&str>,
) -> AiInterruptionModePolicy {
    let (default_id, modes) = load_ai_interruption_modes(discovery_roots);
    if let Some(req) = requested_id.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(found) = modes.iter().find(|m| m.id == req) {
            return found.clone();
        }
    }
    modes
        .iter()
        .find(|m| m.id == default_id)
        .or_else(|| modes.first())
        .cloned()
        .unwrap_or_default()
}

/// Open-DATA self-correction & side-effect classification rules from `turn-routing.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpeculativeCorrectionConfig {
    #[serde(default = "default_correction_phrases")]
    pub correction_phrases: Vec<String>,
    #[serde(default = "default_target_override_phrases")]
    pub target_override_phrases: Vec<String>,
    #[serde(default = "default_min_actionable_words")]
    pub min_actionable_words: usize,
    #[serde(default = "default_irreversible_keywords")]
    pub irreversible_keywords: Vec<String>,
    #[serde(default = "default_confirm_held_keywords")]
    pub confirm_held_keywords: Vec<String>,
    #[serde(default = "default_reversible_keywords")]
    pub reversible_keywords: Vec<String>,
    #[serde(default = "default_readonly_keywords")]
    pub readonly_keywords: Vec<String>,
}

fn default_correction_phrases() -> Vec<String> {
    [
        "wait", "no", "nope", "actually", "instead", "not that", "not the",
        "scratch that", "cancel that", "oops", "i meant", "go back", "undo",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_target_override_phrases() -> Vec<String> {
    ["second one", "third one", "fourth one", "other one", "different one"]
        .into_iter()
        .map(String::from)
        .collect()
}

fn default_min_actionable_words() -> usize {
    2
}

fn default_irreversible_keywords() -> Vec<String> {
    [
        "delete", "remove", "rm ", "send ", "email", "pay", "purchase", "buy",
        "transfer", "git push", "force push", "drop table", "submit", "publish",
        "format", "wipe", "destroy",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_confirm_held_keywords() -> Vec<String> {
    ["click", "press", "open", "launch", "type ", "fill", "save", "write", "edit", "rename"]
        .into_iter()
        .map(String::from)
        .collect()
}

fn default_reversible_keywords() -> Vec<String> {
    ["highlight", "circle", "arrow", "box", "draw", "scroll", "focus", "zoom", "preview", "point"]
        .into_iter()
        .map(String::from)
        .collect()
}

fn default_readonly_keywords() -> Vec<String> {
    ["check", "search", "find", "read", "look", "show", "list", "status", "what", "where", "how"]
        .into_iter()
        .map(String::from)
        .collect()
}

impl Default for SpeculativeCorrectionConfig {
    fn default() -> Self {
        Self {
            correction_phrases: default_correction_phrases(),
            target_override_phrases: default_target_override_phrases(),
            min_actionable_words: default_min_actionable_words(),
            irreversible_keywords: default_irreversible_keywords(),
            confirm_held_keywords: default_confirm_held_keywords(),
            reversible_keywords: default_reversible_keywords(),
            readonly_keywords: default_readonly_keywords(),
        }
    }
}

impl SpeculativeCorrectionConfig {
    pub fn all_correction_triggers(&self) -> Vec<String> {
        let mut all = self.correction_phrases.clone();
        all.extend(self.target_override_phrases.iter().cloned());
        all
    }
}

/// Open-DATA conservative `stay_quiet` guard policy loaded from `turn-routing.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StayQuietPolicy {
    #[serde(default = "default_min_engaged_words")]
    pub min_engaged_words: usize,
    #[serde(default = "default_max_backchannel_words")]
    pub max_backchannel_words: usize,
    #[serde(default = "default_potion_audience_min_confidence")]
    pub potion_audience_min_confidence: f32,
    #[serde(default = "default_backchannel_phrases")]
    pub backchannel_phrases: Vec<String>,
    #[serde(default = "default_direct_engagement_cues")]
    pub direct_engagement_cues: Vec<String>,
    /// Stay quiet while the person talks to viewers, a camera or themselves ("Livestream & camera quiet mode").
    #[serde(default = "default_quiet_for_viewers")]
    pub quiet_for_viewers: bool,
}

fn default_quiet_for_viewers() -> bool {
    true
}

fn default_min_engaged_words() -> usize {
    5
}
fn default_max_backchannel_words() -> usize {
    3
}
fn default_potion_audience_min_confidence() -> f32 {
    0.96
}
fn default_backchannel_phrases() -> Vec<String> {
    [
        "mm", "mmm", "mhm", "mm-hmm", "mm hmm", "uh", "uhh", "uh-huh", "uh huh", "um", "umm",
        "hmm", "hm", "yeah", "yep", "yup", "okay", "ok", "cool", "gotcha", "nice", "right",
        "sure", "ah", "oh",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}
fn default_direct_engagement_cues() -> Vec<String> {
    [
        "is there", "what ", "what's", "whats ", "why ", "how ", "can you", "could you",
        "will you", "would you", "tell me", "check ", "show ", "open ", "fix ", "run ",
        "hey ", "coordinator", "xdive", "status", "update", "problem", "problems", "issue",
        "issues", "bug", "bugs", "broken", "wrong", "incorrect", "not working",
        "doesn't work", "isn't working", "jumping", "streaming", "birthday", "help",
        "please", "listen", "look at", "i think", "there's a", "there are", "you're",
        "you are", "your ",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

impl Default for StayQuietPolicy {
    fn default() -> Self {
        Self {
            min_engaged_words: default_min_engaged_words(),
            max_backchannel_words: default_max_backchannel_words(),
            potion_audience_min_confidence: default_potion_audience_min_confidence(),
            backchannel_phrases: default_backchannel_phrases(),
            direct_engagement_cues: default_direct_engagement_cues(),
            quiet_for_viewers: default_quiet_for_viewers(),
        }
    }
}

impl StayQuietPolicy {
    pub fn is_backchannel(&self, text: &str) -> bool {
        let trimmed = text.trim();
        if trimmed.is_empty() || trimmed.contains('?') {
            return false;
        }
        let words: Vec<String> = trimmed
            .split_whitespace()
            .map(|w| {
                w.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'' && c != '-')
                    .to_lowercase()
            })
            .filter(|w| !w.is_empty())
            .collect();
        if words.is_empty() || words.len() > self.max_backchannel_words {
            return false;
        }
        let normalized = words.join(" ");
        self.backchannel_phrases
            .iter()
            .any(|p| p.eq_ignore_ascii_case(&normalized))
    }

    pub fn has_direct_engagement_cue(&self, lower: &str) -> bool {
        self.direct_engagement_cues
            .iter()
            .any(|kw| lower.starts_with(kw.as_str()) || lower.contains(kw.as_str()))
    }
}

/// Open-DATA voice exit command policy loaded from `turn-routing.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EndCallPolicy {
    #[serde(default = "default_end_call_phrases")]
    pub phrases: Vec<String>,
    #[serde(default = "default_end_call_ack_text")]
    pub ack_text: String,
}

fn default_end_call_phrases() -> Vec<String> {
    [
        "end the call",
        "end call",
        "hang up",
        "leave the call",
        "disconnect voice",
        "close the call",
        "bye for now",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_end_call_ack_text() -> String {
    "Call ended. Tap Live whenever you want me back.".to_string()
}

impl Default for EndCallPolicy {
    fn default() -> Self {
        Self {
            phrases: default_end_call_phrases(),
            ack_text: default_end_call_ack_text(),
        }
    }
}

pub(crate) fn normalize_command_phrase(text: &str) -> String {
    text.trim()
        .to_lowercase()
        .replace('\u{2019}', "'")
        .replace(
            |c: char| !c.is_alphanumeric() && c != '\'' && c != ' ',
            " ",
        )
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnReleaseProfile {
    pub profile_id: String,
    pub coalesce_grace_ms: u64,
    pub vad_min_hangover_ms: u64,
    pub incomplete_hold_ms: u64,
    pub fast_tier_policy: String,
    #[serde(default = "default_early_pause_ticks")]
    pub early_pause_ticks_ms: Vec<u64>,
    #[serde(default = "default_silence_floor")]
    pub turn_release_silence_floor_ms: u64,
    #[serde(default = "default_turn_hangover")]
    pub turn_release_hangover_ms: u64,
    #[serde(default = "default_clause_st_threshold")]
    pub clause_smart_turn_threshold: f32,
    #[serde(default = "default_release_st_threshold")]
    pub turn_release_smart_turn_threshold: f32,
    #[serde(default)]
    pub speculative_correction: SpeculativeCorrectionConfig,
    #[serde(default)]
    pub ai_interruption_mode: AiInterruptionModePolicy,
    #[serde(default)]
    pub stay_quiet_policy: StayQuietPolicy,
    #[serde(default)]
    pub end_call_policy: EndCallPolicy,
}

fn default_early_pause_ticks() -> Vec<u64> {
    DEFAULT_EARLY_PAUSE_TICKS_MS.to_vec()
}
fn default_silence_floor() -> u64 {
    DEFAULT_SILENCE_FLOOR_MS
}
fn default_turn_hangover() -> u64 {
    DEFAULT_HANGOVER_MS
}
fn default_clause_st_threshold() -> f32 {
    DEFAULT_CLAUSE_SMART_TURN_THRESHOLD
}
fn default_release_st_threshold() -> f32 {
    DEFAULT_TURN_RELEASE_SMART_TURN_THRESHOLD
}

impl Default for TurnReleaseProfile {
    fn default() -> Self {
        Self {
            profile_id: "snappy".to_string(),
            coalesce_grace_ms: 0,
            vad_min_hangover_ms: DEFAULT_HANGOVER_MS,
            incomplete_hold_ms: 1600,
            fast_tier_policy: "ack_and_deliver".to_string(),
            early_pause_ticks_ms: default_early_pause_ticks(),
            turn_release_silence_floor_ms: default_silence_floor(),
            turn_release_hangover_ms: default_turn_hangover(),
            clause_smart_turn_threshold: default_clause_st_threshold(),
            turn_release_smart_turn_threshold: default_release_st_threshold(),
            speculative_correction: SpeculativeCorrectionConfig::default(),
            ai_interruption_mode: AiInterruptionModePolicy::default(),
            stay_quiet_policy: StayQuietPolicy::default(),
            end_call_policy: EndCallPolicy::default(),
        }
    }
}

/// Whether a text ends the way a sentence does, in any script. Quotes and brackets that close after the sign don't count.
pub fn ends_a_sentence(text: &str) -> bool {
    let said = text.trim_end_matches(|c: char| c.is_whitespace() || "\"')]}\u{bb}\u{ab}\u{2019}\u{2018}\u{201d}\u{201c}\u{203a}\u{2039}」』）】》〉".contains(c));
    !said.ends_with("..") && said.ends_with(['.', '!', '?', '。', '！', '？', '؟', '۔', '।'])
}

/// Whether a text ends with a question, in any script.
pub fn asks(text: &str) -> bool {
    ends_a_sentence(text) && text.trim_end_matches(|c: char| !matches!(c, '.' | '!' | '?' | '。' | '！' | '？' | '؟' | '۔' | '।')).ends_with(['?', '？', '؟'])
}

impl TurnReleaseProfile {
    /// What a pause means. `written_end`: whether the recognizer wrote the end of a sentence, `None` if it never writes any.
    pub fn judge_pause(&self, sentence_prob: f32, written_end: Option<bool>) -> PauseVerdict {
        let sounds_over = sentence_prob >= self.clause_smart_turn_threshold;
        let second = written_end.unwrap_or(sentence_prob >= self.turn_release_smart_turn_threshold);
        match (sounds_over, second) {
            (true, true) => PauseVerdict::Over,
            (false, false) => PauseVerdict::GoesOn,
            _ => PauseVerdict::Unsure,
        }
    }

    /// Whether somebody ends the call: the whole sentence is one of the phrases of `end_call_policy` in `turn-routing.json`.
    /// Only xdive's name, "please" or a filler like "okay" may stand around it, so "leave the call open" ends nothing.
    pub fn is_end_call_command(&self, text: &str) -> bool {
        let said = format!(" {} ", normalize_command_phrase(text));
        self.end_call_policy.phrases.iter().any(|phrase| {
            let phrase = normalize_command_phrase(phrase);
            !phrase.is_empty()
                && said.split_once(&format!(" {phrase} ")).is_some_and(|(before, after)| {
                    before.split(' ').chain(after.split(' ')).all(|word| {
                        matches!(word, "" | "hey" | "xdive" | "please") || self.stay_quiet_policy.is_backchannel(word)
                    })
                })
        })
    }

    /// Classify an early-pause clause candidate for the dual-clock `ClauseBoundaryFsm`.
    /// `unfinished`: the recognizer writes full stops and wrote none here, so nothing is done with it yet.
    pub fn evaluate_clause_completeness(&self, text: &str, unfinished: bool) -> ClauseCompleteness {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return ClauseCompleteness::IncompleteHold {
                reason: "empty_clause".to_string(),
            };
        }
        let lower = trimmed.to_lowercase();

        for phrase in self.speculative_correction.all_correction_triggers() {
            if contains_phrase(&lower, &phrase) {
                return ClauseCompleteness::SelfCorrection {
                    matched_phrase: phrase,
                };
            }
        }

        if unfinished {
            return ClauseCompleteness::IncompleteHold {
                reason: "no_sentence_end".to_string(),
            };
        }

        let words: Vec<String> = trimmed
            .split_whitespace()
            .map(|w| {
                w.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'')
                    .to_lowercase()
            })
            .filter(|w| !w.is_empty())
            .collect();

        let padded = format!(" {lower} ");
        let matches_any = |kws: &[String]| -> bool {
            kws.iter().any(|k| {
                let kl = k.to_lowercase();
                if kl.contains(' ') {
                    padded.contains(&kl)
                } else {
                    words.iter().any(|w| w == &kl)
                }
            })
        };

        if words.len() < self.speculative_correction.min_actionable_words {
            return ClauseCompleteness::PrefetchOnly {
                reason: "below_min_actionable_words".to_string(),
            };
        }

        if matches_any(&self.speculative_correction.irreversible_keywords) {
            return ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::IrreversibleMutation,
            };
        }
        if matches_any(&self.speculative_correction.confirm_held_keywords) {
            return ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ConfirmHeldMutation,
            };
        }
        if matches_any(&self.speculative_correction.reversible_keywords) {
            return ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReversibleUiDraft,
            };
        }
        if matches_any(&self.speculative_correction.readonly_keywords) {
            return ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReadonlyPrefetch,
            };
        }
        ClauseCompleteness::PrefetchOnly {
            reason: "no_action_keyword_matched".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PotionClassification {
    pub label: String,
    pub confidence: f32,
    pub margin: f32,
    pub probs: HashMap<String, f32>,
    pub latency_us: u64,
    pub model_ref: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnDecision {
    pub text: String,
    pub action: String, // answer_now | ack_and_deliver | real_work | interrupt_stop | mute_mic | end_call | stay_quiet
    pub ack_mode: String,
    pub fast_spoke: bool,
    pub wake_actors: bool,
    pub cancel_speech: bool,
    pub coalesce_grace_ms: u64,
    pub profile: String,
    pub potion: Option<PotionClassification>,
    pub router_result: Option<Value>,
    pub router_us: u64,
    pub target_actors: Vec<String>,
}

impl TurnDecision {
    /// Structured read-receipt reason emitted on `coordinator:silent_ack` when `action == "stay_quiet"`.
    pub fn silent_ack_reason(&self) -> String {
        if let Some(ref p) = self.potion {
            if !p.label.trim().is_empty() {
                return p.label.clone();
            }
        }
        let trimmed = self.text.trim();
        if trimmed.is_empty() {
            return "empty_utterance".to_string();
        }
        let f = extract_turn_features(trimmed);
        if f[4] >= 1.0 {
            "livestream_audience".to_string()
        } else if f[5] >= 1.0 {
            "camera_monologue".to_string()
        } else {
            "not_addressed".to_string()
        }
    }
}

struct SafetensorsEmbeddings {
    _mmap: Mmap,
    data_offset: usize,
    is_f16: bool,
    rows: usize,
    dim: usize,
    vocab: HashMap<String, usize>,
    unk_id: usize,
}

impl SafetensorsEmbeddings {
    fn load(snapshot_dir: &Path) -> Result<Self, String> {
        let tok_path = snapshot_dir.join("tokenizer.json");
        let tok_raw = fs::read_to_string(&tok_path)
            .map_err(|e| format!("read potion tokenizer {}: {e}", tok_path.display()))?;
        let tok_val: Value =
            serde_json::from_str(&tok_raw).map_err(|e| format!("parse potion tokenizer: {e}"))?;
        let vocab_obj = tok_val
            .get("model")
            .and_then(|m| m.get("vocab"))
            .and_then(|v| v.as_object())
            .ok_or_else(|| "potion tokenizer.json missing model.vocab".to_string())?;
        let mut vocab = HashMap::with_capacity(vocab_obj.len());
        for (k, v) in vocab_obj {
            if let Some(id) = v.as_u64() {
                vocab.insert(k.clone(), id as usize);
            }
        }
        let unk_id = *vocab.get("[UNK]").unwrap_or(&100);

        let st_path = snapshot_dir.join("model.safetensors");
        let file = File::open(&st_path)
            .map_err(|e| format!("open potion safetensors {}: {e}", st_path.display()))?;
        let mmap = unsafe { Mmap::map(&file) }
            .map_err(|e| format!("mmap potion safetensors: {e}"))?;
        if mmap.len() < 8 {
            return Err("potion safetensors truncated".to_string());
        }
        let hdr_len = u64::from_le_bytes(mmap[0..8].try_into().unwrap()) as usize;
        if 8 + hdr_len > mmap.len() {
            return Err("potion safetensors header exceeds file length".to_string());
        }
        let hdr_str = std::str::from_utf8(&mmap[8..8 + hdr_len])
            .map_err(|e| format!("potion safetensors header utf8: {e}"))?;
        let hdr: Value =
            serde_json::from_str(hdr_str).map_err(|e| format!("potion safetensors header json: {e}"))?;
        let emb = hdr
            .get("embeddings")
            .ok_or_else(|| "potion safetensors missing embeddings tensor".to_string())?;
        let dtype = emb.get("dtype").and_then(|v| v.as_str()).unwrap_or("F32");
        let is_f16 = dtype.eq_ignore_ascii_case("F16");
        let shape = emb
            .get("shape")
            .and_then(|v| v.as_array())
            .ok_or_else(|| "potion safetensors missing shape".to_string())?;
        if shape.len() != 2 {
            return Err(format!("unexpected potion embeddings shape: {shape:?}"));
        }
        let rows = shape[0].as_u64().unwrap_or(0) as usize;
        let dim = shape[1].as_u64().unwrap_or(0) as usize;
        let offsets = emb
            .get("data_offsets")
            .and_then(|v| v.as_array())
            .ok_or_else(|| "potion safetensors missing data_offsets".to_string())?;
        let start = offsets.first().and_then(|v| v.as_u64()).unwrap_or(0) as usize;
        let data_offset = 8 + hdr_len + start;

        Ok(Self {
            _mmap: mmap,
            data_offset,
            is_f16,
            rows,
            dim,
            vocab,
            unk_id,
        })
    }

    fn tokenize(&self, text: &str) -> Vec<usize> {
        let lower = text.to_lowercase();
        let mut basic_tokens = Vec::new();
        let mut cur = String::new();
        for ch in lower.chars() {
            if ch.is_ascii_alphanumeric() {
                cur.push(ch);
            } else {
                if !cur.is_empty() {
                    basic_tokens.push(std::mem::take(&mut cur));
                }
                if !ch.is_whitespace() && !ch.is_alphanumeric() && ch != '_' {
                    basic_tokens.push(ch.to_string());
                }
            }
        }
        if !cur.is_empty() {
            basic_tokens.push(cur);
        }

        let mut ids = Vec::with_capacity(basic_tokens.len() * 2);
        let mut sub_buf = String::new();
        for tok in basic_tokens {
            if let Some(&id) = self.vocab.get(&tok) {
                ids.push(id);
                continue;
            }
            let bytes = tok.as_bytes();
            let mut start = 0usize;
            let mut sub_ids = Vec::new();
            let mut bad = false;
            while start < bytes.len() {
                let mut end = bytes.len();
                let mut found = None;
                while start < end {
                    if let Ok(slice) = std::str::from_utf8(&bytes[start..end]) {
                        let lookup = if start == 0 {
                            slice
                        } else {
                            sub_buf.clear();
                            sub_buf.push_str("##");
                            sub_buf.push_str(slice);
                            sub_buf.as_str()
                        };
                        if let Some(&vid) = self.vocab.get(lookup) {
                            found = Some(vid);
                            break;
                        }
                    }
                    end -= 1;
                }
                match found {
                    Some(vid) => {
                        sub_ids.push(vid);
                        start = end;
                    }
                    None => {
                        bad = true;
                        break;
                    }
                }
            }
            if bad {
                ids.push(self.unk_id);
            } else {
                ids.extend(sub_ids);
            }
        }
        ids
    }

    fn row_into(&self, row_id: usize, dst: &mut [f32]) {
        if row_id >= self.rows {
            dst.fill(0.0);
            return;
        }
        let elem_bytes = if self.is_f16 { 2 } else { 4 };
        let byte_start = self.data_offset + row_id * self.dim * elem_bytes;
        let byte_end = byte_start + self.dim * elem_bytes;
        if byte_end > self._mmap.len() {
            dst.fill(0.0);
            return;
        }
        let slice = &self._mmap[byte_start..byte_end];
        if self.is_f16 {
            for i in 0..self.dim {
                let bits = u16::from_le_bytes([slice[2 * i], slice[2 * i + 1]]);
                dst[i] = f16_to_f32(bits);
            }
        } else {
            for i in 0..self.dim {
                dst[i] = f32::from_le_bytes([
                    slice[4 * i],
                    slice[4 * i + 1],
                    slice[4 * i + 2],
                    slice[4 * i + 3],
                ]);
            }
        }
    }

    /// Encode text into `[mean_l2(dim), prefix6_l2(dim)]` matching `_ZeroDepPotion32M.encode_mean_prefix`.
    fn encode_mean_prefix(&self, text: &str) -> Vec<f32> {
        let ids = self.tokenize(text);
        let mut out = vec![0.0_f32; self.dim * 2];
        if ids.is_empty() {
            return out;
        }
        let mut row = vec![0.0_f32; self.dim];
        let mut mean = vec![0.0_f32; self.dim];
        let mut pref = vec![0.0_f32; self.dim];
        let pref_n = ids.len().min(6);

        for (idx, &id) in ids.iter().enumerate() {
            self.row_into(id, &mut row);
            for j in 0..self.dim {
                mean[j] += row[j];
                if idx < pref_n {
                    pref[j] += row[j];
                }
            }
        }

        let inv_n = 1.0 / (ids.len() as f32);
        let inv_p = 1.0 / (pref_n as f32);
        for j in 0..self.dim {
            mean[j] *= inv_n;
            pref[j] *= inv_p;
        }

        l2_normalize_in_place(&mut mean);
        l2_normalize_in_place(&mut pref);
        out[..self.dim].copy_from_slice(&mean);
        out[self.dim..].copy_from_slice(&pref);
        out
    }
}

#[inline]
fn l2_normalize_in_place(v: &mut [f32]) {
    let norm = v.iter().map(|&x| (x as f64) * (x as f64)).sum::<f64>().sqrt() as f32;
    if norm > 1e-8 {
        let inv = 1.0 / norm;
        for x in v.iter_mut() {
            *x *= inv;
        }
    }
}

/// IEEE 754 binary16 -> binary32 conversion (zero extra crate dependency).
#[inline]
fn f16_to_f32(bits: u16) -> f32 {
    let sign = ((bits & 0x8000) as u32) << 16;
    let exp = ((bits >> 10) & 0x1F) as u32;
    let frac = (bits & 0x03FF) as u32;
    if exp == 0 {
        if frac == 0 {
            return f32::from_bits(sign);
        }
        let mut e = -14i32;
        let mut f = frac;
        while (f & 0x0400) == 0 {
            f <<= 1;
            e -= 1;
        }
        f &= 0x03FF;
        let out_exp = ((e + 127) as u32) << 23;
        return f32::from_bits(sign | out_exp | (f << 13));
    }
    if exp == 31 {
        return f32::from_bits(sign | 0x7F80_0000 | (frac << 13));
    }
    let out_exp = (exp + (127 - 15)) << 23;
    f32::from_bits(sign | out_exp | (frac << 13))
}

#[derive(Debug, Deserialize)]
struct PotionMeta {
    classes: Vec<String>,
    scaler_mean: Vec<f32>,
    scaler_scale: Vec<f32>,
}

pub struct PotionTurnClassifier {
    session: Mutex<Session>,
    meta: PotionMeta,
    embeddings: SafetensorsEmbeddings,
    pub onnx_path: PathBuf,
}

impl PotionTurnClassifier {
    pub fn discover_and_load(discovery_roots: &[PathBuf]) -> Option<Self> {
        let (onnx_path, meta_path) = find_potion_onnx_files(discovery_roots)?;
        let snapshot_dir = find_potion_snapshot()?;
        let meta_raw = fs::read_to_string(&meta_path).ok()?;
        let meta: PotionMeta = serde_json::from_str(&meta_raw).ok()?;
        let embeddings = SafetensorsEmbeddings::load(&snapshot_dir).ok()?;
        let session = Session::builder()
            .ok()?
            .with_intra_threads(1)
            .ok()?
            .commit_from_file(&onnx_path)
            .ok()?;
        Some(Self {
            session: Mutex::new(session),
            meta,
            embeddings,
            onnx_path,
        })
    }

    pub fn classify(&self, text: &str) -> Result<PotionClassification, String> {
        let t0 = Instant::now();
        let emb = self.embeddings.encode_mean_prefix(text);
        let raw_struct = extract_turn_features(text);
        let mut feats = Vec::with_capacity(emb.len() + raw_struct.len());
        feats.extend_from_slice(&emb);
        for i in 0..raw_struct.len() {
            let mean = self.meta.scaler_mean.get(i).copied().unwrap_or(0.0);
            let scale = self.meta.scaler_scale.get(i).copied().unwrap_or(1.0);
            let denom = if scale == 0.0 { 1.0 } else { scale };
            feats.push((raw_struct[i] - mean) / denom);
        }
        let dim = feats.len();
        let tensor = Tensor::<f32>::from_array(([1usize, dim], feats))
            .map_err(|e| format!("potion tensor: {e}"))?;

        let logits: Vec<f32> = {
            let mut sess = self
                .session
                .lock()
                .map_err(|_| "potion session lock poisoned".to_string())?;
            let in_name = sess
                .inputs
                .first()
                .map(|i| i.name.clone())
                .unwrap_or_else(|| "features".to_string());
            let outputs = sess
                .run(ort::inputs! { in_name.as_str() => tensor })
                .map_err(|e| format!("potion run: {e}"))?;
            let (_, slice) = outputs[0]
                .try_extract_tensor::<f32>()
                .map_err(|e| format!("potion output extract: {e}"))?;
            slice.to_vec()
        };

        if logits.is_empty() {
            return Err("potion returned empty logits".to_string());
        }
        let max_l = logits.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        let exps: Vec<f32> = logits.iter().map(|&l| (l - max_l).exp()).collect();
        let sum_e: f32 = exps.iter().sum::<f32>().max(1e-12);
        let probs_vec: Vec<f32> = exps.iter().map(|&e| e / sum_e).collect();

        let mut order: Vec<usize> = (0..probs_vec.len()).collect();
        order.sort_by(|&a, &b| probs_vec[b].partial_cmp(&probs_vec[a]).unwrap_or(std::cmp::Ordering::Equal));
        let top1 = order[0];
        let top2 = *order.get(1).unwrap_or(&top1);

        let mut probs = HashMap::new();
        for (i, cls) in self.meta.classes.iter().enumerate() {
            if let Some(&p) = probs_vec.get(i) {
                probs.insert(cls.clone(), p);
            }
        }
        let label = self
            .meta
            .classes
            .get(top1)
            .cloned()
            .unwrap_or_else(|| "addressed_to_agent".to_string());

        Ok(PotionClassification {
            label,
            confidence: probs_vec[top1],
            margin: probs_vec[top1] - probs_vec[top2],
            probs,
            latency_us: t0.elapsed().as_micros() as u64,
            model_ref: "onnx:potion32m_pure_turn".to_string(),
        })
    }
}

/// Exact 16 structural features matching `sub1ms_classifiers.py::extract_turn_features`.
pub fn extract_turn_features(text: &str) -> [f32; 16] {
    let t = text.trim();
    let lower = t.to_lowercase();
    let words: Vec<String> = split_words(&lower);
    let n_words = words.len().max(1) as f32;

    let wake_start = if starts_with_wake(&lower) { 1.0 } else { 0.0 };
    let wake_any = if contains_word(&words, "xdive") || contains_word(&words, "assistant") {
        1.0
    } else {
        0.0
    };
    let wake_mid = if wake_any > 0.5 && wake_start < 0.5 { 1.0 } else { 0.0 };
    let imp_start = if starts_with_imperative(&lower) { 1.0 } else { 0.0 };
    let aud_cnt = count_phrase_matches(&lower, &words, AUDIENCE_WORDS, AUDIENCE_PHRASES);
    let mono_cnt = count_phrase_matches(&lower, &words, MONOLOGUE_WORDS, MONOLOGUE_PHRASES);
    let int_hard = count_phrase_matches(&lower, &words, INTERRUPT_WORDS, INTERRUPT_PHRASES);
    let stop_imp = if is_stop_imperative(&lower) { 1.0 } else { 0.0 };
    let excl = t.chars().filter(|&c| c == '!').count() as f32;
    let qmark = t.chars().filter(|&c| c == '?').count() as f32;
    let ellipsis = if t.contains("...") { 1.0 } else { 0.0 };
    let has_you = words.iter().filter(|w| *w == "you" || *w == "your").count() as f32 / n_words;
    let has_i_me = words
        .iter()
        .filter(|w| matches!(w.as_str(), "i" | "i'm" | "my" | "myself"))
        .count() as f32
        / n_words;
    let has_can_you = if lower.contains("can you") || lower.contains("could you") {
        1.0
    } else {
        0.0
    };
    let narrative_stop = if lower.contains("to stop")
        || lower.contains("said stop")
        || contains_word(&words, "stopped")
        || contains_word(&words, "stopping")
    {
        1.0
    } else {
        0.0
    };
    let log_words = (n_words + 1.0).ln();

    [
        wake_start,
        wake_any,
        wake_mid,
        imp_start,
        aud_cnt,
        mono_cnt,
        int_hard,
        stop_imp,
        excl,
        qmark,
        ellipsis,
        has_you,
        has_i_me,
        has_can_you,
        narrative_stop,
        log_words,
    ]
}

const AUDIENCE_WORDS: &[&str] = &[
    "chat", "guys", "everybody", "everyone", "viewers", "folks", "stream", "livestream",
    "comments", "subscribe", "superchat", "twitch", "youtube", "watching", "shoutout",
    "audience", "replay",
];
const AUDIENCE_PHRASES: &[&str] = &[
    "like button", "watch closely", "drop a", "welcome back", "welcome in", "pinned link",
];
const MONOLOGUE_WORDS: &[&str] = &["hmm", "uh", "rehearse", "honestly"];
const MONOLOGUE_PHRASES: &[&str] = &[
    "take one", "take two", "take three", "let me think", "to myself", "rolling camera",
    "b-roll", "broll", "a-roll", "aroll", "i wonder", "i thought", "i used to",
    "man i", "good grief", "my coffee", "my notebook", "redo that", "one more time",
    "talking straight to camera", "wait a second", "wait a minute",
];
const INTERRUPT_WORDS: &[&str] = &["abort", "halt", "freeze"];
const INTERRUPT_PHRASES: &[&str] = &[
    "barge in", "shut it down", "shut up", "kill that", "kill the", "cut it off", "back off",
    "don't click", "do not click", "don't send", "do not send", "don't run", "do not run",
    "don't touch", "don't push", "don't submit", "do not submit", "don't confirm",
    "don't overwrite", "don't publish", "don't archive", "don't close",
];
const IMPERATIVE_VERBS: &[&str] = &[
    "open", "close", "scroll", "click", "switch", "pull up", "check", "search", "find",
    "type", "paste", "copy", "run", "mute", "zoom", "minimize", "maximize", "move",
    "navigate", "read", "summarize", "grab", "set", "draft", "go back", "look at",
    "pause", "play", "take a screenshot",
    "draw", "circle", "arrow", "box", "highlight", "drag", "clear", "erase", "sketch", "point",
];

fn split_words(lower: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in lower.chars() {
        if ch.is_ascii_alphanumeric() || ch == '\'' {
            cur.push(ch);
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn contains_word(words: &[String], target: &str) -> bool {
    words.iter().any(|w| w == target)
}

fn starts_with_wake(lower: &str) -> bool {
    let stripped = lower
        .trim_start()
        .strip_prefix("hey ")
        .or_else(|| lower.trim_start().strip_prefix("yo "))
        .or_else(|| lower.trim_start().strip_prefix("okay "))
        .or_else(|| lower.trim_start().strip_prefix("ok "))
        .unwrap_or(lower.trim_start())
        .trim_start();
    stripped.starts_with("xdive") || stripped.starts_with("assistant")
}

fn starts_with_imperative(lower: &str) -> bool {
    let mut s = lower.trim_start();
    for prefix in ["hey xdive", "xdive", "can you", "could you", "please"] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest.trim_start_matches(|c: char| c.is_whitespace() || c == ',');
            break;
        }
    }
    IMPERATIVE_VERBS.iter().any(|v| {
        s.starts_with(v)
            && s[v.len()..]
                .chars()
                .next()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true)
    })
}

fn is_stop_imperative(lower: &str) -> bool {
    let mut s = lower.trim_start();
    for prefix in ["whoa", "wait", "hold on", "no", "hey", "xdive"] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest.trim_start_matches(|c: char| c.is_whitespace() || c == ',');
        }
    }
    for lead in ["stop", "cancel", "abort", "freeze", "halt", "quit", "hold it", "hold everything"] {
        if s.starts_with(lead)
            && s[lead.len()..]
                .chars()
                .next()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true)
        {
            return true;
        }
    }
    for phrase in [
        "cancel that",
        "cancel everything",
        "cancel the",
        "stop talking",
        "stop right now",
        "stop right there",
        "stop everything",
        "stop executing",
        "stop running",
        "stop clicking",
        "right now!",
        "immediately!",
    ] {
        if lower.contains(phrase) {
            return true;
        }
    }
    false
}

/// Deterministic spoken/typed mic-mute command detector (`"mute your mic"`, `"mute my mic"`,
/// `"stop listening"`, `"pause mic"`, etc.) so muting executes immediately at the session layer
/// without ever calling an LLM or hanging in `"Thinking..."`.
pub fn is_mic_mute_command(text: &str) -> bool {
    let normalized: String = text
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '\'' || c.is_whitespace() { c } else { ' ' })
        .collect();
    let collapsed = normalized.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return false;
    }
    // Never hijack questions or narrative mentions about muting.
    for narrative in [
        "why did", "did you", "how do", "is my mic", "is the mic", "was muted",
        "said mute", "told me to mute", "if you mute", "when you mute",
    ] {
        if collapsed.contains(narrative) {
            return false;
        }
    }
    let mut s = collapsed.as_str();
    loop {
        let before = s;
        for prefix in [
            "hey xdive ", "ok xdive ", "okay xdive ", "yo xdive ",
            "hey assistant ", "hey coordinator ", "hey ", "okay ", "ok ",
            "xdive ", "assistant ", "coordinator ",
            "please ", "can you ", "could you ", "would you ", "go ahead and ", "just ",
        ] {
            if let Some(rest) = s.strip_prefix(prefix) {
                s = rest.trim_start();
            }
        }
        if s == before {
            break;
        }
    }
    loop {
        let before = s;
        for suffix in [
            " please",
            " for now",
            " for a second",
            " for a moment",
            " right now",
            " now",
        ] {
            if let Some(rest) = s.strip_suffix(suffix) {
                s = rest.trim_end();
            }
        }
        if s == before {
            break;
        }
    }
    matches!(
        s,
        "mute"
            | "mute mic"
            | "mute the mic"
            | "mute my mic"
            | "mute your mic"
            | "mute yourself"
            | "mute microphone"
            | "mute the microphone"
            | "mute my microphone"
            | "mute your microphone"
            | "turn off mic"
            | "turn off the mic"
            | "turn off my mic"
            | "turn off your mic"
            | "turn off microphone"
            | "turn off the microphone"
            | "turn off listening"
            | "pause mic"
            | "pause the mic"
            | "pause my mic"
            | "pause your mic"
            | "pause listening"
            | "stop listening"
            | "stop listening to me"
            | "go deaf"
            | "ears off"
    )
}

fn count_phrase_matches(lower: &str, words: &[String], single: &[&str], phrases: &[&str]) -> f32 {
    let mut count = 0usize;
    for w in words {
        if single.iter().any(|s| w == s) {
            count += 1;
        }
    }
    for p in phrases {
        if lower.contains(p) {
            count += 1;
        }
    }
    count as f32
}

/// Load the live voice TurnReleaseProfile honoring DATA values directly (no hardcoded `v.max(850)` clamp!).
pub fn load_turn_release_profile(discovery_roots: &[PathBuf], requested_profile: Option<&str>) -> TurnReleaseProfile {
    let mut profile = TurnReleaseProfile::default();
    let Some(path) = find_turn_routing_json(discovery_roots) else {
        return profile;
    };
    let Ok(raw) = fs::read_to_string(&path) else {
        return profile;
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return profile;
    };
    if let Some(ftp) = val.get("fast_tier_policy").and_then(|v| v.as_str()) {
        profile.fast_tier_policy = ftp.to_string();
    }
    let tr = val.get("turn_release");
    let chosen = requested_profile
        .filter(|s| !s.trim().is_empty())
        .or_else(|| tr.and_then(|t| t.get("default_profile")).and_then(|v| v.as_str()))
        .unwrap_or("snappy");
    profile.profile_id = chosen.to_string();
    if let Some(p) = tr.and_then(|t| t.get("profiles")).and_then(|m| m.get(chosen)) {
        if let Some(v) = p.get("coalesce_grace_ms").and_then(|x| x.as_u64()) {
            profile.coalesce_grace_ms = v;
        }
        if let Some(v) = p.get("incomplete_hold_ms").and_then(|x| x.as_u64()) {
            profile.incomplete_hold_ms = v;
        }
        if let Some(v) = p.get("vad_min_hangover_ms").and_then(|x| x.as_u64()) {
            profile.vad_min_hangover_ms = v;
        }
        if let Some(arr) = p.get("early_pause_ticks_ms").and_then(|x| x.as_array()) {
            let ticks: Vec<u64> = arr.iter().filter_map(|x| x.as_u64()).collect();
            if !ticks.is_empty() {
                profile.early_pause_ticks_ms = ticks;
            }
        }
        if let Some(v) = p.get("turn_release_silence_floor_ms").and_then(|x| x.as_u64()) {
            profile.turn_release_silence_floor_ms = v;
        }
        if let Some(v) = p.get("turn_release_hangover_ms").and_then(|x| x.as_u64()) {
            profile.turn_release_hangover_ms = v;
        } else {
            profile.turn_release_hangover_ms = profile.vad_min_hangover_ms;
        }
        if let Some(v) = p.get("clause_smart_turn_threshold").and_then(|x| x.as_f64()) {
            profile.clause_smart_turn_threshold = v as f32;
        }
        if let Some(v) = p.get("turn_release_smart_turn_threshold").and_then(|x| x.as_f64()) {
            profile.turn_release_smart_turn_threshold = v as f32;
        }
    }
    if let Some(sc) = val.get("speculative_correction") {
        let parse_str_list = |key: &str| -> Option<Vec<String>> {
            sc.get(key).and_then(|v| v.as_array()).map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.to_lowercase()))
                    .collect()
            })
        };
        if let Some(list) = parse_str_list("correction_phrases") {
            if !list.is_empty() {
                profile.speculative_correction.correction_phrases = list;
            }
        }
        if let Some(list) = parse_str_list("target_override_phrases") {
            if !list.is_empty() {
                profile.speculative_correction.target_override_phrases = list;
            }
        }
        if let Some(min_w) = sc.get("min_actionable_words").and_then(|x| x.as_u64()) {
            profile.speculative_correction.min_actionable_words = min_w as usize;
        }
        if let Some(kw) = sc.get("clause_side_effect_keywords") {
            let parse_kw = |k: &str| -> Option<Vec<String>> {
                kw.get(k).and_then(|v| v.as_array()).map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_lowercase()))
                        .collect()
                })
            };
            if let Some(v) = parse_kw("irreversible_mutation") {
                if !v.is_empty() {
                    profile.speculative_correction.irreversible_keywords = v;
                }
            }
            if let Some(v) = parse_kw("confirm_held_mutation") {
                if !v.is_empty() {
                    profile.speculative_correction.confirm_held_keywords = v;
                }
            }
            if let Some(v) = parse_kw("reversible_ui_draft") {
                if !v.is_empty() {
                    profile.speculative_correction.reversible_keywords = v;
                }
            }
            if let Some(v) = parse_kw("readonly_prefetch") {
                if !v.is_empty() {
                    profile.speculative_correction.readonly_keywords = v;
                }
            }
        }
    }
    if let Some(sq) = val.get("stay_quiet_policy") {
        if let Some(v) = sq.get("min_engaged_words").and_then(|x| x.as_u64()) {
            profile.stay_quiet_policy.min_engaged_words = v as usize;
        }
        if let Some(v) = sq.get("max_backchannel_words").and_then(|x| x.as_u64()) {
            profile.stay_quiet_policy.max_backchannel_words = v as usize;
        }
        if let Some(v) = sq.get("potion_audience_min_confidence").and_then(|x| x.as_f64()) {
            profile.stay_quiet_policy.potion_audience_min_confidence = v as f32;
        }
        if let Some(arr) = sq.get("backchannel_phrases").and_then(|v| v.as_array()) {
            let list: Vec<String> = arr
                .iter()
                .filter_map(|x| x.as_str().map(|s| s.trim().to_lowercase()))
                .filter(|s| !s.is_empty())
                .collect();
            if !list.is_empty() {
                profile.stay_quiet_policy.backchannel_phrases = list;
            }
        }
        if let Some(arr) = sq.get("direct_engagement_cues").and_then(|v| v.as_array()) {
            let list: Vec<String> = arr
                .iter()
                .filter_map(|x| x.as_str().map(|s| s.to_lowercase()))
                .filter(|s| !s.is_empty())
                .collect();
            if !list.is_empty() {
                profile.stay_quiet_policy.direct_engagement_cues = list;
            }
        }
    }
    if let Some(ec) = val.get("end_call_policy") {
        if let Some(arr) = ec.get("phrases").and_then(|v| v.as_array()) {
            let list: Vec<String> = arr
                .iter()
                .filter_map(|x| x.as_str().map(|s| s.trim().to_lowercase()))
                .filter(|s| !s.is_empty())
                .collect();
            if !list.is_empty() {
                profile.end_call_policy.phrases = list;
            }
        }
        if let Some(ack) = ec
            .get("ack_text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            profile.end_call_policy.ack_text = ack.to_string();
        }
    }
    let (default_mode_id, modes) = parse_ai_interruption_modes_json(&val);
    if let Some(policy) = modes
        .iter()
        .find(|m| m.id == default_mode_id)
        .or_else(|| modes.first())
    {
        profile.ai_interruption_mode = policy.clone();
    }
    profile
}

/// Evaluate a spoken or typed turn through `potion32m_pure_turn.onnx` + `libturn_router.dylib`
/// under the active `snappy` (`coalesce_grace_ms: 0`, `ack_and_deliver`) profile.
pub fn route_voice_turn(
    state: &DaemonState,
    potion: Option<&PotionTurnClassifier>,
    profile: &TurnReleaseProfile,
    text: &str,
) -> TurnDecision {
    route_what_was_said_to(state, potion, profile, text, &state.targeted_actor_ids_snapshot())
}

/// The same, when the person had chosen these AIs while they said it.
pub fn route_what_was_said_to(
    state: &DaemonState,
    potion: Option<&PotionTurnClassifier>,
    profile: &TurnReleaseProfile,
    text: &str,
    chosen: &[String],
) -> TurnDecision {
    let t0 = Instant::now();
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return TurnDecision {
            text: String::new(),
            action: "stay_quiet".to_string(),
            ack_mode: "silent_ack".to_string(),
            fast_spoke: false,
            wake_actors: false,
            cancel_speech: false,
            coalesce_grace_ms: profile.coalesce_grace_ms,
            profile: profile.profile_id.clone(),
            potion: None,
            router_result: None,
            router_us: t0.elapsed().as_micros() as u64,
            target_actors: Vec::new(),
        };
    }

    let potion_res = potion.and_then(|p| p.classify(trimmed).ok());

    // Build active actors list for libturn_router.dylib addressing
    let actors_val = state.list_actors(None);
    let listeners = actors_val
        .get("actors")
        .cloned()
        .unwrap_or_else(|| Value::Array(Vec::new()));

    let router_req = json!({
        "text": trimmed,
        "fast_tier_policy": profile.fast_tier_policy,
        "listeners": listeners,
    });
    let router_res = state.route_turn(&router_req).ok();

    let named: Vec<String> = router_res
        .as_ref()
        .filter(|r| r["kind"] != "broadcast") // everybody is nobody in particular
        .and_then(|r| {
            r.get("targets")
                .or_else(|| r.get("addressed"))
                .and_then(|v| v.as_array())
        })
        .map(|arr| {
            arr.iter()
                .filter_map(|v| {
                    v.as_str()
                        .map(String::from)
                        .or_else(|| v.get("id").and_then(|x| x.as_str()).map(String::from))
                        .or_else(|| v.get("name").and_then(|x| x.as_str()).map(String::from))
                })
                .collect()
        })
        .unwrap_or_default();
    let target_actors = who_is_meant(actors_val["actors"].as_array().map_or(&[][..], Vec::as_slice), chosen, &named);

    // Evaluate final action combining mic-mute intent + backchannel guard + Potion ONNX classifier
    // + libturn_router + fast_tier_policy. Real sentences/feedback/questions (>= min_engaged_words
    // or containing direct engagement cues) MUST NEVER falsely drop into stay_quiet!
    let lower = trimmed.to_lowercase();
    let words = split_words(&lower);
    let feats = extract_turn_features(trimmed);
    let has_wake = feats[1] > 0.5;
    let has_imp = feats[3] > 0.5;
    let aud_cnt = feats[4];
    let mono_cnt = feats[5];
    let sq = &profile.stay_quiet_policy;

    let is_end_call = profile.is_end_call_command(trimmed);
    let is_mic_mute = !is_end_call && is_mic_mute_command(&lower);
    let is_interrupt = !is_end_call
        && !is_mic_mute
        && (potion_res
            .as_ref()
            .map(|p| p.label == "interrupt_stop" && p.confidence >= 0.55)
            .unwrap_or(false)
            || is_stop_imperative(&lower));

    let is_short_backchannel = !has_wake
        && !has_imp
        && !is_end_call
        && !is_mic_mute
        && !is_interrupt
        && target_actors.is_empty()
        && sq.is_backchannel(trimmed);

    let has_direct_cue =
        trimmed.contains('?') || has_wake || has_imp || sq.has_direct_engagement_cue(&lower);
    let is_engaged_sentence = has_direct_cue
        || (words.len() >= sq.min_engaged_words && aud_cnt < 2.0);
    let is_clear_livestream_audience =
        sq.quiet_for_viewers && !has_direct_cue && target_actors.is_empty() && aud_cnt >= 2.0;

    let (action, ack_mode, fast_spoke, wake_actors, cancel_speech) = if is_end_call {
        (
            "end_call".to_string(),
            "voice_end_call".to_string(),
            false,
            false,
            false,
        )
    } else if is_mic_mute {
        (
            "mute_mic".to_string(),
            "mic_muted".to_string(),
            false,
            false,
            false,
        )
    } else if is_interrupt {
        // It stops the voice, and whom it was said to gets it too. Unless it can only have been about the voice: they said stop, one had
        // just spoken, and none of them is at work. What only sounds like a stop is never kept from anybody.
        let only_the_voice = is_stop_imperative(&lower) && words.len() <= sq.max_backchannel_words && state.tts_echo().has_recent_spoken() && !state.is_one_at_work(&target_actors);
        (
            "interrupt_stop".to_string(),
            "silent_ack".to_string(),
            false,
            !target_actors.is_empty() && !only_the_voice,
            true,
        )
    } else if is_short_backchannel || is_clear_livestream_audience {
        (
            "stay_quiet".to_string(),
            "silent_ack".to_string(),
            false,
            false,
            false,
        )
    } else if let Some(ref p) = potion_res {
        let potion_says_stay_quiet = match p.label.as_str() {
            "livestream_audience" => {
                p.confidence >= sq.potion_audience_min_confidence
                    && !is_engaged_sentence
                    && aud_cnt >= 1.0
            }
            "camera_monologue" => {
                p.confidence >= sq.potion_audience_min_confidence
                    && !is_engaged_sentence
                    && words.len() < sq.min_engaged_words
            }
            _ => false,
        };
        if sq.quiet_for_viewers && potion_says_stay_quiet && target_actors.is_empty() {
            (
                "stay_quiet".to_string(),
                "silent_ack".to_string(),
                false,
                false,
                false,
            )
        } else {
            classify_addressed_turn(&profile.fast_tier_policy, &router_res, trimmed, !target_actors.is_empty())
        }
    } else if sq.quiet_for_viewers
        && !is_engaged_sentence
        && target_actors.is_empty()
        && mono_cnt >= 1.0
        && words.len() < sq.min_engaged_words
    {
        (
            "stay_quiet".to_string(),
            "silent_ack".to_string(),
            false,
            false,
            false,
        )
    } else {
        classify_addressed_turn(&profile.fast_tier_policy, &router_res, trimmed, !target_actors.is_empty())
    };

    TurnDecision {
        text: trimmed.to_string(),
        action,
        ack_mode,
        fast_spoke,
        wake_actors,
        cancel_speech,
        coalesce_grace_ms: profile.coalesce_grace_ms,
        profile: profile.profile_id.clone(),
        potion: potion_res,
        router_result: router_res,
        router_us: t0.elapsed().as_micros() as u64,
        target_actors,
    }
}

/// Whom a line is for: whom the person had chosen, and of several those they name in it. A name that isn't among them is only talked about,
/// unless none of those they chose is here.
fn who_is_meant(rows: &[Value], chosen: &[String], named: &[String]) -> Vec<String> {
    let id_of = |who: &String| crate::chats::who_is(rows, who).and_then(|row| row["id"].as_str()).unwrap_or(who).to_string();
    let chosen: Vec<String> = chosen.iter().map(id_of).collect();
    let named: Vec<String> = named.iter().map(id_of).filter(|who| !crate::hub_ops::is_somebody(&chosen) || chosen.contains(who)).collect();
    if named.is_empty() { chosen } else { named }
}

fn classify_addressed_turn(
    fast_tier_policy: &str,
    router_res: &Option<Value>,
    text: &str,
    has_targets: bool,
) -> (String, String, bool, bool, bool) {
    let kind = router_res
        .as_ref()
        .and_then(|r| {
            r.get("kind")
                .or_else(|| r.get("intent"))
                .or_else(|| r.get("route"))
                .and_then(|v| v.as_str())
        })
        .unwrap_or("");
    let is_work = has_targets
        || matches!(kind, "real_work" | "work" | "delegate" | "command" | "act")
        || looks_like_work_request(text);

    if fast_tier_policy == "silent_ack" {
        return (
            if is_work { "real_work" } else { "answer_now" }.to_string(),
            "silent_ack".to_string(),
            false,
            is_work,
            false,
        );
    }

    if is_work {
        (
            "ack_and_deliver".to_string(),
            "ack_and_deliver".to_string(),
            true,
            true,
            false,
        )
    } else {
        (
            "answer_now".to_string(),
            "answer_now".to_string(),
            true,
            false,
            false,
        )
    }
}

fn looks_like_work_request(text: &str) -> bool {
    let lower = text.to_lowercase();
    let work_verbs = [
        "build ", "fix ", "refactor ", "deploy ", "create ", "write ", "implement ",
        "commit ", "push ", "search ", "run ", "open ", "click ", "scroll ", "test ",
        "check the ", "check my ", "debug ", "audit ",
    ];
    work_verbs.iter().any(|v| lower.contains(v))
}

fn find_turn_routing_json(roots: &[PathBuf]) -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_TURN_ROUTING_JSON") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    for root in roots {
        for rel in [
            "tools/talk-to-my-ais-by-voice/read-data/turn-routing.json",
            "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/turn-routing.json",
        ] {
            let p = root.join(rel);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

fn find_potion_onnx_files(roots: &[PathBuf]) -> Option<(PathBuf, PathBuf)> {
    if let Ok(env_p) = std::env::var("XDIVE_POTION_TURN_ONNX") {
        let onnx = PathBuf::from(env_p.trim());
        let meta = onnx.with_extension("meta.json");
        if onnx.is_file() && meta.is_file() {
            return Some((onnx, meta));
        }
    }
    for root in roots {
        for rel in [
            "tools/talk-to-my-ais-by-voice/read-data/models",
            "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/models",
        ] {
            let dir = root.join(rel);
            let onnx = dir.join("potion32m_pure_turn.onnx");
            let meta = dir.join("potion32m_pure_turn.meta.json");
            if onnx.is_file() && meta.is_file() {
                return Some((onnx, meta));
            }
        }
    }
    None
}

fn find_potion_snapshot() -> Option<PathBuf> {
    if let Ok(env_d) = std::env::var("XDIVE_POTION_SNAPSHOT_DIR") {
        let p = PathBuf::from(env_d.trim());
        if p.join("model.safetensors").is_file() && p.join("tokenizer.json").is_file() {
            return Some(p);
        }
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    let snaps = home
        .join(".cache")
        .join("huggingface")
        .join("hub")
        .join("models--minishlab--potion-retrieval-32M")
        .join("snapshots");
    let rd = fs::read_dir(snaps).ok()?;
    let mut dirs: Vec<PathBuf> = rd
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.join("model.safetensors").is_file() && p.join("tokenizer.json").is_file())
        .collect();
    dirs.sort();
    dirs.pop()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn turn_features_detect_wake_stop_and_audience() {
        let f_wake = extract_turn_features("Hey xdive open Safari please?");
        assert_eq!(f_wake[0], 1.0); // wake_start
        assert_eq!(f_wake[3], 1.0); // imp_start
        assert_eq!(f_wake[9], 1.0); // qmark

        let f_stop = extract_turn_features("Stop right now! Don't click that!");
        assert!(f_stop[6] >= 1.0); // int_hard
        assert_eq!(f_stop[7], 1.0); // stop_imp

        let f_aud = extract_turn_features("Welcome back chat, drop a like everybody!");
        assert!(f_aud[4] >= 2.0); // aud_cnt
    }

    #[test]
    fn f16_decode_exact_common_values() {
        assert_eq!(f16_to_f32(0x3C00), 1.0);
        assert_eq!(f16_to_f32(0xBC00), -1.0);
        assert_eq!(f16_to_f32(0x0000), 0.0);
        assert_eq!(f16_to_f32(0x4000), 2.0);
    }

    #[test]
    fn mic_mute_command_matches_spoken_variants_and_rejects_narratives() {
        for cmd in [
            "Mute your mic",
            "mute my mic.",
            "Hey xdive, mute your mic please!",
            "Can you stop listening for now?",
            "pause listening",
            "turn off the mic",
        ] {
            assert!(is_mic_mute_command(cmd), "expected mute command match for {cmd:?}");
        }
        for non_cmd in [
            "Why did you mute my mic?",
            "He told me to mute the mic yesterday",
            "Is my mic muted right now?",
            "Open Safari and check the build",
        ] {
            assert!(!is_mic_mute_command(non_cmd), "expected non-match for {non_cmd:?}");
        }
    }

    #[test]
    fn a_sentence_ends_with_its_sign_in_every_script() {
        for over in ["What?\"", "Ja.", "نعم؟", "好。", "ہاں۔", "हाँ।", "Stop!", "(So it is.)", "„Komm.“ ", "« Oui. »", "走！」", "Really?!"] {
            assert!(ends_a_sentence(over), "{over:?} is over");
        }
        for open in ["and,", "so…", "so...", "to", "", "\"", "three things:"] {
            assert!(!ends_a_sentence(open), "{open:?} goes on");
        }
    }

    #[test]
    fn a_question_is_known_by_its_sign_in_any_script() {
        assert!(["Is it done?", "“Really?”", "真的吗？", "حقا؟"].into_iter().all(asks));
        assert!(!["It is done.", "Is it? Yes.", "and then", "", "What if…"].into_iter().any(asks));
    }

    #[test]
    fn the_sound_and_the_full_stop_decide_together() {
        let profile = TurnReleaseProfile::default();
        for (prob, written, verdict) in [
            (0.6, Some(true), PauseVerdict::Over),
            (0.6, Some(false), PauseVerdict::Unsure),
            (0.4, Some(true), PauseVerdict::Unsure),
            (0.4, Some(false), PauseVerdict::GoesOn),
            // A recognizer that writes no signs leaves it to the sound alone.
            (0.72, None, PauseVerdict::Over),
            (0.6, None, PauseVerdict::Unsure),
            (0.4, None, PauseVerdict::GoesOn),
        ] {
            assert_eq!(profile.judge_pause(prob, written), verdict, "{prob} {written:?}");
        }
    }

    #[test]
    fn load_turn_release_profile_respects_data_without_850ms_clamp_and_classifies_clauses() {
        let tmp_dir = std::env::temp_dir().join(format!("xdive_turn_prof_test_{}", std::process::id()));
        let read_data = tmp_dir.join("tools/talk-to-my-ais-by-voice/read-data");
        let _ = fs::create_dir_all(&read_data);
        let cfg = r#"{
          "fast_tier_policy": "ack_and_deliver",
          "turn_release": {
            "default_profile": "snappy",
            "profiles": {
              "snappy": {
                "coalesce_grace_ms": 0,
                "vad_min_hangover_ms": 280,
                "early_pause_ticks_ms": [200, 350, 500, 700],
                "turn_release_silence_floor_ms": 600,
                "turn_release_hangover_ms": 950,
                "clause_smart_turn_threshold": 0.50,
                "turn_release_smart_turn_threshold": 0.72
              }
            }
          }
        }"#;
        fs::write(read_data.join("turn-routing.json"), cfg).unwrap();

        let prof = load_turn_release_profile(&[tmp_dir.clone()], Some("snappy"));
        let _ = fs::remove_dir_all(&tmp_dir);

        // Hardcoded v.max(850) clamp MUST be gone!
        assert_eq!(prof.vad_min_hangover_ms, 280);
        assert_eq!(prof.early_pause_ticks_ms, vec![200, 350, 500, 700]);
        assert_eq!(prof.turn_release_silence_floor_ms, 600);
        assert_eq!(prof.turn_release_hangover_ms, 950);

        // Clause completeness classification
        assert!(matches!(
            prof.evaluate_clause_completeness("open Safari and", true),
            ClauseCompleteness::IncompleteHold { .. }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("highlight the button,", true),
            ClauseCompleteness::IncompleteHold { .. }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("wait no click the second one", true),
            ClauseCompleteness::SelfCorrection { .. }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("delete the project folder", false),
            ClauseCompleteness::ActionableClause { side_effect_class: SideEffectClass::IrreversibleMutation }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("open Safari", false),
            ClauseCompleteness::ActionableClause { side_effect_class: SideEffectClass::ConfirmHeldMutation }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("highlight the first button", false),
            ClauseCompleteness::ActionableClause { side_effect_class: SideEffectClass::ReversibleUiDraft }
        ));
        assert!(matches!(
            prof.evaluate_clause_completeness("check the localhost tab", false),
            ClauseCompleteness::ActionableClause { side_effect_class: SideEffectClass::ReadonlyPrefetch }
        ));
    }

    #[test]
    fn open_data_custom_ai_interruption_mode_loads_without_enum_changes() {
        let tmp_dir = std::env::temp_dir().join(format!("xdive_ai_int_mode_{}", std::process::id()));
        let read_data = tmp_dir.join("tools/talk-to-my-ais-by-voice/read-data");
        let _ = fs::create_dir_all(&read_data);
        let cfg = r#"{
          "default_ai_interruption_mode": "coach_strict",
          "ai_interruption_modes": [
            {
              "id": "polite",
              "label": "Polite",
              "description": "Wait.",
              "allow_mid_sentence_interjection": false,
              "min_pause_ms": 0,
              "max_interjection_words": 0,
              "trigger_kinds": []
            },
            {
              "id": "coach_strict",
              "label": "Coach Strict",
              "description": "Interrupt fast to correct technique.",
              "allow_mid_sentence_interjection": true,
              "min_pause_ms": 180,
              "max_interjection_words": 7,
              "trigger_kinds": ["form_error", "safety_alert"]
            }
          ]
        }"#;
        fs::write(read_data.join("turn-routing.json"), cfg).unwrap();

        let (def_id, modes) = load_ai_interruption_modes(&[tmp_dir.clone()]);
        let resolved = resolve_ai_interruption_mode(&[tmp_dir.clone()], Some("coach_strict"));
        let _ = fs::remove_dir_all(&tmp_dir);

        assert_eq!(def_id, "coach_strict");
        assert_eq!(modes.len(), 2);
        assert_eq!(resolved.id, "coach_strict");
        assert!(resolved.allow_mid_sentence_interjection);
        assert_eq!(resolved.min_pause_ms, 180);
        assert_eq!(resolved.max_interjection_words, 7);
        assert_eq!(resolved.trigger_kinds, vec!["form_error", "safety_alert"]);
    }

    #[test]
    fn multi_word_feedback_never_false_triggers_stay_quiet_while_backchannels_do() {
        let state = DaemonState::new(crate::state::DaemonConfig::default());
        let profile = TurnReleaseProfile::default();

        for real_turn in [
            "So there's a few problems. One, its writing is incorrect and it's jumping around.",
            "Okay, what's your birthday?",
            "Honestly I think the chat text isn't streaming right when I speak to you.",
            "The reply showed up above my question in the chat window.",
        ] {
            let dec = route_voice_turn(&state, None, &profile, real_turn);
            assert_ne!(
                dec.action, "stay_quiet",
                "real user utterance must NEVER stay_quiet: {real_turn:?} -> {dec:?}"
            );
        }

        for filler in ["mm", "uh huh", "yeah", "okay", "cool", "hmm"] {
            let dec = route_voice_turn(&state, None, &profile, filler);
            assert_eq!(
                dec.action, "stay_quiet",
                "short filler/backchannel should stay_quiet: {filler:?} -> {dec:?}"
            );
        }

        let aud = route_voice_turn(
            &state,
            None,
            &profile,
            "Welcome back chat, drop a like everybody watching the livestream",
        );
        assert_eq!(aud.action, "stay_quiet");

        // Settings > Voice > "Livestream & camera quiet mode" turned off.
        let mut answering = profile.clone();
        answering.stay_quiet_policy.quiet_for_viewers = false;
        let aud = route_voice_turn(
            &state,
            None,
            &answering,
            "Welcome back chat, drop a like everybody watching the livestream",
        );
        assert_ne!(aud.action, "stay_quiet");
        assert_eq!(route_voice_turn(&state, None, &answering, "uh huh").action, "stay_quiet");
    }

    #[test]
    fn whom_they_chose_gets_it_and_of_several_those_they_name() {
        let rows = [json!({ "id": "bot-one", "name": "One" }), json!({ "id": "bot-two", "name": "Two" }), json!({ "id": "bot-three", "name": "Three" })];
        let meant = |chosen: &[&str], named: &[&str]| {
            let ids = |who: &[&str]| who.iter().map(|who| who.to_string()).collect::<Vec<_>>();
            who_is_meant(&rows, &ids(chosen), &ids(named)).join(" ")
        };
        assert_eq!(meant(&["bot-one"], &[]), "bot-one");
        assert_eq!(meant(&["bot-one"], &["bot-two"]), "bot-one", "Two is only talked about");
        assert_eq!(meant(&["bot-one", "bot-two"], &["Two", "bot-three"]), "bot-two");
        assert_eq!(meant(&["bot-one", "bot-two"], &["bot-three"]), "bot-one bot-two");
        assert_eq!(meant(&[], &["Three"]), "bot-three");
        assert_eq!(meant(&[], &[]), "");
        assert_eq!((meant(&["nobody"], &[]).as_str(), meant(&["nobody"], &["Three"]).as_str()), ("nobody", "bot-three"), "a group nobody is in");
    }

    #[test]
    fn whoever_is_spoken_to_gets_short_words_and_a_stop_too() {
        let state = DaemonState::new(crate::state::DaemonConfig::default());
        let profile = TurnReleaseProfile::default();
        let says = |text: &str| route_what_was_said_to(&state, None, &profile, text, &["bot-one".to_string()]);
        for short in ["Yeah.", "Okay.", "The YouTube comments under the livestream."] {
            let decision = says(short);
            assert_eq!((decision.action == "stay_quiet", decision.target_actors), (false, vec!["bot-one".to_string()]), "{short:?}");
        }
        let gets = |text: &str| {
            let decision = says(text);
            assert!(decision.cancel_speech, "{text:?} stops a voice");
            decision.wake_actors
        };
        assert!(gets("Stop.") && gets("Stop, that's the wrong file."));
        state.tts_echo().mark_tts_started("I looked at the file you gave me.", 4_000);
        assert!(!gets("Stop."), "nobody is at work, so it was about the voice");
        assert!(gets("Stop, that's the wrong file."));
        assert!(!route_voice_turn(&state, None, &profile, "Stop, that's the wrong file.").wake_actors, "it was said to nobody");
    }

    #[test]
    fn end_call_command_matches_short_exits_and_rejects_narratives_and_negations() {
        let profile = TurnReleaseProfile::default();
        for cmd in [
            "end the call",
            "End the call.",
            "hang up",
            "leave the call",
            "disconnect voice",
            "close the call",
            "bye for now",
            "Hey xdive, end the call!",
            "Okay, hang up please.",
        ] {
            assert!(
                profile.is_end_call_command(cmd),
                "expected end-call match for {cmd:?}"
            );
        }
        for non_cmd in [
            "yesterday I told him to end the call after the meeting",
            "he told me to end the call yesterday and then write a report",
            "don't hang up",
            "do not end the call",
            "why did you hang up",
            "leave the call open",
            "leave the call volume alone",
            "did she hang up on you",
            "hang up my coat please",
            "sign it bye for now",
            "do people still hang up phones",
            "Open Safari and check the build",
            "",
        ] {
            assert!(
                !profile.is_end_call_command(non_cmd),
                "expected non-match for {non_cmd:?}"
            );
        }

        let state = DaemonState::new(crate::state::DaemonConfig::default());
        let dec = route_voice_turn(&state, None, &profile, "end the call");
        assert_eq!(dec.action, "end_call");
        assert_eq!(dec.ack_mode, "voice_end_call");
        assert!(!dec.wake_actors);
    }

    #[test]
    fn custom_open_data_end_call_policy_works_without_rust_changes() {
        let tmp_dir =
            std::env::temp_dir().join(format!("xdive_end_call_policy_test_{}", std::process::id()));
        let read_data = tmp_dir.join("tools/talk-to-my-ais-by-voice/read-data");
        let _ = fs::create_dir_all(&read_data);
        let cfg = r#"{
          "end_call_policy": {
            "phrases": ["corte la llamada", "sayonara voice"],
            "ack_text": "Llamada finalizada."
          }
        }"#;
        fs::write(read_data.join("turn-routing.json"), cfg).unwrap();

        let prof = load_turn_release_profile(&[tmp_dir.clone()], None);
        let _ = fs::remove_dir_all(&tmp_dir);

        assert_eq!(prof.end_call_policy.ack_text, "Llamada finalizada.");
        assert!(prof.is_end_call_command("corte la llamada."));
        assert!(prof.is_end_call_command("sayonara voice"));
        assert!(!prof.is_end_call_command("hang up"));
        assert!(!prof.is_end_call_command("please sayonara voice right now thanks"));
    }
}
