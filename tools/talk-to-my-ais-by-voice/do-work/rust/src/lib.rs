//! Native Rust unified `TurnRouter` for `talk-to-my-ais-by-voice`.
//!
//! Replaces 5 competing Python routers (`fan_out`, `hearing`, `answer` early-return,
//! `live_actors` one-off, `session.start` fallback) with ONE pure, `<0.5 ms`,
//! DATA-driven set-algebra router resolving `T subseteq ActiveActors` (`0, 1, K, All`)
//! and keeping `AckMode` orthogonal to `DeliverySet` so fast-tier replies NEVER
//! silently cancel waking/delivering to connected actors.

use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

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
pub struct RoutingConfig {
    pub default_scope: String,
    pub conversation_s: f64,
    pub fast_tier_policy: String,
    pub session_id_keys: Vec<String>,
    pub hand_out: HandOutRule,
    pub all_actor_patterns: Vec<String>,
    pub fit: FitRule,
    pub intent_patterns: IntentPatterns,
}

impl Default for RoutingConfig {
    fn default() -> Self {
        Self {
            default_scope: "all_on_call".to_string(),
            conversation_s: 180.0,
            fast_tier_policy: "ack_and_deliver".to_string(),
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

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TargetDecision {
    pub id: String,
    pub name: String,
    pub transport: String,
    pub client_id: Option<String>,
    pub matched_by: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RoutePlan {
    pub kind: String,
    pub ack_mode: String,
    pub targets: Vec<TargetDecision>,
    pub hand_out_tasks: Vec<String>,
    pub ambiguous_names: Vec<String>,
    pub fallback_to_planner: bool,
    pub intent: IntentClassification,
    pub reason: String,
    pub elapsed_us: u64,
}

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
        if guard.len() > 2048 {
            guard.clear();
        }
        guard.insert(pattern.to_string(), built.clone());
    }
    built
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

fn to_target(actor: &ActorEntry, matched_by: &str) -> TargetDecision {
    TargetDecision {
        id: actor.id.clone(),
        name: actor.name.clone(),
        transport: actor.transport.clone(),
        client_id: actor.client_id.clone(),
        matched_by: matched_by.to_string(),
    }
}

fn active_actors(actors: &[ActorEntry]) -> Vec<&ActorEntry> {
    actors
        .iter()
        .filter(|a| a.status.as_deref() != Some("dissolving"))
        .collect()
}

fn on_call_actors<'a>(actors: &[&'a ActorEntry]) -> Vec<&'a ActorEntry> {
    actors.iter().copied().filter(|a| a.on_call).collect()
}

fn select_ack_mode(config: &RoutingConfig, intent: &IntentClassification, explicit_multi_or_pinned: bool) -> String {
    let policy = config.fast_tier_policy.trim().to_ascii_lowercase();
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
    "ack_and_deliver".to_string()
}

