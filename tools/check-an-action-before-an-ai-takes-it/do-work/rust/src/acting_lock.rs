//! One actor acts on this computer at a time: exclusive OS file lock + V72-10a per-app allow list
//! + kill switch enforcement (`one_actor_at_a_time.py` 100% parity).

use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use crate::pre_action::app_matches;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub const DEFAULT_ACTING_LOCK_JSON: &str = include_str!("../../../read-data/acting-lock.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActingLockPolicy {
    pub busy: String,
    pub unavailable: String,
    #[serde(default = "default_app_not_allowed")]
    pub app_not_allowed: String,
    #[serde(default = "default_app_allow_list_empty")]
    pub app_allow_list_empty: String,
    #[serde(default = "default_stopped")]
    pub stopped: String,
    #[serde(default)]
    pub per_app_allow_list: BTreeMap<String, Value>,
}

fn default_app_not_allowed() -> String {
    "AI actor '{actor}' is not allowed to act in '{app}' (allowed apps: {allowed}). Update read-data/acting-lock.json or stop the agent.".to_string()
}
fn default_app_allow_list_empty() -> String {
    "AI actor '{actor}' has no apps in its per-app allow list, so it will not act in '{app}'. Add allowed apps in read-data/acting-lock.json.".to_string()
}
fn default_stopped() -> String {
    "Stopped by kill switch (stop-everything-an-ai-is-doing): no action will run.".to_string()
}

impl ActingLockPolicy {
    pub fn validate(&self) -> SafetyResult<()> {
        if self.busy.trim().is_empty() || self.unavailable.trim().is_empty() {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_acting_lock_policy",
                "acting-lock.json must define non-empty busy and unavailable templates",
            ));
        }
        Ok(())
    }

    pub fn allow_list_map(&self) -> BTreeMap<String, Vec<String>> {
        let mut out = BTreeMap::new();
        for (k, v) in &self.per_app_allow_list {
            if k.starts_with('_') {
                continue;
            }
            if let Some(arr) = v.as_array() {
                let items: Vec<String> = arr
                    .iter()
                    .filter_map(|item| item.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect();
                out.insert(k.clone(), items);
            }
        }
        out
    }
}

