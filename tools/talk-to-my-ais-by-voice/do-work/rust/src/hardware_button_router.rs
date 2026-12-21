//! V72-4a: Generic DATA-driven hardware button input-row router (Pattern 81 Enum Dissolution).
//!
//! Full Rust port of `server/hardware_button_router.py`:
//! - Zero hardcoded device, vendor, product, or button enums!
//! - Maps raw button edge/gesture events (`down`, `up`, `press`, `double_press`, `long_press`,
//!   `hold_start`, `hold_end`) against open input rows in `read-data/hardware-buttons.json`.

use crate::error::VoiceDeskError;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::path::Path;
use std::time::Instant;

pub const DEFAULT_BUTTONS_JSON: &str = include_str!("../../../read-data/hardware-buttons.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ButtonDefaults {
    #[serde(default = "default_debounce_ms")]
    pub debounce_ms: f64,
    #[serde(default = "default_dbl_ms")]
    pub double_press_window_ms: f64,
    #[serde(default = "default_long_ms")]
    pub long_press_ms: f64,
    #[serde(default = "default_speed_budget_ms")]
    pub speed_budget_ms: f64,
}

fn default_debounce_ms() -> f64 { 35.0 }
fn default_dbl_ms() -> f64 { 320.0 }
fn default_long_ms() -> f64 { 550.0 }
fn default_speed_budget_ms() -> f64 { 1.0 }

