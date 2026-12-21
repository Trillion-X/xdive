//! V69 fabrohl: real-time just-enough on-screen words synced with speech & cursor attention.
//!
//! Full Rust port of `server/realtime_visual.py` + `read-data/realtime-visual.json`.

use crate::error::VoiceDeskError;
use chrono::Local;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Instant;

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

pub const DEFAULT_REALTIME_VISUAL_JSON: &str =
    include_str!("../../../read-data/realtime-visual.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct JustEnoughConfig {
    #[serde(default = "default_max_words")]
    pub max_words: usize,
    #[serde(default = "default_max_chars")]
    pub max_chars: usize,
    #[serde(default = "default_ellipsis")]
    pub ellipsis: String,
    #[serde(default)]
    pub strip_fillers: Vec<String>,
    #[serde(default)]
    pub strip_lead_ins: Vec<String>,
}

fn default_max_words() -> usize { 8 }
fn default_max_chars() -> usize { 56 }
fn default_ellipsis() -> String { "…".to_string() }

impl Default for JustEnoughConfig {
    fn default() -> Self {
        Self {
            max_words: 8,
            max_chars: 56,
            ellipsis: "…".to_string(),
            strip_fillers: Vec::new(),
            strip_lead_ins: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CursorAttentionConfig {
    #[serde(default)]
    pub default_preset: Option<String>,
    #[serde(default)]
    pub stream_duration_s: f64,
    #[serde(default = "default_clear_after_ms")]
    pub clear_after_ms: u64,
    #[serde(default)]
    pub attention_verbs: Vec<String>,
}

fn default_clear_after_ms() -> u64 { 2400 }

impl Default for CursorAttentionConfig {
    fn default() -> Self {
        Self {
            default_preset: Some("indigo".to_string()),
            stream_duration_s: 0.0,
            clear_after_ms: 2400,
            attention_verbs: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct VisualTimingConfig {
    #[serde(default = "default_timing_file")]
    pub file: String,
    #[serde(default = "default_true")]
    pub redact_words: bool,
}

fn default_timing_file() -> String { "realtime-visual.jsonl".to_string() }
fn default_true() -> bool { true }

impl Default for VisualTimingConfig {
    fn default() -> Self {
        Self {
            file: default_timing_file(),
            redact_words: true,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct RealtimeVisualPolicy {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default = "default_budget_ms")]
    pub speed_budget_ms: f64,
    #[serde(default)]
    pub just_enough: JustEnoughConfig,
    #[serde(default)]
    pub cursor_attention: CursorAttentionConfig,
    #[serde(default)]
    pub timing: VisualTimingConfig,
}

fn default_version() -> u32 { 1 }
fn default_budget_ms() -> f64 { 1.0 }

impl RealtimeVisualPolicy {
    pub fn load_default() -> Result<Self, VoiceDeskError> {
        let p: Self = serde_json::from_str(DEFAULT_REALTIME_VISUAL_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        p.validate()?;
        Ok(p)
    }

    pub fn validate(&self) -> Result<(), VoiceDeskError> {
        if !self.speed_budget_ms.is_finite() || self.speed_budget_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "speed_budget_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        Ok(())
    }
}

const TRIM_CHARS: &[char] = &['.', ',', '!', '?', ';', ':', '"', '\'', '(', ')', '[', ']'];

fn truncate_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

/// Distill a live spoken line to a compact "just-enough" visual cue.
pub fn condense_just_enough(spoken_line: &str, policy: &RealtimeVisualPolicy) -> String {
    let mut raw: String = spoken_line.split_whitespace().collect::<Vec<_>>().join(" ");
    if raw.is_empty() {
        return String::new();
    }
    let cfg = &policy.just_enough;
    let max_words = cfg.max_words.max(1);
    let max_chars = cfg.max_chars.max(8);
    let ellipsis = &cfg.ellipsis;
    let ellipsis_chars = ellipsis.chars().count();

    let fillers: HashSet<String> = cfg.strip_fillers.iter().map(|w| w.to_lowercase()).collect();

    let mut lowered = raw.to_lowercase();
    for phrase in &cfg.strip_lead_ins {
        let prefix = format!("{} ", phrase.to_lowercase());
        if lowered.starts_with(&prefix) {
            let cut_chars = prefix.chars().count();
            let byte_idx = raw
                .char_indices()
                .nth(cut_chars)
                .map(|(i, _)| i)
                .unwrap_or(raw.len());
            raw = raw[byte_idx..]
                .trim_start_matches([' ', ',', ';', ':', '-'])
                .to_string();
            lowered = raw.to_lowercase();
        }
    }

    let tokens: Vec<&str> = raw.split(' ').filter(|t| !t.is_empty()).collect();
    let mut kept: Vec<&str> = Vec::with_capacity(tokens.len());
    for &tok in &tokens {
        let cleaned = tok.trim_matches(TRIM_CHARS);
        if !cleaned.is_empty() && fillers.contains(&cleaned.to_lowercase()) {
            continue;
        }
        kept.push(tok);
    }
    if kept.is_empty() {
        kept = tokens;
    }

    let mut truncated = false;
    if kept.len() > max_words {
        kept.truncate(max_words);
        truncated = true;
    }

    let mut cue = kept.join(" ").trim().to_string();
    let cue_len = cue.chars().count();
    if cue_len > max_chars {
        let budget = max_chars.saturating_sub(ellipsis_chars).max(1);
        let mut cut = truncate_chars(&cue, budget).trim_end().to_string();
        if let Some(pos) = cut.rfind(' ') {
            if cut.chars().count() > budget / 2 {
                cut = cut[..pos].trim_end().to_string();
            }
        }
        cue = format!("{cut}{ellipsis}");
    } else if truncated {
        if cue_len + ellipsis_chars <= max_chars {
            cue = format!("{}{ellipsis}", cue.trim_end_matches(['.', ',', ';', ':']));
        } else {
            let budget = max_chars.saturating_sub(ellipsis_chars).max(1);
            cue = format!("{}{ellipsis}", truncate_chars(&cue, budget).trim_end());
        }
    }
    cue
}

/// True when the spoken line carries a configured attention-directing verb.
pub fn line_directs_attention(spoken_line: &str, policy: &RealtimeVisualPolicy) -> bool {
    let verbs: HashSet<String> = policy
        .cursor_attention
        .attention_verbs
        .iter()
        .map(|v| v.to_lowercase())
        .collect();
    if verbs.is_empty() {
        return false;
    }
    spoken_line.split_whitespace().any(|tok| {
        let cleaned = tok.trim_matches(TRIM_CHARS).to_lowercase();
        verbs.contains(&cleaned)
    })
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VisualDispatchReceipt {
    pub agent: String,
    pub cue: String,
    pub op: String,
    pub target: Option<(f64, f64)>,
    pub sample_to_pixel_ms: f64,
    pub speed_budget_ms: f64,
    pub within_one_ms: bool,
    pub deduped: bool,
    pub directs_attention: bool,
}

pub trait CursorSink: Send + Sync {
    fn present_spoken_cue(
        &self,
        agent: &str,
        cue: &str,
        target: Option<(f64, f64)>,
        preset: Option<&str>,
        duration_s: f64,
    );
}

#[derive(Debug, Default)]
pub struct RecordingCursorSink {
    pub events: Mutex<Vec<(String, String, Option<(f64, f64)>, Option<String>, f64)>>,
}

impl CursorSink for RecordingCursorSink {
    fn present_spoken_cue(
        &self,
        agent: &str,
        cue: &str,
        target: Option<(f64, f64)>,
        preset: Option<&str>,
        duration_s: f64,
    ) {
        self.events
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((
                agent.to_string(),
                cue.to_string(),
                target,
                preset.map(String::from),
                duration_s,
            ));
    }
}

pub type PixelCommittedCallback = std::sync::Arc<dyn Fn(&VisualDispatchReceipt) + Send + Sync>;

pub struct RealtimeVisualPresenter<S: CursorSink> {
    pub cursor_sink: S,
    pub policy: RealtimeVisualPolicy,
    pub timing_dir: Option<PathBuf>,
    pub on_pixel_committed: Option<PixelCommittedCallback>,
    last_state: HashMap<String, (String, Option<(f64, f64)>)>,
    pub receipts: Vec<VisualDispatchReceipt>,
}

impl<S: CursorSink> RealtimeVisualPresenter<S> {
    pub fn new(
        cursor_sink: S,
        policy: Option<RealtimeVisualPolicy>,
        timing_dir: Option<PathBuf>,
    ) -> Result<Self, VoiceDeskError> {
        let pol = match policy {
            Some(p) => {
                p.validate()?;
                p
            }
            None => RealtimeVisualPolicy::load_default()?,
        };
        Ok(Self {
            cursor_sink,
            policy: pol,
            timing_dir,
            on_pixel_committed: None,
            last_state: HashMap::new(),
            receipts: Vec::new(),
        })
    }

    pub fn with_on_pixel_committed(mut self, cb: PixelCommittedCallback) -> Self {
        self.on_pixel_committed = Some(cb);
        self
    }

    pub fn present_spoken_line(
        &mut self,
        agent: &str,
        spoken_line: &str,
        target: Option<(f64, f64)>,
        preset: Option<&str>,
    ) -> VisualDispatchReceipt {
        self.present_spoken_line_with_sample_ts(agent, spoken_line, target, preset, None)
    }

    /// Present a spoken line and measure true audio-sample-to-pixel latency against `sample_ts_ns`
    /// (monotonic/epoch nanoseconds from the last voiced audio sample) when supplied, firing
    /// `on_pixel_committed` once the cue is committed.
    pub fn present_spoken_line_with_sample_ts(
        &mut self,
        agent: &str,
        spoken_line: &str,
        target: Option<(f64, f64)>,
        preset: Option<&str>,
        sample_ts_ns: Option<u128>,
    ) -> VisualDispatchReceipt {
        let t0 = Instant::now();
        let now_ns = || -> u128 {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        };
        let cue = condense_just_enough(spoken_line, &self.policy);
        let attention = target.is_some() || line_directs_attention(spoken_line, &self.policy);
        let budget_ms = self.policy.speed_budget_ms;
        let stream_duration = self.policy.cursor_attention.stream_duration_s;
        let eff_preset = preset.or(self.policy.cursor_attention.default_preset.as_deref());

        if !cue.is_empty() && self.last_state.get(agent) == Some(&(cue.clone(), target)) {
            let elapsed_ms = sample_ts_ns
                .and_then(|s| now_ns().checked_sub(s))
                .map(|ns| (ns as f64) / 1_000_000.0)
                .unwrap_or_else(|| t0.elapsed().as_secs_f64() * 1000.0);
            let receipt = VisualDispatchReceipt {
                agent: agent.to_string(),
                cue,
                op: "noop".to_string(),
                target,
                sample_to_pixel_ms: elapsed_ms,
                speed_budget_ms: budget_ms,
                within_one_ms: elapsed_ms <= budget_ms,
                deduped: true,
                directs_attention: attention,
            };
            self.receipts.push(receipt.clone());
            return receipt;
        }

        let op = if target.is_some() { "point" } else { "text" };
        self.cursor_sink
            .present_spoken_cue(agent, &cue, target, eff_preset, stream_duration);
        self.last_state
            .insert(agent.to_string(), (cue.clone(), target));
        let elapsed_ms = sample_ts_ns
            .and_then(|s| now_ns().checked_sub(s))
            .map(|ns| (ns as f64) / 1_000_000.0)
            .unwrap_or_else(|| t0.elapsed().as_secs_f64() * 1000.0);

        let receipt = VisualDispatchReceipt {
            agent: agent.to_string(),
            cue,
            op: op.to_string(),
            target,
            sample_to_pixel_ms: elapsed_ms,
            speed_budget_ms: budget_ms,
            within_one_ms: elapsed_ms <= budget_ms,
            deduped: false,
            directs_attention: attention,
        };
        if let Some(ref cb) = self.on_pixel_committed {
            cb(&receipt);
        }
        self.receipts.push(receipt.clone());
        if self.timing_dir.is_some() {
            let _ = self.write_timing_row(&receipt);
        }
        receipt
    }

    pub fn present_stream(
        &mut self,
        agent: &str,
        chunks: &[(&str, Option<(f64, f64)>)],
        preset: Option<&str>,
    ) -> Vec<VisualDispatchReceipt> {
        chunks
            .iter()
            .map(|(line, tgt)| self.present_spoken_line(agent, line, *tgt, preset))
            .collect()
    }

    fn write_timing_row(&self, receipt: &VisualDispatchReceipt) -> std::io::Result<()> {
        let Some(ref base) = self.timing_dir else {
            return Ok(());
        };
        let folder = base.join("timing");
        #[cfg(unix)]
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&folder)?;
        #[cfg(not(unix))]
        fs::create_dir_all(&folder)?;

        let path = folder.join(&self.policy.timing.file);
        let mut row = json!({
            "path": "v69-realtime-just-enough-visual",
            "written_at": Local::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, false),
            "agent": receipt.agent,
            "op": receipt.op,
            "cue_chars": receipt.cue.chars().count(),
            "cue_words": receipt.cue.split_whitespace().count(),
            "sample_to_pixel_ms": (receipt.sample_to_pixel_ms * 10_000.0).round() / 10_000.0,
            "speed_budget_ms": receipt.speed_budget_ms,
            "within_one_ms": receipt.within_one_ms,
            "deduped": receipt.deduped,
            "directs_attention": receipt.directs_attention,
        });
        if !self.policy.timing.redact_words {
            row["cue"] = serde_json::Value::String(receipt.cue.clone());
        }

        let mut opts = OpenOptions::new();
        opts.create(true).append(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut fh = opts.open(path)?;
        writeln!(fh, "{}", serde_json::to_string(&row).unwrap_or_default())?;
        Ok(())
    }
}
