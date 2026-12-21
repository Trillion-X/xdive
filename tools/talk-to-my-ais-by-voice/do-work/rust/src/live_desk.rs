//! Live Desk: Pattern 30 bounded multimodal `VecDeque` hot ring buffer + Pattern 81 pluggable
//! fail-closed nuance gate & open effect registry.
//!
//! Full Rust port of `server/live_desk.py` + `read-data/live-desk.json`:
//! - Zero closed modality/effect/model enums; every rule, threshold, abstain band, scorer chain
//!   entry, and proactive trigger is open DATA.
//! - Monotonic conversation window (`Instant` / high-water monotonic ms — immune to wall-clock rollback).
//! - Built-in scorers: `rules_fastpath`, `onnx_speaker_verify` (cosine similarity + taint propagation),
//!   `http_or_local_classifier` (heterogeneous prob/label extraction), plus runtime `register_nuance_scorer()`.
//! - Built-in effects: `stay_quiet`, `act_now`, `steer_worker`, `cancel_worker`, `hand_out_worker`,
//!   `coalesce_pending`, plus runtime `register_effect()`.

use crate::error::VoiceDeskError;
use crate::find_name_match;
use regex::RegexBuilder;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::Instant;

pub const DEFAULT_LIVE_DESK_JSON: &str = include_str!("../../../read-data/live-desk.json");

pub const DEFAULT_MAX_EVENTS: usize = 256;
pub const DEFAULT_WINDOW_MS: u64 = 300_000;
pub const DEFAULT_MAX_TEXT_CHARS: usize = 2000;
pub const DEFAULT_MAX_BYTES: usize = 524_288;
pub const DEFAULT_ATTACH_MAX_ITEMS: usize = 12;
pub const DEFAULT_ATTACH_MAX_CHARS: usize = 2400;
pub const DEFAULT_CONVERSATION_WINDOW_MS: u64 = 45_000;

/// Pure-Rust cosine similarity for speaker embeddings.
pub fn cosine_similarity(vec_a: &[f64], vec_b: &[f64]) -> Result<f64, VoiceDeskError> {
    if vec_a.is_empty() || vec_a.len() != vec_b.len() {
        return Err(VoiceDeskError::InvalidConfig {
            field: "embedding".to_string(),
            reason: "embedding vectors must be non-empty and of equal length".to_string(),
        });
    }
    let mut dot = 0.0f64;
    let mut na = 0.0f64;
    let mut nb = 0.0f64;
    for (&a, &b) in vec_a.iter().zip(vec_b.iter()) {
        dot += a * b;
        na += a * a;
        nb += b * b;
    }
    if na <= 0.0 || nb <= 0.0 {
        return Ok(0.0);
    }
    Ok((dot / (na.sqrt() * nb.sqrt())).clamp(-1.0, 1.0))
}

fn any_pattern_matches(patterns: &[String], text: &str) -> bool {
    if text.is_empty() || patterns.is_empty() {
        return false;
    }
    for pat in patterns {
        let p = pat.trim();
        if p.is_empty() {
            continue;
        }
        if let Ok(re) = RegexBuilder::new(p).case_insensitive(true).build() {
            if re.is_match(text) {
                return true;
            }
        }
    }
    false
}

fn match_actor_name(text: &str, known_actors: &[String]) -> Option<String> {
    if text.is_empty() || known_actors.is_empty() {
        return None;
    }
    let mut best: Option<(usize, isize, String)> = None;
    for raw in known_actors {
        let name = raw.trim();
        if name.is_empty() {
            continue;
        }
        if let Some(pos) = find_name_match(name, text) {
            let cand = (pos, -(name.len() as isize), name.to_string());
            let better = match &best {
                None => true,
                Some(b) => (cand.0, cand.1) < (b.0, b.1),
            };
            if better {
                best = Some(cand);
            }
        }
    }
    best.map(|b| b.2)
}