impl Default for ButtonDefaults {
    fn default() -> Self {
        Self {
            debounce_ms: 35.0,
            double_press_window_ms: 320.0,
            long_press_ms: 550.0,
            speed_budget_ms: 1.0,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GestureActionSpec {
    pub action: String,
    #[serde(default)]
    pub target: Option<String>,
    #[serde(default)]
    pub signal_kind: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ButtonInputRow {
    pub row_id: String,
    pub input_kind: String,
    #[serde(default)]
    pub transport_class: Option<String>,
    #[serde(default)]
    pub signal_code: Option<String>,
    #[serde(default)]
    pub debounce_ms: Option<f64>,
    #[serde(default)]
    pub double_press_window_ms: Option<f64>,
    #[serde(default)]
    pub long_press_ms: Option<f64>,
    #[serde(default)]
    pub gestures: HashMap<String, GestureActionSpec>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct HardwareButtonsConfig {
    #[serde(default)]
    pub defaults: ButtonDefaults,
    #[serde(default)]
    pub input_rows: Vec<ButtonInputRow>,
}

impl HardwareButtonsConfig {
    pub fn load_default() -> Result<Self, VoiceDeskError> {
        let cfg: Self = serde_json::from_str(DEFAULT_BUTTONS_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), VoiceDeskError> {
        let d = &self.defaults;
        if !d.debounce_ms.is_finite() || d.debounce_ms < 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "defaults.debounce_ms".to_string(),
                reason: "must be finite >= 0".to_string(),
            });
        }
        if !d.double_press_window_ms.is_finite() || d.double_press_window_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "defaults.double_press_window_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        if !d.long_press_ms.is_finite() || d.long_press_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "defaults.long_press_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        if !d.speed_budget_ms.is_finite() || d.speed_budget_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "defaults.speed_budget_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        for row in &self.input_rows {
            if let Some(v) = row.debounce_ms {
                if !v.is_finite() || v < 0.0 {
                    return Err(VoiceDeskError::InvalidConfig {
                        field: format!("input_rows[{}].debounce_ms", row.row_id),
                        reason: "must be finite >= 0".to_string(),
                    });
                }
            }
            if let Some(v) = row.double_press_window_ms {
                if !v.is_finite() || v <= 0.0 {
                    return Err(VoiceDeskError::InvalidConfig {
                        field: format!("input_rows[{}].double_press_window_ms", row.row_id),
                        reason: "must be finite > 0".to_string(),
                    });
                }
            }
            if let Some(v) = row.long_press_ms {
                if !v.is_finite() || v <= 0.0 {
                    return Err(VoiceDeskError::InvalidConfig {
                        field: format!("input_rows[{}].long_press_ms", row.row_id),
                        reason: "must be finite > 0".to_string(),
                    });
                }
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ButtonEvent {
    pub event_kind: String,
    pub ts_ms: f64,
    #[serde(default)]
    pub row_id: Option<String>,
    #[serde(default)]
    pub signal_code: Option<String>,
    #[serde(default)]
    pub transport_class: Option<String>,
    #[serde(default = "default_actor")]
    pub actor_id: String,
    #[serde(default)]
    pub extra: Map<String, Value>,
}

fn default_actor() -> String {
    "actor:person".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RoutedButtonAction {
    pub matched: bool,
    pub row_id: Option<String>,
    pub gesture: Option<String>,
    pub action: Option<String>,
    pub target: Option<String>,
    pub signal_kind: Option<String>,
    pub debounced: bool,
    pub ts_ms: f64,
    pub elapsed_ms: f64,
    pub extra: Map<String, Value>,
}

#[derive(Debug, Default, Clone)]
struct RowRuntimeState {
    is_down: bool,
    down_ts_ms: Option<f64>,
    last_edge_ts_ms: Option<f64>,
    last_press_ts_ms: Option<f64>,
    hold_started: bool,
}

#[derive(Debug)]
pub struct HardwareButtonRouter {
    defaults: ButtonDefaults,
    by_row_id: HashMap<String, ButtonInputRow>,
    by_signal_code: HashMap<String, String>, // signal_code -> row_id
    states: HashMap<String, RowRuntimeState>,
}

impl HardwareButtonRouter {
    pub fn new(config: Option<HardwareButtonsConfig>) -> Result<Self, VoiceDeskError> {
        let cfg = match config {
            Some(c) => {
                c.validate()?;
                c
            }
            None => HardwareButtonsConfig::load_default()?,
        };
        let mut router = Self {
            defaults: cfg.defaults,
            by_row_id: HashMap::new(),
            by_signal_code: HashMap::new(),
            states: HashMap::new(),
        };
        for row in cfg.input_rows {
            router.register_row(row)?;
        }
        Ok(router)
    }

    pub fn register_row(&mut self, row: ButtonInputRow) -> Result<(), VoiceDeskError> {
        if row.input_kind != "hardware_button" {
            return Err(VoiceDeskError::InvalidButtonRow {
                reason: format!("Expected input_kind='hardware_button', got '{}'", row.input_kind),
            });
        }
        let rid = row.row_id.trim().to_string();
        if rid.is_empty() {
            return Err(VoiceDeskError::InvalidButtonRow {
                reason: "Hardware button input row requires non-empty row_id".to_string(),
            });
        }
        if let Some(ref sig) = row.signal_code {
            let trimmed = sig.trim();
            if !trimmed.is_empty() {
                self.by_signal_code.insert(trimmed.to_string(), rid.clone());
            }
        }
        self.states.entry(rid.clone()).or_default();
        self.by_row_id.insert(rid, row);
        Ok(())
    }

    pub fn rows(&self) -> Vec<ButtonInputRow> {
        let mut out: Vec<_> = self.by_row_id.values().cloned().collect();
        out.sort_by(|a, b| a.row_id.cmp(&b.row_id));
        out
    }

    fn resolve_row_id(&self, event: &ButtonEvent) -> Option<String> {
        if let Some(ref rid) = event.row_id {
            if self.by_row_id.contains_key(rid) {
                return Some(rid.clone());
            }
        }
        if let Some(ref sig) = event.signal_code {
            if let Some(rid) = self.by_signal_code.get(sig) {
                if let Some(row) = self.by_row_id.get(rid) {
                    if event.transport_class.is_none()
                        || row.transport_class == event.transport_class
                    {
                        return Some(rid.clone());
                    }
                }
            }
        }
        None
    }

    fn emit(
        row: &ButtonInputRow,
        gesture: &str,
        ts_ms: f64,
        t0: Instant,
        mut extra: Map<String, Value>,
    ) -> RoutedButtonAction {
        let Some(spec) = row.gestures.get(gesture) else {
            return RoutedButtonAction {
                matched: false,
                row_id: Some(row.row_id.clone()),
                gesture: Some(gesture.to_string()),
                action: None,
                target: None,
                signal_kind: None,
                debounced: false,
                ts_ms,
                elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                extra,
            };
        };
        if let Some(ref tc) = row.transport_class {
            extra.insert("transport_class".to_string(), Value::String(tc.clone()));
        }
        RoutedButtonAction {
            matched: true,
            row_id: Some(row.row_id.clone()),
            gesture: Some(gesture.to_string()),
            action: Some(spec.action.clone()),
            target: spec.target.clone().filter(|s| !s.is_empty()),
            signal_kind: spec.signal_kind.clone().filter(|s| !s.is_empty()),
            debounced: false,
            ts_ms,
            elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
            extra,
        }
    }

    pub fn handle_event(&mut self, event: &ButtonEvent) -> Result<RoutedButtonAction, VoiceDeskError> {
        let t0 = Instant::now();
        let Some(rid) = self.resolve_row_id(event) else {
            return Ok(RoutedButtonAction {
                matched: false,
                row_id: event.row_id.clone(),
                gesture: None,
                action: None,
                target: None,
                signal_kind: None,
                debounced: false,
                ts_ms: event.ts_ms,
                elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                extra: event.extra.clone(),
            });
        };

        let row = self.by_row_id.get(&rid).expect("resolved").clone();
        let st = self.states.entry(rid.clone()).or_default();
        let debounce_ms = row.debounce_ms.unwrap_or(self.defaults.debounce_ms);
        let dbl_ms = row
            .double_press_window_ms
            .unwrap_or(self.defaults.double_press_window_ms);
        let long_ms = row.long_press_ms.unwrap_or(self.defaults.long_press_ms);
        let kind = event.event_kind.trim().to_lowercase();

        if matches!(
            kind.as_str(),
            "press" | "double_press" | "long_press" | "hold_start" | "hold_end"
        ) {
            if let Some(last) = st.last_edge_ts_ms {
                let dt = event.ts_ms - last;
                if (0.0..debounce_ms).contains(&dt) {
                    return Ok(RoutedButtonAction {
                        matched: false,
                        row_id: Some(rid),
                        gesture: Some(kind),
                        action: None,
                        target: None,
                        signal_kind: None,
                        debounced: true,
                        ts_ms: event.ts_ms,
                        elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        extra: Map::new(),
                    });
                }
            }
            st.last_edge_ts_ms = Some(event.ts_ms);
            return Ok(Self::emit(&row, &kind, event.ts_ms, t0, event.extra.clone()));
        }

        if kind == "down" {
            if let Some(last) = st.last_edge_ts_ms {
                let dt = event.ts_ms - last;
                if (0.0..debounce_ms).contains(&dt) {
                    return Ok(RoutedButtonAction {
                        matched: false,
                        row_id: Some(rid),
                        gesture: None,
                        action: None,
                        target: None,
                        signal_kind: None,
                        debounced: true,
                        ts_ms: event.ts_ms,
                        elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        extra: Map::new(),
                    });
                }
            }
            st.is_down = true;
            st.down_ts_ms = Some(event.ts_ms);
            st.last_edge_ts_ms = Some(event.ts_ms);
            if row.gestures.contains_key("hold_start") {
                st.hold_started = true;
                return Ok(Self::emit(
                    &row,
                    "hold_start",
                    event.ts_ms,
                    t0,
                    event.extra.clone(),
                ));
            }
            return Ok(RoutedButtonAction {
                matched: false,
                row_id: Some(rid),
                gesture: Some("down".to_string()),
                action: None,
                target: None,
                signal_kind: None,
                debounced: false,
                ts_ms: event.ts_ms,
                elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                extra: Map::new(),
            });
        }

        if kind == "up" {
            if !st.is_down || st.down_ts_ms.is_none() {
                return Ok(RoutedButtonAction {
                    matched: false,
                    row_id: Some(rid),
                    gesture: Some("up".to_string()),
                    action: None,
                    target: None,
                    signal_kind: None,
                    debounced: false,
                    ts_ms: event.ts_ms,
                    elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
                    extra: Map::new(),
                });
            }
            let held_ms = (event.ts_ms - st.down_ts_ms.unwrap()).max(0.0);
            let was_hold = st.hold_started;
            st.is_down = false;
            st.down_ts_ms = None;
            st.hold_started = false;
            st.last_edge_ts_ms = Some(event.ts_ms);

            let mut extra = event.extra.clone();
            extra.insert("held_ms".to_string(), Value::from(held_ms));

            if held_ms >= long_ms {
                st.last_press_ts_ms = None;
                if row.gestures.contains_key("long_press") {
                    return Ok(Self::emit(&row, "long_press", event.ts_ms, t0, extra));
                }
                if was_hold && row.gestures.contains_key("hold_end") {
                    return Ok(Self::emit(&row, "hold_end", event.ts_ms, t0, extra));
                }
            }

            if was_hold && row.gestures.contains_key("hold_end") && held_ms >= debounce_ms * 2.0 {
                st.last_press_ts_ms = None;
                return Ok(Self::emit(&row, "hold_end", event.ts_ms, t0, extra));
            }

            if let Some(last_p) = st.last_press_ts_ms {
                let dt = event.ts_ms - last_p;
                if dt > 0.0 && dt <= dbl_ms {
                    st.last_press_ts_ms = None;
                    if row.gestures.contains_key("double_press") {
                        return Ok(Self::emit(&row, "double_press", event.ts_ms, t0, extra));
                    }
                }
            }

            st.last_press_ts_ms = Some(event.ts_ms);
            return Ok(Self::emit(&row, "press", event.ts_ms, t0, extra));
        }

        Err(VoiceDeskError::UnknownButtonEvent {
            event_kind: event.event_kind.clone(),
        })
    }
}
