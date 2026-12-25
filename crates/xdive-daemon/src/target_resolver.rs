//! Finds the one thing somebody means by a name: by what is on the screen (`look_up.rs`), else a small model that knows what
//! "Send" is called here, else a model that looks at the picture. What things are called, the small words, the layers and the
//! ways of finding, in order, are rows of `tools/route-model-calls/read-data/target-resolver-policy.json` (read again when the
//! file changes; the same file is built in).

use crate::element_store::{AxElementRecord, AxSnapshotTable};
use crate::look_up::{line, look_up, For, Found};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Instant, SystemTime};

pub const TARGET_RESOLVER_POLICY_REL_PATH: &str =
    "tools/route-model-calls/read-data/target-resolver-policy.json";
pub const BUNDLE_TARGET_RESOLVER_POLICY_REL_PATH: &str =
    "Contents/Resources/brain/tools/route-model-calls/read-data/target-resolver-policy.json";

const EMBEDDED_POLICY: &str = include_str!("../../../tools/route-model-calls/read-data/target-resolver-policy.json");

/// One kind of thing on a screen, and what people call it.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Kind {
    pub role: String,
    /// What it is called in an answer: "button".
    pub word: String,
    /// The same with its own article, for a word that takes none: "text".
    #[serde(default)]
    pub said: Option<String>,
    /// Other words people use for it.
    #[serde(default)]
    pub also: Vec<String>,
    /// Only something to read or look at.
    #[serde(default)]
    pub plain: bool,
    /// A row that holds other things.
    #[serde(default)]
    pub holds: bool,
    /// A window or a part of one: something to mark, never to press.
    #[serde(default)]
    pub area: bool,
    /// Something to write in: its value is what was written, not its name.
    #[serde(default)]
    pub writes: bool,
    /// Its value says how it stands, in these words.
    #[serde(default)]
    pub states: Option<BTreeMap<String, String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolverBudget {
    #[serde(default = "default_max_attempts")]
    pub max_attempts: usize,
    #[serde(default = "default_max_cost_usd")]
    pub max_cost_usd: f64,
    #[serde(default = "default_max_total_ms")]
    pub max_total_ms: u64,
}

fn default_max_attempts() -> usize { 4 }
fn default_max_cost_usd() -> f64 { 0.02 }
fn default_max_total_ms() -> u64 { 6000 }

