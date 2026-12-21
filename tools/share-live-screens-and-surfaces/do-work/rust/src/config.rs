//! Pattern 5: Single `SurfaceBridgeConfig` struct with defaults, bounds, and `validate()`.
//! Pattern 81: Open DATA ACL rank map and primitive capability map — ZERO closed enums!

use crate::errors::{SurfaceBridgeError, SurfaceBridgeErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const DEFAULT_CONTROL_PORT: u16 = 8765;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SurfaceBridgeConfig {
    #[serde(default = "default_control_port")]
    pub control_port: u16,
    #[serde(default = "default_socket_timeout_ms")]
    pub socket_timeout_ms: u64,
    #[serde(default = "default_max_stroke_points")]
    pub max_stroke_points: usize,
    #[serde(default = "default_max_draw_id_len")]
    pub max_draw_id_len: usize,
    #[serde(default = "default_max_label_len")]
    pub max_label_len: usize,
    #[serde(default = "default_width_min")]
    pub stroke_width_min: i64,
    #[serde(default = "default_width_max")]
    pub stroke_width_max: i64,
    #[serde(default = "default_max_frame_history")]
    pub max_frame_history: usize,
    #[serde(default = "default_max_sse_line_bytes")]
    pub max_sse_line_bytes: usize,
    /// Pattern 81: Open ACL mode -> rank map (default: view=1, draw=2, control=3).
    #[serde(default = "default_acl_ranks")]
    pub acl_ranks: BTreeMap<String, u32>,
    /// Pattern 81: Open operation -> minimum required ACL rank.
    #[serde(default = "default_op_min_ranks")]
    pub op_min_ranks: BTreeMap<String, u32>,
}

fn default_control_port() -> u16 { DEFAULT_CONTROL_PORT }
fn default_socket_timeout_ms() -> u64 { 2000 }
fn default_max_stroke_points() -> usize { 48 }
fn default_max_draw_id_len() -> usize { 24 }
fn default_max_label_len() -> usize { 120 }
fn default_width_min() -> i64 { 1 }
fn default_width_max() -> i64 { 24 }
fn default_max_frame_history() -> usize { 128 }
fn default_max_sse_line_bytes() -> usize { 1_048_576 }

fn default_acl_ranks() -> BTreeMap<String, u32> {
    let mut m = BTreeMap::new();
    m.insert("view".into(), 1);
    m.insert("draw".into(), 2);
    m.insert("control".into(), 3);
    m
}

fn default_op_min_ranks() -> BTreeMap<String, u32> {
    let mut m = BTreeMap::new();
    m.insert("view".into(), 1);
    m.insert("switch".into(), 1);
    m.insert("cursor".into(), 2);
    m.insert("draw".into(), 2);
    m.insert("erase".into(), 2);
    m.insert("control".into(), 3);
    m
}

impl Default for SurfaceBridgeConfig {
    fn default() -> Self {
        Self {
            control_port: default_control_port(),
            socket_timeout_ms: default_socket_timeout_ms(),
            max_stroke_points: default_max_stroke_points(),
            max_draw_id_len: default_max_draw_id_len(),
            max_label_len: default_max_label_len(),
            stroke_width_min: default_width_min(),
            stroke_width_max: default_width_max(),
            max_frame_history: default_max_frame_history(),
            max_sse_line_bytes: default_max_sse_line_bytes(),
            acl_ranks: default_acl_ranks(),
            op_min_ranks: default_op_min_ranks(),
        }
    }
}

impl SurfaceBridgeConfig {
    pub fn validate(&self) -> Result<(), SurfaceBridgeError> {
        if self.control_port == 0 {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                "control_port must be > 0",
            ));
        }
        if self.socket_timeout_ms == 0 || self.socket_timeout_ms > 120_000 {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                format!(
                    "socket_timeout_ms={} must be in [1..=120000]",
                    self.socket_timeout_ms
                ),
            ));
        }
        if self.max_stroke_points < 2 || self.max_stroke_points > 4096 {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                format!(
                    "max_stroke_points={} must be in [2..=4096]",
                    self.max_stroke_points
                ),
            ));
        }
        if self.stroke_width_min < 1 || self.stroke_width_min > self.stroke_width_max {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                format!(
                    "stroke width bounds [{}, {}] invalid",
                    self.stroke_width_min, self.stroke_width_max
                ),
            ));
        }
        if self.max_frame_history == 0 {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                "max_frame_history must be >= 1",
            ));
        }
        if self.max_sse_line_bytes < 256 {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                "max_sse_line_bytes must be >= 256",
            ));
        }
        if self.acl_ranks.is_empty() {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_CONFIG",
                "acl_ranks must define at least one ACL mode",
            ));
        }
        Ok(())
    }
}
