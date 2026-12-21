//! Pattern 62: 3-State Circuit Breaker FSM (`Closed -> Open -> HalfOpen`).
//!
//! Protects remote catalog fetches and provider/transport calls with:
//! - Sliding-window failure rate evaluation
//! - Minimum volume threshold before tripping
//! - Cooldown duration before probing (`HalfOpen`)
//! - Permanent error bypass (4xx auth/validation errors do NOT trip the breaker)
//! - Deterministic `now_ms` clock injection for zero-flake testing

use crate::errors::{Result, RouterError, RouterErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, VecDeque};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CircuitState {
    Closed,
    Open,
    HalfOpen,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CircuitBreakerConfig {
    /// Sliding window size of recent outcomes (default: 20).
    pub window_size: usize,
    /// Minimum outcomes recorded before failure-rate tripping activates (default: 5).
    pub min_volume: usize,
    /// Failure ratio `[0.0..=1.0]` that trips Closed -> Open (default: 0.5).
    pub failure_rate_threshold: f64,
    /// Cooldown duration in ms before Open -> HalfOpen (default: 30_000).
    pub open_cooldown_ms: u64,
    /// Consecutive successes required in HalfOpen to recover to Closed (default: 2).
    pub half_open_success_threshold: u32,
}

impl Default for CircuitBreakerConfig {
    fn default() -> Self {
        Self {
            window_size: 20,
            min_volume: 5,
            failure_rate_threshold: 0.5,
            open_cooldown_ms: 30_000,
            half_open_success_threshold: 2,
        }
    }
}

impl CircuitBreakerConfig {
    pub fn validate(&self) -> Result<()> {
        if self.window_size == 0 || self.min_volume == 0 || self.min_volume > self.window_size {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_breaker_window",
                "CircuitBreakerConfig requires 1 <= min_volume <= window_size",
            ));
        }
        if !self.failure_rate_threshold.is_finite()
            || self.failure_rate_threshold <= 0.0
            || self.failure_rate_threshold > 1.0
        {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_breaker_threshold",
                "failure_rate_threshold must be finite in (0.0, 1.0]",
            ));
        }
        if self.open_cooldown_ms == 0 || self.half_open_success_threshold == 0 {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_breaker_timing",
                "open_cooldown_ms and half_open_success_threshold must be >= 1",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CircuitBreakerSnapshot {
    pub target_id: String,
    pub state: CircuitState,
    pub failure_rate: f64,
    pub window_count: usize,
    pub half_open_successes: u32,
    pub opened_at_ms: Option<u64>,
    pub total_trips: u64,
}

#[derive(Debug, Clone)]
pub struct CircuitBreaker {
    target_id: String,
    config: CircuitBreakerConfig,
    state: CircuitState,
    window: VecDeque<bool>, // true = success, false = transient failure
    opened_at_ms: Option<u64>,
    half_open_successes: u32,
    total_trips: u64,
}

impl CircuitBreaker {
    pub fn new(target_id: impl Into<String>, config: CircuitBreakerConfig) -> Result<Self> {
        config.validate()?;
        let cap = config.window_size;
        Ok(Self {
            target_id: target_id.into(),
            config,
            state: CircuitState::Closed,
            window: VecDeque::with_capacity(cap),
            opened_at_ms: None,
            half_open_successes: 0,
            total_trips: 0,
        })
    }

    pub fn state(&self, now_ms: u64) -> CircuitState {
        if self.state == CircuitState::Open {
            if let Some(opened) = self.opened_at_ms {
                if now_ms.saturating_sub(opened) >= self.config.open_cooldown_ms {
                    return CircuitState::HalfOpen;
                }
            }
        }
        self.state
    }

    /// Gate check before issuing a remote call. Transitions `Open -> HalfOpen` when cooldown expires.
    pub fn allow_request(&mut self, now_ms: u64) -> Result<()> {
        match self.state {
            CircuitState::Closed | CircuitState::HalfOpen => Ok(()),
            CircuitState::Open => {
                if let Some(opened) = self.opened_at_ms {
                    if now_ms.saturating_sub(opened) >= self.config.open_cooldown_ms {
                        self.state = CircuitState::HalfOpen;
                        self.half_open_successes = 0;
                        return Ok(());
                    }
                    let remaining = self
                        .config
                        .open_cooldown_ms
                        .saturating_sub(now_ms.saturating_sub(opened));
                    return Err(RouterError::new(
                        RouterErrorCode::CircuitBreakerOpen,
                        "circuit_breaker_open",
                        format!(
                            "circuit breaker for '{}' is open ({remaining} ms cooldown remaining)",
                            self.target_id
                        ),
                    )
                    .with_context(json!({
                        "target_id": self.target_id,
                        "remaining_cooldown_ms": remaining,
                    })));
                }
                Err(RouterError::new(
                    RouterErrorCode::CircuitBreakerOpen,
                    "circuit_breaker_open",
                    format!("circuit breaker for '{}' is open", self.target_id),
                ))
            }
        }
    }

    pub fn record_success(&mut self) {
        self.push_outcome(true);
        if self.state == CircuitState::HalfOpen {
            self.half_open_successes = self.half_open_successes.saturating_add(1);
            if self.half_open_successes >= self.config.half_open_success_threshold {
                self.state = CircuitState::Closed;
                self.opened_at_ms = None;
                self.half_open_successes = 0;
                self.window.clear();
            }
        }
    }

    /// Record a failure. `is_permanent == true` bypasses breaker tripping (e.g., 400/401/403 client errors).
    pub fn record_failure(&mut self, now_ms: u64, is_permanent: bool) {
        if is_permanent {
            return;
        }
        self.push_outcome(false);
        match self.state {
            CircuitState::HalfOpen => {
                self.trip(now_ms);
            }
            CircuitState::Closed => {
                if self.window.len() >= self.config.min_volume
                    && self.failure_rate() >= self.config.failure_rate_threshold
                {
                    self.trip(now_ms);
                }
            }
            CircuitState::Open => {
                self.opened_at_ms = Some(now_ms);
            }
        }
    }

    pub fn failure_rate(&self) -> f64 {
        if self.window.is_empty() {
            return 0.0;
        }
        let failures = self.window.iter().filter(|&&ok| !ok).count();
        failures as f64 / self.window.len() as f64
    }

    pub fn snapshot(&self, now_ms: u64) -> CircuitBreakerSnapshot {
        CircuitBreakerSnapshot {
            target_id: self.target_id.clone(),
            state: self.state(now_ms),
            failure_rate: (self.failure_rate() * 10_000.0).round() / 10_000.0,
            window_count: self.window.len(),
            half_open_successes: self.half_open_successes,
            opened_at_ms: self.opened_at_ms,
            total_trips: self.total_trips,
        }
    }

    fn push_outcome(&mut self, ok: bool) {
        if self.window.len() >= self.config.window_size {
            self.window.pop_front();
        }
        self.window.push_back(ok);
    }

    fn trip(&mut self, now_ms: u64) {
        self.state = CircuitState::Open;
        self.opened_at_ms = Some(now_ms);
        self.half_open_successes = 0;
        self.total_trips = self.total_trips.saturating_add(1);
    }
}

/// Per-provider/catalog circuit breaker registry (Pattern 81 open string keys).
#[derive(Debug, Clone)]
pub struct CircuitBreakerRegistry {
    default_config: CircuitBreakerConfig,
    breakers: BTreeMap<String, CircuitBreaker>,
}

impl CircuitBreakerRegistry {
    pub fn new(default_config: CircuitBreakerConfig) -> Result<Self> {
        default_config.validate()?;
        Ok(Self {
            default_config,
            breakers: BTreeMap::new(),
        })
    }

    pub fn get_or_create(&mut self, target_id: &str) -> &mut CircuitBreaker {
        let cfg = self.default_config.clone();
        self.breakers
            .entry(target_id.to_string())
            .or_insert_with(|| CircuitBreaker::new(target_id, cfg).expect("validated config"))
    }

    pub fn allow_request(&mut self, target_id: &str, now_ms: u64) -> Result<()> {
        self.get_or_create(target_id).allow_request(now_ms)
    }

    pub fn record_success(&mut self, target_id: &str) {
        self.get_or_create(target_id).record_success();
    }

    pub fn record_failure(&mut self, target_id: &str, now_ms: u64, is_permanent: bool) {
        self.get_or_create(target_id)
            .record_failure(now_ms, is_permanent);
    }

    pub fn snapshot_all(&self, now_ms: u64) -> Vec<CircuitBreakerSnapshot> {
        self.breakers.values().map(|b| b.snapshot(now_ms)).collect()
    }
}
