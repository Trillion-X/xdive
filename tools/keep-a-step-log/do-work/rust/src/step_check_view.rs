//! V46-tl514: Record and project which step and which check an actor is on, and why it did
//! each thing (`step_check_view.py` 100% parity).

use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub const DEFAULT_STEP_CHECK_VIEW_JSON: &str =
    include_str!("../../../read-data/step-check-view.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScreenLookTokens {
    pub surface: String,
    pub border: String,
    pub text_primary: String,
    pub text_secondary: String,
    #[serde(default)]
    pub badge_by_status: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlainLabels {
    pub step_prefix: String,
    pub check_prefix: String,
    pub why_prefix: String,
    pub no_reason_fallback: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepCheckStorage {
    pub filename: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepCheckPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub check_statuses: Vec<String>,
    pub default_check_status: String,
    pub screen_look_tokens: ScreenLookTokens,
    pub plain_labels: PlainLabels,
    #[serde(default = "default_max_card")]
    pub max_card_chars: usize,
    #[serde(default = "default_budget")]
    pub speed_budget_ms: f64,
    pub storage: StepCheckStorage,
}

fn default_one() -> u32 {
    1
}
fn default_max_card() -> usize {
    160
}
fn default_budget() -> f64 {
    1.0
}

impl StepCheckPolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.check_statuses.is_empty() || self.max_card_chars < 8 {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_step_check_policy",
                "check_statuses must be non-empty and max_card_chars >= 8",
            ));
        }
        Ok(())
    }
}

pub fn default_step_check_policy() -> &'static StepCheckPolicy {
    static POL: OnceLock<StepCheckPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<StepCheckPolicy>(DEFAULT_STEP_CHECK_VIEW_JSON)
            .expect("shipped read-data/step-check-view.json must parse")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepCheckRow {
    pub at: String,
    pub day: String,
    pub agent: String,
    pub step: String,
    pub check_name: String,
    pub check_status: String,
    pub reason: String,
    pub point: Option<[f64; 2]>,
    pub outcome: String,
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InYourFaceCardTokens {
    pub surface: String,
    pub border: String,
    pub text_primary: String,
    pub text_secondary: String,
    pub badge: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InYourFaceCard {
    pub agent: String,
    pub step: String,
    pub check_name: String,
    pub check_status: String,
    pub why: String,
    pub headline: String,
    pub summary: String,
    pub point: Option<[f64; 2]>,
    pub tokens: InYourFaceCardTokens,
}

pub struct StepCheckLog {
    pub policy: StepCheckPolicy,
    statuses: BTreeSet<String>,
    path: PathBuf,
}

impl StepCheckLog {
    pub fn new(data_dir: impl AsRef<Path>, policy: Option<StepCheckPolicy>) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_step_check_policy().clone());
        pol.validate()?;
        let statuses = pol.check_statuses.iter().cloned().collect();
        let path = data_dir.as_ref().join(&pol.storage.filename);
        Ok(Self {
            policy: pol,
            statuses,
            path,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn record(
        &self,
        agent: &str,
        step: &str,
        check_name: &str,
        reason: &str,
        check_status: Option<&str>,
        point: Option<[f64; 2]>,
        outcome: &str,
        error: &str,
    ) -> StepLogResult<StepCheckRow> {
        let status = check_status
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.policy.default_check_status);
        if !self.statuses.contains(status) {
            return Err(StepLogError::new(
                StepLogErrorCode::StepCheckInvalidStatus,
                "invalid_check_status",
                format!("Unsupported check_status '{status}'"),
            ));
        }
        let now = Utc::now();
        let row = StepCheckRow {
            at: now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            day: now.format("%Y-%m-%d").to_string(),
            agent: agent.to_string(),
            step: step.to_string(),
            check_name: check_name.to_string(),
            check_status: status.to_string(),
            reason: reason.to_string(),
            point,
            outcome: outcome.to_string(),
            error: error.to_string(),
        };
        if let Some(parent) = self.path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| {
                    StepLogError::new(StepLogErrorCode::IoError, "mkdir_failed", e.to_string())
                })?;
            }
        }
        let mut f = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .map_err(|e| StepLogError::new(StepLogErrorCode::IoError, "open_failed", e.to_string()))?;
        writeln!(f, "{}", serde_json::to_string(&row).unwrap_or_default())
            .map_err(|e| StepLogError::new(StepLogErrorCode::IoError, "write_failed", e.to_string()))?;
        Ok(row)
    }

    pub fn read(&self, agent: Option<&str>) -> StepLogResult<Vec<StepCheckRow>> {
        if !self.path.is_file() {
            return Ok(Vec::new());
        }
        let raw = fs::read_to_string(&self.path).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "read_failed", e.to_string())
        })?;
        let mut rows = Vec::new();
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Ok(r) = serde_json::from_str::<StepCheckRow>(trimmed) {
                if agent.map(|a| r.agent == a).unwrap_or(true) {
                    rows.push(r);
                }
            }
        }
        Ok(rows)
    }

    pub fn project_in_your_face_card(&self, row: &StepCheckRow) -> InYourFaceCard {
        let labels = &self.policy.plain_labels;
        let tokens = &self.policy.screen_look_tokens;
        let max_chars = self.policy.max_card_chars;
        let why = if row.reason.trim().is_empty() {
            labels.no_reason_fallback.clone()
        } else {
            row.reason.trim().to_string()
        };
        let status = if row.check_status.is_empty() {
            self.policy.default_check_status.clone()
        } else {
            row.check_status.clone()
        };
        let headline = format!(
            "{}: {} | {}: {} ({})",
            labels.step_prefix, row.step, labels.check_prefix, row.check_name, status
        );
        let mut summary = format!("{headline} — {}: {why}", labels.why_prefix);
        if summary.chars().count() > max_chars {
            let cut: String = summary.chars().take(max_chars.saturating_sub(1)).collect();
            summary = format!("{}…", cut.trim_end());
        }
        let badge = tokens
            .badge_by_status
            .get(&status)
            .cloned()
            .unwrap_or_else(|| "status.neutral".to_string());
        InYourFaceCard {
            agent: row.agent.clone(),
            step: row.step.clone(),
            check_name: row.check_name.clone(),
            check_status: status,
            why,
            headline,
            summary,
            point: row.point,
            tokens: InYourFaceCardTokens {
                surface: tokens.surface.clone(),
                border: tokens.border.clone(),
                text_primary: tokens.text_primary.clone(),
                text_secondary: tokens.text_secondary.clone(),
                badge,
            },
        }
    }

    pub fn project_branded_screen_rows(&self, agent: Option<&str>) -> StepLogResult<Vec<InYourFaceCard>> {
        let rows = self.read(agent)?;
        Ok(rows
            .iter()
            .map(|r| self.project_in_your_face_card(r))
            .collect())
    }
}

