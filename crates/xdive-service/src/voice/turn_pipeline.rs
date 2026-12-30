//! Native Rust acoustic Turn Release & structural Room Router (L244 / L101).
//!
//! Zero natural-language phrase lists, zero English keyword/regex classifiers:
//! - Acoustic timing profiles & open-DATA `ai_interruption_modes` from `turn-routing.json`
//! - Language-agnostic sentence punctuation (`ends_a_sentence`, `asks`)
//! - Structural room & phonetic actor-name routing (`called.rs` via `libturn_router.dylib`)
//! - Natural commands (leave call, end call, mute mic, speed, chrome) go to the peer's
//!   backing AI harness + real MCP tools; optional personal <1 ms shortcuts live in `~/.xdive/triggers.json`.

use crate::state::ServiceState;
use crate::voice::audio_capture::PauseVerdict;
use crate::voice::clause_fsm::{
    DEFAULT_CLAUSE_SMART_TURN_THRESHOLD, DEFAULT_EARLY_PAUSE_TICKS_MS, DEFAULT_HANGOVER_MS,
    DEFAULT_SILENCE_FLOOR_MS, DEFAULT_TURN_RELEASE_SMART_TURN_THRESHOLD,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::path::PathBuf;
use std::time::Instant;

use super::room::Takers;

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
            label: "They wait until I finish".to_string(),
            description: "Nobody talks over you.".to_string(),
            allow_mid_sentence_interjection: false,
            min_pause_ms: 0,
            max_interjection_words: 0,
            trigger_kinds: Vec::new(),
        }
    }

    pub fn watchful_fallback() -> Self {
        Self {
            id: "watchful".to_string(),
            label: "Only to warn me".to_string(),
            description: "They cut in only when you're about to make a mistake, or when something is urgent.".to_string(),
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
            label: "Whenever they like".to_string(),
            description: "Like friends talking: they may cut in, and so may you.".to_string(),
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

/// Unicode-aware normalization helper for user-configured trigger phrases (`~/.xdive/triggers.json`).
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
    pub ai_interruption_mode: AiInterruptionModePolicy,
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
            ai_interruption_mode: AiInterruptionModePolicy::default(),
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
    ends_a_sentence(text)
        && text
            .trim_end_matches(|c: char| !matches!(c, '.' | '!' | '?' | '。' | '！' | '？' | '؟' | '۔' | '।'))
            .ends_with(['?', '？', '؟'])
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
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnDecision {
    pub text: String,
    pub action: String, // answer_now | ack_and_deliver | real_work | stay_quiet
    pub ack_mode: String,
    pub fast_spoke: bool,
    pub wake_actors: bool,
    pub cancel_speech: bool,
    pub coalesce_grace_ms: u64,
    pub profile: String,
    pub router_result: Option<Value>,
    pub router_us: u64,
    #[serde(default)]
    pub room: Vec<String>,
    #[serde(default)]
    pub called_by_name: bool,
    pub target_actors: Vec<String>,
}

impl TurnDecision {
    pub fn silent_ack_reason(&self) -> String {
        if self.text.trim().is_empty() {
            "empty_utterance".to_string()
        } else {
            "not_addressed".to_string()
        }
    }
}

/// Load acoustic turn-release timing profile & `ai_interruption_mode` from `turn-routing.json`.
pub fn load_turn_release_profile(
    discovery_roots: &[PathBuf],
    profile_override: Option<&str>,
) -> TurnReleaseProfile {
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
    if let Some(ftp) = val
        .get("fast_tier_policy")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        profile.fast_tier_policy = ftp.to_string();
    }
    if let Some(tr) = val.get("turn_release") {
        let wanted = profile_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| tr.get("default_profile").and_then(|v| v.as_str()).map(str::trim))
            .unwrap_or("snappy");
        if let Some(p) = tr.get("profiles").and_then(|m| m.get(wanted)) {
            profile.profile_id = wanted.to_string();
            if let Some(v) = p.get("coalesce_grace_ms").and_then(|v| v.as_u64()) {
                profile.coalesce_grace_ms = v;
            }
            if let Some(v) = p.get("vad_min_hangover_ms").and_then(|v| v.as_u64()) {
                profile.vad_min_hangover_ms = v;
                profile.turn_release_hangover_ms = v;
            }
            if let Some(v) = p.get("incomplete_hold_ms").and_then(|v| v.as_u64()) {
                profile.incomplete_hold_ms = v;
            }
            if let Some(arr) = p.get("early_pause_ticks_ms").and_then(|v| v.as_array()) {
                let ticks: Vec<u64> = arr.iter().filter_map(|v| v.as_u64()).collect();
                if !ticks.is_empty() {
                    profile.early_pause_ticks_ms = ticks;
                }
            }
        }
        if let Some(v) = tr.get("turn_release_silence_floor_ms").and_then(|v| v.as_u64()) {
            profile.turn_release_silence_floor_ms = v;
        }
        if let Some(v) = tr.get("turn_release_hangover_ms").and_then(|v| v.as_u64()) {
            profile.turn_release_hangover_ms = v;
        }
        if let Some(v) = tr.get("clause_smart_turn_threshold").and_then(|v| v.as_f64()) {
            profile.clause_smart_turn_threshold = v as f32;
        }
        if let Some(v) = tr.get("turn_release_smart_turn_threshold").and_then(|v| v.as_f64()) {
            profile.turn_release_smart_turn_threshold = v as f32;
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

/// Evaluate a spoken or typed turn structurally through `libturn_router.dylib` (phonetic name + room focus).
/// Zero hardcoded natural-language phrase lists: every non-empty utterance routes to the targeted peer(s)'
/// backing AI harness so intelligence handles any language or phrasing natively.
pub fn route_voice_turn(
    state: &ServiceState,
    profile: &TurnReleaseProfile,
    text: &str,
) -> TurnDecision {
    route_what_was_said_to(state, profile, text, &state.targeted_actor_ids_snapshot())
}

/// The same, when the person had chosen these AIs while they said it.
pub fn route_what_was_said_to(
    state: &ServiceState,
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
            router_result: None,
            router_us: t0.elapsed().as_micros() as u64,
            room: chosen.to_vec(),
            called_by_name: false,
            target_actors: Vec::new(),
        };
    }

    let actors_val = state.list_actors(None);
    let rows = actors_val["actors"].as_array().map_or(&[][..], Vec::as_slice);
    let router_res = state.spoken_route(rows, trimmed, Some(&profile.fast_tier_policy));
    let Takers {
        who: target_actors,
        room,
        called_by_name,
        ..
    } = state.takers(rows, chosen, router_res.as_ref());
    let written = router_res
        .as_ref()
        .and_then(|route| route["line"].as_str())
        .unwrap_or(trimmed);

    let explicitly_picked_nobody = !chosen.is_empty() && !crate::hub_ops::is_somebody(chosen);
    let is_for_nobody = explicitly_picked_nobody && !crate::hub_ops::is_somebody(&target_actors);
    let has_targets = !target_actors.is_empty() && !is_for_nobody;
    let (action, ack_mode, fast_spoke, wake_actors) = if is_for_nobody {
        (
            "stay_quiet".to_string(),
            "silent_ack".to_string(),
            false,
            false,
        )
    } else if profile.fast_tier_policy == "silent_ack" {
        (
            if has_targets { "real_work" } else { "answer_now" }.to_string(),
            "silent_ack".to_string(),
            false,
            has_targets,
        )
    } else if has_targets {
        (
            "ack_and_deliver".to_string(),
            "ack_and_deliver".to_string(),
            true,
            true,
        )
    } else {
        (
            "answer_now".to_string(),
            "answer_now".to_string(),
            true,
            false,
        )
    };

    TurnDecision {
        text: written.to_string(),
        action,
        ack_mode,
        fast_spoke,
        wake_actors,
        cancel_speech: false,
        coalesce_grace_ms: profile.coalesce_grace_ms,
        profile: profile.profile_id.clone(),
        room,
        called_by_name,
        router_result: router_res,
        router_us: t0.elapsed().as_micros() as u64,
        target_actors,
    }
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sentence_end_and_question_are_script_agnostic() {
        assert!(ends_a_sentence("Hello."));
        assert!(ends_a_sentence("Sal de la llamada."));
        assert!(ends_a_sentence("終わりました。"));
        assert!(!ends_a_sentence("wait..."));
        assert!(asks("Are you there?"));
        assert!(asks("本当に？"));
    }

    #[test]
    fn natural_multilingual_and_short_affirmative_never_dropped() {
        let dir = std::env::temp_dir().join(format!("xdive-tp-l244-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            enable_native_engines: false,
            http_port: 0,
            auto_approve_rules_path: dir.join("rules.json"),
            ..Default::default()
        });
        state
            .register_present("peer:lisa", serde_json::json!({ "name": "Lisa" }).as_object().unwrap())
            .unwrap();
        let profile = TurnReleaseProfile::default();
        for utterance in [
            "okay",
            "yeah",
            "Lisa, get off the call",
            "Lisa, puedes salir de la llamada",
            "I am standing on a boat dock talking about quiet mode",
            "don't stop the server yet",
            "let me grab my coffee and think out loud about this bug",
        ] {
            let dec = route_what_was_said_to(&state, &profile, utterance, &["peer:lisa".to_string()]);
            assert_ne!(dec.action, "stay_quiet", "must not drop {utterance:?}");
            assert_ne!(dec.action, "end_call", "must not hijack {utterance:?}");
            assert_ne!(dec.action, "mute_mic", "must not hijack {utterance:?}");
            assert_eq!(dec.target_actors, vec!["peer:lisa".to_string()]);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