fn str_vec_from(v: Option<&Value>) -> Vec<String> {
    v.and_then(|x| x.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|i| i.as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

fn parse_band(v: Option<&Value>) -> Option<(f64, f64)> {
    let arr = v?.as_array()?;
    if arr.len() != 2 {
        return None;
    }
    let a = arr[0].as_f64()?;
    let b = arr[1].as_f64()?;
    if a.is_finite() && b.is_finite() {
        Some((a.min(b), a.max(b)))
    } else {
        None
    }
}

fn in_band(score: Option<f64>, band: Option<(f64, f64)>) -> bool {
    match (score, band) {
        (Some(s), Some((lo, hi))) => s >= lo && s <= hi,
        _ => false,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveDeskEvent {
    pub seq: u64,
    pub monotonic_ms: u64,
    pub actor: String,
    pub modality: String,
    pub text: String,
    pub payload_ref: Option<String>,
    pub context_refs: Vec<String>,
}

impl LiveDeskEvent {
    pub fn approx_bytes(&self) -> usize {
        let mut b = 64 + self.actor.len() + self.modality.len() + self.text.len();
        if let Some(ref pr) = self.payload_ref {
            b += pr.len();
        }
        for r in &self.context_refs {
            b += r.len();
        }
        b
    }
}

/// Pattern 30: Bounded O(hot working set) append-only `VecDeque` multimodal ring buffer.
pub struct HotRingBuffer {
    pub max_events: usize,
    pub window_ms: u64,
    pub max_text_chars: usize,
    pub max_bytes: usize,
    origin: Instant,
    events: VecDeque<LiveDeskEvent>,
    seq: u64,
    last_ms: Option<u64>,
    total_bytes: usize,
}

impl HotRingBuffer {
    pub fn new(
        max_events: usize,
        window_ms: u64,
        max_text_chars: usize,
        max_bytes: usize,
    ) -> Self {
        Self {
            max_events: max_events.max(1),
            window_ms,
            max_text_chars: max_text_chars.max(32),
            max_bytes: max_bytes.max(1024),
            origin: Instant::now(),
            events: VecDeque::new(),
            seq: 0,
            last_ms: None,
            total_bytes: 0,
        }
    }

    pub fn now_ms(&mut self) -> u64 {
        let raw = self.origin.elapsed().as_millis() as u64;
        let eff = match self.last_ms {
            Some(prev) if raw < prev => prev,
            _ => raw,
        };
        self.last_ms = Some(eff);
        eff
    }

    pub fn append(
        &mut self,
        actor: &str,
        modality: &str,
        text: &str,
        payload_ref: Option<&str>,
        context_refs: &[String],
        monotonic_ms: Option<u64>,
    ) -> LiveDeskEvent {
        let clean_actor = {
            let a = actor.trim();
            if a.is_empty() { "person" } else { a }.to_string()
        };
        let clean_mod = {
            let m = modality.trim();
            if m.is_empty() { "unknown" } else { m }.to_string()
        };
        let mut clean_text = text.trim().to_string();
        if clean_text.chars().count() > self.max_text_chars {
            let cut: String = clean_text
                .chars()
                .take(self.max_text_chars.saturating_sub(1))
                .collect();
            clean_text = format!("{}…", cut.trim_end());
        }
        let clean_ref = payload_ref
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let clean_ctx: Vec<String> = context_refs
            .iter()
            .map(|r| r.trim().to_string())
            .filter(|r| !r.is_empty())
            .collect();

        let now = match monotonic_ms {
            Some(m) => m.max(self.last_ms.unwrap_or(0)),
            None => self.now_ms(),
        };
        self.last_ms = Some(now);
        self.seq += 1;

        let ev = LiveDeskEvent {
            seq: self.seq,
            monotonic_ms: now,
            actor: clean_actor,
            modality: clean_mod,
            text: clean_text,
            payload_ref: clean_ref,
            context_refs: clean_ctx,
        };
        self.total_bytes += ev.approx_bytes();
        self.events.push_back(ev.clone());

        while self.events.len() > self.max_events {
            if let Some(evicted) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.approx_bytes());
            }
        }
        while self.total_bytes > self.max_bytes && self.events.len() > 1 {
            if let Some(evicted) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(evicted.approx_bytes());
            }
        }
        ev
    }

    pub fn recent_events(
        &mut self,
        window_ms: Option<u64>,
        modalities: Option<&[String]>,
        limit: Option<usize>,
        exclude_seq: Option<u64>,
    ) -> Vec<LiveDeskEvent> {
        let now = self.now_ms();
        let eff_win = window_ms.unwrap_or(self.window_ms);
        let mod_set: Option<HashSet<&str>> = modalities
            .map(|arr| arr.iter().map(|m| m.trim()).filter(|m| !m.is_empty()).collect());

        let mut matched: Vec<LiveDeskEvent> = self
            .events
            .iter()
            .filter(|ev| {
                if exclude_seq == Some(ev.seq) {
                    return false;
                }
                if now.saturating_sub(ev.monotonic_ms) > eff_win {
                    return false;
                }
                if let Some(ref ms) = mod_set {
                    if !ms.contains(ev.modality.as_str()) {
                        return false;
                    }
                }
                true
            })
            .cloned()
            .collect();
        if let Some(lim) = limit {
            if matched.len() > lim {
                matched = matched.split_off(matched.len() - lim);
            }
        }
        matched
    }

    pub fn recent_context(
        &mut self,
        window_ms: Option<u64>,
        modalities: Option<&[String]>,
        max_items: usize,
        max_chars: usize,
        exclude_seq: Option<u64>,
    ) -> Value {
        let now = self.now_ms();
        let eff_win = window_ms.unwrap_or(self.window_ms);
        let mut events = self.recent_events(Some(eff_win), modalities, Some(max_items), exclude_seq);
        let mut lines: Vec<String> = events
            .iter()
            .map(|ev| {
                let age_s = now.saturating_sub(ev.monotonic_ms) / 1000;
                let ref_part = ev
                    .payload_ref
                    .as_deref()
                    .map(|r| format!(" (ref={r})"))
                    .unwrap_or_default();
                let ctx_part = if ev.context_refs.is_empty() {
                    String::new()
                } else {
                    format!(" [refs={}]", ev.context_refs.join(","))
                };
                format!(
                    "[{} -{age_s}s] {}: {}{ref_part}{ctx_part}",
                    ev.modality, ev.actor, ev.text
                )
            })
            .collect();

        while lines.len() > 1
            && lines.iter().map(|l| l.chars().count() + 1).sum::<usize>() > max_chars
        {
            lines.remove(0);
            events.remove(0);
        }
        let mut summary = lines.join("\n");
        if summary.chars().count() > max_chars {
            summary = summary
                .chars()
                .rev()
                .take(max_chars)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect();
        }
        let mut mods: Vec<String> = events
            .iter()
            .map(|e| e.modality.clone())
            .collect::<HashSet<_>>()
            .into_iter()
            .collect();
        mods.sort();

        json!({
            "window_ms": eff_win,
            "now_monotonic_ms": now,
            "count": events.len(),
            "modalities": mods,
            "events": events,
            "summary": summary,
        })
    }

    pub fn clear(&mut self) {
        self.events.clear();
        self.total_bytes = 0;
    }

    pub fn len(&self) -> usize {
        self.events.len()
    }

    pub fn is_empty(&self) -> bool {
        self.events.is_empty()
    }

    pub fn last_seq(&self) -> u64 {
        self.seq
    }

    pub fn stats(&self) -> Value {
        json!({
            "size": self.events.len(),
            "max_events": self.max_events,
            "bytes": self.total_bytes,
            "max_bytes": self.max_bytes,
            "window_ms": self.window_ms,
            "last_seq": self.seq,
        })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NuanceDecision {
    pub effect: String,
    pub reason: String,
    pub event: LiveDeskEvent,
    pub addressed_actor: Option<String>,
    pub conversation_active: bool,
    pub conversation_remaining_ms: u64,
    pub hot_context: Option<Value>,
    pub references_prior_context: bool,
    pub should_wake: bool,
    pub metadata: Value,
}

#[derive(Debug, Clone)]
pub struct ScorerInput {
    pub text: String,
    pub modality: String,
    pub actor: String,
    pub source: String,
    pub surface: Option<String>,
    pub addressed_actor: Option<String>,
    pub known_actors: Vec<String>,
    pub conversation_active: bool,
    pub conversation_actor: Option<String>,
    pub conversation_remaining_ms: u64,
    pub quiet_by_default: bool,
    pub explicit_trigger: bool,
    pub references_prior_context: bool,
    pub obs_live: bool,
    pub camera_gaze: Option<String>,
    pub speaker_similarity: Option<f64>,
    pub speaker_embedding: Option<Vec<f64>>,
    pub enrolled_embedding: Option<Vec<f64>>,
    pub recent_events_count: usize,
    pub event: LiveDeskEvent,
    pub features: Map<String, Value>,
    pub scorer_config: Value,
    pub desk_config: Value,
    pub recent_screen_seq: Option<u64>,
}

#[derive(Debug, Clone, Default)]
pub struct ScorerResult {
    pub scorer_id: String,
    pub model_ref: String,
    pub probs: HashMap<String, f64>,
    pub confidence: Option<f64>,
    pub verdict: Option<String>,
    pub effect: Option<String>,
    pub reason: String,
    pub latency_ms: f64,
    pub provenance: String,
    pub speaker_similarity: Option<f64>,
    pub short_circuit: bool,
    pub extra: Map<String, Value>,
}

pub trait NuanceScorer: Send + Sync {
    fn score(&self, inp: &ScorerInput) -> Result<ScorerResult, VoiceDeskError>;
}

pub trait EffectHandler: Send + Sync {
    fn handle(&self, decision: &NuanceDecision, context: &Value) -> Value;
}

fn make_metadata(
    scorer_id: &str,
    model_ref: &str,
    confidence: f64,
    latency_ms: f64,
    provenance: &str,
    extra: Option<&Map<String, Value>>,
) -> Value {
    let mut m = Map::new();
    m.insert("scorer_id".to_string(), Value::String(scorer_id.to_string()));
    m.insert("model_ref".to_string(), Value::String(model_ref.to_string()));
    m.insert(
        "confidence".to_string(),
        Value::from((confidence * 1_000_000.0).round() / 1_000_000.0),
    );
    m.insert(
        "latency_ms".to_string(),
        Value::from((latency_ms.max(0.0) * 10_000.0).round() / 10_000.0),
    );
    m.insert("provenance".to_string(), Value::String(provenance.to_string()));
    if let Some(ex) = extra {
        for (k, v) in ex {
            m.entry(k.clone()).or_insert_with(|| v.clone());
        }
    }
    Value::Object(m)
}

/// Built-in <1ms DATA-driven `rules_fastpath` scorer.
struct RulesFastpathScorer;

impl NuanceScorer for RulesFastpathScorer {
    fn score(&self, inp: &ScorerInput) -> Result<ScorerResult, VoiceDeskError> {
        let scfg = &inp.scorer_config;
        let dcfg = &inp.desk_config;
        let ng = dcfg.get("nuance_gate").unwrap_or(&Value::Null);
        let feats = scfg.get("features").unwrap_or(&Value::Null);
        let pt_cfg = dcfg.get("proactive_triggers").unwrap_or(&Value::Null);

        let model_ref = scfg
            .get("model_ref")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let scorer_id = scfg
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("rules_fastpath")
            .to_string();

        let lens_values: HashSet<String> = str_vec_from(feats.get("camera_gaze_lens_values"))
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();
        let gaze_is_lens = inp
            .camera_gaze
            .as_deref()
            .map(|g| lens_values.contains(&g.trim().to_lowercase()))
            .unwrap_or(false);
        let livestream_mode = inp.obs_live || gaze_is_lens;

        let is_monologue_text =
            any_pattern_matches(&str_vec_from(ng.get("monologue_patterns")), &inp.text);
        let is_direct_cmd =
            any_pattern_matches(&str_vec_from(feats.get("direct_command_patterns")), &inp.text);

        let always_active: HashSet<String> =
            str_vec_from(ng.get("always_active_modalities")).into_iter().collect();
        let explicit_sources: HashSet<String> = str_vec_from(ng.get("explicit_sources"))
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();

        let f_opt = |k: &str| feats.get(k).and_then(|v| v.as_f64());

        // 1. Explicit triggers
        if inp.addressed_actor.is_some() {
            let conf = f_opt("addressed_by_name_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("addressed".to_string(), conf),
                    ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
                ]),
                confidence: Some(conf),
                verdict: Some("wake".to_string()),
                reason: "addressed_by_name".to_string(),
                provenance: format!("{scorer_id}:addressed_by_name"),
                ..Default::default()
            });
        }
        if always_active.contains(&inp.modality) {
            let conf = f_opt("explicit_modality_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("addressed".to_string(), conf),
                    ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
                ]),
                confidence: Some(conf),
                verdict: Some("wake".to_string()),
                reason: format!("explicit_modality:{}", inp.modality),
                provenance: format!("{scorer_id}:explicit_modality"),
                ..Default::default()
            });
        }
        if explicit_sources.contains(&inp.source) {
            let conf = f_opt("explicit_source_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("addressed".to_string(), conf),
                    ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
                ]),
                confidence: Some(conf),
                verdict: Some("wake".to_string()),
                reason: format!("explicit_source:{}", inp.source),
                provenance: format!("{scorer_id}:explicit_source"),
                ..Default::default()
            });
        }

        // 2. Livestream / camera-lens monologue mode
        if livestream_mode {
            let direct_override = scfg
                .get("direct_command_override_in_livestream")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            if direct_override && (is_direct_cmd || inp.references_prior_context) && !is_monologue_text {
                let conf = f_opt("direct_command_score").unwrap_or(1.0);
                return Ok(ScorerResult {
                    scorer_id: scorer_id.clone(),
                    model_ref,
                    probs: HashMap::from([
                        ("addressed".to_string(), conf),
                        ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
                    ]),
                    confidence: Some(conf),
                    verdict: Some("wake".to_string()),
                    reason: "direct_command_in_livestream".to_string(),
                    provenance: format!("{scorer_id}:direct_command_in_livestream"),
                    ..Default::default()
                });
            }
            let mut mono_parts = Vec::new();
            if inp.obs_live {
                if let Some(s) = f_opt("obs_live_monologue_score") {
                    mono_parts.push(s);
                }
            }
            if gaze_is_lens {
                if let Some(s) = f_opt("camera_gaze_lens_monologue_score") {
                    mono_parts.push(s);
                }
            }
            if is_monologue_text {
                if let Some(s) = f_opt("monologue_pattern_score") {
                    mono_parts.push(s);
                }
            }
            let mut mono_score = mono_parts.iter().copied().fold(0.0f64, f64::max);
            if mono_parts.len() >= 2 {
                let bonus = f_opt("livestream_combined_bonus").unwrap_or(0.0);
                let max_mono = f_opt("max_monologue_score").unwrap_or(0.99);
                mono_score = (mono_score + bonus).min(max_mono);
            }
            let reason = if inp.obs_live && gaze_is_lens {
                "livestream_camera_monologue"
            } else if gaze_is_lens {
                "camera_gaze_lens_monologue"
            } else {
                "obs_live_monologue"
            };
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("monologue_or_camera".to_string(), mono_score),
                    ("addressed".to_string(), (1.0 - mono_score).max(0.0)),
                ]),
                confidence: Some(mono_score),
                verdict: Some("stay_quiet".to_string()),
                reason: reason.to_string(),
                provenance: format!("{scorer_id}:{reason}"),
                short_circuit: scfg
                    .get("short_circuit_on_monologue")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true),
                ..Default::default()
            });
        }

        // 3. Monologue text cue
        if is_monologue_text {
            let mono_score = f_opt("monologue_pattern_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("monologue_or_camera".to_string(), mono_score),
                    ("addressed".to_string(), (1.0 - mono_score).max(0.0)),
                ]),
                confidence: Some(mono_score),
                verdict: Some("stay_quiet".to_string()),
                reason: "monologue_cue".to_string(),
                provenance: format!("{scorer_id}:monologue_cue"),
                short_circuit: scfg
                    .get("short_circuit_on_monologue")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true),
                ..Default::default()
            });
        }

        // 4. Proactive screen-delta + voice co-occurrence
        if !inp.conversation_active
            && inp.quiet_by_default
            && pt_cfg.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false)
        {
            if let Some(co_cfg) = pt_cfg.get("screen_delta_voice_cooccurrence") {
                if co_cfg.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false) {
                    if let Some(screen_seq) = inp.recent_screen_seq {
                        let voice_mods: HashSet<String> =
                            str_vec_from(co_cfg.get("voice_modalities")).into_iter().collect();
                        let min_chars =
                            co_cfg.get("min_voice_chars").and_then(|v| v.as_u64()).unwrap_or(0)
                                as usize;
                        let deictics = str_vec_from(co_cfg.get("deictic_patterns"));
                        if (voice_mods.is_empty() || voice_mods.contains(&inp.modality))
                            && inp.text.len() >= min_chars
                            && (deictics.is_empty() || any_pattern_matches(&deictics, &inp.text))
                        {
                            let conf = co_cfg.get("confidence").and_then(|v| v.as_f64()).unwrap_or(1.0);
                            let eff = co_cfg
                                .get("effect")
                                .and_then(|v| v.as_str())
                                .or_else(|| pt_cfg.get("default_effect").and_then(|v| v.as_str()))
                                .unwrap_or("act_now")
                                .to_string();
                            let should_wake = co_cfg
                                .get("should_wake")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(true);
                            let mut extra = Map::new();
                            extra.insert("screen_event_seq".to_string(), Value::from(screen_seq));
                            return Ok(ScorerResult {
                                scorer_id: format!("{scorer_id}:proactive_cooccurrence"),
                                model_ref: pt_cfg
                                    .get("model_ref")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or(&model_ref)
                                    .to_string(),
                                probs: HashMap::from([("addressed".to_string(), conf)]),
                                confidence: Some(conf),
                                verdict: Some(if should_wake { "wake" } else { "stay_quiet" }.to_string()),
                                effect: Some(eff),
                                reason: co_cfg
                                    .get("reason")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("proactive:screen_delta_voice_cooccurrence")
                                    .to_string(),
                                provenance: "proactive_trigger:screen_delta_voice_cooccurrence"
                                    .to_string(),
                                extra,
                                ..Default::default()
                            });
                        }
                    }
                }
            }
        }

        // 5. Unaddressed ambient outside conversation window when quiet_by_default
        if !inp.conversation_active && inp.quiet_by_default {
            let mono_score = f_opt("unaddressed_ambient_monologue_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("monologue_or_camera".to_string(), mono_score),
                    ("addressed".to_string(), (1.0 - mono_score).max(0.0)),
                ]),
                confidence: Some(mono_score),
                verdict: Some("stay_quiet".to_string()),
                reason: "unaddressed_ambient".to_string(),
                provenance: format!("{scorer_id}:unaddressed_ambient"),
                ..Default::default()
            });
        }

        // 6. Inside monotonic conversation window
        if inp.conversation_active {
            let conf = f_opt("conversation_window_score").unwrap_or(1.0);
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                probs: HashMap::from([
                    ("addressed".to_string(), conf),
                    ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
                ]),
                confidence: Some(conf),
                verdict: Some("wake".to_string()),
                reason: "conversation_window".to_string(),
                provenance: format!("{scorer_id}:conversation_window"),
                ..Default::default()
            });
        }

        // 7. Open listening
        let conf = f_opt("open_listening_score").unwrap_or(1.0);
        Ok(ScorerResult {
            scorer_id: scorer_id.clone(),
            model_ref,
            probs: HashMap::from([
                ("addressed".to_string(), conf),
                ("monologue_or_camera".to_string(), (1.0 - conf).max(0.0)),
            ]),
            confidence: Some(conf),
            verdict: Some("wake".to_string()),
            reason: "open_listening".to_string(),
            provenance: format!("{scorer_id}:open_listening"),
            ..Default::default()
        })
    }
}

