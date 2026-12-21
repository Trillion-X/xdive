//! Pattern 5: Single validated config struct for `space-board-engine`.

use crate::errors::{require_finite, SpaceBoardError, SpaceBoardErrorCode};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpaceBoardConfig {
    #[serde(default = "default_max_export_dim")]
    pub max_export_dimension_px: u32,
    #[serde(default = "default_min_export_dim")]
    pub min_export_dimension_px: u32,
    #[serde(default = "default_snap_grid_m")]
    pub default_snap_grid_m: f64,
    #[serde(default = "default_max_search_steps")]
    pub max_placement_search_steps: usize,
    #[serde(default = "default_max_items_per_board")]
    pub max_items_per_board: usize,
}

fn default_max_export_dim() -> u32 { 8192 }
fn default_min_export_dim() -> u32 { 64 }
fn default_snap_grid_m() -> f64 { 0.05 }
fn default_max_search_steps() -> usize { 10_000 }
fn default_max_items_per_board() -> usize { 50_000 }

impl Default for SpaceBoardConfig {
    fn default() -> Self {
        Self {
            max_export_dimension_px: default_max_export_dim(),
            min_export_dimension_px: default_min_export_dim(),
            default_snap_grid_m: default_snap_grid_m(),
            max_placement_search_steps: default_max_search_steps(),
            max_items_per_board: default_max_items_per_board(),
        }
    }
}

impl SpaceBoardConfig {
    pub fn validate(&self) -> Result<(), SpaceBoardError> {
        if self.min_export_dimension_px == 0
            || self.min_export_dimension_px > self.max_export_dimension_px
        {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_export_dimensions",
                format!(
                    "export dimension bounds [{}, {}] invalid",
                    self.min_export_dimension_px, self.max_export_dimension_px
                ),
            ));
        }
        require_finite(self.default_snap_grid_m, "default_snap_grid_m")?;
        if self.default_snap_grid_m <= 0.0 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_snap_grid",
                "default_snap_grid_m must be > 0",
            ));
        }
        if self.max_placement_search_steps == 0 || self.max_items_per_board == 0 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_limits",
                "search step limit and max_items_per_board must be >= 1",
            ));
        }
        Ok(())
    }
}