impl Default for ResolverBudget {
    fn default() -> Self {
        Self {
            max_attempts: default_max_attempts(),
            max_cost_usd: default_max_cost_usd(),
            max_total_ms: default_max_total_ms(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TargetResolverPolicy {
    #[serde(default = "default_stale_retry")]
    pub stale_target_retry_limit: u32,
    #[serde(default = "default_max_choices")]
    pub max_disambiguate_choices: usize,
    #[serde(default = "default_min_prob")]
    pub disambiguate_min_prob: f64,
    #[serde(default = "default_ax_retry_window")]
    pub ax_retry_window_ms: u64,
    #[serde(default = "default_ax_poll")]
    pub ax_poll_interval_ms: u64,
    /// What lies on top of an app, the topmost first.
    pub layers: Vec<String>,
    pub kinds: Vec<Kind>,
    pub ordinals: BTreeMap<String, i32>,
    /// Small words before a name: "the Send button".
    pub skip_first: Vec<String>,
    /// Small words between a kind and a name: "button named Send".
    pub skip_after_kind: Vec<String>,
    pub stop_words: Vec<String>,
    /// Words that mean the same on a button. They help to list the closest names, never to choose.
    pub same_meaning: Vec<Vec<String>>,
    pub tiers: Vec<String>,
    #[serde(default = "default_redact_roles")]
    pub redact_secure_roles: Vec<String>,
    #[serde(default)]
    pub budget: ResolverBudget,
}

fn default_stale_retry() -> u32 { 1 }
fn default_max_choices() -> usize { 40 }
fn default_min_prob() -> f64 { 0.40 }
fn default_ax_retry_window() -> u64 { 1500 }
fn default_ax_poll() -> u64 { 250 }
fn default_redact_roles() -> Vec<String> { vec!["AXSecureTextField".to_string()] }

impl Default for TargetResolverPolicy {
    fn default() -> Self {
        serde_json::from_str(EMBEDDED_POLICY).expect("valid embedded target-resolver-policy.json")
    }
}

struct CachedPolicy {
    path: Option<PathBuf>,
    mtime: Option<SystemTime>,
    policy: TargetResolverPolicy,
}

fn policy_cache() -> &'static Mutex<Option<CachedPolicy>> {
    static CACHE: OnceLock<Mutex<Option<CachedPolicy>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn find_policy_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("XDIVE_TARGET_RESOLVER_POLICY_JSON") {
        let pb = PathBuf::from(p.trim());
        if pb.is_file() {
            return Some(pb);
        }
    }
    let mut roots = Vec::new();
    if let Ok(r) = std::env::var("XDIVE_REPO_ROOT") {
        if !r.trim().is_empty() {
            roots.push(PathBuf::from(r.trim()));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd.clone());
        for a in cwd.ancestors().skip(1).take(4) {
            roots.push(a.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for a in exe.ancestors().skip(1).take(5) {
            roots.push(a.to_path_buf());
        }
    }
    for root in roots {
        for rel in [
            TARGET_RESOLVER_POLICY_REL_PATH,
            BUNDLE_TARGET_RESOLVER_POLICY_REL_PATH,
        ] {
            let cand = root.join(rel);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub fn load_target_resolver_policy() -> TargetResolverPolicy {
    let found = find_policy_path();
    let mtime = found
        .as_ref()
        .and_then(|p| fs::metadata(p).ok().and_then(|m| m.modified().ok()));
    if let Ok(mut guard) = policy_cache().lock() {
        if let Some(ref cached) = *guard {
            if cached.path == found && cached.mtime == mtime {
                return cached.policy.clone();
            }
        }
        let policy = found
            .as_deref()
            .and_then(load_target_resolver_policy_from)
            .unwrap_or_default();
        *guard = Some(CachedPolicy {
            path: found,
            mtime,
            policy: policy.clone(),
        });
        return policy;
    }
    found
        .as_deref()
        .and_then(load_target_resolver_policy_from)
        .unwrap_or_default()
}

pub fn load_target_resolver_policy_from(path: &Path) -> Option<TargetResolverPolicy> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<TargetResolverPolicy>(&raw).ok()
}

/// One way that was tried, and how it went.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttemptReceipt {
    pub tier_or_rung: String,
    pub structured: bool,
    pub ok: bool,
    pub duration_ms: f64,
    pub cost_usd: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// A thing that was found: what it is, where it stands, and how it was found.
#[derive(Debug, Clone)]
pub struct ResolvedTarget {
    /// `t7`, for one that a find gave.
    pub ref_id: String,
    pub target_query: String,
    /// Its middle, in the picture's pixels.
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub label: String,
    /// The way it was found: one of the policy's `tiers`, `number`, or `grounder:<id>`.
    pub via: String,
    /// The app's own list it is in, with its number there. None when the app keeps no such list, or only the picture shows it.
    pub table_id: Option<String>,
    pub thing: Option<AxElementRecord>,
    /// Nothing else in that list looks like it.
    pub is_alone: bool,
    /// Only the words that were asked for are meant, not the whole text they stand in.
    pub is_part: bool,
    pub score: f64,
    pub frame_seq: u32,
    pub resolve_ms: f64,
    pub attempts: Vec<AttemptReceipt>,
}

impl ResolvedTarget {
    pub fn of(query: &str, list: &AxSnapshotTable, el: &AxElementRecord, via: &str, score: f64) -> Self {
        let (x, y) = el.center();
        Self {
            ref_id: String::new(),
            target_query: query.to_string(),
            x,
            y,
            w: el.w,
            h: el.h,
            label: el.display_name().to_string(),
            via: via.to_string(),
            table_id: list.is_kept.then(|| list.table_id.clone()),
            thing: Some(el.clone()),
            is_alone: crate::look_up::is_alone(el, list),
            is_part: false,
            score,
            frame_seq: list.frame_seq,
            resolve_ms: 0.0,
            attempts: Vec::new(),
        }
    }

    /// `(list, number)`, for the app that made the list.
    pub fn handle(&self) -> Option<(String, u32)> {
        Some((self.table_id.clone()?, self.thing.as_ref()?.n))
    }
}

/// Map coordinates from `coord_space` into exact screenshot pixel space `(x, y)`.
pub fn map_coords(x: f64, y: f64, coord_space: &str, frame_w: u32, frame_h: u32) -> Option<(i32, i32)> {
    if frame_w == 0 || frame_h == 0 || !x.is_finite() || !y.is_finite() {
        return None;
    }
    let (px, py) = match coord_space.trim().to_ascii_lowercase().as_str() {
        "norm1000" => {
            if !(0.0..=1000.0).contains(&x) || !(0.0..=1000.0).contains(&y) {
                return None;
            }
            (
                ((x / 1000.0) * frame_w as f64).round() as i32,
                ((y / 1000.0) * frame_h as f64).round() as i32,
            )
        }
        "normalized" => {
            if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
                return None;
            }
            (
                (x * frame_w as f64).round() as i32,
                (y * frame_h as f64).round() as i32,
            )
        }
        _ => (x.round() as i32, y.round() as i32),
    };
    let max_x = frame_w.saturating_sub(1) as i32;
    let max_y = frame_h.saturating_sub(1) as i32;
    if px < 0 || py < 0 || px > frame_w as i32 || py > frame_h as i32 {
        return None;
    }
    Some((px.clamp(0, max_x), py.clamp(0, max_y)))
}

/// Parse strict JSON grounding output or `click X Y` native action token fallback.
pub fn parse_grounder_response(
    raw: &str,
    coord_space: &str,
    frame_w: u32,
    frame_h: u32,
) -> Option<(i32, i32, Option<[i32; 4]>, f64)> {
    let trimmed = raw.trim();
    if let (Some(start), Some(end)) = (trimmed.find('{'), trimmed.rfind('}')) {
        if start <= end {
            if let Ok(v) = serde_json::from_str::<Value>(&trimmed[start..=end]) {
                if v.get("found").and_then(|b| b.as_bool()) == Some(false) {
                    return None;
                }
                let x = v.get("x").and_then(|n| n.as_f64())?;
                let y = v.get("y").and_then(|n| n.as_f64())?;
                let (px, py) = map_coords(x, y, coord_space, frame_w, frame_h)?;
                let conf = v.get("confidence").and_then(|c| c.as_f64()).unwrap_or(0.8);
                let box_px = v.get("box").and_then(|b| b.as_array()).and_then(|arr| {
                    if arr.len() >= 4 {
                        let (bx, by) = map_coords(
                            arr[0].as_f64()?,
                            arr[1].as_f64()?,
                            coord_space,
                            frame_w,
                            frame_h,
                        )?;
                        let (bx2, by2) = match coord_space.to_ascii_lowercase().as_str() {
                            "norm1000" => (
                                ((arr[2].as_f64()? / 1000.0) * frame_w as f64).round() as i32,
                                ((arr[3].as_f64()? / 1000.0) * frame_h as f64).round() as i32,
                            ),
                            "normalized" => (
                                (arr[2].as_f64()? * frame_w as f64).round() as i32,
                                (arr[3].as_f64()? * frame_h as f64).round() as i32,
                            ),
                            _ => (arr[2].as_f64()?.round() as i32, arr[3].as_f64()?.round() as i32),
                        };
                        Some([bx, by, bx2.max(1), by2.max(1)])
                    } else {
                        None
                    }
                });
                return Some((px, py, box_px, conf));
            }
        }
    }

    // Native action fallback (`click X Y`)
    for line in trimmed.lines() {
        let low = line.trim().to_ascii_lowercase();
        if let Some(rest) = low.strip_prefix("click ") {
            let nums: Vec<f64> = rest
                .split([',', ' ', '(', ')'])
                .filter_map(|s| s.parse::<f64>().ok())
                .collect();
            if nums.len() >= 2 {
                let (px, py) = map_coords(nums[0], nums[1], coord_space, frame_w, frame_h)?;
                return Some((px, py, None, 0.7));
            }
        }
    }
    None
}

#[derive(Debug, Clone)]
pub struct DisambiguateChoice {
    pub index: usize,
    pub probability: f64,
    pub cost_usd: f64,
}

#[derive(Debug, Clone)]
pub struct GrounderHit {
    pub provider_id: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub confidence: f64,
    pub frame_seq: u32,
    pub cost_usd: f64,
}

pub trait ResolverBackend {
    fn choose_ax_candidate(
        &self,
        _query: &str,
        _choices: &[(usize, String)],
    ) -> Result<Option<DisambiguateChoice>, String> {
        Ok(None)
    }

    fn ground_visually(&self, _query: &str) -> Result<Option<GrounderHit>, String> {
        Ok(None)
    }
}

pub struct ResolverPipeline;

impl ResolverPipeline {
    /// Goes through the policy's `tiers`. When several things have the name it ends there: which one is meant is for whoever
    /// asked to say, not for a model to guess. `Err`: what was tried.
    pub fn find(
        query: &str, near: Option<&str>, want: For, list: Option<&AxSnapshotTable>, policy: &TargetResolverPolicy, backend: &dyn ResolverBackend,
    ) -> Result<ResolvedTarget, Vec<AttemptReceipt>> {
        let start = Instant::now();
        let mut attempts: Vec<AttemptReceipt> = Vec::new();
        let mut spent = 0.0;
        let found = list.map(|list| look_up(query, near, want, list, policy));
        let done = |target: ResolvedTarget, attempts| Ok(ResolvedTarget { attempts, resolve_ms: start.elapsed().as_secs_f64() * 1000.0, ..target });

        for tier in &policy.tiers {
            let t0 = Instant::now();
            let receipt = |ok: bool, cost_usd: f64, reason: Option<&str>| AttemptReceipt {
                tier_or_rung: tier.clone(),
                structured: tier != "vision_grounder",
                ok,
                duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                cost_usd,
                reason: reason.map(String::from),
            };
            let spent_up = [
                (attempts.len() >= policy.budget.max_attempts, "budget_max_attempts_exceeded"),
                (spent >= policy.budget.max_cost_usd, "budget_max_cost_exceeded"),
                (start.elapsed().as_millis() as u64 >= policy.budget.max_total_ms, "budget_max_total_ms_exceeded"),
            ];
            if let Some((_, why)) = spent_up.iter().find(|(over, _)| *over) {
                attempts.push(receipt(false, 0.0, Some(why)));
                break;
            }
            match (tier.as_str(), list.zip(found.as_ref())) {
                ("ax_direct" | "ax_fuzzy" | "ax_choice_text", None) => attempts.push(receipt(false, 0.0, Some("no_ax_table"))),
                ("ax_direct" | "ax_fuzzy", Some((list, Found::One(hit)))) if hit.sure == (tier == "ax_direct") => {
                    attempts.push(receipt(true, 0.0, None));
                    let found = ResolvedTarget::of(query, list, hit.thing, tier, if hit.sure { 1.0 } else { 0.8 });
                    return done(ResolvedTarget { is_part: hit.part, ..found }, attempts);
                }
                ("ax_direct" | "ax_fuzzy", Some((_, Found::Several(_)))) => {
                    attempts.push(receipt(false, 0.0, Some("several_things_have_the_name")));
                    return Err(attempts);
                }
                ("ax_direct" | "ax_fuzzy", _) => attempts.push(receipt(false, 0.0, Some("no_such_name"))),
                ("ax_choice_text", Some((list, _))) => {
                    let close = match &found {
                        Some(Found::Nothing(close)) => close.as_slice(),
                        _ => &[],
                    };
                    let others = list.elements.iter().filter(|el| el.w > 0 && el.h > 0 && !close.iter().any(|c| c.n == el.n));
                    let cands: Vec<&AxElementRecord> = close.iter().copied().chain(others).take(policy.max_disambiguate_choices).collect();
                    let mut choices: Vec<(usize, String)> = cands.iter().enumerate().map(|(i, el)| (i, line(el, policy))).collect();
                    choices.push((cands.len(), "none of these".to_string()));
                    match backend.choose_ax_candidate(query, &choices) {
                        Ok(Some(hit)) if hit.index < cands.len() && hit.probability >= policy.disambiguate_min_prob => {
                            attempts.push(receipt(true, hit.cost_usd, None));
                            return done(ResolvedTarget::of(query, list, cands[hit.index], tier, hit.probability), attempts);
                        }
                        Ok(declined) => {
                            let cost = declined.map_or(0.0, |hit| hit.cost_usd);
                            spent += cost;
                            attempts.push(receipt(false, cost, Some("choice_declined_or_low_prob")));
                        }
                        Err(err) => attempts.push(receipt(false, 0.0, Some(&err))),
                    }
                }
                ("vision_grounder", _) => match backend.ground_visually(query) {
                    Ok(Some(hit)) => {
                        attempts.push(receipt(true, hit.cost_usd, None));
                        let seen = ResolvedTarget {
                            ref_id: String::new(),
                            target_query: query.to_string(),
                            x: hit.x,
                            y: hit.y,
                            w: hit.w,
                            h: hit.h,
                            label: query.to_string(),
                            via: format!("grounder:{}", hit.provider_id),
                            table_id: None,
                            thing: None,
                            is_alone: false,
                            is_part: false,
                            score: hit.confidence,
                            frame_seq: hit.frame_seq,
                            resolve_ms: 0.0,
                            attempts: Vec::new(),
                        };
                        return done(seen, attempts);
                    }
                    Ok(None) => attempts.push(receipt(false, 0.0, Some("grounder_unavailable_or_not_found"))),
                    Err(err) => attempts.push(receipt(false, 0.0, Some(&err))),
                },
                _ => attempts.push(receipt(false, 0.0, Some("unknown_tier_skipped"))),
            }
        }
        Err(attempts)
    }
}

/// What `find` answers.
pub fn resolved_target_to_json(t: &ResolvedTarget) -> Value {
    json!({
        "ok": true,
        "found": true,
        "ref": t.ref_id,
        "target_query": t.target_query,
        "x": t.x,
        "y": t.y,
        "w": t.w,
        "h": t.h,
        "table_id": t.table_id,
        "element_n": t.thing.as_ref().map(|el| el.n),
        "label": t.label,
        "role": t.thing.as_ref().map(|el| &el.role),
        "layer": t.thing.as_ref().and_then(|el| el.layer.as_ref()),
        "via": t.via,
        "score": t.score,
        "frame_seq": t.frame_seq,
        "resolve_ms": t.resolve_ms,
        "attempts": t.attempts,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::element_store::ElementTableStore;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// A model that always answers the same, and counts how often it is asked.
    #[derive(Default)]
    struct Model {
        asked: AtomicUsize,
        picks: Option<DisambiguateChoice>,
        sees: Option<GrounderHit>,
    }

    impl ResolverBackend for Model {
        fn choose_ax_candidate(&self, _query: &str, _choices: &[(usize, String)]) -> Result<Option<DisambiguateChoice>, String> {
            self.asked.fetch_add(1, Ordering::Relaxed);
            Ok(self.picks.clone())
        }

        fn ground_visually(&self, _query: &str) -> Result<Option<GrounderHit>, String> {
            Ok(self.sees.clone())
        }
    }

    fn list(elements: Value) -> AxSnapshotTable {
        let mut store = ElementTableStore::new(1);
        store.ingest_ax_payload(&json!({ "table": "e1", "frame_seq": 5, "frame": [1728, 1117], "elements": elements }), 0, &[]);
        store.latest().unwrap().clone()
    }

    fn picks(probability: f64, cost_usd: f64) -> Option<DisambiguateChoice> {
        Some(DisambiguateChoice { index: 0, probability, cost_usd })
    }

    fn sees() -> Option<GrounderHit> {
        Some(GrounderHit { provider_id: "eyes".into(), x: 7, y: 8, w: 1, h: 1, confidence: 0.9, frame_seq: 1, cost_usd: 0.0 })
    }

    #[test]
    fn a_name_is_found_without_a_model_and_a_question_stays_a_question() {
        let policy = TargetResolverPolicy::default();
        let list = list(json!([
            { "n": 1, "role": "AXButton", "title": "Delete", "x": 100, "y": 100, "w": 80, "h": 28 },
            { "n": 2, "role": "AXButton", "title": "Delete", "layer": "menu", "x": 200, "y": 100, "w": 80, "h": 28 },
            { "n": 3, "role": "AXLink", "title": "Open", "x": 50, "y": 200, "w": 60, "h": 20 },
            { "n": 4, "role": "AXLink", "title": "Open", "x": 50, "y": 240, "w": 60, "h": 20 },
            { "n": 5, "role": "AXButton", "title": "Submit", "x": 50, "y": 280, "w": 60, "h": 20 }
        ]));
        let model = Model { picks: picks(0.88, 0.0001), sees: sees(), ..Model::default() };
        let find = |words: &str| ResolverPipeline::find(words, None, For::Action, Some(&list), &policy, &model);
        for (words, n, via) in [("Delete", 2, "ax_direct"), ("second open link", 4, "ax_direct"), ("submt button", 5, "ax_fuzzy")] {
            let found = find(words).unwrap();
            assert_eq!((found.handle(), found.via.as_str()), (Some(("e1".to_string(), n)), via), "{words}");
        }
        // Two things with one name: which one is meant is not for a model to guess.
        assert_eq!(find("Open").unwrap_err().last().unwrap().reason.as_deref(), Some("several_things_have_the_name"));
        assert_eq!(model.asked.load(Ordering::Relaxed), 0);
        // A name that is not there is what the model is for: it knows that this app calls it something else.
        assert_eq!(find("Launch").unwrap().via, "ax_choice_text");
        assert_eq!(model.asked.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn what_only_the_picture_shows_has_a_place_and_no_number() {
        let policy = TargetResolverPolicy::default();
        let model = Model { sees: sees(), ..Model::default() };
        let found = ResolverPipeline::find("the red dot", None, For::Action, None, &policy, &model).unwrap();
        assert_eq!((found.x, found.y, found.handle(), found.via.as_str()), (7, 8, None, "grounder:eyes"));
        assert_eq!(resolved_target_to_json(&found)["element_n"], Value::Null);
    }

    #[test]
    fn an_answer_that_cost_too_much_ends_the_search() {
        let mut policy = TargetResolverPolicy::default();
        policy.budget.max_cost_usd = 0.02;
        policy.budget.max_attempts = 10;
        let list = list(json!([{ "role": "AXButton", "title": "Save Draft", "x": 10, "y": 10, "w": 60, "h": 24 }]));
        let model = Model { picks: picks(0.1, 0.05), sees: sees(), ..Model::default() };
        let tried = ResolverPipeline::find("Keep it", None, For::Action, Some(&list), &policy, &model).unwrap_err();
        assert_eq!(tried.last().unwrap().reason.as_deref(), Some("budget_max_cost_exceeded"), "{tried:?}");
    }

    #[test]
    fn a_place_is_read_in_every_scale_a_model_uses() {
        assert_eq!(map_coords(500.0, 250.0, "norm1000", 1728, 1117), Some((864, 279)));
        assert_eq!(map_coords(0.5, 0.25, "normalized", 1000, 800), Some((500, 200)));
        assert_eq!(map_coords(120.0, 240.0, "pixels", 1000, 800), Some((120, 240)));
        assert_eq!(map_coords(1200.0, 500.0, "norm1000", 1000, 800), None);
        let read = |raw: &str| parse_grounder_response(raw, "norm1000", 1728, 1117).map(|(x, y, _, _)| (x, y));
        assert_eq!(read(r#"{"found": true, "x": 500, "y": 250, "confidence": 0.94}"#), Some((864, 279)));
        assert_eq!((read("} {"), read("] [")), (None, None));
    }
}