/// Built-in DATA-parameterized speaker-ID verification scorer with taint propagation.
struct SpeakerVerifyScorer;

impl NuanceScorer for SpeakerVerifyScorer {
    fn score(&self, inp: &ScorerInput) -> Result<ScorerResult, VoiceDeskError> {
        let scfg = &inp.scorer_config;
        let scorer_id = scfg
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("onnx_speaker_verify")
            .to_string();
        let model_ref = scfg
            .get("model_ref")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let applies_mods: HashSet<String> =
            str_vec_from(scfg.get("applies_to_modalities")).into_iter().collect();
        if !applies_mods.is_empty() && !applies_mods.contains(&inp.modality) {
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                confidence: Some(1.0),
                verdict: Some("pass".to_string()),
                reason: "modality_not_applicable".to_string(),
                provenance: format!("{scorer_id}:skipped_modality"),
                ..Default::default()
            });
        }

        let mut sim = inp
            .speaker_similarity
            .or_else(|| inp.features.get("speaker_similarity").and_then(|v| v.as_f64()));
        if sim.is_none() {
            if let (Some(ref a), Some(ref b)) = (&inp.speaker_embedding, &inp.enrolled_embedding) {
                sim = Some(cosine_similarity(a, b)?);
            }
        }

        let Some(sim) = sim else {
            let on_missing = scfg
                .get("on_missing_voiceprint")
                .or_else(|| scfg.get("fallback"))
                .and_then(|v| v.as_str())
                .unwrap_or("pass")
                .trim()
                .to_lowercase();
            if on_missing == "tag_untrusted" {
                let mut extra = Map::new();
                extra.insert("taint".to_string(), Value::String("untrusted_data".to_string()));
                extra.insert("taint_sources".to_string(), json!(["ambient_audio"]));
                extra.insert("speaker_verified".to_string(), Value::Bool(false));
                return Ok(ScorerResult {
                    scorer_id: scorer_id.clone(),
                    model_ref,
                    confidence: Some(1.0),
                    verdict: Some("pass".to_string()),
                    reason: "missing_voiceprint_tag_untrusted".to_string(),
                    provenance: format!("{scorer_id}:tag_untrusted"),
                    extra,
                    ..Default::default()
                });
            }
            if on_missing == "pass" {
                return Ok(ScorerResult {
                    scorer_id: scorer_id.clone(),
                    model_ref,
                    confidence: Some(1.0),
                    verdict: Some("pass".to_string()),
                    reason: "missing_voiceprint_pass".to_string(),
                    provenance: format!("{scorer_id}:missing_voiceprint_pass"),
                    ..Default::default()
                });
            }
            let mut extra = Map::new();
            extra.insert("taint".to_string(), Value::String("untrusted_data".to_string()));
            extra.insert("taint_sources".to_string(), json!(["ambient_audio"]));
            extra.insert("speaker_verified".to_string(), Value::Bool(false));
            return Ok(ScorerResult {
                scorer_id,
                model_ref,
                confidence: Some(0.0),
                verdict: Some("stay_quiet".to_string()),
                effect: Some(
                    scfg.get("reject_effect")
                        .or_else(|| scfg.get("fallback"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("stay_quiet")
                        .to_string(),
                ),
                reason: "missing_voiceprint_fail_closed".to_string(),
                provenance: "fail_closed:missing_voiceprint".to_string(),
                extra,
                ..Default::default()
            });
        };

        let min_sim = scfg.get("min_similarity").and_then(|v| v.as_f64());
        let band = parse_band(scfg.get("abstain_band"));
        let reject_eff = scfg
            .get("reject_effect")
            .or_else(|| scfg.get("fallback"))
            .and_then(|v| v.as_str())
            .unwrap_or("stay_quiet")
            .to_string();

        if min_sim.map(|ms| sim >= ms).unwrap_or(false) {
            let mut extra = Map::new();
            extra.insert("taint".to_string(), Value::String("trusted_speaker".to_string()));
            extra.insert("speaker_verified".to_string(), Value::Bool(true));
            extra.insert("speaker_similarity".to_string(), Value::from(sim));
            return Ok(ScorerResult {
                scorer_id: scorer_id.clone(),
                model_ref,
                confidence: Some(sim),
                speaker_similarity: Some(sim),
                verdict: Some("pass".to_string()),
                reason: "speaker_verified".to_string(),
                provenance: format!("{scorer_id}:verified"),
                extra,
                ..Default::default()
            });
        }
        if let Some((lo, hi)) = band {
            let upper = min_sim.unwrap_or(hi);
            if sim >= lo && sim < upper {
                let mut extra = Map::new();
                extra.insert("taint".to_string(), Value::String("untrusted_data".to_string()));
                extra.insert("taint_sources".to_string(), json!(["ambient_audio"]));
                extra.insert("speaker_verified".to_string(), Value::Bool(false));
                extra.insert("speaker_similarity".to_string(), Value::from(sim));
                return Ok(ScorerResult {
                    scorer_id,
                    model_ref,
                    confidence: Some(sim),
                    speaker_similarity: Some(sim),
                    verdict: Some("abstain".to_string()),
                    effect: Some(reject_eff),
                    reason: "speaker_id_abstain".to_string(),
                    provenance: "fail_closed:abstain_band".to_string(),
                    extra,
                    ..Default::default()
                });
            }
        }
        let mut extra = Map::new();
        extra.insert("taint".to_string(), Value::String("untrusted_data".to_string()));
        extra.insert("taint_sources".to_string(), json!(["ambient_audio"]));
        extra.insert("speaker_verified".to_string(), Value::Bool(false));
        extra.insert("speaker_similarity".to_string(), Value::from(sim));
        Ok(ScorerResult {
            scorer_id: scorer_id.clone(),
            model_ref,
            confidence: Some(sim),
            speaker_similarity: Some(sim),
            verdict: Some("reject".to_string()),
            effect: Some(reject_eff),
            reason: "speaker_id_rejected".to_string(),
            provenance: format!("{scorer_id}:rejected"),
            extra,
            ..Default::default()
        })
    }
}

struct DefaultEffectHandler {
    dispatched: bool,
    extra_flag: Option<&'static str>,
}

impl EffectHandler for DefaultEffectHandler {
    fn handle(&self, decision: &NuanceDecision, _context: &Value) -> Value {
        let mut out = json!({
            "effect": decision.effect,
            "dispatched": self.dispatched,
            "addressed_actor": decision.addressed_actor,
            "seq": decision.event.seq,
            "reason": decision.reason,
            "metadata": decision.metadata,
        });
        if let Some(flag) = self.extra_flag {
            out[flag] = Value::Bool(true);
        }
        if !self.dispatched && decision.effect == "stay_quiet" {
            out["wake_count"] = Value::from(0);
            out["cloud_calls"] = Value::from(0);
        } else if let Some(ref hc) = decision.hot_context {
            out["attached_context"] = hc.clone();
        }
        out
    }
}

#[derive(Debug, Clone, Default)]
pub struct EvaluateOptions {
    pub modality: String,
    pub actor: String,
    pub source: String,
    pub surface: Option<String>,
    pub addressed_actor: Option<String>,
    pub known_actors: Vec<String>,
    pub worker_busy: bool,
    pub supports_steer: bool,
    pub quiet_by_default: Option<bool>,
    pub payload_ref: Option<String>,
    pub context_refs: Vec<String>,
    pub record: bool,
    pub attach_window_ms: Option<u64>,
    pub obs_live: bool,
    pub camera_gaze: Option<String>,
    pub speaker_similarity: Option<f64>,
    pub speaker_embedding: Option<Vec<f64>>,
    pub enrolled_embedding: Option<Vec<f64>>,
    pub features: Map<String, Value>,
}

impl EvaluateOptions {
    pub fn voice_live() -> Self {
        Self {
            modality: "voice".to_string(),
            actor: "person".to_string(),
            source: "live".to_string(),
            record: true,
            ..Default::default()
        }
    }
}

