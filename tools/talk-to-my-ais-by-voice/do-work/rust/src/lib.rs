//! Native Rust unified `TurnRouter` for `talk-to-my-ais-by-voice`.
//!
//! Replaces 5 competing Python routers (`fan_out`, `hearing`, `answer` early-return,
//! `live_actors` one-off, `session.start` fallback) with ONE pure, `<0.5 ms`,
//! DATA-driven set-algebra router resolving `T subseteq ActiveActors` (`0, 1, K, All`)
//! and keeping `AckMode` orthogonal to `DeliverySet` so fast-tier replies NEVER
//! silently cancel waking/delivering to connected actors.

pub mod barge_in_gate;
pub mod error;
pub mod hardware_button_router;
pub mod known_click;
pub mod live_desk;
pub mod memory_store;
pub mod placed_items;
pub mod policy;
pub mod realtime_visual;
pub mod ring;
pub mod stack_instructions;
pub mod sub1ms_classifiers;
pub mod talk_mode;
pub mod voice_desk_ffi;

use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

// ------------------------------------------------------------------ Open SignalEvent -> OperationSpec[] Triggers

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct OperationSpec {
    pub op: String,
    #[serde(default)]
    pub params: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
}

impl Default for OperationSpec {
    fn default() -> Self {
        Self {
            op: String::new(),
            params: Value::Object(serde_json::Map::new()),
            target: None,
        }
    }
}

impl<'de> Deserialize<'de> for OperationSpec {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum RawOp {
            Str(String),
            Obj {
                #[serde(alias = "action", alias = "kind", default)]
                op: String,
                #[serde(alias = "args", default = "default_empty_obj")]
                params: Value,
                #[serde(default)]
                target: Option<String>,
            },
        }
        match RawOp::deserialize(deserializer)? {
            RawOp::Str(s) => Ok(OperationSpec {
                op: s,
                params: default_empty_obj(),
                target: None,
            }),
            RawOp::Obj { op, params, target } => Ok(OperationSpec { op, params, target }),
        }
    }
}

fn default_empty_obj() -> Value {
    Value::Object(serde_json::Map::new())
}

fn default_signal_modality() -> String {
    "voice_phrase".to_string()
}

fn default_match_kind() -> String {
    "exact".to_string()
}