pub fn default_acting_lock_policy() -> &'static ActingLockPolicy {
    static POLICY: OnceLock<ActingLockPolicy> = OnceLock::new();
    POLICY.get_or_init(|| {
        serde_json::from_str::<ActingLockPolicy>(DEFAULT_ACTING_LOCK_JSON)
            .expect("shipped read-data/acting-lock.json must parse")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckAppAllowedRequest {
    pub app: String,
    #[serde(default = "default_actor")]
    pub actor: String,
    #[serde(default)]
    pub allow_list: Option<Vec<String>>,
    #[serde(default)]
    pub killswitch_stopped: bool,
    #[serde(default)]
    pub policy: Option<ActingLockPolicy>,
}

fn default_actor() -> String {
    "default".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckAppAllowedResponse {
    pub ok: bool,
    pub allowed: bool,
    pub actor: String,
    pub app: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<SafetyError>,
}

/// V72-10a: Verify kill switch is clear and `app` is in `actor`'s per-app allow list.
pub fn check_app_allowed(
    app: &str,
    actor: &str,
    explicit_allow_list: Option<&[String]>,
    killswitch_stopped: bool,
    policy: Option<&ActingLockPolicy>,
) -> SafetyResult<()> {
    let pol = policy.unwrap_or_else(|| default_acting_lock_policy());
    if killswitch_stopped {
        return Err(SafetyError::new(
            SafetyErrorCode::KillSwitchStopped,
            "kill_switch_stopped",
            pol.stopped.clone(),
        ));
    }

    let allowed: Vec<String> = match explicit_allow_list {
        Some(list) => list
            .iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
        None => {
            let table = pol.allow_list_map();
            table
                .get(actor)
                .or_else(|| table.get("default"))
                .cloned()
                .unwrap_or_default()
        }
    };

    if allowed.iter().any(|entry| app_matches(app, entry)) {
        return Ok(());
    }

    let msg = if allowed.is_empty() {
        pol.app_allow_list_empty
            .replace("{actor}", actor)
            .replace("{app}", app)
    } else {
        pol.app_not_allowed
            .replace("{actor}", actor)
            .replace("{app}", app)
            .replace("{allowed}", &allowed.join(", "))
    };
    Err(SafetyError::new(SafetyErrorCode::AppNotAllowed, "app_not_allowed", msg).with_context(
        json!({
            "actor": actor,
            "app": app,
            "allowed": allowed,
        }),
    ))
}

/// RAII exclusive OS file lock (`flock(LOCK_EX | LOCK_NB)`) enforcing one actor at a time.
/// Automatically releases the lock when dropped or when the process exits/crashes.
#[derive(Debug)]
pub struct ActingLockGuard {
    _file: File,
    pub path: PathBuf,
}

impl ActingLockGuard {
    pub fn acquire(
        path: impl AsRef<Path>,
        app: Option<&str>,
        actor: &str,
        explicit_allow_list: Option<&[String]>,
        killswitch_stopped: bool,
        policy: Option<&ActingLockPolicy>,
    ) -> SafetyResult<Self> {
        let pol = policy.unwrap_or_else(|| default_acting_lock_policy());
        if killswitch_stopped {
            return Err(SafetyError::new(
                SafetyErrorCode::KillSwitchStopped,
                "kill_switch_stopped",
                pol.stopped.clone(),
            ));
        }
        if let Some(app_name) = app {
            check_app_allowed(app_name, actor, explicit_allow_list, false, Some(pol))?;
        }

        let lock_path = path.as_ref().to_path_buf();
        if let Some(parent) = lock_path.parent() {
            if !parent.as_os_str().is_empty() {
                let mut builder = fs::DirBuilder::new();
                builder.recursive(true).mode(0o700);
                builder.create(parent).map_err(|e| {
                    SafetyError::new(
                        SafetyErrorCode::LockUnavailable,
                        "lock_unavailable",
                        pol.unavailable.replace("{why}", &e.to_string()),
                    )
                })?;
            }
        }

        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .mode(0o600)
            .open(&lock_path)
            .map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::LockUnavailable,
                    "lock_unavailable",
                    pol.unavailable.replace("{why}", &e.to_string()),
                )
            })?;

        let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::WouldBlock
                || err.raw_os_error() == Some(libc::EWOULDBLOCK)
            {
                return Err(SafetyError::new(
                    SafetyErrorCode::AgentActing,
                    "agent_acting",
                    pol.busy.clone(),
                ));
            }
            return Err(SafetyError::new(
                SafetyErrorCode::LockUnavailable,
                "lock_unavailable",
                pol.unavailable.replace("{why}", &err.to_string()),
            ));
        }

        Ok(Self {
            _file: file,
            path: lock_path,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn acting_lock_is_mutually_exclusive_and_releases_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let lock_path = dir.path().join("acting.lock");

        let guard1 = ActingLockGuard::acquire(&lock_path, None, "default", None, false, None).unwrap();
        let err = ActingLockGuard::acquire(&lock_path, None, "default", None, false, None).unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::AgentActing);
        assert!(err.is_retryable());

        drop(guard1);
        let _guard2 = ActingLockGuard::acquire(&lock_path, None, "default", None, false, None).unwrap();
    }

    #[test]
    fn per_app_allow_list_and_kill_switch_fail_closed() {
        let allowed = vec!["Notes".to_string(), "Safari".to_string()];
        assert!(check_app_allowed("com.apple.Notes", "agent:a", Some(&allowed), false, None).is_ok());

        let err = check_app_allowed("com.apple.Terminal", "agent:a", Some(&allowed), false, None).unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::AppNotAllowed);

        let ks = check_app_allowed("com.apple.Notes", "agent:a", Some(&allowed), true, None).unwrap_err();
        assert_eq!(ks.code, SafetyErrorCode::KillSwitchStopped);
        assert!(ks.is_fatal());
    }
}
