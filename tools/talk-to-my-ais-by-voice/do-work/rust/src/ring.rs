//! Native Rust monotonic hot-ring buffer + dedupe + window compaction + C ABI `live_ring_op_json`.
//!
//! O(hot working set) bounded append-only multimodal ring buffer:
//! - Accepts ANY open modality string (`voice`, `typed`, `screen_delta`, `mouse_mark`, `file_drop`,
//!   or custom DATA modalities — ZERO closed enums).
//! - Strictly monotonic millisecond clock enforcement (immune to wall-clock jump or backward input).
//! - Configurable deduplication within `dedupe_window_ms` (by explicit `dedupe_key` or normalized
//!   `(actor, modality, text, payload_ref)`), folding duplicates into `repeat_count`.
//! - Deterministic window compaction (`compact`) evicting expired entries and merging duplicates.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

pub const DEFAULT_MAX_EVENTS: usize = 256;
pub const DEFAULT_WINDOW_MS: u64 = 300_000;
pub const DEFAULT_MAX_TEXT_CHARS: usize = 2000;
pub const DEFAULT_MAX_BYTES: usize = 524_288;
pub const DEFAULT_ATTACH_MAX_ITEMS: usize = 12;
pub const DEFAULT_ATTACH_MAX_CHARS: usize = 2400;

fn default_max_events() -> usize {
    DEFAULT_MAX_EVENTS
}
fn default_window_ms() -> u64 {
    DEFAULT_WINDOW_MS
}
fn default_max_text_chars() -> usize {
    DEFAULT_MAX_TEXT_CHARS
}
fn default_max_bytes() -> usize {
    DEFAULT_MAX_BYTES
}
fn default_attach_max_items() -> usize {
    DEFAULT_ATTACH_MAX_ITEMS
}
fn default_attach_max_chars() -> usize {
    DEFAULT_ATTACH_MAX_CHARS
}
fn default_repeat_count() -> u32 {
    1
}

/// Open DATA configuration for a monotonic hot ring buffer.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RingConfig {
    #[serde(default = "default_max_events")]
    pub max_events: usize,
    #[serde(default = "default_window_ms")]
    pub window_ms: u64,
    #[serde(default = "default_max_text_chars")]
    pub max_text_chars: usize,
    #[serde(default = "default_max_bytes")]
    pub max_bytes: usize,
    #[serde(default)]
    pub dedupe_window_ms: u64,
    #[serde(default = "default_attach_max_items")]
    pub attach_max_items: usize,
    #[serde(default = "default_attach_max_chars")]
    pub attach_max_chars: usize,
}

impl Default for RingConfig {
    fn default() -> Self {
        Self {
            max_events: DEFAULT_MAX_EVENTS,
            window_ms: DEFAULT_WINDOW_MS,
            max_text_chars: DEFAULT_MAX_TEXT_CHARS,
            max_bytes: DEFAULT_MAX_BYTES,
            dedupe_window_ms: 0,
            attach_max_items: DEFAULT_ATTACH_MAX_ITEMS,
            attach_max_chars: DEFAULT_ATTACH_MAX_CHARS,
        }
    }
}

impl RingConfig {
    pub fn sanitized(mut self) -> Self {
        self.max_events = self.max_events.max(1);
        self.max_text_chars = self.max_text_chars.max(32);
        self.max_bytes = self.max_bytes.max(1024);
        self.attach_max_items = self.attach_max_items.max(1);
        self.attach_max_chars = self.attach_max_chars.max(64);
        self
    }
}

/// Single immutable-semantics hot-ring observation across any open modality.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RingEvent {
    pub seq: u64,
    pub monotonic_ms: u64,
    pub actor: String,
    pub modality: String,
    pub text: String,
    #[serde(default)]
    pub payload_ref: Option<String>,
    #[serde(default)]
    pub context_refs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dedupe_key: Option<String>,
    #[serde(default = "default_repeat_count")]
    pub repeat_count: u32,
}

impl RingEvent {
    pub fn approx_bytes(&self) -> usize {
        let mut base = 64 + self.actor.len() + self.modality.len() + self.text.len();
        if let Some(ref p) = self.payload_ref {
            base += p.len();
        }
        if let Some(ref k) = self.dedupe_key {
            base += k.len();
        }
        for r in &self.context_refs {
            base += r.len();
        }
        base
    }
}