fn default_trigger_scope() -> String {
    "global".to_string()
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct TriggerBinding {
    pub id: String,
    #[serde(alias = "trigger_modality")]
    pub modality: String,
    pub modalities: Vec<String>,
    #[serde(alias = "match", alias = "match_type", alias = "matcher")]
    pub match_kind: String,
    #[serde(alias = "phrase", alias = "key", alias = "signal")]
    pub pattern: String,
    #[serde(alias = "phrases", alias = "keys")]
    pub patterns: Vec<String>,
    pub operations: Vec<OperationSpec>,
    pub scope: String,
    pub require_speaker_match: bool,
    pub min_confidence: Option<f64>,
    pub enabled: bool,
    pub priority: i32,
}

impl Default for TriggerBinding {
    fn default() -> Self {
        Self {
            id: String::new(),
            modality: default_signal_modality(),
            modalities: Vec::new(),
            match_kind: default_match_kind(),
            pattern: String::new(),
            patterns: Vec::new(),
            operations: Vec::new(),
            scope: default_trigger_scope(),
            require_speaker_match: false,
            min_confidence: None,
            enabled: true,
            priority: 0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct MatchedTrigger {
    pub id: String,
    pub operations: Vec<OperationSpec>,
    pub scope: String,
    pub modality: String,
    pub match_kind: String,
    pub matched_pattern: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct HandOutRule {
    pub prefix_pattern: String,
    pub delimiter: String,
}

impl Default for HandOutRule {
    fn default() -> Self {
        Self {
            prefix_pattern: r"^\s*hand\s+out\s*:\s*(.*)$".to_string(),
            delimiter: "|".to_string(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct FitRule {
    pub min_chars: usize,
    pub stop_words: Vec<String>,
}

impl Default for FitRule {
    fn default() -> Self {
        Self {
            min_chars: 4,
            stop_words: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct IntentPatterns {
    pub pixel_vision: Vec<String>,
    pub cursor_query: Vec<String>,
    pub cursor_pixel_action: Vec<String>,
    pub voice_checkin_max_words: usize,
    pub voice_checkin: Vec<String>,
    pub explicit_coords_query: Vec<String>,
    pub cursor_coords_reply: Vec<String>,
    pub blind_or_slop: Vec<String>,
}

impl Default for IntentPatterns {
    fn default() -> Self {
        Self {
            pixel_vision: Vec::new(),
            cursor_query: Vec::new(),
            cursor_pixel_action: Vec::new(),
            voice_checkin_max_words: 10,
            voice_checkin: Vec::new(),
            explicit_coords_query: Vec::new(),
            cursor_coords_reply: Vec::new(),
            blind_or_slop: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct TurnReleaseProfile {
    pub pause_budget_ms: u64,
    pub coalesce_grace_ms: u64,
    pub incomplete_hold_ms: u64,
    pub hesitation_bonus_ms: u64,
    pub joined_fragment_bonus_ms: u64,
    pub queued_chunk_hold_ms: u64,
    pub vad_min_hangover_ms: u64,
    pub vad_noise_escape_ms: u64,
    pub smart_turn_ask_floor_ms: u64,
    pub max_total_hold_ms: u64,
}

impl Default for TurnReleaseProfile {
    fn default() -> Self {
        Self {
            pause_budget_ms: 2400,
            coalesce_grace_ms: 1300,
            incomplete_hold_ms: 3200,
            hesitation_bonus_ms: 900,
            joined_fragment_bonus_ms: 700,
            queued_chunk_hold_ms: 250,
            vad_min_hangover_ms: 1350,
            vad_noise_escape_ms: 1650,
            smart_turn_ask_floor_ms: 450,
            max_total_hold_ms: 8500,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(default)]
pub struct TurnReleaseOverrides {
    pub pause_budget_ms: Option<u64>,
    pub coalesce_grace_ms: Option<u64>,
    pub incomplete_hold_ms: Option<u64>,
    pub hesitation_bonus_ms: Option<u64>,
    pub joined_fragment_bonus_ms: Option<u64>,
    pub queued_chunk_hold_ms: Option<u64>,
    pub vad_min_hangover_ms: Option<u64>,
    pub vad_noise_escape_ms: Option<u64>,
    pub smart_turn_ask_floor_ms: Option<u64>,
    pub max_total_hold_ms: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct TurnReleaseConfig {
    pub default_profile: String,
    pub surface_profiles: HashMap<String, String>,
    pub profiles: HashMap<String, TurnReleaseProfile>,
}

impl Default for TurnReleaseConfig {
    fn default() -> Self {
        Self {
            default_profile: "thoughtful".to_string(),
            surface_profiles: HashMap::new(),
            profiles: HashMap::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct ContinuationRule {
    pub hold_continuation_ms: u64,
    pub queued_chunk_hold_ms: u64,
    pub short_unterminated_max_words: usize,
    pub hesitation_words: Vec<String>,
    pub mid_clause_trailing_chars: Vec<String>,
    pub incomplete_trailing_words: Vec<String>,
}

impl Default for ContinuationRule {
    fn default() -> Self {
        Self {
            hold_continuation_ms: 2400,
            queued_chunk_hold_ms: 250,
            short_unterminated_max_words: 5,
            hesitation_words: vec![
                "um", "uh", "uhh", "umm", "er", "erm", "hmm", "hm", "ah", "ahh", "eh",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
            mid_clause_trailing_chars: vec![",", ";", ":", "-", "—", "–", "…"]
                .into_iter()
                .map(String::from)
                .collect(),
            incomplete_trailing_words: vec![
                "actually", "to", "and", "but", "or", "so", "because", "like", "that", "with",
                "for", "if", "when", "just", "gonna", "want", "um", "uh",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct RoutingConfig {
    pub default_scope: String,
    pub conversation_s: f64,
    pub fast_tier_policy: String,
    pub anonymous_mcp_default_policy: String,
    pub turn_release: TurnReleaseConfig,
    pub continuation: ContinuationRule,
    pub session_id_keys: Vec<String>,
    pub hand_out: HandOutRule,
    pub all_actor_patterns: Vec<String>,
    pub fit: FitRule,
    pub intent_patterns: IntentPatterns,
    pub trigger_bindings: Vec<TriggerBinding>,
}

impl Default for RoutingConfig {
    fn default() -> Self {
        Self {
            default_scope: "all_on_call".to_string(),
            conversation_s: 180.0,
            fast_tier_policy: "silent_on_agent_delivery".to_string(),
            anonymous_mcp_default_policy: "fallback_only".to_string(),
            turn_release: TurnReleaseConfig::default(),
            continuation: ContinuationRule::default(),
            session_id_keys: vec![
                "CLAUDE_CODE_SESSION_ID".to_string(),
                "T3CODE_THREAD_ID".to_string(),
                "CODEX_SESSION_ID".to_string(),
                "AGY_CONVERSATION_ID".to_string(),
            ],
            hand_out: HandOutRule::default(),
            all_actor_patterns: vec![
                r"\b(?:every|all)\b(?:\s+of)?(?:\s+the)?\s+(?:ai|ais|agent|agents|assistant|assistants|you|team)\b"
                    .to_string(),
                r"\b(?:everyone|everybody)\b".to_string(),
                r"^\s*(?:hey\s+|hi\s+|ok(?:ay)?\s+|to\s+)?all\s*[,:!]".to_string(),
            ],
            fit: FitRule::default(),
            intent_patterns: IntentPatterns::default(),
            trigger_bindings: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ActorEntry {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub client_id: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub session_key: Option<String>,
    #[serde(default)]
    pub is_anonymous_mcp: bool,
    #[serde(default = "default_transport")]
    pub transport: String,
    #[serde(default)]
    pub on_call: bool,
    #[serde(default)]
    pub waiting: bool,
    #[serde(default)]
    pub active: f64,
    #[serde(default)]
    pub working_on: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub has_route: bool,
    #[serde(default)]
    pub busy: bool,
    #[serde(default)]
    pub supports_steer: bool,
    #[serde(default)]
    pub harness_id: Option<String>,
}

fn default_transport() -> String {
    "socket".to_string()
}

#[derive(Debug, Clone, Deserialize)]
pub struct RouteRequest {
    pub text: String,
    #[serde(default = "default_true")]
    pub spoken: bool,
    #[serde(default)]
    pub addressed_only: bool,
    #[serde(default)]
    pub ui_selected_ids: Vec<String>,
    #[serde(default)]
    pub actors: Vec<ActorEntry>,
    #[serde(default)]
    pub conversation_actor_id: Option<String>,
    #[serde(default)]
    pub conversation_age_s: Option<f64>,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub live_vad: bool,
    #[serde(default)]
    pub has_queued_continuation: bool,
    #[serde(default)]
    pub is_sounding: bool,
    #[serde(default)]
    pub surface: Option<String>,
    #[serde(default)]
    pub turn_release_profile: Option<String>,
    #[serde(default)]
    pub turn_release_overrides: Option<TurnReleaseOverrides>,
    #[serde(default)]
    pub was_joined: bool,
    #[serde(default)]
    pub held_ms_so_far: u64,
    #[serde(default)]
    pub trigger_bindings: Vec<TriggerBinding>,
    #[serde(default = "default_signal_modality")]
    pub signal_modality: String,
    #[serde(default)]
    pub speaker_verified: bool,
    #[serde(default)]
    pub signal_confidence: Option<f64>,
    #[serde(default = "default_true")]
    pub use_config_triggers: bool,
    #[serde(default)]
    pub fast_tier_policy: Option<String>,
    #[serde(default)]
    pub config: RoutingConfig,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct IntentClassification {
    pub is_voice_checkin: bool,
    pub is_cursor_query: bool,
    pub needs_pixel_vision: bool,
    pub is_local_only_intent: bool,
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TargetDecision {
    pub id: String,
    pub name: String,
    pub transport: String,
    pub client_id: Option<String>,
    pub matched_by: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_key: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub busy: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dispatch_action: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RoutePlan {
    pub kind: String,
    pub ack_mode: String,
    pub targets: Vec<TargetDecision>,
    pub hand_out_tasks: Vec<String>,
    pub ambiguous_names: Vec<String>,
    pub fallback_to_planner: bool,
    pub hold_continuation: bool,
    pub hold_ms: u64,
    pub turn_release_profile: String,
    pub coalesce_grace_ms: u64,
    pub intent: IntentClassification,
    pub matched_triggers: Vec<MatchedTrigger>,
    pub signal_modality: String,
    pub reason: String,
    pub elapsed_us: u64,
}

pub type RouteDecision = RoutePlan;

static REGEX_CACHE: OnceLock<Mutex<HashMap<String, Option<Regex>>>> = OnceLock::new();

fn compile_ci(pattern: &str) -> Option<Regex> {
    let cache = REGEX_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(cached) = guard.get(pattern) {
            return cached.clone();
        }
    }
    let built = RegexBuilder::new(pattern)
        .case_insensitive(true)
        .dot_matches_new_line(true)
        .build()
        .ok();
    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 8192 {
            guard.clear();
        }
        guard.insert(pattern.to_string(), built.clone());
    }
    built
}

fn normalize_trigger_text(raw: &str) -> String {
    let trimmed = raw.trim().trim_matches(|c: char| {
        matches!(c, '.' | ',' | '!' | '?' | ';' | ':' | '"' | '\'' | '”' | '’')
    });
    let mut out = String::with_capacity(trimmed.len());
    let mut prev_ws = false;
    for ch in trimmed.chars() {
        if ch.is_whitespace() {
            if !prev_ws && !out.is_empty() {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_ws = false;
        }
    }
    while out.ends_with(' ') {
        out.pop();
    }
    out
}

fn binding_matches_modality(binding: &TriggerBinding, modality: &str) -> bool {
    let m = binding.modality.trim();
    if m == "*" || m.eq_ignore_ascii_case(modality) {
        return true;
    }
    for extra in &binding.modalities {
        let em = extra.trim();
        if em == "*" || em.eq_ignore_ascii_case(modality) {
            return true;
        }
    }
    false
}

fn pattern_matches(match_kind: &str, pattern: &str, raw_lc: &str, norm_lc: &str, raw_orig: &str) -> bool {
    let pat_trimmed = pattern.trim();
    if pat_trimmed.is_empty() {
        return false;
    }
    match match_kind.trim().to_ascii_lowercase().as_str() {
        "exact" => {
            if raw_lc == pat_trimmed.to_lowercase() {
                return true;
            }
            let pat_norm = normalize_trigger_text(pat_trimmed);
            !pat_norm.is_empty() && norm_lc == pat_norm
        }
        "prefix" => {
            let pat_norm = normalize_trigger_text(pat_trimmed);
            if pat_norm.is_empty() {
                return false;
            }
            if let Some(rest) = norm_lc.strip_prefix(pat_norm.as_str()) {
                let pat_ends_alnum = pat_norm
                    .chars()
                    .next_back()
                    .map(|c| c.is_alphanumeric())
                    .unwrap_or(false);
                if !pat_ends_alnum {
                    return true;
                }
                rest.is_empty()
                    || rest
                        .chars()
                        .next()
                        .map(|c| !c.is_alphanumeric())
                        .unwrap_or(true)
            } else {
                raw_lc.starts_with(&pat_trimmed.to_lowercase())
            }
        }
        "contains" => {
            let pat_norm = normalize_trigger_text(pat_trimmed);
            (!pat_norm.is_empty() && norm_lc.contains(pat_norm.as_str()))
                || raw_lc.contains(&pat_trimmed.to_lowercase())
        }
        "regex" => compile_ci(pat_trimmed)
            .map(|re| re.is_match(raw_orig))
            .unwrap_or(false),
        _ => {
            // Open fallback: treat unknown match_kind cleanly as exact match.
            let pat_norm = normalize_trigger_text(pat_trimmed);
            !pat_norm.is_empty() && norm_lc == pat_norm
        }
    }
}

/// Evaluate open `SignalEvent -> OperationSpec[]` trigger bindings in `<0.2 ms` across 1,000+ bindings.
pub fn match_trigger_bindings(req: &RouteRequest) -> Vec<MatchedTrigger> {
    let modality = {
        let m = req.signal_modality.trim();
        if m.is_empty() {
            "voice_phrase"
        } else {
            m
        }
    };
    let raw_orig = req.text.trim();
    if raw_orig.is_empty() {
        return Vec::new();
    }
    let raw_lc = raw_orig.to_lowercase();
    let norm_lc = normalize_trigger_text(raw_orig);

    let mut override_ids: HashSet<&str> = HashSet::new();
    if !req.trigger_bindings.is_empty() && req.use_config_triggers && !req.config.trigger_bindings.is_empty() {
        for b in &req.trigger_bindings {
            if !b.id.is_empty() {
                override_ids.insert(b.id.as_str());
            }
        }
    }

    let mut scored: Vec<(i32, usize, MatchedTrigger)> = Vec::new();
    let mut seq = 0usize;

    let mut eval_binding = |binding: &TriggerBinding| {
        seq += 1;
        if !binding.enabled {
            return;
        }
        if binding.require_speaker_match && !req.speaker_verified {
            return;
        }
        if let (Some(min_c), Some(sig_c)) = (binding.min_confidence, req.signal_confidence) {
            if sig_c < min_c {
                return;
            }
        }
        if !binding_matches_modality(binding, modality) {
            return;
        }
        let mk = if binding.match_kind.trim().is_empty() {
            "exact"
        } else {
            binding.match_kind.trim()
        };

        let mut hit_pattern: Option<&str> = None;
        if !binding.pattern.trim().is_empty()
            && pattern_matches(mk, &binding.pattern, &raw_lc, &norm_lc, raw_orig)
        {
            hit_pattern = Some(binding.pattern.as_str());
        } else {
            for pat in &binding.patterns {
                if !pat.trim().is_empty() && pattern_matches(mk, pat, &raw_lc, &norm_lc, raw_orig) {
                    hit_pattern = Some(pat.as_str());
                    break;
                }
            }
        }

        if let Some(matched_pat) = hit_pattern {
            scored.push((
                binding.priority,
                seq,
                MatchedTrigger {
                    id: binding.id.clone(),
                    operations: binding.operations.clone(),
                    scope: if binding.scope.trim().is_empty() {
                        "global".to_string()
                    } else {
                        binding.scope.clone()
                    },
                    modality: modality.to_string(),
                    match_kind: mk.to_ascii_lowercase(),
                    matched_pattern: matched_pat.to_string(),
                },
            ));
        }
    };

    for binding in &req.trigger_bindings {
        eval_binding(binding);
    }
    if req.use_config_triggers {
        for binding in &req.config.trigger_bindings {
            if !binding.id.is_empty() && override_ids.contains(binding.id.as_str()) {
                continue;
            }
            eval_binding(binding);
        }
    }

    if scored.len() > 1 {
        scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    }
    scored.into_iter().map(|(_, _, m)| m).collect()
}

fn any_matches(patterns: &[String], text: &str) -> bool {
    patterns
        .iter()
        .filter_map(|p| compile_ci(p))
        .any(|re| re.is_match(text))
}

/// Extract word tokens (`[^\W_]+` equivalent) in lowercase for whole-word name/fit matching.
fn word_tokens(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in s.chars() {
        if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                cur.push(lc);
            }
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// Whole-word, separator-insensitive match of `candidate` inside `text` (matching Python's
/// `name_pattern`: `voice-team` matches `voice team`, `Voice-Team`, `voiceteam`, `Zoë`, never inside a longer word).
pub fn find_name_match(candidate: &str, text: &str) -> Option<usize> {
    let words = word_tokens(candidate);
    if words.is_empty() {
        return None;
    }
    // Build unicode-safe word-boundary regex without lookaround (Rust `regex` is guaranteed O(n)).
    let joined = words
        .iter()
        .map(|w| regex::escape(w))
        .collect::<Vec<_>>()
        .join(r"[\s\-_]*");
    let re = compile_ci(&joined)?;
    for m in re.find_iter(text) {
        let before_ok = text[..m.start()]
            .chars()
            .next_back()
            .map(|c| !c.is_alphanumeric())
            .unwrap_or(true);
        let after_ok = text[m.end()..]
            .chars()
            .next()
            .map(|c| !c.is_alphanumeric())
            .unwrap_or(true);
        if before_ok && after_ok {
            return Some(m.start());
        }
    }
    None
}

pub fn classify_intent(text: &str, patterns: &IntentPatterns) -> IntentClassification {
    let cleaned = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if cleaned.is_empty() {
        return IntentClassification {
            is_voice_checkin: false,
            is_cursor_query: false,
            needs_pixel_vision: false,
            is_local_only_intent: false,
        };
    }
    let is_cursor_query = any_matches(&patterns.cursor_query, &cleaned)
        && !any_matches(&patterns.cursor_pixel_action, &cleaned);
    let needs_pixel_vision = !is_cursor_query && any_matches(&patterns.pixel_vision, &cleaned);
    let max_words = if patterns.voice_checkin_max_words == 0 {
        10
    } else {
        patterns.voice_checkin_max_words
    };
    let word_count = cleaned.split_whitespace().count();
    let is_voice_checkin = word_count <= max_words
        && !needs_pixel_vision
        && !is_cursor_query
        && any_matches(&patterns.voice_checkin, &cleaned);
    let is_local_only_intent = is_voice_checkin || is_cursor_query;
    IntentClassification {
        is_voice_checkin,
        is_cursor_query,
        needs_pixel_vision,
        is_local_only_intent,
    }
}

fn canonical_session_key(actor: &ActorEntry) -> Option<String> {
    if let Some(sk) = actor.session_key.as_deref() {
        let trimmed = sk.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_lowercase());
        }
    }
    if let Some(sid) = actor.session_id.as_deref() {
        let trimmed = sid.trim();
        if !trimmed.is_empty() {
            return Some(format!("session:{}", trimmed.to_lowercase()));
        }
    }
    None
}

fn to_target(actor: &ActorEntry, matched_by: &str) -> TargetDecision {
    let dispatch_action = if actor.busy {
        Some(if actor.supports_steer {
            "steer".to_string()
        } else {
            "spawn_or_coalesce".to_string()
        })
    } else {
        None
    };
    TargetDecision {
        id: actor.id.clone(),
        name: actor.name.clone(),
        transport: actor.transport.clone(),
        client_id: actor.client_id.clone(),
        matched_by: matched_by.to_string(),
        session_key: canonical_session_key(actor),
        busy: actor.busy,
        dispatch_action,
    }
}

/// Deduplicate delivery targets sharing the same underlying `session_key` (e.g. named `Neon`
/// and anonymous `mcp_<hex>` attached to the same T3 thread), keeping ONLY ONE target per
/// underlying session and strictly preferring named, non-anonymous actors over `mcp_<hex>`.
fn dedupe_targets_by_session(pairs: Vec<(&ActorEntry, TargetDecision)>) -> Vec<TargetDecision> {
    let mut order: Vec<String> = Vec::new();
    let mut best: HashMap<String, (u8, u8, u8, i64, TargetDecision)> = HashMap::new();

    for (actor, target) in pairs {
        let key = canonical_session_key(actor).unwrap_or_else(|| format!("id:{}", actor.id.to_lowercase()));
        let non_anon: u8 = if actor.is_anonymous_mcp { 0 } else { 1 };
        let explicit: u8 = match target.matched_by.as_str() {
            "addressed_name" | "ui_selected" => 2,
            "work_fit" | "conversation" => 1,
            _ => 0,
        };
        let waiting: u8 = if actor.waiting { 1 } else { 0 };
        let active_key: i64 = (actor.active * 1000.0) as i64;
        let rank = (non_anon, explicit, waiting, active_key);

        if let Some(existing) = best.get_mut(&key) {
            if rank > (existing.0, existing.1, existing.2, existing.3) {
                *existing = (rank.0, rank.1, rank.2, rank.3, target);
            }
        } else {
            order.push(key.clone());
            best.insert(key, (rank.0, rank.1, rank.2, rank.3, target));
        }
    }

    order
        .into_iter()
        .filter_map(|k| best.remove(&k).map(|entry| entry.4))
        .collect()
}

fn lookup_ci<'a, V>(map: &'a HashMap<String, V>, key: &str) -> Option<(&'a str, &'a V)> {
    let needle = key.trim();
    if needle.is_empty() {
        return None;
    }
    if let Some((k, v)) = map.get_key_value(needle) {
        return Some((k.as_str(), v));
    }
    map.iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(needle))
        .map(|(k, v)| (k.as_str(), v))
}

/// Resolve the active Turn-Release Policy profile from DATA (`turn_release.profiles` +
/// `turn_release.surface_profiles`), applying any explicit user/session overrides.
pub fn resolve_turn_release_profile(req: &RouteRequest) -> (String, TurnReleaseProfile) {
    let tr = &req.config.turn_release;
    let fallback_profile = || {
        let rule = &req.config.continuation;
        let hold = if rule.hold_continuation_ms == 0 {
            2400
        } else {
            rule.hold_continuation_ms
        };
        let queued = if rule.queued_chunk_hold_ms == 0 {
            250
        } else {
            rule.queued_chunk_hold_ms
        };
        TurnReleaseProfile {
            pause_budget_ms: hold,
            coalesce_grace_ms: 0,
            incomplete_hold_ms: hold,
            hesitation_bonus_ms: 750,
            joined_fragment_bonus_ms: 500,
            queued_chunk_hold_ms: queued,
            vad_min_hangover_ms: 1150,
            vad_noise_escape_ms: 1400,
            smart_turn_ask_floor_ms: 350,
            max_total_hold_ms: 8500,
        }
    };

    let (mut name, mut profile) = if let Some(explicit) = req.turn_release_profile.as_deref() {
        if let Some((k, p)) = lookup_ci(&tr.profiles, explicit) {
            (k.to_string(), p.clone())
        } else if let Some((_, mapped)) = lookup_ci(&tr.surface_profiles, explicit) {
            if let Some((k, p)) = lookup_ci(&tr.profiles, mapped) {
                (k.to_string(), p.clone())
            } else {
                (explicit.trim().to_string(), fallback_profile())
            }
        } else if let Some((k, p)) = lookup_ci(&tr.profiles, &tr.default_profile) {
            (k.to_string(), p.clone())
        } else {
            (tr.default_profile.clone(), fallback_profile())
        }
    } else if let Some(surface) = req.surface.as_deref() {
        if let Some((_, mapped)) = lookup_ci(&tr.surface_profiles, surface) {
            if let Some((k, p)) = lookup_ci(&tr.profiles, mapped) {
                (k.to_string(), p.clone())
            } else {
                (mapped.clone(), fallback_profile())
            }
        } else if let Some((k, p)) = lookup_ci(&tr.profiles, surface) {
            (k.to_string(), p.clone())
        } else if let Some((k, p)) = lookup_ci(&tr.profiles, &tr.default_profile) {
            (k.to_string(), p.clone())
        } else {
            (tr.default_profile.clone(), fallback_profile())
        }
    } else if let Some((k, p)) = lookup_ci(&tr.profiles, &tr.default_profile) {
        (k.to_string(), p.clone())
    } else {
        ("default".to_string(), fallback_profile())
    };

    if name.trim().is_empty() {
        name = "default".to_string();
    }

    if let Some(ov) = &req.turn_release_overrides {
        if let Some(v) = ov.pause_budget_ms {
            profile.pause_budget_ms = v;
        }
        if let Some(v) = ov.coalesce_grace_ms {
            profile.coalesce_grace_ms = v;
        }
        if let Some(v) = ov.incomplete_hold_ms {
            profile.incomplete_hold_ms = v;
        }
        if let Some(v) = ov.hesitation_bonus_ms {
            profile.hesitation_bonus_ms = v;
        }
        if let Some(v) = ov.joined_fragment_bonus_ms {
            profile.joined_fragment_bonus_ms = v;
        }
        if let Some(v) = ov.queued_chunk_hold_ms {
            profile.queued_chunk_hold_ms = v;
        }
        if let Some(v) = ov.vad_min_hangover_ms {
            profile.vad_min_hangover_ms = v;
        }
        if let Some(v) = ov.vad_noise_escape_ms {
            profile.vad_noise_escape_ms = v;
        }
        if let Some(v) = ov.smart_turn_ask_floor_ms {
            profile.smart_turn_ask_floor_ms = v;
        }
        if let Some(v) = ov.max_total_hold_ms {
            profile.max_total_hold_ms = v;
        }
    }

    (name, profile)
}

/// Decide whether a hands-free live utterance should be held in `line_join` and coalesced with
/// the person's next words before waking any actor, governed by the resolved DATA Turn-Release Policy.
pub fn should_hold_continuation(
    req: &RouteRequest,
    intent: &IntentClassification,
    profile: &TurnReleaseProfile,
) -> (bool, u64, u64, &'static str) {
    let src = req.source.trim().to_ascii_lowercase();
    if src == "push_to_talk" || src == "held_release" || !req.spoken {
        return (false, 0, 0, "immediate");
    }
    let rule = &req.config.continuation;
    let queued_ms = if profile.queued_chunk_hold_ms == 0 {
        rule.queued_chunk_hold_ms.max(50)
    } else {
        profile.queued_chunk_hold_ms
    };
    let incomplete_ms = if profile.incomplete_hold_ms == 0 {
        rule.hold_continuation_ms.max(500)
    } else {
        profile.incomplete_hold_ms
    };

    // 1. Another live speech chunk is already queued behind this one -> always merge before waking!
    if req.has_queued_continuation {
        return (true, queued_ms, 0, "queued_continuation_chunk");
    }

    let cap = |ms: u64| -> u64 {
        if profile.max_total_hold_ms > 0 {
            ms.min(profile.max_total_hold_ms.saturating_sub(req.held_ms_so_far))
        } else {
            ms
        }
    };

    // Respect max_total_hold_ms safety ceiling so a thought never stalls unboundedly.
    if profile.max_total_hold_ms > 0 && req.held_ms_so_far >= profile.max_total_hold_ms {
        return (false, 0, 0, "max_hold_budget_reached");
    }

    let trimmed = req.text.trim();
    let tokens = word_tokens(trimmed);

    // 2. Person is actively speaking again right now -> merge before waking!
    if req.is_sounding {
        let ms = cap(incomplete_ms.max(profile.coalesce_grace_ms));
        if ms > 0 {
            return (true, ms, profile.coalesce_grace_ms, "speaker_still_talking");
        }
        return (false, 0, 0, "max_hold_budget_reached");
    }

    // 3. Remaining clause/grace heuristics apply only on continuous hands-free VAD streams (`live_vad == true`),
    //    and never delay pure local mic check-ins or cursor queries.
    if !req.live_vad || intent.is_local_only_intent {
        return (false, 0, 0, "complete");
    }
    if trimmed.is_empty() || tokens.is_empty() {
        return (false, 0, 0, "empty");
    }

    // 3a. Ends on an incomplete trailing word (e.g. "I want you to actually", "and", "to", "um")
    if let Some(last) = tokens.last() {
        if rule
            .incomplete_trailing_words
            .iter()
            .any(|w| w.eq_ignore_ascii_case(last))
        {
            let ms = cap(incomplete_ms);
            if ms > 0 {
                return (true, ms, profile.coalesce_grace_ms, "incomplete_trailing_word");
            }
        }
    }

    // Strip trailing quotes/brackets/whitespace to inspect true trailing punctuation.
    let unquoted = trimmed.trim_end_matches(|c: char| {
        c.is_whitespace() || matches!(c, '"' | '\'' | ')' | ']' | '”' | '’')
    });
    let ends_with_ellipsis = unquoted.ends_with("...") || unquoted.ends_with('…');

    // 3b. Ends on mid-clause punctuation (comma, dash, colon, semicolon, ellipsis)
    let has_mid_clause_punct = ends_with_ellipsis
        || rule
            .mid_clause_trailing_chars
            .iter()
            .any(|s| !s.is_empty() && unquoted.ends_with(s.as_str()));
    if has_mid_clause_punct {
        let ms = cap(incomplete_ms);
        if ms > 0 {
            return (true, ms, profile.coalesce_grace_ms, "mid_clause_punctuation");
        }
    }

    // 3c. Short clause with no terminal sentence punctuation (. ? !)
    let has_terminal_punct = !ends_with_ellipsis
        && unquoted
            .chars()
            .next_back()
            .map(|c| matches!(c, '.' | '?' | '!'))
            .unwrap_or(false);
    if !has_terminal_punct && tokens.len() <= rule.short_unterminated_max_words {
        let ms = cap(incomplete_ms);
        if ms > 0 {
            return (true, ms, profile.coalesce_grace_ms, "short_unterminated_clause");
        }
    }

    // 4. Coalescing grace window + hesitation/disfluency & joined-fragment extension:
    //    Protects multi-part thoughts ("Please see my um What's on my clipboard?" -> "And then start an agent to...")
    //    across all surfaces according to the active DATA Turn-Release Policy.
    let has_hesitation = tokens.iter().any(|tok| {
        rule.hesitation_words
            .iter()
            .any(|h| h.eq_ignore_ascii_case(tok))
    });
    let mut grace = profile.coalesce_grace_ms;
    if has_hesitation {
        grace = grace.saturating_add(profile.hesitation_bonus_ms);
    }
    if req.was_joined {
        grace = grace.saturating_add(profile.joined_fragment_bonus_ms);
    }
    let capped_grace = cap(grace);
    if capped_grace > 0 {
        let reason = if has_hesitation {
            "hesitation_coalesce_grace"
        } else if req.was_joined {
            "joined_coalesce_grace"
        } else {
            "coalesce_grace"
        };
        return (true, capped_grace, capped_grace, reason);
    }

    (false, 0, 0, "complete")
}

fn active_actors(actors: &[ActorEntry]) -> Vec<&ActorEntry> {
    actors
        .iter()
        .filter(|a| a.status.as_deref() != Some("dissolving"))
        .collect()
}

fn on_call_actors<'a>(actors: &[&'a ActorEntry], cfg: &RoutingConfig) -> Vec<&'a ActorEntry> {
    // Collect session keys already represented by a named, non-anonymous on-call actor so
    // an anonymous `mcp_<hex>` bridge socket sharing the same thread never duplicates it.
    let named_sessions: HashSet<String> = actors
        .iter()
        .filter(|a| a.on_call && !a.is_anonymous_mcp)
        .filter_map(|a| canonical_session_key(a))
        .collect();
    let has_named_on_call = actors.iter().any(|a| a.on_call && !a.is_anonymous_mcp);
    let anon_policy = cfg.anonymous_mcp_default_policy.trim().to_ascii_lowercase();

    actors
        .iter()
        .copied()
        .filter(|a| {
            if !a.on_call {
                return false;
            }
            if !a.is_anonymous_mcp {
                return true;
            }
            if canonical_session_key(a)
                .map(|sk| named_sessions.contains(&sk))
                .unwrap_or(false)
            {
                return false;
            }
            match anon_policy.as_str() {
                "always" => true,
                "never" => false,
                // Default `"fallback_only"`: passive unnamed `mcp_<hex>` transport sockets do NOT
                // get fanned out alongside named on-call actors unless they are actively blocking
                // in `waiting`; when no named on-call actors exist, they remain eligible fallback.
                _ => !has_named_on_call || a.waiting,
            }
        })
        .collect()
}

fn select_ack_mode(
    req: &RouteRequest,
    intent: &IntentClassification,
    explicit_multi_or_pinned: bool,
    has_agent_targets: bool,
) -> String {
    let raw_policy = req
        .fast_tier_policy
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| req.config.fast_tier_policy.trim());
    let policy = raw_policy.to_ascii_lowercase();
    if policy == "silent_ack" {
        return "silent_ack".to_string();
    }
    if intent.needs_pixel_vision {
        return "silent_ack".to_string();
    }
    if intent.is_local_only_intent && !explicit_multi_or_pinned {
        return "local_only".to_string();
    }
    if policy == "local_only" {
        return "local_only".to_string();
    }
    if has_agent_targets && policy != "ack_and_deliver" {
        return "silent_ack".to_string();
    }
    "ack_and_deliver".to_string()
}

pub fn route_turn(req: &RouteRequest) -> RoutePlan {
    let t0 = Instant::now();
    let cfg = &req.config;
    let active = active_actors(&req.actors);
    let intent = classify_intent(&req.text, &cfg.intent_patterns);
    let signal_modality = {
        let m = req.signal_modality.trim();
        if m.is_empty() {
            "voice_phrase".to_string()
        } else {
            m.to_string()
        }
    };
    let matched_triggers = match_trigger_bindings(req);

    let (profile_name, release_profile) = resolve_turn_release_profile(req);
    let is_voice_phrase = signal_modality.eq_ignore_ascii_case("voice_phrase");
    let (hold_continuation, hold_ms, coalesce_grace_ms, hold_reason) = if !is_voice_phrase {
        (false, 0, 0, "non_voice_signal")
    } else if !matched_triggers.is_empty() && !req.has_queued_continuation && !req.is_sounding {
        (false, 0, 0, "matched_trigger")
    } else {
        should_hold_continuation(req, &intent, &release_profile)
    };

    let finish = |kind: &str,
                  ack_mode: String,
                  targets: Vec<TargetDecision>,
                  hand_out_tasks: Vec<String>,
                  ambiguous_names: Vec<String>,
                  fallback_to_planner: bool,
                  reason: &str| {
        RoutePlan {
            kind: kind.to_string(),
            ack_mode,
            targets,
            hand_out_tasks,
            ambiguous_names,
            fallback_to_planner,
            hold_continuation,
            hold_ms,
            turn_release_profile: profile_name.clone(),
            coalesce_grace_ms,
            intent: intent.clone(),
            matched_triggers: matched_triggers.clone(),
            signal_modality: signal_modality.clone(),
            reason: if hold_continuation {
                hold_reason.to_string()
            } else {
                reason.to_string()
            },
            elapsed_us: t0.elapsed().as_micros() as u64,
        }
    };

    // 0. If this is an unfinished hands-free live continuation fragment, hold & merge before routing/waking!
    if hold_continuation {
        return finish(
            "hold_continuation",
            "silent_ack".to_string(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            false,
            hold_reason,
        );
    }

    // 1. Hand-out syntax (`hand out: task1 | task2`)
    if let Some(re) = compile_ci(&cfg.hand_out.prefix_pattern) {
        if let Some(caps) = re.captures(&req.text) {
            let body = caps.get(1).map(|m| m.as_str()).unwrap_or("");
            let delim = if cfg.hand_out.delimiter.is_empty() {
                "|"
            } else {
                cfg.hand_out.delimiter.as_str()
            };
            let tasks: Vec<String> = body
                .split(delim)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            let routable = dedupe_targets_by_session(
                active
                    .iter()
                    .filter(|a| a.has_route || a.transport == "socket")
                    .map(|a| (*a, to_target(a, "hand_out")))
                    .collect(),
            );
            return finish(
                "hand_out",
                "silent_ack".to_string(),
                routable,
                tasks,
                Vec::new(),
                false,
                "explicit_hand_out",
            );
        }
    }

    // 2. Explicit broadcast (`everyone`, `all agents`, `all, ...`)
    if any_matches(&cfg.all_actor_patterns, &req.text) {
        let on_call = on_call_actors(&active, cfg);
        let pool = if !on_call.is_empty() { on_call } else { active.clone() };
        if !pool.is_empty() {
            let targets = dedupe_targets_by_session(
                pool.iter().map(|a| (*a, to_target(a, "broadcast"))).collect(),
            );
            let ack = select_ack_mode(req, &intent, true, !targets.is_empty());
            return finish(
                "broadcast",
                ack,
                targets,
                Vec::new(),
                Vec::new(),
                false,
                "explicit_broadcast",
            );
        }
    }

    // 3. Explicit spoken name(s) — matches 1 or K distinct actors in order of appearance!
    let mut name_hits: Vec<(usize, usize, &ActorEntry)> = Vec::new();
    for actor in &active {
        let mut best_hit: Option<(usize, usize)> = None;
        for cand in std::iter::once(actor.name.as_str()).chain(actor.aliases.iter().map(|s| s.as_str())) {
            let trimmed = cand.trim();
            if trimmed.chars().count() < 2 {
                continue;
            }
            if let Some(pos) = find_name_match(trimmed, &req.text) {
                let len = trimmed.chars().count();
                let key = (pos, usize::MAX - len);
                if best_hit.map(|b| key < b).unwrap_or(true) {
                    best_hit = Some(key);
                }
            }
        }
        if let Some((pos, neg_len)) = best_hit {
            name_hits.push((pos, neg_len, actor));
        }
    }
    name_hits.sort_by_key(|(pos, neg_len, _)| (*pos, *neg_len));

    if !name_hits.is_empty() {
        // Check socket-listener ambiguity on the first matched canonical name (V7.2)
        let first_name_lc = name_hits[0].2.name.to_lowercase();
        let same_socket: Vec<&ActorEntry> = active
            .iter()
            .copied()
            .filter(|a| a.transport == "socket" && a.name.to_lowercase() == first_name_lc)
            .collect();
        if same_socket.len() >= 2 {
            let ambiguous: Vec<String> = same_socket
                .iter()
                .map(|a| format!("{} ({})", a.name, a.kind.as_deref().unwrap_or("agent")))
                .collect();
            return finish(
                "ask_which",
                "silent_ack".to_string(),
                Vec::new(),
                Vec::new(),
                ambiguous,
                false,
                "ambiguous_socket_name",
            );
        }

        let mut seen = HashSet::new();
        let mut pairs = Vec::new();
        for (_, _, actor) in name_hits {
            if seen.insert(actor.id.clone()) {
                pairs.push((actor, to_target(actor, "addressed_name")));
            }
        }
        let targets = dedupe_targets_by_session(pairs);
        let explicit_multi = targets.len() >= 2;
        let ack = select_ack_mode(req, &intent, explicit_multi, !targets.is_empty());
        return finish(
            "addressed",
            ack,
            targets,
            Vec::new(),
            Vec::new(),
            false,
            "explicit_spoken_name",
        );
    }

    // 4. Addressed-only mode (talk mode wake-word filter)
    if req.addressed_only {
        return finish(
            "ignored_unaddressed",
            "silent_ack".to_string(),
            Vec::new(),
            Vec::new(),
            Vec::new(),
            false,
            "addressed_only_no_name",
        );
    }

    // 5. Explicit UI-selected actor set (`selected_actor_ids` from popover/control socket)
    let clean_selected: Vec<String> = req
        .ui_selected_ids
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if !clean_selected.is_empty() {
        let is_all_token = clean_selected
            .iter()
            .any(|s| s == "*" || s.eq_ignore_ascii_case("all"));
        let pairs: Vec<(&ActorEntry, TargetDecision)> = if is_all_token {
            let on_call = on_call_actors(&active, cfg);
            let pool = if !on_call.is_empty() { on_call } else { active.clone() };
            pool.iter().map(|a| (*a, to_target(a, "ui_selected_all"))).collect()
        } else {
            let wanted: HashSet<String> = clean_selected.iter().map(|s| s.to_lowercase()).collect();
            active
                .iter()
                .filter(|a| {
                    wanted.contains(&a.id.to_lowercase())
                        || a.client_id
                            .as_ref()
                            .map(|c| wanted.contains(&c.to_lowercase()))
                            .unwrap_or(false)
                        || a.session_id
                            .as_ref()
                            .map(|s| wanted.contains(&s.to_lowercase()))
                            .unwrap_or(false)
                        || wanted.contains(&a.name.to_lowercase())
                })
                .map(|a| (*a, to_target(a, "ui_selected")))
                .collect()
        };
        let targets = dedupe_targets_by_session(pairs);
        if !targets.is_empty() {
            let ack = select_ack_mode(req, &intent, true, true);
            return finish(
                "selected",
                ack,
                targets,
                Vec::new(),
                Vec::new(),
                false,
                "ui_selected_targets",
            );
        }
    }

    // 6. Default unaddressed routing (`ui_selected_ids == []` => ALL on-call or scope per DATA)
    let on_call = on_call_actors(&active, cfg);
    if !on_call.is_empty() {
        let scope = cfg.default_scope.trim().to_ascii_lowercase();
        let ack = select_ack_mode(req, &intent, false, true);

        // Topic/work fit on spoken utterances when configured
        if req.spoken && scope == "work_fit" {
            let stop: HashSet<String> = cfg.fit.stop_words.iter().map(|w| w.to_lowercase()).collect();
            let line_words: HashSet<String> = word_tokens(&req.text)
                .into_iter()
                .filter(|w| w.chars().count() >= cfg.fit.min_chars.max(1) && !stop.contains(w))
                .collect();
            if !line_words.is_empty() {
                let fitted = dedupe_targets_by_session(
                    on_call
                        .iter()
                        .filter(|a| {
                            let blob = format!("{} {}", a.working_on.as_deref().unwrap_or(""), a.name);
                            word_tokens(&blob).iter().any(|w| line_words.contains(w))
                        })
                        .map(|a| (*a, to_target(a, "work_fit")))
                        .collect(),
                );
                if !fitted.is_empty() {
                    return finish(
                        "default",
                        ack,
                        fitted,
                        Vec::new(),
                        Vec::new(),
                        false,
                        "work_fit_match",
                    );
                }
            }
        }

        if scope == "most_recent" || scope == "conversation" {
            if let (Some(conv_id), Some(age)) = (&req.conversation_actor_id, req.conversation_age_s) {
                if age <= cfg.conversation_s {
                    if let Some(actor) = on_call.iter().find(|a| {
                        a.id == *conv_id || a.client_id.as_deref() == Some(conv_id.as_str())
                    }) {
                        return finish(
                            "default",
                            ack,
                            vec![to_target(actor, "conversation")],
                            Vec::new(),
                            Vec::new(),
                            false,
                            "conversation_continuity",
                        );
                    }
                }
            }
            let waiting: Vec<&ActorEntry> = on_call.iter().copied().filter(|a| a.waiting).collect();
            let pool: &[&ActorEntry] = if !waiting.is_empty() {
                waiting.as_slice()
            } else {
                on_call.as_slice()
            };
            if let Some(best) = pool
                .iter()
                .max_by(|a, b| a.active.partial_cmp(&b.active).unwrap_or(std::cmp::Ordering::Equal))
            {
                return finish(
                    "default",
                    ack,
                    vec![to_target(best, "most_recent")],
                    Vec::new(),
                    Vec::new(),
                    false,
                    "most_recent_actor",
                );
            }
        }

        // Default `all_on_call`: deliver to ALL distinct connected on-call sessions (NEVER wake same session twice)!
        let targets = dedupe_targets_by_session(
            on_call.iter().map(|a| (*a, to_target(a, "all_on_call"))).collect(),
        );
        return finish(
            "default",
            ack,
            targets,
            Vec::new(),
            Vec::new(),
            false,
            "all_on_call_default",
        );
    }

    // 7. No connected on-call actors -> fallback to local planner (unless fast-tier answered locally)
    let ack = select_ack_mode(req, &intent, false, false);
    finish(
        "planner",
        ack,
        Vec::new(),
        Vec::new(),
        Vec::new(),
        true,
        "no_on_call_actors",
    )
}

// ------------------------------------------------------------------ Native Rust Unbounded N×N Dispatch Engine

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct DispatchConfig {
    pub auto_spawn_when_busy: bool,
    pub steer_when_busy_if_supported: bool,
    /// `None` = unbounded parallel workers (never capped to 8); `Some(k)` enforces an optional user cap.
    pub max_parallel_spawns: Option<usize>,
    pub default_spawn_slot_prefix: String,
    pub ready_states: Vec<String>,
    pub busy_states: Vec<String>,
}

impl Default for DispatchConfig {
    fn default() -> Self {
        Self {
            auto_spawn_when_busy: true,
            steer_when_busy_if_supported: false,
            max_parallel_spawns: None,
            default_spawn_slot_prefix: "worker".to_string(),
            ready_states: vec!["ready".to_string(), "idle".to_string()],
            busy_states: vec!["busy".to_string(), "working".to_string(), "running".to_string()],
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct DispatchSession {
    pub session_id: String,
    pub actor: String,
    pub state: String,
    pub space: Option<String>,
    pub work_key: Option<String>,
    pub supports_steer: bool,
    pub harness: Option<String>,
}

impl Default for DispatchSession {
    fn default() -> Self {
        Self {
            session_id: String::new(),
            actor: String::new(),
            state: "ready".to_string(),
            space: None,
            work_key: None,
            supports_steer: false,
            harness: None,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct DispatchIntent {
    pub text: String,
    pub space: Option<String>,
    pub work_key: Option<String>,
    pub target_actors: Vec<String>,
    pub force_spawn: bool,
    pub prefer_steer: bool,
}

impl Default for DispatchIntent {
    fn default() -> Self {
        Self {
            text: String::new(),
            space: None,
            work_key: None,
            target_actors: Vec::new(),
            force_spawn: false,
            prefer_steer: false,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct DispatchRequest {
    pub modality: String,
    pub made_by: String,
    pub intents: Vec<DispatchIntent>,
    pub sessions: Vec<DispatchSession>,
    pub config: DispatchConfig,
}

impl Default for DispatchRequest {
    fn default() -> Self {
        Self {
            modality: "voice".to_string(),
            made_by: "person".to_string(),
            intents: Vec::new(),
            sessions: Vec::new(),
            config: DispatchConfig::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DispatchAction {
    pub decision: String,
    pub session_id: Option<String>,
    pub actor: Option<String>,
    pub reason: String,
    pub modality: String,
    pub made_by: String,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DispatchPlan {
    pub ok: bool,
    pub refused: Option<String>,
    pub modality: String,
    pub actions: Vec<DispatchAction>,
    pub elapsed_us: u64,
}

fn next_spawn_actor_name(
    sessions: &[DispatchSession],
    reserved: &mut HashSet<String>,
    prefix: &str,
) -> String {
    let mut taken: HashSet<String> = sessions
        .iter()
        .map(|s| s.actor.to_lowercase())
        .collect();
    for r in reserved.iter() {
        taken.insert(r.to_lowercase());
    }
    let clean_prefix = if prefix.trim().is_empty() { "worker" } else { prefix.trim() };
    let mut i: usize = 1;
    loop {
        let cand = format!("{clean_prefix}-{i}");
        if !taken.contains(&cand.to_lowercase()) {
            reserved.insert(cand.clone());
            return cand;
        }
        i += 1;
    }
}

/// Pure sub-millisecond Rust unbounded N×N dispatch-or-spawn planner.
/// `config.max_parallel_spawns == None` permits arbitrary N parallel workers (50 intents -> 50 parallel spawns).
pub fn decide_dispatch_rust(req: &DispatchRequest) -> DispatchPlan {
    let t0 = Instant::now();
    let cfg = &req.config;
    if let Some(cap) = cfg.max_parallel_spawns {
        if cap > 0 && req.intents.len() > cap {
            return DispatchPlan {
                ok: false,
                refused: Some(format!("too-many-parallel-intents:{}>{}", req.intents.len(), cap)),
                modality: req.modality.clone(),
                actions: Vec::new(),
                elapsed_us: t0.elapsed().as_micros() as u64,
            };
        }
    }

    let ready_states: HashSet<String> = cfg.ready_states.iter().map(|s| s.to_lowercase()).collect();
    let busy_states: HashSet<String> = cfg.busy_states.iter().map(|s| s.to_lowercase()).collect();
    let mut reserved_sessions: HashSet<String> = HashSet::new();
    let mut reserved_names: HashSet<String> = HashSet::new();
    let mut actions: Vec<DispatchAction> = Vec::with_capacity(req.intents.len());

    for intent in &req.intents {
        if !intent.target_actors.is_empty() {
            for target_name in &intent.target_actors {
                let lower = target_name.trim().to_lowercase();
                if lower.is_empty() {
                    continue;
                }
                let matching: Vec<&DispatchSession> = req
                    .sessions
                    .iter()
                    .filter(|s| s.actor.to_lowercase() == lower)
                    .collect();
                if !intent.force_spawn {
                    if let Some(ready) = matching.iter().find(|s| {
                        ready_states.contains(&s.state.to_lowercase())
                            && !reserved_sessions.contains(&s.session_id)
                    }) {
                        reserved_sessions.insert(ready.session_id.clone());
                        actions.push(DispatchAction {
                            decision: "wake".to_string(),
                            session_id: Some(ready.session_id.clone()),
                            actor: Some(ready.actor.clone()),
                            reason: "named-session-ready".to_string(),
                            modality: req.modality.clone(),
                            made_by: req.made_by.clone(),
                            text: intent.text.clone(),
                        });
                        continue;
                    }
                    if let Some(steerable) = matching.iter().find(|s| {
                        busy_states.contains(&s.state.to_lowercase()) && s.supports_steer
                    }) {
                        if cfg.steer_when_busy_if_supported || intent.prefer_steer || !cfg.auto_spawn_when_busy {
                            actions.push(DispatchAction {
                                decision: "steer".to_string(),
                                session_id: Some(steerable.session_id.clone()),
                                actor: Some(steerable.actor.clone()),
                                reason: "named-actor-busy-steer".to_string(),
                                modality: req.modality.clone(),
                                made_by: req.made_by.clone(),
                                text: intent.text.clone(),
                            });
                            continue;
                        }
                    }
                }
                if cfg.auto_spawn_when_busy || intent.force_spawn || matching.is_empty() {
                    let actor_name = if matching.is_empty() {
                        reserved_names.insert(target_name.trim().to_string());
                        target_name.trim().to_string()
                    } else {
                        next_spawn_actor_name(&req.sessions, &mut reserved_names, target_name.trim())
                    };
                    actions.push(DispatchAction {
                        decision: "spawn".to_string(),
                        session_id: None,
                        actor: Some(actor_name),
                        reason: if matching.is_empty() {
                            "named-actor-not-open-auto-spawn".to_string()
                        } else {
                            "named-actor-busy-auto-spawn".to_string()
                        },
                        modality: req.modality.clone(),
                        made_by: req.made_by.clone(),
                        text: intent.text.clone(),
                    });
                } else {
                    actions.push(DispatchAction {
                        decision: "queue".to_string(),
                        session_id: Some(matching[0].session_id.clone()),
                        actor: Some(matching[0].actor.clone()),
                        reason: "named-actor-busy-queued".to_string(),
                        modality: req.modality.clone(),
                        made_by: req.made_by.clone(),
                        text: intent.text.clone(),
                    });
                }
            }
            continue;
        }

        let scoped: Vec<&DispatchSession> = req
            .sessions
            .iter()
            .filter(|s| {
                intent
                    .space
                    .as_deref()
                    .map(|sp| s.space.as_deref().map(|ss| ss == sp).unwrap_or(true))
                    .unwrap_or(true)
                    && intent
                        .work_key
                        .as_deref()
                        .map(|wk| s.work_key.as_deref().map(|sw| sw == wk).unwrap_or(true))
                        .unwrap_or(true)
            })
            .collect();

        if !intent.force_spawn {
            if let Some(ready) = scoped.iter().find(|s| {
                ready_states.contains(&s.state.to_lowercase())
                    && !reserved_sessions.contains(&s.session_id)
            }) {
                reserved_sessions.insert(ready.session_id.clone());
                actions.push(DispatchAction {
                    decision: "wake".to_string(),
                    session_id: Some(ready.session_id.clone()),
                    actor: Some(ready.actor.clone()),
                    reason: "idle-session-ready".to_string(),
                    modality: req.modality.clone(),
                    made_by: req.made_by.clone(),
                    text: intent.text.clone(),
                });
                continue;
            }
            if let Some(steerable) = scoped
                .iter()
                .find(|s| busy_states.contains(&s.state.to_lowercase()) && s.supports_steer)
            {
                if cfg.steer_when_busy_if_supported || intent.prefer_steer || !cfg.auto_spawn_when_busy {
                    actions.push(DispatchAction {
                        decision: "steer".to_string(),
                        session_id: Some(steerable.session_id.clone()),
                        actor: Some(steerable.actor.clone()),
                        reason: "busy-session-steer".to_string(),
                        modality: req.modality.clone(),
                        made_by: req.made_by.clone(),
                        text: intent.text.clone(),
                    });
                    continue;
                }
            }
        }

        if cfg.auto_spawn_when_busy || intent.force_spawn || scoped.is_empty() {
            let any_busy = scoped.iter().any(|s| {
                busy_states.contains(&s.state.to_lowercase()) || reserved_sessions.contains(&s.session_id)
            });
            let actor_name =
                next_spawn_actor_name(&req.sessions, &mut reserved_names, &cfg.default_spawn_slot_prefix);
            actions.push(DispatchAction {
                decision: "spawn".to_string(),
                session_id: None,
                actor: Some(actor_name),
                reason: if intent.force_spawn {
                    "parallel-trigger-auto-spawn".to_string()
                } else if any_busy {
                    "all-matching-busy-auto-spawn".to_string()
                } else {
                    "no-open-session-auto-spawn".to_string()
                },
                modality: req.modality.clone(),
                made_by: req.made_by.clone(),
                text: intent.text.clone(),
            });
        } else {
            actions.push(DispatchAction {
                decision: "refuse".to_string(),
                session_id: None,
                actor: None,
                reason: "no-ready-session-and-auto-spawn-disabled".to_string(),
                modality: req.modality.clone(),
                made_by: req.made_by.clone(),
                text: intent.text.clone(),
            });
        }
    }

    DispatchPlan {
        ok: true,
        refused: None,
        modality: req.modality.clone(),
        actions,
        elapsed_us: t0.elapsed().as_micros() as u64,
    }
}

// ------------------------------------------------------------------ C ABI JSON FFI

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_router_route_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<RouteRequest>(raw) {
        Ok(req) => to_c_string(serde_json::to_string(&route_turn(&req)).unwrap_or_else(|_| "{}".to_string())),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_router_dispatch_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<DispatchRequest>(raw) {
        Ok(req) => to_c_string(
            serde_json::to_string(&decide_dispatch_rust(&req)).unwrap_or_else(|_| "{}".to_string()),
        ),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn policy_compile_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"ok\":false,\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"ok\":false,\"error\":\"invalid_utf8\"}".to_string()),
    };
    to_c_string(policy::compile_rules_json_str(raw).to_string())
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn policy_evaluate_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"ok\":false,\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"ok\":false,\"error\":\"invalid_utf8\"}".to_string()),
    };
    to_c_string(policy::evaluate_action_json_str(raw).to_string())
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn policy_op_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"ok\":false,\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"ok\":false,\"error\":\"invalid_utf8\"}".to_string()),
    };
    to_c_string(policy::handle_policy_op_json(raw).to_string())
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn placed_items_op_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"ok\":false,\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"ok\":false,\"error\":\"invalid_utf8\"}".to_string()),
    };
    to_c_string(placed_items::handle_placed_items_op_json(raw).to_string())
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn live_ring_op_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"ok\":false,\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"ok\":false,\"error\":\"invalid_utf8\"}".to_string()),
    };
    to_c_string(ring::handle_live_ring_op_json(raw).to_string())
}

/// # Safety
/// `ptr` must be a pointer returned by any `turn_router_*`, `policy_*`, `placed_items_*`, or `live_ring_*` FFI call (or null).
#[no_mangle]
pub unsafe extern "C" fn turn_router_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn load_shipped_config() -> RoutingConfig {
        let raw = include_str!("../../../read-data/turn-routing.json");
        serde_json::from_str(raw).expect("valid turn-routing.json")
    }

    fn actor(id: &str, name: &str, on_call: bool, transport: &str) -> ActorEntry {
        ActorEntry {
            id: id.to_string(),
            name: name.to_string(),
            aliases: Vec::new(),
            kind: Some(name.to_lowercase()),
            client_id: if transport == "socket" {
                Some(id.to_string())
            } else {
                None
            },
            session_id: None,
            session_key: None,
            is_anonymous_mcp: false,
            transport: transport.to_string(),
            on_call,
            waiting: false,
            active: 100.0,
            working_on: None,
            status: Some("working".to_string()),
            has_route: true,
            busy: false,
            supports_steer: false,
            harness_id: None,
        }
    }

    fn base_req(text: &str, actors: Vec<ActorEntry>, cfg: RoutingConfig) -> RouteRequest {
        RouteRequest {
            text: text.to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors,
            conversation_actor_id: None,
            conversation_age_s: None,
            source: "live".to_string(),
            live_vad: false,
            has_queued_continuation: false,
            is_sounding: false,
            surface: None,
            turn_release_profile: None,
            turn_release_overrides: None,
            was_joined: false,
            held_ms_so_far: 0,
            trigger_bindings: Vec::new(),
            signal_modality: "voice_phrase".to_string(),
            speaker_verified: false,
            signal_confidence: None,
            use_config_triggers: true,
            fast_tier_policy: None,
            config: cfg,
        }
    }

    #[test]
    fn explicit_single_and_multi_names_and_broadcast_resolve_exact_sets() {
        let mut cfg = load_shipped_config();
        cfg.fast_tier_policy = "silent_on_agent_delivery".to_string();
        let actors = vec![
            actor("a1", "Neon", true, "socket"),
            actor("a2", "Claude", true, "socket"),
            actor("a3", "Codex", false, "inbox"),
        ];

        // Single explicit name -> Neon, silent_ack by default so clueless fast-tier never hijacks Neon
        let r1 = route_turn(&base_req("Neon, fix the voice router", actors.clone(), cfg.clone()));
        assert_eq!(r1.kind, "addressed");
        assert_eq!(r1.ack_mode, "silent_ack");
        assert_eq!(r1.targets.len(), 1);
        assert_eq!(r1.targets[0].id, "a1");

        // Multi explicit names across transports -> Neon + Codex!
        let r2 = route_turn(&base_req("Neon and Codex check the tests", actors.clone(), cfg.clone()));
        assert_eq!(r2.kind, "addressed");
        assert_eq!(r2.ack_mode, "silent_ack");
        assert_eq!(
            r2.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a3"]
        );

        // Broadcast "everyone" -> all on-call actors (a1, a2)
        let r3 = route_turn(&base_req("Hey everyone, give me a quick status", actors.clone(), cfg.clone()));
        assert_eq!(r3.kind, "broadcast");
        assert_eq!(r3.ack_mode, "silent_ack");
        assert_eq!(
            r3.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a2"]
        );

        // Explicit opt-in (`fast_tier_policy = "ack_and_deliver"`) restores fast-tier ack alongside delivery!
        let mut r4_req = base_req("Neon, fix the voice router", actors, cfg);
        r4_req.fast_tier_policy = Some("ack_and_deliver".to_string());
        let r4 = route_turn(&r4_req);
        assert_eq!(r4.ack_mode, "ack_and_deliver");
        assert_eq!(r4.targets.len(), 1);
        assert_eq!(r4.targets[0].id, "a1");
    }

    #[test]
    fn ui_selected_subset_and_empty_all_on_call_work_and_never_swallow_real_commands() {
        let mut cfg = load_shipped_config();
        cfg.fast_tier_policy = "silent_on_agent_delivery".to_string();
        let actors = vec![
            actor("a1", "Neon", true, "socket"),
            actor("a2", "Claude", true, "socket"),
            actor("a3", "Codex", true, "socket"),
        ];

        // UI selected subset [a1, a3]
        let mut req_sub = base_req("check why the build failed", actors.clone(), cfg.clone());
        req_sub.ui_selected_ids = vec!["a1".to_string(), "a3".to_string()];
        let r_sub = route_turn(&req_sub);
        assert_eq!(r_sub.kind, "selected");
        assert_eq!(r_sub.ack_mode, "silent_ack");
        assert_eq!(
            r_sub.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a3"]
        );

        // UI selected empty ([] = ALL) -> delivers to ALL 3 on-call actors with silent_ack by default!
        let r_all = route_turn(&base_req("i am saying so many words", actors, cfg));
        assert_eq!(r_all.kind, "default");
        assert_eq!(r_all.ack_mode, "silent_ack");
        assert_eq!(r_all.targets.len(), 3);
        assert!(r_all.elapsed_us < 2_000, "routing took {} us", r_all.elapsed_us);
    }

    #[test]
    fn pure_checkin_and_cursor_query_get_local_only_ack_mode_while_work_always_delivers() {
        let mut cfg = load_shipped_config();
        cfg.fast_tier_policy = "silent_on_agent_delivery".to_string();
        let actors = vec![actor("a1", "Clive", true, "socket")];

        let r_checkin = route_turn(&base_req("Clive, can you hear me", actors.clone(), cfg.clone()));
        assert_eq!(r_checkin.ack_mode, "local_only");
        assert!(r_checkin.intent.is_voice_checkin);

        let r_cursor = route_turn(&base_req("Do you see my cursor?", actors.clone(), cfg.clone()));
        assert_eq!(r_cursor.ack_mode, "local_only");
        assert!(r_cursor.intent.is_cursor_query);

        let r_work = route_turn(&base_req("Clive, run the full build", actors.clone(), cfg.clone()));
        assert_eq!(r_work.ack_mode, "silent_ack");
        assert_eq!(r_work.targets.len(), 1);

        // No connected external agents -> planner fallback still allows fast-tier ack_and_deliver!
        let r_planner = route_turn(&base_req("what is the capital of france", Vec::new(), cfg.clone()));
        assert_eq!(r_planner.kind, "planner");
        assert_eq!(r_planner.ack_mode, "ack_and_deliver");

        // Explicit silent_ack silences even local check-ins.
        let mut req_silent = base_req("Can you hear me?", actors, cfg);
        req_silent.fast_tier_policy = Some("silent_ack".to_string());
        assert_eq!(route_turn(&req_silent).ack_mode, "silent_ack");
    }

    #[test]
    fn dedupes_targets_sharing_same_session_key_preferring_named_over_anonymous_mcp() {
        let cfg = load_shipped_config();
        let mut neon = actor("present:t3-neon-5bab9ceb", "Neon", true, "socket");
        neon.session_key = Some("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d".to_string());
        neon.is_anonymous_mcp = false;

        let mut anon = actor(
            "present:mcp_a132cb78fcb742afb47ae942f047d706",
            "mcp_a132cb78fcb742afb47ae942f047d706",
            true,
            "socket",
        );
        anon.session_key = Some("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d".to_string());
        anon.is_anonymous_mcp = true;
        anon.active = 999.0; // even if more recently touched, named Neon MUST win!

        let mut claude = actor("present:claude-2", "Claude", true, "socket");
        claude.session_key = Some("session:claude-session-99".to_string());

        // Anonymous appears first in input order; Neon still wins and thread is NEVER woken twice!
        let r = route_turn(&base_req(
            "Okay, let's continue all the work.",
            vec![anon, neon, claude],
            cfg,
        ));
        assert_eq!(r.targets.len(), 2);
        assert_eq!(
            r.targets.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(),
            vec!["Neon", "Claude"]
        );
    }

    #[test]
    fn passive_anonymous_mcp_on_other_thread_is_not_fanned_out_alongside_named_agents_but_works_as_fallback() {
        let mut cfg = load_shipped_config();
        cfg.fast_tier_policy = "silent_on_agent_delivery".to_string();
        let mut neon = actor("present:t3-neon-5bab9ceb", "Neon", true, "socket");
        neon.session_key = Some("session:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d".to_string());

        let mut other_anon = actor(
            "present:mcp_21f46cfc5ea44722bbd3f397921c444e",
            "mcp_21f46cfc5ea44722bbd3f397921c444e",
            true,
            "socket",
        );
        other_anon.session_key = Some("session:743d32ec-07bf-4abc-a610-e90d0abd29b5".to_string());
        other_anon.is_anonymous_mcp = true;
        other_anon.waiting = false;

        // 1. Named Neon + passive unnamed mcp_<hex> on a DIFFERENT thread -> ONLY Neon receives unaddressed speech!
        let r_named = route_turn(&base_req(
            "Alright, are we live?",
            vec![other_anon.clone(), neon.clone()],
            cfg.clone(),
        ));
        assert_eq!(r_named.ack_mode, "silent_ack");
        assert_eq!(
            r_named.targets.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(),
            vec!["Neon"]
        );

        // 2. When NO named on-call actor exists, the single unnamed open chat still receives speech as fallback!
        let r_fallback = route_turn(&base_req("Alright, are we live?", vec![other_anon.clone()], cfg.clone()));
        assert_eq!(
            r_fallback.targets.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(),
            vec!["mcp_21f46cfc5ea44722bbd3f397921c444e"]
        );

        // 3. Explicit DATA policy `"always"` restores fan-out to distinct-session anonymous sockets;
        //    `"never"` excludes anonymous sockets even when no named actor exists.
        let mut cfg_always = cfg.clone();
        cfg_always.anonymous_mcp_default_policy = "always".to_string();
        let r_always = route_turn(&base_req(
            "Alright, are we live?",
            vec![other_anon.clone(), neon],
            cfg_always,
        ));
        assert_eq!(r_always.targets.len(), 2);

        let mut cfg_never = cfg;
        cfg_never.anonymous_mcp_default_policy = "never".to_string();
        let r_never = route_turn(&base_req("Alright, are we live?", vec![other_anon], cfg_never));
        assert!(r_never.targets.is_empty());
        assert_eq!(r_never.kind, "planner");
    }

    #[test]
    fn holds_unfinished_live_continuations_and_never_holds_ptt_or_held_release() {
        let cfg = load_shipped_config();
        let actors = vec![actor("a1", "Neon", true, "socket")];

        // 1. Live VAD trailing incomplete word ("I want you to actually") -> HOLD with thoughtful profile (3200 ms)!
        let mut req_trailing = base_req("I want you to actually", actors.clone(), cfg.clone());
        req_trailing.live_vad = true;
        req_trailing.surface = Some("agent_chat".to_string());
        let r1 = route_turn(&req_trailing);
        assert!(r1.hold_continuation);
        assert_eq!(r1.kind, "hold_continuation");
        assert_eq!(r1.reason, "incomplete_trailing_word");
        assert_eq!(r1.turn_release_profile, "thoughtful");
        assert_eq!(r1.hold_ms, 3200);

        // 2. Queued continuation chunk waiting -> HOLD & merge immediately!
        let mut req_queued = base_req("Okay, let's continue all the work.", actors.clone(), cfg.clone());
        req_queued.live_vad = true;
        req_queued.has_queued_continuation = true;
        let r2 = route_turn(&req_queued);
        assert!(r2.hold_continuation);
        assert_eq!(r2.reason, "queued_continuation_chunk");

        // 3. Complete merged sentence on snappy live_call -> IMMEDIATE DELIVER (0 ms grace)!
        let mut req_snappy = base_req(
            "Okay, let's continue all the work. I want you to actually finish everything.",
            actors.clone(),
            cfg.clone(),
        );
        req_snappy.live_vad = true;
        req_snappy.surface = Some("live_call".to_string());
        let r3 = route_turn(&req_snappy);
        assert!(!r3.hold_continuation);
        assert_eq!(r3.turn_release_profile, "snappy");
        assert_eq!(r3.targets.len(), 1);

        // 4. Held release or Push-to-Talk NEVER re-holds even on incomplete word!
        let mut req_release = base_req("I want you to actually", actors.clone(), cfg.clone());
        req_release.live_vad = true;
        req_release.source = "held_release".to_string();
        assert!(!route_turn(&req_release).hold_continuation);

        let mut req_ptt = base_req("I want you to actually", actors, cfg);
        req_ptt.live_vad = true;
        req_ptt.source = "push_to_talk".to_string();
        assert!(!route_turn(&req_ptt).hold_continuation);
    }

    #[test]
    fn turn_release_policy_protects_hesitations_across_all_surfaces_and_honors_custom_profiles() {
        let mut cfg = load_shipped_config();
        let actors = vec![actor("a1", "Neon", true, "socket")];

        // Exact Dec 19 15:18 live failure: "Please see my um What's on my clipboard?" (was_joined=true on agent_chat)
        // Must hold with hesitation + joined-fragment coalescing grace (1300 + 900 + 700 = 2900 ms) instead of firing early!
        let mut req_clip = base_req("Please see my um What's on my clipboard?", actors.clone(), cfg.clone());
        req_clip.live_vad = true;
        req_clip.surface = Some("agent_chat".to_string());
        req_clip.was_joined = true;
        let r_clip = route_turn(&req_clip);
        assert!(r_clip.hold_continuation);
        assert_eq!(r_clip.reason, "hesitation_coalesce_grace");
        assert_eq!(r_clip.turn_release_profile, "thoughtful");
        assert_eq!(r_clip.hold_ms, 2900);

        // Second half "And then start an agent to" -> trailing incomplete word holds 3200 ms!
        let mut req_to = base_req("And then start an agent to", actors.clone(), cfg.clone());
        req_to.live_vad = true;
        req_to.surface = Some("agent_chat".to_string());
        let r_to = route_turn(&req_to);
        assert!(r_to.hold_continuation);
        assert_eq!(r_to.reason, "incomplete_trailing_word");
        assert_eq!(r_to.hold_ms, 3200);

        // Mid-clause punctuation (comma / ellipsis) -> holds!
        let mut req_comma = base_req("First check my clipboard,", actors.clone(), cfg.clone());
        req_comma.live_vad = true;
        req_comma.surface = Some("live_call".to_string());
        let r_comma = route_turn(&req_comma);
        assert!(r_comma.hold_continuation);
        assert_eq!(r_comma.reason, "mid_clause_punctuation");
        assert_eq!(r_comma.hold_ms, 1600);

        let mut req_ellip = base_req("Check my clipboard...", actors.clone(), cfg.clone());
        req_ellip.live_vad = true;
        req_ellip.surface = Some("live_call".to_string());
        assert_eq!(route_turn(&req_ellip).reason, "mid_clause_punctuation");

        // Snappy live_call STILL gives hesitation grace when speaker says "um", while releasing clean lines at 0 ms!
        let mut req_snappy_um = base_req("Check my um clipboard please.", actors.clone(), cfg.clone());
        req_snappy_um.live_vad = true;
        req_snappy_um.surface = Some("live_call".to_string());
        let r_snappy_um = route_turn(&req_snappy_um);
        assert!(r_snappy_um.hold_continuation);
        assert_eq!(r_snappy_um.reason, "hesitation_coalesce_grace");
        assert_eq!(r_snappy_um.hold_ms, 600);

        // Pure local check-in ("Can you hear me?") NEVER waits for coalescing grace even on thoughtful surface!
        let mut req_checkin = base_req("Can you hear me?", actors.clone(), cfg.clone());
        req_checkin.live_vad = true;
        req_checkin.surface = Some("agent_chat".to_string());
        req_checkin.fast_tier_policy = Some("silent_on_agent_delivery".to_string());
        let r_checkin = route_turn(&req_checkin);
        assert!(!r_checkin.hold_continuation);
        assert_eq!(r_checkin.ack_mode, "local_only");

        // Dictation surface resolves deliberate profile (2200 ms coalesce grace, 4500 ms incomplete hold).
        let mut req_dict = base_req("Here is paragraph one.", actors.clone(), cfg.clone());
        req_dict.live_vad = true;
        req_dict.surface = Some("dictation".to_string());
        let r_dict = route_turn(&req_dict);
        assert!(r_dict.hold_continuation);
        assert_eq!(r_dict.turn_release_profile, "deliberate");
        assert_eq!(r_dict.hold_ms, 2200);

        // Max total hold budget guarantees bounded release (never holds forever).
        let mut req_cap = base_req("Please see my um What's on my clipboard?", actors.clone(), cfg.clone());
        req_cap.live_vad = true;
        req_cap.surface = Some("agent_chat".to_string());
        req_cap.held_ms_so_far = 8500;
        let r_cap = route_turn(&req_cap);
        assert!(!r_cap.hold_continuation);
        assert_eq!(r_cap.targets.len(), 1);

        // Open DATA profile map (zero closed enums) + per-user overrides work without touching code!
        cfg.turn_release.profiles.insert(
            "studio-podcast".to_string(),
            TurnReleaseProfile {
                coalesce_grace_ms: 1750,
                incomplete_hold_ms: 3500,
                hesitation_bonus_ms: 500,
                ..TurnReleaseProfile::default()
            },
        );
        let mut req_custom = base_req("This is a test sentence.", actors, cfg);
        req_custom.live_vad = true;
        req_custom.turn_release_profile = Some("studio-podcast".to_string());
        req_custom.turn_release_overrides = Some(TurnReleaseOverrides {
            coalesce_grace_ms: Some(1900),
            ..TurnReleaseOverrides::default()
        });
        let r_custom = route_turn(&req_custom);
        assert!(r_custom.hold_continuation);
        assert_eq!(r_custom.turn_release_profile, "studio-podcast");
        assert_eq!(r_custom.hold_ms, 1900);
    }

    #[test]
    fn matches_open_signal_triggers_across_modalities_and_enforces_speaker_verification() {
        let cfg = load_shipped_config();
        let actors = vec![actor("a1", "Maya", true, "socket")];

        // 1. Starter DATA binding ("undock") matches immediately even under live_vad!
        let mut req_undock = base_req("Undock.", actors.clone(), cfg.clone());
        req_undock.live_vad = true;
        req_undock.surface = Some("agent_chat".to_string());
        let r_undock = route_turn(&req_undock);
        assert!(!r_undock.hold_continuation);
        assert_eq!(r_undock.matched_triggers.len(), 1);
        assert_eq!(r_undock.matched_triggers[0].id, "starter:surface-undock");
        assert_eq!(r_undock.matched_triggers[0].operations[0].op, "surface_undock");
        assert_eq!(r_undock.matched_triggers[0].scope, "surface");

        // 2. require_speaker_match blocks when speaker_verified == false, allows when true!
        let mut req_party_unverified = base_req("party lock", actors.clone(), cfg.clone());
        req_party_unverified.speaker_verified = false;
        assert!(route_turn(&req_party_unverified).matched_triggers.is_empty());

        let mut req_party_verified = base_req("party lock", actors.clone(), cfg.clone());
        req_party_verified.speaker_verified = true;
        let r_party = route_turn(&req_party_verified);
        assert_eq!(r_party.matched_triggers.len(), 1);
        assert_eq!(r_party.matched_triggers[0].id, "starter:party-lock");
        assert_eq!(r_party.matched_triggers[0].scope, "party");

        // 3. Open modalities + prefix/contains/regex matching
        let custom_bindings = vec![
            TriggerBinding {
                id: "gesture:pinch".into(),
                modality: "gesture".into(),
                match_kind: "exact".into(),
                pattern: "pinch-confirm".into(),
                operations: vec![OperationSpec {
                    op: "approve_suggestion".into(),
                    params: serde_json::json!({"source": "hand"}),
                    target: None,
                }],
                scope: "surface".into(),
                require_speaker_match: false,
                enabled: true,
                priority: 50,
                ..TriggerBinding::default()
            },
            TriggerBinding {
                id: "silent:quiet".into(),
                modality: "silent_speech".into(),
                match_kind: "prefix".into(),
                pattern: "cafe".into(),
                operations: vec![OperationSpec {
                    op: "profile_overlay_activate".into(),
                    params: serde_json::json!({"overlay": "cafe"}),
                    target: None,
                }],
                scope: "profile".into(),
                require_speaker_match: false,
                enabled: true,
                priority: 60,
                ..TriggerBinding::default()
            },
            TriggerBinding {
                id: "hotkey:viewer".into(),
                modality: "hotkey".into(),
                match_kind: "contains".into(),
                pattern: "cmd+shift+e".into(),
                operations: vec![OperationSpec {
                    op: "surface_viewer_toggle".into(),
                    params: serde_json::json!({}),
                    target: None,
                }],
                scope: "surface".into(),
                require_speaker_match: false,
                enabled: true,
                priority: 40,
                ..TriggerBinding::default()
            },
            TriggerBinding {
                id: "vocal:bonk".into(),
                modality: "vocal_sound".into(),
                match_kind: "regex".into(),
                pattern: r"^s2[-_]bonk\b".into(),
                operations: vec![OperationSpec {
                    op: "pause_mic".into(),
                    params: serde_json::json!({}),
                    target: None,
                }],
                scope: "global".into(),
                require_speaker_match: true,
                enabled: true,
                priority: 80,
                ..TriggerBinding::default()
            },
        ];

        // Gesture exact
        let mut req_g = base_req("pinch-confirm", actors.clone(), cfg.clone());
        req_g.signal_modality = "gesture".into();
        req_g.trigger_bindings = custom_bindings.clone();
        let rg = route_turn(&req_g);
        assert_eq!(rg.matched_triggers.len(), 1);
        assert_eq!(rg.matched_triggers[0].id, "gesture:pinch");
        assert_eq!(rg.signal_modality, "gesture");

        // Silent speech prefix
        let mut req_s = base_req("cafe posture now", actors.clone(), cfg.clone());
        req_s.signal_modality = "silent_speech".into();
        req_s.trigger_bindings = custom_bindings.clone();
        let rs = route_turn(&req_s);
        assert_eq!(rs.matched_triggers.len(), 1);
        assert_eq!(rs.matched_triggers[0].id, "silent:quiet");

        // Hotkey contains
        let mut req_h = base_req("press cmd+shift+e", actors.clone(), cfg.clone());
        req_h.signal_modality = "hotkey".into();
        req_h.trigger_bindings = custom_bindings.clone();
        let rh = route_turn(&req_h);
        assert_eq!(rh.matched_triggers.len(), 1);
        assert_eq!(rh.matched_triggers[0].id, "hotkey:viewer");

        // Vocal sound regex + require_speaker_match
        let mut req_v_unverified = base_req("S2-Bonk", actors.clone(), cfg.clone());
        req_v_unverified.signal_modality = "vocal_sound".into();
        req_v_unverified.speaker_verified = false;
        req_v_unverified.trigger_bindings = custom_bindings.clone();
        assert!(route_turn(&req_v_unverified).matched_triggers.is_empty());

        let mut req_v_verified = req_v_unverified;
        req_v_verified.speaker_verified = true;
        let rv = route_turn(&req_v_verified);
        assert_eq!(rv.matched_triggers.len(), 1);
        assert_eq!(rv.matched_triggers[0].id, "vocal:bonk");
    }

    #[test]
    fn matches_1000_open_trigger_bindings_within_sub_200us_budget() {
        let cfg = load_shipped_config();
        let actors = vec![actor("a1", "Maya", true, "socket")];
        let mut bindings: Vec<TriggerBinding> = (0..1000)
            .map(|i| TriggerBinding {
                id: format!("custom:trig-{i:04}"),
                modality: if i % 4 == 0 {
                    "voice_phrase".into()
                } else if i % 4 == 1 {
                    "gesture".into()
                } else if i % 4 == 2 {
                    "hotkey".into()
                } else {
                    "silent_speech".into()
                },
                match_kind: if i % 3 == 0 {
                    "exact".into()
                } else if i % 3 == 1 {
                    "prefix".into()
                } else {
                    "contains".into()
                },
                pattern: format!("command trigger phrase {i:04}"),
                operations: vec![OperationSpec {
                    op: format!("custom_op_{i}"),
                    params: serde_json::json!({"idx": i}),
                    target: None,
                }],
                scope: "surface".into(),
                enabled: true,
                priority: i as i32,
                ..TriggerBinding::default()
            })
            .collect();
        bindings.push(TriggerBinding {
            id: "custom:hit-1000".into(),
            modality: "voice_phrase".into(),
            match_kind: "exact".into(),
            pattern: "deploy fleet".into(),
            operations: vec![OperationSpec {
                op: "fleet_deploy".into(),
                params: serde_json::json!({}),
                target: None,
            }],
            scope: "global".into(),
            enabled: true,
            priority: 9999,
            ..TriggerBinding::default()
        });

        let mut req = base_req("deploy fleet", actors, cfg);
        req.trigger_bindings = bindings;

        // Warm once, then measure 20 runs
        let warm = match_trigger_bindings(&req);
        assert_eq!(warm.len(), 1);
        assert_eq!(warm[0].id, "custom:hit-1000");

        let t0 = Instant::now();
        for _ in 0..20 {
            let hits = match_trigger_bindings(&req);
            assert_eq!(hits.len(), 1);
        }
        let avg_us = (t0.elapsed().as_micros() as f64) / 20.0;
        #[cfg(not(debug_assertions))]
        assert!(avg_us < 200.0, "1001 trigger bindings took {avg_us:.1} us (> 200 us)");
        #[cfg(debug_assertions)]
        assert!(avg_us < 5000.0, "debug 1001 trigger bindings took {avg_us:.1} us");
    }

    #[test]
    fn busy_actor_routing_marks_steer_or_spawn_and_unbounded_dispatch_spawns_50_workers() {
        let cfg = load_shipped_config();
        let mut t3_busy = actor("present:t3-1", "Neon", true, "socket");
        t3_busy.busy = true;
        t3_busy.supports_steer = false;
        t3_busy.harness_id = Some("t3-code".to_string());

        let mut steerable_busy = actor("present:live-2", "Nova", true, "socket");
        steerable_busy.busy = true;
        steerable_busy.supports_steer = true;

        let plan = route_turn(&base_req("Neon and Nova, inspect logs", vec![t3_busy, steerable_busy], cfg));
        assert_eq!(plan.targets.len(), 2);
        assert!(plan.targets[0].busy);
        assert_eq!(plan.targets[0].dispatch_action.as_deref(), Some("spawn_or_coalesce"));
        assert!(plan.targets[1].busy);
        assert_eq!(plan.targets[1].dispatch_action.as_deref(), Some("steer"));

        // 50 parallel intents with unbounded max_parallel_spawns=None -> 50 parallel spawns with zero cap error!
        let fifty_intents: Vec<DispatchIntent> = (1..=50)
            .map(|i| DispatchIntent {
                text: format!("Parallel task {i}"),
                ..DispatchIntent::default()
            })
            .collect();
        let dreq = DispatchRequest {
            modality: "voice".to_string(),
            made_by: "person".to_string(),
            intents: fifty_intents.clone(),
            sessions: vec![DispatchSession {
                session_id: "t3-1".to_string(),
                actor: "Neon".to_string(),
                state: "busy".to_string(),
                space: Some("screen".to_string()),
                supports_steer: false,
                harness: Some("t3-code".to_string()),
                ..DispatchSession::default()
            }],
            config: DispatchConfig::default(),
        };
        let dplan = decide_dispatch_rust(&dreq);
        assert!(dplan.ok, "unexpected refusal: {:?}", dplan.refused);
        assert_eq!(dplan.actions.len(), 50);
        assert!(dplan.actions.iter().all(|a| a.decision == "spawn"));
        assert_eq!(dplan.actions[0].actor.as_deref(), Some("worker-1"));
        assert_eq!(dplan.actions[49].actor.as_deref(), Some("worker-50"));

        // Optional explicit cap is respected cleanly when user configures one
        let mut capped_req = dreq;
        capped_req.config.max_parallel_spawns = Some(10);
        let capped = decide_dispatch_rust(&capped_req);
        assert!(!capped.ok);
        assert_eq!(capped.refused.as_deref(), Some("too-many-parallel-intents:50>10"));

        // Busy steerable session steers instead of spawning when prefer_steer=true
        let steer_req = DispatchRequest {
            modality: "voice".to_string(),
            made_by: "person".to_string(),
            intents: vec![DispatchIntent {
                text: "Adjust header spacing".to_string(),
                prefer_steer: true,
                ..DispatchIntent::default()
            }],
            sessions: vec![DispatchSession {
                session_id: "s-live".to_string(),
                actor: "Nova".to_string(),
                state: "busy".to_string(),
                supports_steer: true,
                ..DispatchSession::default()
            }],
            config: DispatchConfig::default(),
        };
        let splan = decide_dispatch_rust(&steer_req);
        assert!(splan.ok);
        assert_eq!(splan.actions.len(), 1);
        assert_eq!(splan.actions[0].decision, "steer");
        assert_eq!(splan.actions[0].session_id.as_deref(), Some("s-live"));
    }
}