pub fn route_turn(req: &RouteRequest) -> RoutePlan {
    let t0 = Instant::now();
    let cfg = &req.config;
    let active = active_actors(&req.actors);
    let intent = classify_intent(&req.text, &cfg.intent_patterns);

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
            intent: intent.clone(),
            reason: reason.to_string(),
            elapsed_us: t0.elapsed().as_micros() as u64,
        }
    };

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
            let routable: Vec<TargetDecision> = active
                .iter()
                .filter(|a| a.has_route || a.transport == "socket")
                .map(|a| to_target(a, "hand_out"))
                .collect();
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
        let on_call = on_call_actors(&active);
        let pool = if !on_call.is_empty() { on_call } else { active.clone() };
        if !pool.is_empty() {
            let targets: Vec<TargetDecision> = pool.iter().map(|a| to_target(a, "broadcast")).collect();
            let ack = select_ack_mode(cfg, &intent, true);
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
        let mut targets = Vec::new();
        for (_, _, actor) in name_hits {
            if seen.insert(actor.id.clone()) {
                targets.push(to_target(actor, "addressed_name"));
            }
        }
        let explicit_multi = targets.len() >= 2;
        let ack = select_ack_mode(cfg, &intent, explicit_multi);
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
        let targets: Vec<TargetDecision> = if is_all_token {
            let on_call = on_call_actors(&active);
            let pool = if !on_call.is_empty() { on_call } else { active.clone() };
            pool.iter().map(|a| to_target(a, "ui_selected_all")).collect()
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
                .map(|a| to_target(a, "ui_selected"))
                .collect()
        };
        if !targets.is_empty() {
            let ack = select_ack_mode(cfg, &intent, true);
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
    let on_call = on_call_actors(&active);
    if !on_call.is_empty() {
        let scope = cfg.default_scope.trim().to_ascii_lowercase();
        let ack = select_ack_mode(cfg, &intent, false);

        // Topic/work fit on spoken utterances when configured
        if req.spoken && scope == "work_fit" {
            let stop: HashSet<String> = cfg.fit.stop_words.iter().map(|w| w.to_lowercase()).collect();
            let line_words: HashSet<String> = word_tokens(&req.text)
                .into_iter()
                .filter(|w| w.chars().count() >= cfg.fit.min_chars.max(1) && !stop.contains(w))
                .collect();
            if !line_words.is_empty() {
                let fitted: Vec<TargetDecision> = on_call
                    .iter()
                    .filter(|a| {
                        let blob = format!("{} {}", a.working_on.as_deref().unwrap_or(""), a.name);
                        word_tokens(&blob).iter().any(|w| line_words.contains(w))
                    })
                    .map(|a| to_target(a, "work_fit"))
                    .collect();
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

        // Default `all_on_call`: deliver to ALL connected on-call actors (1 -> that 1, K -> all K)!
        let targets: Vec<TargetDecision> = on_call.iter().map(|a| to_target(a, "all_on_call")).collect();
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
    let ack = select_ack_mode(cfg, &intent, false);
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
/// `ptr` must be a pointer returned by `turn_router_route_json` (or null).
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
            transport: transport.to_string(),
            on_call,
            waiting: false,
            active: 100.0,
            working_on: None,
            status: Some("working".to_string()),
            has_route: true,
        }
    }

    #[test]
    fn explicit_single_and_multi_names_and_broadcast_resolve_exact_sets() {
        let cfg = load_shipped_config();
        let actors = vec![
            actor("a1", "Neon", true, "socket"),
            actor("a2", "Claude", true, "socket"),
            actor("a3", "Codex", false, "inbox"),
        ];

        // Single explicit name -> Neon, ack_and_deliver (NEVER skipped slow wake!)
        let r1 = route_turn(&RouteRequest {
            text: "Neon, fix the voice router".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r1.kind, "addressed");
        assert_eq!(r1.ack_mode, "ack_and_deliver");
        assert_eq!(r1.targets.len(), 1);
        assert_eq!(r1.targets[0].id, "a1");

        // Multi explicit names across transports -> Neon + Codex!
        let r2 = route_turn(&RouteRequest {
            text: "Neon and Codex check the tests".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r2.kind, "addressed");
        assert_eq!(r2.ack_mode, "ack_and_deliver");
        assert_eq!(
            r2.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a3"]
        );

        // Broadcast "everyone" -> all on-call actors (a1, a2)
        let r3 = route_turn(&RouteRequest {
            text: "Hey everyone, give me a quick status".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r3.kind, "broadcast");
        assert_eq!(r3.ack_mode, "ack_and_deliver");
        assert_eq!(
            r3.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a2"]
        );
    }

    #[test]
    fn ui_selected_subset_and_empty_all_on_call_work_and_never_swallow_real_commands() {
        let cfg = load_shipped_config();
        let actors = vec![
            actor("a1", "Neon", true, "socket"),
            actor("a2", "Claude", true, "socket"),
            actor("a3", "Codex", true, "socket"),
        ];

        // UI selected subset [a1, a3]
        let r_sub = route_turn(&RouteRequest {
            text: "check why the build failed".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: vec!["a1".to_string(), "a3".to_string()],
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r_sub.kind, "selected");
        assert_eq!(r_sub.ack_mode, "ack_and_deliver");
        assert_eq!(
            r_sub.targets.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            vec!["a1", "a3"]
        );

        // UI selected empty ([] = ALL) -> delivers to ALL 3 on-call actors!
        let r_all = route_turn(&RouteRequest {
            text: "i am saying so many words".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r_all.kind, "default");
        assert_eq!(r_all.ack_mode, "ack_and_deliver");
        assert_eq!(r_all.targets.len(), 3);
        assert!(r_all.elapsed_us < 2_000, "routing took {} us", r_all.elapsed_us);
    }

    #[test]
    fn pure_checkin_and_cursor_query_get_local_only_ack_mode_while_work_always_delivers() {
        let cfg = load_shipped_config();
        let actors = vec![actor("a1", "Clive", true, "socket")];

        let r_checkin = route_turn(&RouteRequest {
            text: "Clive, can you hear me".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r_checkin.ack_mode, "local_only");
        assert!(r_checkin.intent.is_voice_checkin);

        let r_cursor = route_turn(&RouteRequest {
            text: "Do you see my cursor?".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors: actors.clone(),
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg.clone(),
        });
        assert_eq!(r_cursor.ack_mode, "local_only");
        assert!(r_cursor.intent.is_cursor_query);

        let r_work = route_turn(&RouteRequest {
            text: "Clive, run the full build".to_string(),
            spoken: true,
            addressed_only: false,
            ui_selected_ids: Vec::new(),
            actors,
            conversation_actor_id: None,
            conversation_age_s: None,
            config: cfg,
        });
        assert_eq!(r_work.ack_mode, "ack_and_deliver");
        assert_eq!(r_work.targets.len(), 1);
    }
}
