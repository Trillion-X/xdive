//! Pattern 5 (Config Extraction with `validate()`) + Pattern 81 (Enum Dissolution — open String registries).

use crate::error::ProfileError;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

pub const DEFAULT_FORBIDDEN_KEYS: &[&str] = &[
    "__proto__",
    "constructor",
    "prototype",
    "exec",
    "shell",
    "eval",
];

pub const FACET_NAMES: &[&str] = &[
    "identity",
    "trigger_bindings",
    "naming_and_presence",
    "cold_start_dispatch",
    "spatial_chrome",
    "chimes_and_audio",
    "schedules",
    "safety_and_privacy",
    "memory_scope",
    "inheritance",
];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AvailabilityPolicy {
    pub allow_chimes: bool,
    pub allow_screen_drops: bool,
    pub default_drop_channel: String,
}

/// Open DATA-driven configuration for profile resolution and schedule evaluation.
/// Zero closed enums: states, priorities, policies, and forbidden keys are open `String` collections.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileConfig {
    /// Maximum JSON nesting depth allowed in profile/overlay inputs (range: 1..=64, default: 16).
    pub max_nesting_depth: usize,
    /// Maximum inheritance chain depth allowed before failing closed (range: 1..=128, default: 32).
    pub max_extends_depth: usize,
    /// Default base profile ID implicitly rooted when `include_default_base = true`.
    pub default_base_id: String,
    /// Forbidden object keys rejected fail-closed at any nesting depth.
    pub forbidden_keys: Vec<String>,
    /// Open priority ranking table (higher number wins; default: lock=400 > dnd=300 > knock=200 > open=100).
    pub availability_priority: BTreeMap<String, i64>,
    /// Open state -> policy mapping table.
    pub availability_policies: BTreeMap<String, AvailabilityPolicy>,
}

impl Default for ProfileConfig {
    fn default() -> Self {
        let mut availability_priority = BTreeMap::new();
        availability_priority.insert("lock".to_string(), 400);
        availability_priority.insert("dnd".to_string(), 300);
        availability_priority.insert("knock".to_string(), 200);
        availability_priority.insert("open".to_string(), 100);

        let mut availability_policies = BTreeMap::new();
        availability_policies.insert(
            "lock".to_string(),
            AvailabilityPolicy {
                allow_chimes: false,
                allow_screen_drops: false,
                default_drop_channel: "inbox".to_string(),
            },
        );
        availability_policies.insert(
            "dnd".to_string(),
            AvailabilityPolicy {
                allow_chimes: false,
                allow_screen_drops: false,
                default_drop_channel: "inbox".to_string(),
            },
        );
        availability_policies.insert(
            "knock".to_string(),
            AvailabilityPolicy {
                allow_chimes: true,
                allow_screen_drops: false,
                default_drop_channel: "knock_prompt".to_string(),
            },
        );
        availability_policies.insert(
            "open".to_string(),
            AvailabilityPolicy {
                allow_chimes: true,
                allow_screen_drops: true,
                default_drop_channel: "screen_layer".to_string(),
            },
        );

        Self {
            max_nesting_depth: 16,
            max_extends_depth: 32,
            default_base_id: "base:default".to_string(),
            forbidden_keys: DEFAULT_FORBIDDEN_KEYS.iter().map(|s| (*s).to_string()).collect(),
            availability_priority,
            availability_policies,
        }
    }
}

impl ProfileConfig {
    pub fn validate(&self) -> Result<(), ProfileError> {
        if self.max_nesting_depth == 0 || self.max_nesting_depth > 64 {
            return Err(ProfileError::InvalidConfig {
                reason: format!(
                    "max_nesting_depth must be within 1..=64 (got {})",
                    self.max_nesting_depth
                ),
            });
        }
        if self.max_extends_depth == 0 || self.max_extends_depth > 128 {
            return Err(ProfileError::InvalidConfig {
                reason: format!(
                    "max_extends_depth must be within 1..=128 (got {})",
                    self.max_extends_depth
                ),
            });
        }
        if self.default_base_id.trim().is_empty() {
            return Err(ProfileError::InvalidConfig {
                reason: "default_base_id must be non-empty".to_string(),
            });
        }
        for (state, policy) in &self.availability_policies {
            if state.trim().is_empty() {
                return Err(ProfileError::InvalidConfig {
                    reason: "availability_policies contains an empty state key".to_string(),
                });
            }
            if policy.default_drop_channel.trim().is_empty() {
                return Err(ProfileError::InvalidConfig {
                    reason: format!("availability policy for '{state}' has empty default_drop_channel"),
                });
            }
        }
        Ok(())
    }

    pub fn forbidden_key_set(&self) -> HashSet<String> {
        self.forbidden_keys.iter().cloned().collect()
    }
}