/// Input payload for appending one event to a `HotRing`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AppendInput {
    #[serde(default)]
    pub actor: String,
    #[serde(default)]
    pub modality: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub payload_ref: Option<String>,
    #[serde(default)]
    pub context_refs: Vec<String>,
    #[serde(default)]
    pub monotonic_ms: Option<u64>,
    #[serde(default)]
    pub dedupe_key: Option<String>,
    #[serde(default)]
    pub dedupe_window_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppendResult {
    pub event: RingEvent,
    pub deduped: bool,
    pub evicted: usize,
    pub size: usize,
    pub bytes: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CompactResult {
    pub now_monotonic_ms: u64,
    pub window_ms: u64,
    pub removed_expired: usize,
    pub merged_duplicates: usize,
    pub remaining: usize,
    pub bytes: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecentContext {
    pub window_ms: u64,
    pub now_monotonic_ms: u64,
    pub count: usize,
    pub modalities: Vec<String>,
    pub events: Vec<RingEvent>,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RingStats {
    pub size: usize,
    pub max_events: usize,
    pub bytes: usize,
    pub max_bytes: usize,
    pub window_ms: u64,
    pub dedupe_window_ms: u64,
    pub last_seq: u64,
    pub last_monotonic_ms: u64,
    pub deduped_total: u64,
    pub compacted_total: u64,
    pub evicted_total: u64,
}

fn normalize_text_key(s: &str) -> String {
    s.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn truncate_text(raw: &str, max_chars: usize) -> String {
    let trimmed = raw.trim();
    let count = trimmed.chars().count();
    if count <= max_chars {
        return trimmed.to_string();
    }
    let keep = max_chars.saturating_sub(1);
    let prefix: String = trimmed.chars().take(keep).collect();
    format!("{}…", prefix.trim_end())
}

fn events_duplicate(a: &RingEvent, b_actor: &str, b_mod: &str, b_text_norm: &str, b_ref: Option<&str>, b_key: Option<&str>) -> bool {
    if let (Some(ka), Some(kb)) = (a.dedupe_key.as_deref(), b_key) {
        if !ka.is_empty() && ka == kb {
            return true;
        }
    }
    a.actor == b_actor
        && a.modality == b_mod
        && a.payload_ref.as_deref() == b_ref
        && normalize_text_key(&a.text) == b_text_norm
}

/// Bounded O(hot working set) monotonic ring buffer with dedupe & window compaction.
#[derive(Debug, Clone)]
pub struct HotRing {
    pub config: RingConfig,
    events: VecDeque<RingEvent>,
    seq: u64,
    last_ms: Option<u64>,
    total_bytes: usize,
    deduped_total: u64,
    compacted_total: u64,
    evicted_total: u64,
}

impl HotRing {
    pub fn new(config: RingConfig) -> Self {
        Self {
            config: config.sanitized(),
            events: VecDeque::new(),
            seq: 0,
            last_ms: None,
            total_bytes: 0,
            deduped_total: 0,
            compacted_total: 0,
            evicted_total: 0,
        }
    }

    pub fn from_events(config: RingConfig, events: Vec<RingEvent>) -> Self {
        let mut ring = Self::new(config);
        for ev in events {
            ring.seq = ring.seq.max(ev.seq);
            ring.last_ms = Some(ring.last_ms.map_or(ev.monotonic_ms, |m| m.max(ev.monotonic_ms)));
            ring.total_bytes += ev.approx_bytes();
            ring.events.push_back(ev);
        }
        ring.enforce_bounds();
        ring
    }

    fn monotonic_now(&mut self, supplied_ms: Option<u64>) -> u64 {
        let now = match (supplied_ms, self.last_ms) {
            (Some(ms), Some(last)) => ms.max(last),
            (Some(ms), None) => ms,
            (None, Some(last)) => last,
            (None, None) => 0,
        };
        self.last_ms = Some(now);
        now
    }

    fn enforce_bounds(&mut self) -> usize {
        let mut evicted = 0usize;
        while self.events.len() > self.config.max_events {
            if let Some(old) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(old.approx_bytes());
                evicted += 1;
            }
        }
        while self.total_bytes > self.config.max_bytes && self.events.len() > 1 {
            if let Some(old) = self.events.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(old.approx_bytes());
                evicted += 1;
            }
        }
        self.evicted_total += evicted as u64;
        evicted
    }

    /// Append one event across ANY open modality; deduplicates within `dedupe_window_ms` and evicts oldest.
    pub fn append(&mut self, input: AppendInput) -> AppendResult {
        let clean_actor = {
            let s = input.actor.trim();
            if s.is_empty() {
                "person".to_string()
            } else {
                s.to_string()
            }
        };
        let clean_modality = {
            let s = input.modality.trim();
            if s.is_empty() {
                "unknown".to_string()
            } else {
                s.to_string()
            }
        };
        let clean_text = truncate_text(&input.text, self.config.max_text_chars);
        let clean_ref = input
            .payload_ref
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let clean_ctx: Vec<String> = input
            .context_refs
            .into_iter()
            .map(|r| r.trim().to_string())
            .filter(|r| !r.is_empty())
            .collect();
        let clean_key = input
            .dedupe_key
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let now = self.monotonic_now(input.monotonic_ms);
        let eff_dedupe = input.dedupe_window_ms.unwrap_or(self.config.dedupe_window_ms);

        if eff_dedupe > 0 {
            let text_norm = normalize_text_key(&clean_text);
            for existing in self.events.iter_mut().rev() {
                if now.saturating_sub(existing.monotonic_ms) > eff_dedupe {
                    break;
                }
                if events_duplicate(
                    existing,
                    &clean_actor,
                    &clean_modality,
                    &text_norm,
                    clean_ref.as_deref(),
                    clean_key.as_deref(),
                ) {
                    let old_bytes = existing.approx_bytes();
                    existing.repeat_count = existing.repeat_count.saturating_add(1);
                    existing.monotonic_ms = now;
                    for ctx in &clean_ctx {
                        if !existing.context_refs.contains(ctx) {
                            existing.context_refs.push(ctx.clone());
                        }
                    }
                    let new_bytes = existing.approx_bytes();
                    self.total_bytes = self.total_bytes.saturating_sub(old_bytes) + new_bytes;
                    self.deduped_total += 1;
                    let snapshot = existing.clone();
                    let evicted = self.enforce_bounds();
                    return AppendResult {
                        event: snapshot,
                        deduped: true,
                        evicted,
                        size: self.events.len(),
                        bytes: self.total_bytes,
                    };
                }
            }
        }

        self.seq += 1;
        let event = RingEvent {
            seq: self.seq,
            monotonic_ms: now,
            actor: clean_actor,
            modality: clean_modality,
            text: clean_text,
            payload_ref: clean_ref,
            context_refs: clean_ctx,
            dedupe_key: clean_key,
            repeat_count: 1,
        };
        self.total_bytes += event.approx_bytes();
        self.events.push_back(event.clone());
        let evicted = self.enforce_bounds();

        AppendResult {
            event,
            deduped: false,
            evicted,
            size: self.events.len(),
            bytes: self.total_bytes,
        }
    }

    /// Compact the ring: drop expired entries outside `window_ms` and fold duplicates within `dedupe_window_ms`.
    pub fn compact(
        &mut self,
        now_ms: Option<u64>,
        window_ms: Option<u64>,
        dedupe_window_ms: Option<u64>,
    ) -> CompactResult {
        let now = self.monotonic_now(now_ms);
        let eff_window = window_ms.unwrap_or(self.config.window_ms);
        let eff_dedupe = dedupe_window_ms.unwrap_or(self.config.dedupe_window_ms);

        let before = self.events.len();
        let mut alive: Vec<RingEvent> = Vec::with_capacity(before);
        let mut removed_expired = 0usize;

        for ev in self.events.drain(..) {
            if now.saturating_sub(ev.monotonic_ms) > eff_window {
                removed_expired += 1;
            } else {
                alive.push(ev);
            }
        }

        let mut merged_duplicates = 0usize;
        let compacted: Vec<RingEvent> = if eff_dedupe > 0 {
            let mut out: Vec<RingEvent> = Vec::with_capacity(alive.len());
            for ev in alive {
                let text_norm = normalize_text_key(&ev.text);
                let mut merged = false;
                for prev in out.iter_mut().rev() {
                    if ev.monotonic_ms.saturating_sub(prev.monotonic_ms) > eff_dedupe {
                        break;
                    }
                    if events_duplicate(
                        prev,
                        &ev.actor,
                        &ev.modality,
                        &text_norm,
                        ev.payload_ref.as_deref(),
                        ev.dedupe_key.as_deref(),
                    ) {
                        prev.repeat_count = prev.repeat_count.saturating_add(ev.repeat_count);
                        prev.monotonic_ms = prev.monotonic_ms.max(ev.monotonic_ms);
                        for ctx in &ev.context_refs {
                            if !prev.context_refs.contains(ctx) {
                                prev.context_refs.push(ctx.clone());
                            }
                        }
                        merged = true;
                        merged_duplicates += 1;
                        break;
                    }
                }
                if !merged {
                    out.push(ev);
                }
            }
            out
        } else {
            alive
        };

        self.total_bytes = compacted.iter().map(RingEvent::approx_bytes).sum();
        self.events = VecDeque::from(compacted);
        self.compacted_total += (removed_expired + merged_duplicates) as u64;

        CompactResult {
            now_monotonic_ms: now,
            window_ms: eff_window,
            removed_expired,
            merged_duplicates,
            remaining: self.events.len(),
            bytes: self.total_bytes,
        }
    }

    pub fn recent_events(
        &mut self,
        now_ms: Option<u64>,
        window_ms: Option<u64>,
        modalities: Option<&[String]>,
        limit: Option<usize>,
        exclude_seq: Option<u64>,
    ) -> Vec<RingEvent> {
        let now = self.monotonic_now(now_ms);
        let eff_window = window_ms.unwrap_or(self.config.window_ms);
        let mod_set: Option<HashSet<&str>> = modalities.map(|list| {
            list.iter()
                .map(|m| m.trim())
                .filter(|m| !m.is_empty())
                .collect()
        });

        let mut matched: Vec<RingEvent> = self
            .events
            .iter()
            .filter(|ev| {
                if exclude_seq == Some(ev.seq) {
                    return false;
                }
                if now.saturating_sub(ev.monotonic_ms) > eff_window {
                    return false;
                }
                if let Some(ref set) = mod_set {
                    if !set.contains(ev.modality.as_str()) {
                        return false;
                    }
                }
                true
            })
            .cloned()
            .collect();

        if let Some(lim) = limit {
            if matched.len() > lim {
                let start = matched.len() - lim;
                matched = matched.split_off(start);
            }
        }
        matched
    }

    pub fn recent_context(
        &mut self,
        now_ms: Option<u64>,
        window_ms: Option<u64>,
        modalities: Option<&[String]>,
        max_items: Option<usize>,
        max_chars: Option<usize>,
        exclude_seq: Option<u64>,
    ) -> RecentContext {
        let now = self.monotonic_now(now_ms);
        let eff_window = window_ms.unwrap_or(self.config.window_ms);
        let eff_max_items = max_items.unwrap_or(self.config.attach_max_items);
        let eff_max_chars = max_chars.unwrap_or(self.config.attach_max_chars);

        let mut events = self.recent_events(
            Some(now),
            Some(eff_window),
            modalities,
            Some(eff_max_items),
            exclude_seq,
        );

        let mut lines: Vec<String> = events
            .iter()
            .map(|ev| {
                let age_s = now.saturating_sub(ev.monotonic_ms) / 1000;
                let ref_part = match &ev.payload_ref {
                    Some(r) if !r.is_empty() => format!(" (ref={r})"),
                    _ => String::new(),
                };
                let ctx_part = if ev.context_refs.is_empty() {
                    String::new()
                } else {
                    format!(" [refs={}]", ev.context_refs.join(","))
                };
                let rep_part = if ev.repeat_count > 1 {
                    format!(" (x{})", ev.repeat_count)
                } else {
                    String::new()
                };
                format!(
                    "[{} -{}s] {}: {}{}{}{}",
                    ev.modality, age_s, ev.actor, ev.text, ref_part, ctx_part, rep_part
                )
            })
            .collect();

        while lines.len() > 1
            && lines.iter().map(|ln| ln.chars().count() + 1).sum::<usize>() > eff_max_chars
        {
            lines.remove(0);
            events.remove(0);
        }
        let mut summary = lines.join("\n");
        let summary_chars = summary.chars().count();
        if summary_chars > eff_max_chars {
            let skip = summary_chars - eff_max_chars;
            summary = summary.chars().skip(skip).collect();
        }
        let mods: Vec<String> = events
            .iter()
            .map(|e| e.modality.clone())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();

        RecentContext {
            window_ms: eff_window,
            now_monotonic_ms: now,
            count: events.len(),
            modalities: mods,
            events,
            summary,
        }
    }

    pub fn clear(&mut self) {
        self.events.clear();
        self.total_bytes = 0;
    }

    pub fn all_events(&self) -> Vec<RingEvent> {
        self.events.iter().cloned().collect()
    }

    pub fn stats(&self) -> RingStats {
        RingStats {
            size: self.events.len(),
            max_events: self.config.max_events,
            bytes: self.total_bytes,
            max_bytes: self.config.max_bytes,
            window_ms: self.config.window_ms,
            dedupe_window_ms: self.config.dedupe_window_ms,
            last_seq: self.seq,
            last_monotonic_ms: self.last_ms.unwrap_or(0),
            deduped_total: self.deduped_total,
            compacted_total: self.compacted_total,
            evicted_total: self.evicted_total,
        }
    }
}

// ------------------------------------------------------------------ Named Ring Store & FFI Dispatcher

fn ring_store() -> &'static Mutex<HashMap<String, HotRing>> {
    static STORE: OnceLock<Mutex<HashMap<String, HotRing>>> = OnceLock::new();
    STORE.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Debug, Deserialize)]
