//! Pattern 81 Open-DATA Telemetry Privacy Class & Sink Gate
//! (port of `read-data/telemetry-privacy.json` & `read-data/telemetry-gate.mjs`).
//!
//! Non-negotiable invariants:
//! 1. Fails closed: unknown surface/path or unknown declared class -> `unknown_class` (feeds no sink).
//! 2. Highest privacy rank wins between route and declared header (handler can only tighten privacy).
//! 3. Zero closed enums for classes, sinks, or surfaces — every rule comes from open DATA rows.

use crate::errors::{PrivacyGateError, PrivacyGateErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TelemetrySinkRow {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub read_by: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrivacyClassRow {
    pub id: String,
    pub rank: u32,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub sinks: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrivacyRouteRow {
    pub surface: String,
    pub prefix: String,
    pub class: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TelemetryPrivacyPolicy {
    pub header: String,
    pub unknown_class: String,
    #[serde(default)]
    pub sinks: Vec<TelemetrySinkRow>,
    pub classes: Vec<PrivacyClassRow>,
    pub routes: Vec<PrivacyRouteRow>,
}

impl Default for TelemetryPrivacyPolicy {
    fn default() -> Self {
        let raw = include_str!("../../../read-data/telemetry-privacy.json");
        serde_json::from_str(raw).expect("read-data/telemetry-privacy.json must parse")
    }
}

/// Compiled fail-closed telemetry sink gate.
pub struct TelemetryPrivacyGate {
    policy: TelemetryPrivacyPolicy,
    classes_by_id: BTreeMap<String, PrivacyClassRow>,
    class_sinks: BTreeMap<String, BTreeSet<String>>,
    unknown: PrivacyClassRow,
}

impl TelemetryPrivacyGate {
    pub fn new(policy: TelemetryPrivacyPolicy) -> Result<Self, PrivacyGateError> {
        let mut classes_by_id = BTreeMap::new();
        let mut class_sinks = BTreeMap::new();
        for c in &policy.classes {
            classes_by_id.insert(c.id.clone(), c.clone());
            class_sinks.insert(c.id.clone(), c.sinks.iter().cloned().collect());
        }
        let unknown = classes_by_id
            .get(&policy.unknown_class)
            .cloned()
            .ok_or_else(|| {
                PrivacyGateError::new(
                    PrivacyGateErrorCode::InvalidConfig,
                    format!(
                        "unknown_class '{}' is missing from policy classes",
                        policy.unknown_class
                    ),
                )
            })?;
        Ok(Self {
            policy,
            classes_by_id,
            class_sinks,
            unknown,
        })
    }

    pub fn header_name(&self) -> &str {
        &self.policy.header
    }

    fn known<'a>(&'a self, id: &str) -> &'a PrivacyClassRow {
        self.classes_by_id.get(id).unwrap_or(&self.unknown)
    }

    fn clean_path(path: &str) -> &str {
        if !path.starts_with('/') {
            return "/";
        }
        path.split(&['?', '#'][..]).next().unwrap_or("/")
    }

    fn under(path: &str, prefix: &str) -> bool {
        if prefix == "/" || path == prefix {
            return true;
        }
        path.strip_prefix(prefix)
            .map(|rest| rest.starts_with('/'))
            .unwrap_or(false)
    }

    /// Resolve privacy class for `(surface, path, declared)` with longest prefix (first match on tie) & strictest rank.
    pub fn class_of(&self, surface: &str, path: &str, declared: Option<&str>) -> String {
        let at = Self::clean_path(path);
        let route = self
            .policy
            .routes
            .iter()
            .filter(|r| r.surface == surface && Self::under(at, &r.prefix))
            .fold(None::<&PrivacyRouteRow>, |best, r| match best {
                None => Some(r),
                Some(b) if r.prefix.len() > b.prefix.len() => Some(r),
                Some(b) => Some(b),
            });
        let from_route = route
            .map(|r| self.known(&r.class))
            .unwrap_or(&self.unknown);
        let Some(decl) = declared.filter(|s| !s.is_empty()) else {
            return from_route.id.clone();
        };
        let from_header = self.known(decl);
        if from_header.rank > from_route.rank {
            from_header.id.clone()
        } else {
            from_route.id.clone()
        }
    }

    /// Whether a privacy class may feed a named sink.
    pub fn sends(&self, class_id: &str, sink: &str) -> bool {
        let row = self.known(class_id);
        self.class_sinks
            .get(&row.id)
            .map(|set| set.contains(sink))
            .unwrap_or(false)
    }

    /// Whether a served page may feed a named sink based on surface, path, and response headers.
    pub fn page_sends(
        &self,
        surface: &str,
        path: &str,
        headers: &BTreeMap<String, String>,
        sink: &str,
    ) -> bool {
        let target_hdr = self.policy.header.to_ascii_lowercase();
        let declared = headers
            .iter()
            .find(|(k, _)| k.to_ascii_lowercase() == target_hdr)
            .map(|(_, v)| v.as_str());
        let cls = self.class_of(surface, path, declared);
        self.sends(&cls, sink)
    }
}