#[derive(Debug, Deserialize)]
pub struct StepCheckOpRequest {
    pub op: String, // "record" | "read" | "project_cards"
    pub data_dir: String,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub step: String,
    #[serde(default)]
    pub check_name: String,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub check_status: Option<String>,
    #[serde(default)]
    pub point: Option<[f64; 2]>,
    #[serde(default = "default_done")]
    pub outcome: String,
    #[serde(default)]
    pub error: String,
    #[serde(default)]
    pub policy: Option<StepCheckPolicy>,
}

fn default_done() -> String {
    "done".to_string()
}

pub fn handle_step_check_op(req: &StepCheckOpRequest) -> serde_json::Value {
    let log = match StepCheckLog::new(&req.data_dir, req.policy.clone()) {
        Ok(l) => l,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "record" => match log.record(
            req.agent.as_deref().unwrap_or(""),
            &req.step,
            &req.check_name,
            &req.reason,
            req.check_status.as_deref(),
            req.point,
            &req.outcome,
            &req.error,
        ) {
            Ok(row) => {
                let card = log.project_in_your_face_card(&row);
                json!({ "ok": true, "row": row, "card": card })
            }
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "read" => match log.read(req.agent.as_deref()) {
            Ok(rows) => json!({ "ok": true, "rows": rows }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "project_cards" => match log.project_branded_screen_rows(req.agent.as_deref()) {
            Ok(cards) => json!({ "ok": true, "cards": cards }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported step_check op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_reads_and_projects_screen_look_cards_with_truncation() {
        let dir = tempfile::tempdir().unwrap();
        let log = StepCheckLog::new(dir.path(), None).unwrap();

        assert_eq!(
            log.record("neon", "build", "cargo", "ok", Some("bogus"), None, "done", "")
                .unwrap_err()
                .code,
            StepLogErrorCode::StepCheckInvalidStatus
        );

        let long_reason = "x".repeat(220);
        let row = log
            .record("neon", "build", "cargo test", &long_reason, Some("passed"), Some([10.0, 20.0]), "done", "")
            .unwrap();
        let card = log.project_in_your_face_card(&row);
        assert_eq!(card.tokens.badge, "status.positive");
        assert!(card.summary.ends_with('…'));
        assert!(card.summary.chars().count() <= 160);

        let cards = log.project_branded_screen_rows(Some("neon")).unwrap();
        assert_eq!(cards.len(), 1);
    }
}