struct RingOpRequest {
    op: String,
    #[serde(default)]
    ring_id: Option<String>,
    #[serde(default)]
    config: Option<RingConfig>,
    #[serde(default)]
    events: Option<Vec<RingEvent>>,
    #[serde(default)]
    event: Option<AppendInput>,
    #[serde(default)]
    now_ms: Option<u64>,
    #[serde(default)]
    window_ms: Option<u64>,
    #[serde(default)]
    dedupe_window_ms: Option<u64>,
    #[serde(default)]
    modalities: Option<Vec<String>>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    max_items: Option<usize>,
    #[serde(default)]
    max_chars: Option<usize>,
    #[serde(default)]
    exclude_seq: Option<u64>,
}

fn execute_on_ring(ring: &mut HotRing, req: RingOpRequest) -> Value {
    match req.op.as_str() {
        "create" => serde_json::json!({
            "ok": true,
            "stats": ring.stats(),
        }),
        "append" => {
            let input = req.event.unwrap_or_default();
            let res = ring.append(input);
            serde_json::json!({
                "ok": true,
                "event": res.event,
                "deduped": res.deduped,
                "evicted": res.evicted,
                "size": res.size,
                "bytes": res.bytes,
            })
        }
        "compact" => {
            let res = ring.compact(req.now_ms, req.window_ms, req.dedupe_window_ms);
            serde_json::json!({
                "ok": true,
                "result": res,
            })
        }
        "recent_events" => {
            let evs = ring.recent_events(
                req.now_ms,
                req.window_ms,
                req.modalities.as_deref(),
                req.limit,
                req.exclude_seq,
            );
            serde_json::json!({
                "ok": true,
                "events": evs,
            })
        }
        "recent_context" => {
            let ctx = ring.recent_context(
                req.now_ms,
                req.window_ms,
                req.modalities.as_deref(),
                req.max_items,
                req.max_chars,
                req.exclude_seq,
            );
            serde_json::json!({
                "ok": true,
                "context": ctx,
            })
        }
        "stats" => serde_json::json!({
            "ok": true,
            "stats": ring.stats(),
        }),
        "clear" => {
            ring.clear();
            serde_json::json!({
                "ok": true,
                "stats": ring.stats(),
            })
        }
        other => serde_json::json!({
            "ok": false,
            "error": format!("unknown ring op: {other}"),
        }),
    }
}