/// Extract normalized class probabilities from an HTTP or local classifier JSON payload
/// (`live_desk.py` `_extract_label_probs` parity).
pub fn extract_label_probs(raw: &Value) -> HashMap<String, f64> {
    let mut probs = HashMap::new();
    let Some(obj) = raw.as_object() else {
        return probs;
    };

    if let Some(p_obj) = obj
        .get("probs")
        .or_else(|| obj.get("probabilities"))
        .and_then(|v| v.as_object())
    {
        for (k, v) in p_obj {
            if let Some(f) = v.as_f64() {
                if f.is_finite() {
                    probs.insert(k.trim().to_lowercase(), f.clamp(0.0, 1.0));
                }
            }
        }
        if !probs.is_empty() {
            return probs;
        }
    }

    if let Some(p_arr) = obj
        .get("probs")
        .or_else(|| obj.get("probabilities"))
        .and_then(|v| v.as_array())
    {
        let vals: Vec<f64> = p_arr
            .iter()
            .filter_map(|v| v.as_f64().filter(|f| f.is_finite()).map(|f| f.clamp(0.0, 1.0)))
            .collect();
        if vals.len() == 3 {
            probs.insert("device_directed".to_string(), vals[0]);
            probs.insert("monologue".to_string(), vals[1]);
            probs.insert("background".to_string(), vals[2]);
            return probs;
        } else if vals.len() == 2 {
            probs.insert("device_directed".to_string(), vals[0]);
            probs.insert("monologue".to_string(), vals[1]);
            return probs;
        }
    }

    for (key, dst) in [
        ("device_directed_prob", "device_directed"),
        ("addressed_prob", "device_directed"),
        ("monologue_prob", "monologue"),
        ("background_prob", "background"),
    ] {
        if let Some(f) = obj.get(key).and_then(|v| v.as_f64()) {
            if f.is_finite() {
                probs.insert(dst.to_string(), f.clamp(0.0, 1.0));
            }
        }
    }
    if !probs.is_empty() {
        return probs;
    }

    if let (Some(lbl), Some(score)) = (
        obj.get("label").and_then(|v| v.as_str()),
        obj.get("score")
            .or_else(|| obj.get("confidence"))
            .and_then(|v| v.as_f64()),
    ) {
        let clean = lbl.trim().to_lowercase();
        if !clean.is_empty() && score.is_finite() {
            probs.insert(clean, score.clamp(0.0, 1.0));
        }
    }
    probs
}

/// Concrete `http_or_local_classifier` scorer: reads an injected `features["classifier_response"]`
/// OR POSTs the feature bundle to `endpoint_url` over HTTP/1.1 with bounded timeout.
/// Fails closed with `Err(...)` if neither a local response nor a reachable endpoint exists.
pub struct HttpOrLocalClassifierScorer;