/// JSON dispatcher backing C ABI `live_ring_op_json`.
///
/// Supports stateful named rings (`ring_id`: `"default"` or custom) AND stateless single-shot
/// calls when `events` is passed without `ring_id`.
pub fn handle_live_ring_op_json(raw: &str) -> Value {
    let t0 = Instant::now();
    let req: RingOpRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => {
            return serde_json::json!({
                "ok": false,
                "error": format!("invalid ring request: {e}"),
            })
        }
    };

    let mut out = if req.op == "drop" {
        let rid = req.ring_id.unwrap_or_default();
        let dropped = ring_store()
            .lock()
            .ok()
            .map(|mut g| g.remove(&rid).is_some())
            .unwrap_or(false);
        serde_json::json!({ "ok": true, "dropped": dropped })
    } else if let Some(ref rid) = req.ring_id {
        let rid_key = rid.clone();
        match ring_store().lock() {
            Ok(mut guard) => {
                if req.op == "create" {
                    let ring = HotRing::new(req.config.clone().unwrap_or_default());
                    let stats = ring.stats();
                    guard.insert(rid_key.clone(), ring);
                    serde_json::json!({ "ok": true, "ring_id": rid_key, "stats": stats })
                } else {
                    let ring = guard
                        .entry(rid_key.clone())
                        .or_insert_with(|| HotRing::new(req.config.clone().unwrap_or_default()));
                    let mut val = execute_on_ring(ring, req);
                    if let Some(obj) = val.as_object_mut() {
                        obj.insert("ring_id".to_string(), Value::String(rid_key));
                    }
                    val
                }
            }
            Err(_) => serde_json::json!({ "ok": false, "error": "ring_store_poisoned" }),
        }
    } else {
        // Stateless mode: hydrate temporary ring from `events`, run op, return updated `all_events`.
        let cfg = req.config.clone().unwrap_or_default();
        let seed = req.events.clone().unwrap_or_default();
        let mut ring = HotRing::from_events(cfg, seed);
        let mut val = execute_on_ring(&mut ring, req);
        if let Some(obj) = val.as_object_mut() {
            obj.insert(
                "all_events".to_string(),
                serde_json::to_value(ring.all_events()).unwrap_or(Value::Array(Vec::new())),
            );
        }
        val
    };

    if let Some(obj) = out.as_object_mut() {
        obj.insert(
            "elapsed_us".to_string(),
            Value::from(t0.elapsed().as_micros() as u64),
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monotonic_clamp_eviction_and_open_modalities() {
        let mut ring = HotRing::new(RingConfig {
            max_events: 3,
            window_ms: 60_000,
            ..Default::default()
        });
        let r1 = ring.append(AppendInput {
            actor: "person".into(),
            modality: "voice".into(),
            text: "open logs".into(),
            monotonic_ms: Some(10_000),
            ..Default::default()
        });
        assert_eq!(r1.event.seq, 1);
        assert_eq!(r1.event.monotonic_ms, 10_000);

        // Backward clock jump is clamped monotonically!
        let r2 = ring.append(AppendInput {
            actor: "sensor:lidar".into(),
            modality: "custom_telemetry_v9".into(),
            text: "desk motion".into(),
            monotonic_ms: Some(5_000),
            ..Default::default()
        });
        assert_eq!(r2.event.monotonic_ms, 10_000);

        ring.append(AppendInput {
            actor: "person".into(),
            modality: "typed".into(),
            text: "third".into(),
            monotonic_ms: Some(11_000),
            ..Default::default()
        });
        let r4 = ring.append(AppendInput {
            actor: "person".into(),
            modality: "mouse_mark".into(),
            text: "fourth".into(),
            monotonic_ms: Some(12_000),
            ..Default::default()
        });
        assert_eq!(r4.evicted, 1);
        assert_eq!(r4.size, 3);
        let evs = ring.recent_events(Some(12_000), None, None, None, None);
        assert_eq!(evs[0].seq, 2);
        assert_eq!(evs[0].modality, "custom_telemetry_v9");
    }

    #[test]
    fn dedupe_and_window_compaction() {
        let mut ring = HotRing::new(RingConfig {
            max_events: 32,
            window_ms: 10_000,
            dedupe_window_ms: 2_000,
            ..Default::default()
        });
        let a = ring.append(AppendInput {
            actor: "screen".into(),
            modality: "screen_delta".into(),
            text: "Cursor window focused".into(),
            monotonic_ms: Some(1_000),
            context_refs: vec!["win:1".into()],
            ..Default::default()
        });
        assert!(!a.deduped);

        // Duplicate within 2s dedupe window folds into seq 1 instead of bloating ring
        let b = ring.append(AppendInput {
            actor: "screen".into(),
            modality: "screen_delta".into(),
            text: "  cursor   window focused ".into(),
            monotonic_ms: Some(2_500),
            context_refs: vec!["win:2".into()],
            ..Default::default()
        });
        assert!(b.deduped);
        assert_eq!(b.event.seq, 1);
        assert_eq!(b.event.repeat_count, 2);
        assert_eq!(b.event.context_refs, vec!["win:1", "win:2"]);
        assert_eq!(ring.stats().size, 1);

        // Add fresher event at t=20_000 -> compact drops expired seq 1 (age 17.5s > 10s window)
        ring.append(AppendInput {
            actor: "person".into(),
            modality: "voice".into(),
            text: "ship wave 2c".into(),
            monotonic_ms: Some(20_000),
            ..Default::default()
        });
        let c = ring.compact(Some(20_000), None, None);
        assert_eq!(c.removed_expired, 1);
        assert_eq!(c.remaining, 1);

        let ctx = ring.recent_context(Some(21_000), None, None, None, None, None);
        assert_eq!(ctx.count, 1);
        assert!(ctx.summary.contains("[voice -1s] person: ship wave 2c"));
    }
}