impl NuanceScorer for HttpOrLocalClassifierScorer {
    fn score(&self, inp: &ScorerInput) -> Result<ScorerResult, VoiceDeskError> {
        let sid = inp
            .scorer_config
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("http_or_local_classifier")
            .to_string();
        let model_ref = inp
            .scorer_config
            .get("model_ref")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let resp_val = if let Some(local) = inp.features.get("classifier_response") {
            local.clone()
        } else if let Some(url) = inp
            .scorer_config
            .get("endpoint_url")
            .or_else(|| inp.scorer_config.get("url"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            use std::io::{Read, Write};
            use std::net::{TcpStream, ToSocketAddrs};
            use std::time::Duration;

            let rest = url.strip_prefix("http://").ok_or_else(|| {
                VoiceDeskError::InvalidConfig {
                    field: "endpoint_url".to_string(),
                    reason: "http_or_local_classifier requires an http:// endpoint_url".to_string(),
                }
            })?;
            let (authority, path) = match rest.find('/') {
                Some(idx) => (&rest[..idx], &rest[idx..]),
                None => (rest, "/"),
            };
            if authority.is_empty() || authority.contains('@') {
                return Err(VoiceDeskError::InvalidConfig {
                    field: "endpoint_url".to_string(),
                    reason: "invalid authority".to_string(),
                });
            }
            let addr_str = if authority.contains(':') && !authority.ends_with(']') {
                authority.to_string()
            } else {
                format!("{authority}:80")
            };
            let sock_addr = addr_str
                .to_socket_addrs()
                .map_err(|e| VoiceDeskError::Io {
                    message: format!("resolve {addr_str}: {e}"),
                })?
                .next()
                .ok_or_else(|| VoiceDeskError::Io {
                    message: format!("no socket address for {addr_str}"),
                })?;
            let timeout_ms = inp
                .scorer_config
                .get("timeout_ms")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite() && *v > 0.0)
                .unwrap_or(50.0)
                .clamp(5.0, 10_000.0);
            let timeout = Duration::from_secs_f64(timeout_ms / 1000.0);

            let req_payload = json!({
                "text": inp.text,
                "modality": inp.modality,
                "actor": inp.actor,
                "source": inp.source,
                "obs_live": inp.obs_live,
                "camera_gaze": inp.camera_gaze,
                "addressed_actor": inp.addressed_actor,
                "conversation_active": inp.conversation_active,
                "features": inp.features,
            });
            let body = serde_json::to_vec(&req_payload).map_err(|e| VoiceDeskError::InvalidJson {
                message: e.to_string(),
            })?;
            let head = format!(
                "POST {path} HTTP/1.1\r\nHost: {authority}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let mut req_buf = Vec::with_capacity(head.len() + body.len());
            req_buf.extend_from_slice(head.as_bytes());
            req_buf.extend_from_slice(&body);

            let mut stream = TcpStream::connect_timeout(&sock_addr, timeout).map_err(|e| {
                VoiceDeskError::Io {
                    message: format!("connect {addr_str}: {e}"),
                }
            })?;
            let _ = stream.set_read_timeout(Some(timeout));
            let _ = stream.set_write_timeout(Some(timeout));
            stream.write_all(&req_buf).map_err(|e| VoiceDeskError::Io {
                message: format!("write classifier request: {e}"),
            })?;
            let mut raw = Vec::new();
            stream.read_to_end(&mut raw).map_err(|e| VoiceDeskError::Io {
                message: format!("read classifier response: {e}"),
            })?;
            let Some(hdr_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
                return Err(VoiceDeskError::Io {
                    message: "malformed HTTP response from classifier".to_string(),
                });
            };
            let head_s = String::from_utf8_lossy(&raw[..hdr_end]);
            let status = head_s
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(0);
            if !(200..300).contains(&status) {
                return Err(VoiceDeskError::Io {
                    message: format!("classifier HTTP {status}"),
                });
            }
            serde_json::from_slice(&raw[hdr_end + 4..]).map_err(|e| VoiceDeskError::InvalidJson {
                message: e.to_string(),
            })?
        } else {
            return Err(VoiceDeskError::InvalidConfig {
                field: "endpoint_url".to_string(),
                reason: "http_or_local_classifier missing classifier_response and endpoint_url"
                    .to_string(),
            });
        };

        let probs = extract_label_probs(&resp_val);
        if probs.is_empty() {
            return Err(VoiceDeskError::InvalidJson {
                message: "classifier response yielded no probabilities".to_string(),
            });
        }
        let max_p = probs.values().copied().fold(0.0f64, f64::max);
        Ok(ScorerResult {
            scorer_id: sid.clone(),
            model_ref,
            probs,
            confidence: Some(max_p),
            reason: resp_val
                .get("reason")
                .and_then(|v| v.as_str())
                .unwrap_or("classifier_scored")
                .to_string(),
            provenance: format!("http_or_local_classifier:{sid}"),
            ..Default::default()
        })
    }
}

/// Fail-closed sentinel scorer inserted whenever an enabled DATA scorer kind/id is unregistered.
struct UnregisteredScorer {
    id: String,
    kind: String,
}

impl NuanceScorer for UnregisteredScorer {
    fn score(&self, _inp: &ScorerInput) -> Result<ScorerResult, VoiceDeskError> {
        Err(VoiceDeskError::InvalidConfig {
            field: format!("nuance_scorers.chain[{}]", self.id),
            reason: format!(
                "enabled DATA scorer '{}' (kind '{}') is not registered (fail closed)",
                self.id, self.kind
            ),
        })
    }
}

pub type WarmPersistSink = Arc<dyn Fn(&LiveDeskEvent, &NuanceDecision) + Send + Sync>;

/// Unified Live Desk hot ring buffer + pluggable fail-closed nuance gate + open effect dispatcher.
pub struct LiveDesk {
    pub data_config: Value,
    pub ring: HotRingBuffer,
    attach_max_items: usize,
    attach_max_chars: usize,
    session_quiet_override: Option<bool>,
    session_conv_window_ms: Option<u64>,
    conv_actor: Option<String>,
    conv_last_ms: Option<u64>,
    scorer_kinds: HashMap<String, Arc<dyn NuanceScorer>>,
    custom_scorers: HashMap<String, (Arc<dyn NuanceScorer>, Value, i32)>,
    effect_handlers: HashMap<String, Arc<dyn EffectHandler>>,
    warm_sink: Option<WarmPersistSink>,
    extra_rules: Vec<Value>,
    proactive_last_fired_ms: HashMap<String, u64>,
    pub effect_counts: HashMap<String, u64>,
    pub last_decision: Option<NuanceDecision>,
}

impl LiveDesk {
    pub fn new(config_override: Option<Value>) -> Result<Self, VoiceDeskError> {
        let base: Value = serde_json::from_str(DEFAULT_LIVE_DESK_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        let data = match config_override {
            Some(ov) => merge_json_top(&base, &ov),
            None => base,
        };
        let ring_cfg = data.get("ring").unwrap_or(&Value::Null);
        let max_events = ring_cfg
            .get("max_events")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_MAX_EVENTS as u64) as usize;
        let window_ms = ring_cfg
            .get("window_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_WINDOW_MS);
        let max_text_chars = ring_cfg
            .get("max_text_chars")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_MAX_TEXT_CHARS as u64) as usize;
        let max_bytes = ring_cfg
            .get("max_bytes")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_MAX_BYTES as u64) as usize;
        let attach_max_items = ring_cfg
            .get("attach_max_items")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_ATTACH_MAX_ITEMS as u64) as usize;
        let attach_max_chars = ring_cfg
            .get("attach_max_chars")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_ATTACH_MAX_CHARS as u64) as usize;

        let mut scorer_kinds: HashMap<String, Arc<dyn NuanceScorer>> = HashMap::new();
        scorer_kinds.insert("rules_fastpath".to_string(), Arc::new(RulesFastpathScorer));
        scorer_kinds.insert(
            "onnx_speaker_verify".to_string(),
            Arc::new(SpeakerVerifyScorer),
        );
        scorer_kinds.insert(
            "http_or_local_classifier".to_string(),
            Arc::new(HttpOrLocalClassifierScorer),
        );

        let mut effect_handlers: HashMap<String, Arc<dyn EffectHandler>> = HashMap::new();
        effect_handlers.insert(
            "stay_quiet".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: false,
                extra_flag: None,
            }),
        );
        effect_handlers.insert(
            "act_now".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: true,
                extra_flag: None,
            }),
        );
        effect_handlers.insert(
            "steer_worker".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: true,
                extra_flag: Some("steered"),
            }),
        );
        effect_handlers.insert(
            "cancel_worker".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: true,
                extra_flag: Some("cancelled"),
            }),
        );
        effect_handlers.insert(
            "hand_out_worker".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: true,
                extra_flag: Some("handed_out"),
            }),
        );
        effect_handlers.insert(
            "coalesce_pending".to_string(),
            Arc::new(DefaultEffectHandler {
                dispatched: false,
                extra_flag: Some("coalesced"),
            }),
        );

        Ok(Self {
            data_config: data,
            ring: HotRingBuffer::new(max_events, window_ms, max_text_chars, max_bytes),
            attach_max_items,
            attach_max_chars,
            session_quiet_override: None,
            session_conv_window_ms: None,
            conv_actor: None,
            conv_last_ms: None,
            scorer_kinds,
            custom_scorers: HashMap::new(),
            effect_handlers,
            warm_sink: None,
            extra_rules: Vec::new(),
            proactive_last_fired_ms: HashMap::new(),
            effect_counts: HashMap::new(),
            last_decision: None,
        })
    }

    /// Attach a warm-tier persistence sink (e.g. `MemoryStore::observe_turn`) invoked on
    /// `stay_quiet` / non-wake decisions when `nuance_gate.persist_to_warm` is enabled.
    pub fn with_warm_sink(mut self, sink: WarmPersistSink) -> Self {
        self.warm_sink = Some(sink);
        self
    }

    pub fn set_warm_sink(&mut self, sink: Option<WarmPersistSink>) {
        self.warm_sink = sink;
    }

    fn persist_warm(&self, decision: &NuanceDecision) {
        let enabled = self
            .data_config
            .get("nuance_gate")
            .and_then(|ng| ng.get("persist_to_warm"))
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        if !enabled {
            return;
        }
        if let Some(ref sink) = self.warm_sink {
            sink(&decision.event, decision);
        }
    }

    fn camera_gaze_lens_values(&self) -> Vec<String> {
        if let Some(vals) = self
            .data_config
            .get("proactive_triggers")
            .and_then(|pt| pt.get("camera_gaze_lens_values"))
        {
            let v = str_vec_from(Some(vals));
            if !v.is_empty() {
                return v.into_iter().map(|s| s.to_lowercase()).collect();
            }
        }
        if let Some(chain) = self
            .data_config
            .get("nuance_scorers")
            .and_then(|ns| ns.get("chain"))
            .and_then(|v| v.as_array())
        {
            for entry in chain {
                if let Some(vals) = entry
                    .get("features")
                    .and_then(|f| f.get("camera_gaze_lens_values"))
                {
                    let v = str_vec_from(Some(vals));
                    if !v.is_empty() {
                        return v.into_iter().map(|s| s.to_lowercase()).collect();
                    }
                }
            }
        }
        vec![
            "lens".to_string(),
            "camera".to_string(),
            "audience".to_string(),
            "viewer".to_string(),
        ]
    }

    pub fn configure(
        &mut self,
        quiet_by_default: Option<bool>,
        conversation_window_ms: Option<u64>,
    ) {
        if let Some(q) = quiet_by_default {
            self.session_quiet_override = Some(q);
        }
        if let Some(w) = conversation_window_ms {
            self.session_conv_window_ms = Some(w);
        }
    }

    pub fn quiet_by_default_while_unaddressed(&self) -> bool {
        if let Some(q) = self.session_quiet_override {
            return q;
        }
        self.data_config
            .get("nuance_gate")
            .and_then(|ng| ng.get("quiet_by_default_while_unaddressed"))
            .and_then(|v| v.as_bool())
            .unwrap_or(true)
    }

    pub fn conversation_window_ms(&self) -> u64 {
        if let Some(w) = self.session_conv_window_ms {
            return w;
        }
        self.data_config
            .get("nuance_gate")
            .and_then(|ng| ng.get("conversation_window_ms"))
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_CONVERSATION_WINDOW_MS)
    }

    pub fn register_effect(&mut self, name: impl Into<String>, handler: Arc<dyn EffectHandler>) {
        self.effect_handlers.insert(name.into(), handler);
    }

    pub fn register_nuance_scorer(
        &mut self,
        name: impl Into<String>,
        scorer: Arc<dyn NuanceScorer>,
        spec: Value,
        order: i32,
    ) {
        self.custom_scorers
            .insert(name.into(), (scorer, spec, order));
    }

    pub fn add_rule(&mut self, pattern: &str, effect: &str, modality: Option<&str>, should_wake: bool) {
        self.extra_rules.push(json!({
            "pattern": pattern,
            "effect": effect,
            "modality": modality,
            "should_wake": should_wake,
            "reason": format!("custom_rule:{effect}"),
        }));
    }

    pub fn conversation_active(&mut self, now_ms: Option<u64>) -> (bool, Option<String>, u64) {
        let Some(last) = self.conv_last_ms else {
            return (false, None, 0);
        };
        let now = now_ms.unwrap_or_else(|| self.ring.now_ms());
        let win = self.conversation_window_ms();
        let elapsed = now.saturating_sub(last);
        if elapsed <= win {
            (true, self.conv_actor.clone(), win.saturating_sub(elapsed))
        } else {
            (false, None, 0)
        }
    }

    pub fn touch_conversation(&mut self, actor: Option<&str>, now_ms: Option<u64>) {
        let now = now_ms.unwrap_or_else(|| self.ring.now_ms());
        self.conv_last_ms = Some(now);
        if let Some(a) = actor.map(str::trim).filter(|s| !s.is_empty()) {
            self.conv_actor = Some(a.to_string());
        }
    }

    pub fn close_conversation(&mut self) {
        self.conv_actor = None;
        self.conv_last_ms = None;
    }

    pub fn observe(
        &mut self,
        actor: &str,
        modality: &str,
        text: &str,
        payload_ref: Option<&str>,
        context_refs: &[String],
    ) -> LiveDeskEvent {
        self.ring
            .append(actor, modality, text, payload_ref, context_refs, None)
    }

    pub fn format_with_context(text: &str, hot_context: Option<&Value>) -> String {
        let clean_text = text.trim();
        let Some(hc) = hot_context.and_then(|v| v.as_object()) else {
            return clean_text.to_string();
        };
        let summary = hc
            .get("summary")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let count = hc.get("count").and_then(|v| v.as_u64()).unwrap_or(0);
        if summary.is_empty() || count == 0 {
            return clean_text.to_string();
        }
        let win_s = (hc
            .get("window_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_WINDOW_MS)
            / 1000)
            .max(1);
        let label = if win_s >= 60 && win_s % 60 == 0 {
            format!("last {}m", win_s / 60)
        } else {
            format!("last {win_s}s")
        };
        format!("[live-desk context ({label}, {count} events)]\n{summary}\n[/live-desk context]\n\n{clean_text}")
    }

    pub fn evaluate_proactive_trigger(
        &mut self,
        event_kind: &str,
        text: &str,
        actor: &str,
        obs_live: bool,
        camera_gaze: Option<&str>,
        record: bool,
    ) -> NuanceDecision {
        let t0 = Instant::now();
        let pt = self
            .data_config
            .get("proactive_triggers")
            .cloned()
            .unwrap_or_else(|| json!({}));
        let ns = self
            .data_config
            .get("nuance_scorers")
            .cloned()
            .unwrap_or_else(|| json!({}));
        let effects = self
            .data_config
            .get("effects")
            .cloned()
            .unwrap_or_else(|| json!({}));

        let eff_quiet = pt
            .get("quiet_effect")
            .or_else(|| ns.get("fail_closed_effect"))
            .or_else(|| effects.get("unaddressed"))
            .and_then(|v| v.as_str())
            .unwrap_or("stay_quiet")
            .to_string();
        let eff_default = pt
            .get("default_effect")
            .or_else(|| effects.get("addressed"))
            .and_then(|v| v.as_str())
            .unwrap_or("act_now")
            .to_string();
        let model_ref = pt.get("model_ref").and_then(|v| v.as_str()).unwrap_or("");
        let clean_kind = event_kind.trim().to_lowercase();
        let mod_name = if clean_kind.is_empty() {
            "worker_event".to_string()
        } else {
            format!("worker_event:{clean_kind}")
        };
        let ev = if record {
            self.ring.append(actor, &mod_name, text, None, &[], None)
        } else {
            LiveDeskEvent {
                seq: self.ring.last_seq(),
                monotonic_ms: self.ring.now_ms(),
                actor: actor.to_string(),
                modality: mod_name,
                text: text.trim().to_string(),
                payload_ref: None,
                context_refs: Vec::new(),
            }
        };
        let now_ms = ev.monotonic_ms;
        let (conv_active, _, conv_rem_ms) = self.conversation_active(Some(now_ms));

        let rule = pt
            .get("worker_events")
            .and_then(|w| w.get(&clean_kind))
            .filter(|r| r.is_object());
        let pt_enabled = pt.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false);
        let rule_enabled = rule
            .and_then(|r| r.get("enabled"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        if !pt_enabled || rule.is_none() || !rule_enabled {
            let dec = NuanceDecision {
                effect: eff_quiet,
                reason: format!("proactive_worker_disabled:{clean_kind}"),
                event: ev,
                addressed_actor: Some(actor.to_string()),
                conversation_active: conv_active,
                conversation_remaining_ms: conv_rem_ms,
                hot_context: None,
                references_prior_context: false,
                should_wake: false,
                metadata: make_metadata(
                    "proactive_triggers",
                    model_ref,
                    0.0,
                    t0.elapsed().as_secs_f64() * 1000.0,
                    &format!("proactive_trigger:disabled:{clean_kind}"),
                    None,
                ),
            };
            self.last_decision = Some(dec.clone());
            return dec;
        }
        let rule = rule.unwrap();

        let lens_values = self.camera_gaze_lens_values();
        let gaze_is_lens = camera_gaze
            .map(|g| {
                let gl = g.trim().to_lowercase();
                lens_values.iter().any(|v| v == &gl)
            })
            .unwrap_or(false);
        let interrupt_mono = rule
            .get("interrupt_monologue")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if (obs_live || gaze_is_lens) && !interrupt_mono {
            let dec = NuanceDecision {
                effect: eff_quiet,
                reason: format!("proactive_worker_deferred_livestream:{clean_kind}"),
                event: ev,
                addressed_actor: Some(actor.to_string()),
                conversation_active: conv_active,
                conversation_remaining_ms: conv_rem_ms,
                hot_context: None,
                references_prior_context: false,
                should_wake: false,
                metadata: make_metadata(
                    "proactive_triggers",
                    model_ref,
                    rule.get("confidence").and_then(|v| v.as_f64()).unwrap_or(0.0),
                    t0.elapsed().as_secs_f64() * 1000.0,
                    &format!("proactive_trigger:deferred_livestream:{clean_kind}"),
                    None,
                ),
            };
            self.last_decision = Some(dec.clone());
            return dec;
        }

        let cooldown_ms = rule.get("cooldown_ms").and_then(|v| v.as_u64()).unwrap_or(0);
        let cd_key = format!("{clean_kind}:{actor}");
        if cooldown_ms > 0 {
            if let Some(&last) = self.proactive_last_fired_ms.get(&cd_key) {
                if now_ms.saturating_sub(last) < cooldown_ms {
                    let dec = NuanceDecision {
                        effect: eff_quiet,
                        reason: format!("proactive_worker_cooldown:{clean_kind}"),
                        event: ev,
                        addressed_actor: Some(actor.to_string()),
                        conversation_active: conv_active,
                        conversation_remaining_ms: conv_rem_ms,
                        hot_context: None,
                        references_prior_context: false,
                        should_wake: false,
                        metadata: make_metadata(
                            "proactive_triggers",
                            model_ref,
                            rule.get("confidence").and_then(|v| v.as_f64()).unwrap_or(0.0),
                            t0.elapsed().as_secs_f64() * 1000.0,
                            &format!("proactive_trigger:cooldown:{clean_kind}"),
                            None,
                        ),
                    };
                    self.last_decision = Some(dec.clone());
                    return dec;
                }
            }
        }
        self.proactive_last_fired_ms.insert(cd_key, now_ms);

        let chosen_effect = rule
            .get("effect")
            .and_then(|v| v.as_str())
            .unwrap_or(&eff_default)
            .to_string();
        let should_wake = rule
            .get("should_wake")
            .and_then(|v| v.as_bool())
            .unwrap_or(chosen_effect != eff_quiet);
        let hot_ctx = if should_wake {
            Some(self.ring.recent_context(
                None,
                None,
                self.attach_max_items,
                self.attach_max_chars,
                if record { Some(ev.seq) } else { None },
            ))
        } else {
            None
        };
        if should_wake {
            self.touch_conversation(Some(actor), Some(now_ms));
        }
        let conv_win = self.conversation_window_ms();
        let dec = NuanceDecision {
            effect: chosen_effect,
            reason: rule
                .get("reason")
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| format!("proactive_worker:{clean_kind}")),
            event: ev,
            addressed_actor: Some(actor.to_string()),
            conversation_active: should_wake || conv_active,
            conversation_remaining_ms: if should_wake { conv_win } else { conv_rem_ms },
            hot_context: hot_ctx,
            references_prior_context: false,
            should_wake,
            metadata: make_metadata(
                "proactive_triggers",
                model_ref,
                rule.get("confidence").and_then(|v| v.as_f64()).unwrap_or(1.0),
                t0.elapsed().as_secs_f64() * 1000.0,
                &format!("proactive_trigger:worker_events:{clean_kind}"),
                None,
            ),
        };
        self.last_decision = Some(dec.clone());
        dec
    }

    /// Evaluate an incoming multimodal event through custom rules -> cancel/hand_out -> DATA scorer chain.
    pub fn evaluate(&mut self, text: &str, opts: &EvaluateOptions) -> NuanceDecision {
        let t0 = Instant::now();
        let data = self.data_config.clone();
        let ng = data.get("nuance_gate").unwrap_or(&Value::Null);
        let ns = data.get("nuance_scorers").unwrap_or(&Value::Null);
        let effects = data.get("effects").unwrap_or(&Value::Null);

        let eff_unaddressed = ns
            .get("fail_closed_effect")
            .or_else(|| effects.get("unaddressed"))
            .and_then(|v| v.as_str())
            .unwrap_or("stay_quiet")
            .to_string();
        let eff_addressed = effects
            .get("addressed")
            .and_then(|v| v.as_str())
            .unwrap_or("act_now")
            .to_string();
        let eff_conversation = effects
            .get("conversation")
            .and_then(|v| v.as_str())
            .unwrap_or(&eff_addressed)
            .to_string();
        let eff_steer = effects
            .get("steer")
            .and_then(|v| v.as_str())
            .unwrap_or("steer_worker")
            .to_string();
        let eff_busy = effects
            .get("busy")
            .and_then(|v| v.as_str())
            .unwrap_or("coalesce_pending")
            .to_string();
        let eff_cancel = effects
            .get("cancel")
            .and_then(|v| v.as_str())
            .unwrap_or("cancel_worker")
            .to_string();
        let eff_hand_out = effects
            .get("hand_out")
            .and_then(|v| v.as_str())
            .unwrap_or("hand_out_worker")
            .to_string();

        let clean_modality = if opts.modality.trim().is_empty() {
            "voice".to_string()
        } else {
            opts.modality.trim().to_string()
        };
        let clean_source = if opts.source.trim().is_empty() {
            "live".to_string()
        } else {
            opts.source.trim().to_lowercase()
        };
        let clean_actor = if opts.actor.trim().is_empty() {
            "person".to_string()
        } else {
            opts.actor.trim().to_string()
        };
        let clean_text = text.trim().to_string();

        // Delegate modality == "worker_event" to evaluate_proactive_trigger() when worker_event kind is present.
        if clean_modality == "worker_event" {
            if let Some(ev_kind) = opts
                .features
                .get("worker_event")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let dec = self.evaluate_proactive_trigger(
                    ev_kind,
                    &clean_text,
                    &clean_actor,
                    opts.obs_live,
                    opts.camera_gaze.as_deref(),
                    opts.record,
                );
                if !dec.should_wake {
                    self.persist_warm(&dec);
                }
                return dec;
            }
        }

        let ev = if opts.record {
            self.ring.append(
                &clean_actor,
                &clean_modality,
                &clean_text,
                opts.payload_ref.as_deref(),
                &opts.context_refs,
                None,
            )
        } else {
            LiveDeskEvent {
                seq: self.ring.last_seq(),
                monotonic_ms: self.ring.now_ms(),
                actor: clean_actor,
                modality: clean_modality.clone(),
                text: clean_text.clone(),
                payload_ref: opts.payload_ref.clone(),
                context_refs: opts.context_refs.clone(),
            }
        };
        let now_ms = ev.monotonic_ms;
        let (conv_active, conv_actor, conv_rem_ms) = self.conversation_active(Some(now_ms));

        let addressed = opts
            .addressed_actor
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| match_actor_name(&clean_text, &opts.known_actors));

        let references_prior =
            any_pattern_matches(&str_vec_from(ng.get("context_reference_patterns")), &clean_text);

        // 1. Open DATA custom rules
        let mut all_rules = self.extra_rules.clone();
        if let Some(arr) = data.get("custom_rules").and_then(|v| v.as_array()) {
            all_rules.extend(arr.iter().cloned());
        }
        for rule in &all_rules {
            let r_eff = rule.get("effect").and_then(|v| v.as_str()).unwrap_or("").trim();
            let r_pat = rule.get("pattern").and_then(|v| v.as_str()).unwrap_or("").trim();
            let r_mod = rule.get("modality").and_then(|v| v.as_str()).unwrap_or("").trim();
            if r_eff.is_empty() || r_pat.is_empty() {
                continue;
            }
            if !r_mod.is_empty() && r_mod != clean_modality {
                continue;
            }
            if any_pattern_matches(&[r_pat.to_string()], &clean_text) {
                let should_wake = rule
                    .get("should_wake")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(r_eff != eff_unaddressed);
                let target = addressed.clone().or_else(|| conv_actor.clone());
                let hot_ctx = if should_wake {
                    self.touch_conversation(target.as_deref(), Some(now_ms));
                    Some(self.ring.recent_context(
                        opts.attach_window_ms,
                        None,
                        self.attach_max_items,
                        self.attach_max_chars,
                        if opts.record { Some(ev.seq) } else { None },
                    ))
                } else {
                    None
                };
                let dec = NuanceDecision {
                    effect: r_eff.to_string(),
                    reason: rule
                        .get("reason")
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(|| format!("custom_rule:{r_eff}")),
                    event: ev,
                    addressed_actor: target,
                    conversation_active: should_wake || conv_active,
                    conversation_remaining_ms: if should_wake {
                        self.conversation_window_ms()
                    } else {
                        conv_rem_ms
                    },
                    hot_context: hot_ctx,
                    references_prior_context: references_prior,
                    should_wake,
                    metadata: make_metadata(
                        "custom_rule",
                        "data:live-desk.json#custom_rules",
                        1.0,
                        t0.elapsed().as_secs_f64() * 1000.0,
                        &format!("custom_rule:{r_eff}"),
                        None,
                    ),
                };
                self.last_decision = Some(dec.clone());
                return dec;
            }
        }

        // 2. Cancel / stop phrases
        if any_pattern_matches(&str_vec_from(ng.get("cancel_patterns")), &clean_text) {
            self.close_conversation();
            let dec = NuanceDecision {
                effect: eff_cancel,
                reason: "cancel_phrase".to_string(),
                event: ev,
                addressed_actor: addressed.or(conv_actor),
                conversation_active: false,
                conversation_remaining_ms: 0,
                hot_context: None,
                references_prior_context: false,
                should_wake: true,
                metadata: make_metadata(
                    "rules_fastpath",
                    "data:live-desk.json#nuance_gate.cancel_patterns",
                    1.0,
                    t0.elapsed().as_secs_f64() * 1000.0,
                    "rules_fastpath:cancel_phrase",
                    None,
                ),
            };
            self.last_decision = Some(dec.clone());
            return dec;
        }

        // 3. Hand-out syntax
        if any_pattern_matches(&str_vec_from(ng.get("hand_out_patterns")), &clean_text) {
            let hot_ctx = self.ring.recent_context(
                opts.attach_window_ms,
                None,
                self.attach_max_items,
                self.attach_max_chars,
                if opts.record { Some(ev.seq) } else { None },
            );
            let target = addressed.clone().or_else(|| conv_actor.clone());
            self.touch_conversation(target.as_deref(), Some(now_ms));
            let dec = NuanceDecision {
                effect: eff_hand_out,
                reason: "hand_out".to_string(),
                event: ev,
                addressed_actor: addressed,
                conversation_active: true,
                conversation_remaining_ms: self.conversation_window_ms(),
                hot_context: Some(hot_ctx),
                references_prior_context: references_prior,
                should_wake: true,
                metadata: make_metadata(
                    "rules_fastpath",
                    "data:live-desk.json#nuance_gate.hand_out_patterns",
                    1.0,
                    t0.elapsed().as_secs_f64() * 1000.0,
                    "rules_fastpath:hand_out",
                    None,
                ),
            };
            self.last_decision = Some(dec.clone());
            return dec;
        }

        let always_active: HashSet<String> =
            str_vec_from(ng.get("always_active_modalities")).into_iter().collect();
        let explicit_sources: HashSet<String> = str_vec_from(ng.get("explicit_sources"))
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();
        let explicit_trigger = always_active.contains(&clean_modality)
            || explicit_sources.contains(&clean_source)
            || addressed.is_some();
        let eff_quiet = opts
            .quiet_by_default
            .unwrap_or_else(|| self.quiet_by_default_while_unaddressed());

        // Check recent screen event for proactive co-occurrence
        let recent_screen_seq = data
            .get("proactive_triggers")
            .and_then(|pt| pt.get("screen_delta_voice_cooccurrence"))
            .and_then(|co| {
                let win = co.get("cooccurrence_window_ms").and_then(|v| v.as_u64())?;
                let mods = str_vec_from(co.get("screen_modalities"));
                if win == 0 || mods.is_empty() {
                    return None;
                }
                self.ring
                    .recent_events(Some(win), Some(&mods), None, Some(ev.seq))
                    .last()
                    .map(|e| e.seq)
            });

        // Assemble ordered scorer chain from DATA + runtime custom scorers
        let mut chain: Vec<(i32, usize, Value, Arc<dyn NuanceScorer>, bool)> = Vec::new();
        let mut seen_ids = HashSet::new();
        if let Some(arr) = ns.get("chain").and_then(|v| v.as_array()) {
            for (idx, entry) in arr.iter().enumerate() {
                let sid = entry
                    .get("id")
                    .or_else(|| entry.get("kind"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                let kind = entry
                    .get("kind")
                    .and_then(|v| v.as_str())
                    .unwrap_or(sid)
                    .trim();
                if sid.is_empty() {
                    continue;
                }
                seen_ids.insert(sid.to_string());
                if !entry.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true) {
                    continue;
                }
                let order = entry
                    .get("order")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(((idx + 1) * 10) as i64) as i32;
                if let Some((scorer, _, _)) = self
                    .custom_scorers
                    .get(sid)
                    .or_else(|| self.custom_scorers.get(kind))
                {
                    chain.push((order, idx, entry.clone(), Arc::clone(scorer), true));
                } else if let Some(scorer) = self.scorer_kinds.get(kind) {
                    chain.push((order, idx, entry.clone(), Arc::clone(scorer), false));
                } else {
                    // Fail closed whenever an enabled DATA scorer kind/id is unregistered — NEVER silently skip!
                    chain.push((
                        order,
                        idx,
                        entry.clone(),
                        Arc::new(UnregisteredScorer {
                            id: sid.to_string(),
                            kind: kind.to_string(),
                        }),
                        false,
                    ));
                }
            }
        }
        for (r_idx, (name, (scorer, spec, order))) in self.custom_scorers.iter().enumerate() {
            if seen_ids.contains(name) {
                continue;
            }
            let mut merged = spec.clone();
            if let Some(m) = merged.as_object_mut() {
                m.entry("id".to_string())
                    .or_insert_with(|| Value::String(name.clone()));
                m.entry("always_run".to_string())
                    .or_insert(Value::Bool(true));
            }
            chain.push((*order, 1000 + r_idx, merged, Arc::clone(scorer), true));
        }
        chain.sort_by_key(|item| (item.0, item.1));

        let addressed_labels: HashSet<String> = str_vec_from(ns.get("addressed_class_labels"))
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();
        let monologue_labels: HashSet<String> = str_vec_from(ns.get("monologue_class_labels"))
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();

        let mut current_action: Option<String> = None;
        let mut deciding_sid = "fail_closed_empty_chain".to_string();
        let mut deciding_model_ref = String::new();
        let mut deciding_conf = 0.0f64;
        let mut deciding_latency = 0.0f64;
        let mut deciding_prov = "fail_closed:no_enabled_scorers".to_string();
        let mut deciding_reason = "no_enabled_scorers".to_string();
        let mut deciding_effect: Option<String> = Some(eff_unaddressed.clone());
        let mut deciding_extra = Map::new();
        let mut short_circuited = false;
        let mut chain_trace = Vec::new();

        for (_, _, spec, scorer, is_custom) in chain {
            if let Some(ref cur) = current_action {
                let always_run = spec.get("always_run").and_then(|v| v.as_bool()).unwrap_or(false);
                let can_promote = spec
                    .get("can_promote_unaddressed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                if !always_run && !is_custom {
                    if short_circuited || (cur == "stay_quiet" && !can_promote) {
                        continue;
                    }
                }
            }

            let sid = spec
                .get("id")
                .or_else(|| spec.get("kind"))
                .and_then(|v| v.as_str())
                .unwrap_or("scorer")
                .to_string();
            let model_ref = spec
                .get("model_ref")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let inp = ScorerInput {
                text: clean_text.clone(),
                modality: clean_modality.clone(),
                actor: ev.actor.clone(),
                source: clean_source.clone(),
                surface: opts.surface.clone(),
                addressed_actor: addressed.clone(),
                known_actors: opts.known_actors.clone(),
                conversation_active: conv_active,
                conversation_actor: conv_actor.clone(),
                conversation_remaining_ms: conv_rem_ms,
                quiet_by_default: eff_quiet,
                explicit_trigger,
                references_prior_context: references_prior,
                obs_live: opts.obs_live,
                camera_gaze: opts.camera_gaze.clone(),
                speaker_similarity: opts.speaker_similarity,
                speaker_embedding: opts.speaker_embedding.clone(),
                enrolled_embedding: opts.enrolled_embedding.clone(),
                recent_events_count: self.ring.len(),
                event: ev.clone(),
                features: opts.features.clone(),
                scorer_config: spec.clone(),
                desk_config: data.clone(),
                recent_screen_seq,
            };

            let timeout_ms = spec
                .get("timeout_ms")
                .or_else(|| ns.get("default_timeout_ms"))
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite() && *v > 0.0);
            let kind_str = spec.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let enforce_timeout = spec
                .get("enforce_timeout")
                .and_then(|v| v.as_bool())
                .unwrap_or(kind_str != "rules_fastpath");

            let st0 = Instant::now();
            let (scored, timed_out) = if enforce_timeout {
                if let Some(budget_ms) = timeout_ms {
                    let (tx, rx) = std::sync::mpsc::channel();
                    let scorer_bg = Arc::clone(&scorer);
                    let inp_bg = inp.clone();
                    let _ = std::thread::Builder::new()
                        .name("live-desk-scorer".to_string())
                        .spawn(move || {
                            let res = scorer_bg.score(&inp_bg);
                            let _ = tx.send(res);
                        });
                    match rx.recv_timeout(std::time::Duration::from_secs_f64(
                        (budget_ms / 1000.0).clamp(0.001, 30.0),
                    )) {
                        Ok(r) => {
                            let elapsed = st0.elapsed().as_secs_f64() * 1000.0;
                            (r, elapsed > budget_ms)
                        }
                        Err(_) => (
                            Err(VoiceDeskError::InvalidConfig {
                                field: sid.clone(),
                                reason: "scorer timed out".to_string(),
                            }),
                            true,
                        ),
                    }
                } else {
                    (scorer.score(&inp), false)
                }
            } else {
                (scorer.score(&inp), false)
            };
            let elapsed_ms = st0.elapsed().as_secs_f64() * 1000.0;

            if timed_out {
                let fail_eff = spec
                    .get("fallback")
                    .or_else(|| ns.get("fail_closed_effect"))
                    .and_then(|v| v.as_str())
                    .unwrap_or(&eff_unaddressed)
                    .to_string();
                let mut ex = Map::new();
                if let Some(b) = timeout_ms {
                    ex.insert("timeout_ms".to_string(), Value::from(b));
                }
                chain_trace.push(make_metadata(
                    &sid,
                    &model_ref,
                    0.0,
                    elapsed_ms,
                    "fail_closed:timeout",
                    Some(&ex),
                ));
                ex.insert("chain".to_string(), Value::Array(chain_trace));
                let dec = NuanceDecision {
                    effect: fail_eff,
                    reason: "scorer_timeout".to_string(),
                    event: ev,
                    addressed_actor: None,
                    conversation_active: conv_active,
                    conversation_remaining_ms: conv_rem_ms,
                    hot_context: None,
                    references_prior_context: references_prior,
                    should_wake: false,
                    metadata: make_metadata(
                        &sid,
                        &model_ref,
                        0.0,
                        elapsed_ms,
                        "fail_closed:timeout",
                        Some(&ex),
                    ),
                };
                self.persist_warm(&dec);
                self.last_decision = Some(dec.clone());
                return dec;
            }

            let res = match scored {
                Ok(mut r) => {
                    if r.scorer_id.is_empty() {
                        r.scorer_id = sid.clone();
                    }
                    if r.model_ref.is_empty() {
                        r.model_ref = model_ref.clone();
                    }
                    r.latency_ms = elapsed_ms;
                    r
                }
                Err(e) => {
                    // Fail-closed on scorer crash/error!
                    let fail_eff = spec
                        .get("fallback")
                        .and_then(|v| v.as_str())
                        .unwrap_or(&eff_unaddressed)
                        .to_string();
                    let mut ex = Map::new();
                    ex.insert("error".to_string(), Value::String(e.to_string()));
                    chain_trace.push(make_metadata(
                        &sid,
                        &model_ref,
                        0.0,
                        elapsed_ms,
                        "fail_closed:error",
                        Some(&ex),
                    ));
                    ex.insert("chain".to_string(), Value::Array(chain_trace));
                    let dec = NuanceDecision {
                        effect: fail_eff,
                        reason: "scorer_error".to_string(),
                        event: ev,
                        addressed_actor: None,
                        conversation_active: conv_active,
                        conversation_remaining_ms: conv_rem_ms,
                        hot_context: None,
                        references_prior_context: references_prior,
                        should_wake: false,
                        metadata: make_metadata(
                            &sid,
                            &model_ref,
                            0.0,
                            elapsed_ms,
                            "fail_closed:error",
                            Some(&ex),
                        ),
                    };
                    self.persist_warm(&dec);
                    self.last_decision = Some(dec.clone());
                    return dec;
                }
            };

            // Interpret scorer result using DATA thresholds & abstain band
            let fail_closed_eff = spec
                .get("fallback")
                .or_else(|| ns.get("fail_closed_effect"))
                .and_then(|v| v.as_str())
                .unwrap_or(&eff_unaddressed)
                .to_string();
            let band = parse_band(spec.get("abstain_band"))
                .or_else(|| parse_band(ns.get("default_abstain_band")));
            let mono_th = spec
                .get("monologue_threshold")
                .or_else(|| ns.get("default_monologue_threshold"))
                .and_then(|v| v.as_f64());
            let wake_th = spec
                .get("wake_threshold")
                .or_else(|| ns.get("default_wake_threshold"))
                .and_then(|v| v.as_f64());

            let p_addr = res
                .probs
                .iter()
                .filter(|(k, _)| addressed_labels.contains(&k.to_lowercase()))
                .map(|(_, &v)| v)
                .reduce(f64::max);
            let p_mono = res
                .probs
                .iter()
                .filter(|(k, _)| monologue_labels.contains(&k.to_lowercase()))
                .map(|(_, &v)| v)
                .reduce(f64::max);
            let conf = res
                .confidence
                .or_else(|| [p_addr, p_mono].into_iter().flatten().reduce(f64::max))
                .unwrap_or(0.0);
            let verdict = res.verdict.as_deref().unwrap_or("").to_lowercase();

            let (act, reason, eff_conf, prov, exp_eff): (
                &str,
                String,
                f64,
                String,
                Option<String>,
            ) = if verdict == "pass" {
                ("pass", res.reason.clone(), conf, res.provenance.clone(), None)
            } else if verdict == "abstain" {
                (
                    "stay_quiet",
                    if res.reason.is_empty() {
                        "abstain_band".to_string()
                    } else {
                        res.reason.clone()
                    },
                    conf,
                    "fail_closed:abstain_band".to_string(),
                    Some(fail_closed_eff),
                )
            } else if verdict == "reject" {
                (
                    "stay_quiet",
                    if res.reason.is_empty() {
                        "scorer_rejected".to_string()
                    } else {
                        res.reason.clone()
                    },
                    conf,
                    res.provenance.clone(),
                    Some(res.effect.clone().unwrap_or(fail_closed_eff)),
                )
            } else if p_mono.is_some() || p_addr.is_some() {
                if let (Some(pm), Some(mt)) = (p_mono, mono_th) {
                    if pm >= mt {
                        (
                            "stay_quiet",
                            if res.reason.is_empty() {
                                "monologue_or_camera".to_string()
                            } else {
                                res.reason.clone()
                            },
                            pm,
                            res.provenance.clone(),
                            Some(res.effect.clone().unwrap_or(fail_closed_eff)),
                        )
                    } else if let (Some(pa), Some(wt)) = (p_addr, wake_th) {
                        if pa >= wt {
                            ("wake", res.reason.clone(), pa, res.provenance.clone(), res.effect.clone())
                        } else if in_band(p_addr, band) || in_band(p_mono, band) || in_band(Some(conf), band) {
                            ("stay_quiet", "abstain_band".to_string(), conf, "fail_closed:abstain_band".to_string(), Some(fail_closed_eff))
                        } else {
                            ("stay_quiet", "below_wake_threshold".to_string(), conf, "fail_closed:low_confidence".to_string(), Some(fail_closed_eff))
                        }
                    } else if in_band(p_mono, band) || in_band(Some(conf), band) {
                        ("stay_quiet", "abstain_band".to_string(), conf, "fail_closed:abstain_band".to_string(), Some(fail_closed_eff))
                    } else {
                        ("stay_quiet", "below_wake_threshold".to_string(), conf, "fail_closed:low_confidence".to_string(), Some(fail_closed_eff))
                    }
                } else if let (Some(pa), Some(wt)) = (p_addr, wake_th) {
                    if pa >= wt {
                        ("wake", res.reason.clone(), pa, res.provenance.clone(), res.effect.clone())
                    } else if in_band(p_addr, band) || in_band(Some(conf), band) {
                        ("stay_quiet", "abstain_band".to_string(), conf, "fail_closed:abstain_band".to_string(), Some(fail_closed_eff))
                    } else {
                        ("stay_quiet", "below_wake_threshold".to_string(), conf, "fail_closed:low_confidence".to_string(), Some(fail_closed_eff))
                    }
                } else {
                    ("stay_quiet", "abstain_band".to_string(), conf, "fail_closed:abstain_band".to_string(), Some(fail_closed_eff))
                }
            } else if verdict == "wake" {
                if wake_th.map(|wt| conf < wt).unwrap_or(false) {
                    let prov_s = if in_band(Some(conf), band) {
                        "fail_closed:abstain_band"
                    } else {
                        "fail_closed:low_confidence"
                    };
                    ("stay_quiet", "abstain_band".to_string(), conf, prov_s.to_string(), Some(fail_closed_eff))
                } else {
                    ("wake", res.reason.clone(), conf, res.provenance.clone(), res.effect.clone())
                }
            } else {
                ("stay_quiet", res.reason.clone(), conf, "fail_closed:uncertain".to_string(), Some(fail_closed_eff))
            };

            let mut step_ex = res.extra.clone();
            step_ex.insert("action".to_string(), Value::String(act.to_string()));
            step_ex.insert("reason".to_string(), Value::String(reason.clone()));
            chain_trace.push(make_metadata(
                &res.scorer_id,
                &res.model_ref,
                eff_conf,
                res.latency_ms,
                &prov,
                Some(&step_ex),
            ));

            if act == "pass" {
                for tk in ["taint", "taint_sources", "speaker_verified", "speaker_similarity"] {
                    if let Some(v) = res.extra.get(tk) {
                        deciding_extra.insert(tk.to_string(), v.clone());
                    }
                }
                continue;
            }

            current_action = Some(act.to_string());
            deciding_sid = res.scorer_id;
            deciding_model_ref = res.model_ref;
            deciding_conf = eff_conf;
            deciding_latency = res.latency_ms;
            deciding_prov = prov.clone();
            deciding_reason = reason.clone();
            deciding_effect = exp_eff;
            for (k, v) in res.extra {
                deciding_extra.insert(k, v);
            }

            if act == "stay_quiet"
                && (res.short_circuit
                    || prov.starts_with("fail_closed:")
                    || reason.starts_with("speaker_id_"))
            {
                short_circuited = true;
            }
        }

        deciding_extra.insert("chain".to_string(), Value::Array(chain_trace));
        let meta = make_metadata(
            &deciding_sid,
            &deciding_model_ref,
            deciding_conf,
            deciding_latency,
            &deciding_prov,
            Some(&deciding_extra),
        );

        if current_action.as_deref() != Some("wake") {
            let dec = NuanceDecision {
                effect: deciding_effect.unwrap_or(eff_unaddressed),
                reason: deciding_reason,
                event: ev,
                addressed_actor: None,
                conversation_active: conv_active,
                conversation_remaining_ms: conv_rem_ms,
                hot_context: None,
                references_prior_context: references_prior,
                should_wake: false,
                metadata: meta,
            };
            self.persist_warm(&dec);
            self.last_decision = Some(dec.clone());
            return dec;
        }

        let target_actor = addressed.clone().or(conv_actor);
        self.touch_conversation(target_actor.as_deref(), Some(now_ms));
        let hot_ctx = self.ring.recent_context(
            opts.attach_window_ms,
            None,
            self.attach_max_items,
            self.attach_max_chars,
            if opts.record { Some(ev.seq) } else { None },
        );

        let (chosen_effect, final_reason) = if let Some(de) = deciding_effect {
            if de != eff_addressed {
                (de, deciding_reason)
            } else if opts.worker_busy && opts.supports_steer {
                (eff_steer, "busy_worker_steer".to_string())
            } else if opts.worker_busy {
                (eff_busy, "busy_worker_coalesce".to_string())
            } else {
                (eff_addressed, deciding_reason)
            }
        } else if opts.worker_busy && opts.supports_steer {
            (eff_steer, "busy_worker_steer".to_string())
        } else if opts.worker_busy {
            (eff_busy, "busy_worker_coalesce".to_string())
        } else if addressed.is_some() || always_active.contains(&clean_modality) || explicit_sources.contains(&clean_source) {
            (eff_addressed, deciding_reason)
        } else if conv_active {
            (eff_conversation, deciding_reason)
        } else {
            (eff_addressed, deciding_reason)
        };

        let should_wake = chosen_effect != eff_unaddressed;
        let dec = NuanceDecision {
            effect: chosen_effect,
            reason: final_reason,
            event: ev,
            addressed_actor: target_actor,
            conversation_active: true,
            conversation_remaining_ms: self.conversation_window_ms(),
            hot_context: Some(hot_ctx),
            references_prior_context: references_prior,
            should_wake,
            metadata: meta,
        };
        self.last_decision = Some(dec.clone());
        dec
    }

    pub fn dispatch(
        &mut self,
        decision: &NuanceDecision,
        context: &Value,
    ) -> Result<Value, VoiceDeskError> {
        let Some(handler) = self.effect_handlers.get(&decision.effect).cloned() else {
            return Err(VoiceDeskError::UnknownEffectHandler {
                effect: decision.effect.clone(),
            });
        };
        *self
            .effect_counts
            .entry(decision.effect.clone())
            .or_insert(0) += 1;
        Ok(handler.handle(decision, context))
    }

    pub fn status(&mut self) -> Value {
        let (active, actor, rem) = self.conversation_active(None);
        let mut effects: Vec<String> = self.effect_handlers.keys().cloned().collect();
        effects.sort();
        let mut scorers: Vec<String> = self
            .scorer_kinds
            .keys()
            .chain(self.custom_scorers.keys())
            .cloned()
            .collect::<HashSet<_>>()
            .into_iter()
            .collect();
        scorers.sort();
        json!({
            "quiet_by_default_while_unaddressed": self.quiet_by_default_while_unaddressed(),
            "conversation_window_ms": self.conversation_window_ms(),
            "conversation_active": active,
            "conversation_actor": actor,
            "conversation_remaining_ms": rem,
            "ring": self.ring.stats(),
            "registered_effects": effects,
            "registered_scorers": scorers,
            "effect_counts": self.effect_counts,
            "last_effect": self.last_decision.as_ref().map(|d| d.effect.as_str()),
        })
    }
}

fn merge_json_top(base: &Value, ov: &Value) -> Value {
    let (Some(bm), Some(om)) = (base.as_object(), ov.as_object()) else {
        return ov.clone();
    };
    let mut out = bm.clone();
    for (k, v) in om {
        if let (Some(sub_b), Some(sub_o)) = (out.get(k).and_then(|x| x.as_object()), v.as_object())
        {
            let mut merged = sub_b.clone();
            for (sk, sv) in sub_o {
                merged.insert(sk.clone(), sv.clone());
            }
            out.insert(k.clone(), Value::Object(merged));
        } else {
            out.insert(k.clone(), v.clone());
        }
    }
    Value::Object(out)
}
