//! Pattern 81 Open-DATA `TransportAdapterRegistry` trait hook.
//!
//! Designed for zero-refactoring plug-in of Items 2–4 realtime WebSocket,
//! computer-use, HTTP, and CLI provider adapters with integrated Pattern 62
//! per-adapter circuit breakers.

use crate::circuit_breaker::{CircuitBreakerConfig, CircuitBreakerRegistry, CircuitBreakerSnapshot};
use crate::errors::{Result, RouterError, RouterErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

/// Open-DATA descriptor for any pluggable provider transport (HTTP, WS, CLI, IPC, computer-use).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportDescriptor {
    pub transport_id: String,
    /// Open string protocol family, e.g. `"http_sse"`, `"realtime_ws"`, `"cli_stdio"`, `"computer_use"`.
    pub protocol: String,
    pub vendor: String,
    #[serde(default)]
    pub base_url: Option<String>,
    #[serde(default)]
    pub keyless: bool,
    /// Open string capabilities, e.g. `"vision"`, `"tools"`, `"bidi_audio"`, `"screen_act"`.
    #[serde(default)]
    pub capabilities: Vec<String>,
    #[serde(default)]
    pub metadata: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportRequest {
    pub request_id: String,
    pub model: String,
    pub payload: Value,
    #[serde(default)]
    pub stream: bool,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportResponse {
    pub request_id: String,
    pub transport_id: String,
    pub status_code: u16,
    pub payload: Value,
    pub latency_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportHealth {
    pub transport_id: String,
    pub healthy: bool,
    pub detail: String,
}

/// Pluggable transport adapter trait (Pattern 81 — zero closed vendor/protocol enum).
pub trait TransportAdapter: Send + Sync {
    fn descriptor(&self) -> &TransportDescriptor;

    fn supports_capability(&self, capability: &str) -> bool {
        self.descriptor()
            .capabilities
            .iter()
            .any(|c| c.eq_ignore_ascii_case(capability))
    }

    fn invoke(&self, req: &TransportRequest) -> Result<TransportResponse>;

    fn health_check(&self) -> TransportHealth {
        TransportHealth {
            transport_id: self.descriptor().transport_id.clone(),
            healthy: true,
            detail: "ok".to_string(),
        }
    }
}

/// Thread-safe open-DATA registry of pluggable transport adapters guarded by Pattern 62 circuit breakers.
pub struct TransportAdapterRegistry {
    adapters: BTreeMap<String, Arc<dyn TransportAdapter>>,
    breakers: Mutex<CircuitBreakerRegistry>,
}

impl TransportAdapterRegistry {
    pub fn new(breaker_config: CircuitBreakerConfig) -> Result<Self> {
        Ok(Self {
            adapters: BTreeMap::new(),
            breakers: Mutex::new(CircuitBreakerRegistry::new(breaker_config)?),
        })
    }

    pub fn register(&mut self, adapter: Arc<dyn TransportAdapter>) -> Result<()> {
        let id = adapter.descriptor().transport_id.trim().to_string();
        if id.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "empty_transport_id",
                "transport_id must not be empty",
            ));
        }
        if self.adapters.contains_key(&id) {
            return Err(RouterError::new(
                RouterErrorCode::AdapterAlreadyRegistered,
                "adapter_already_registered",
                format!("transport adapter '{id}' is already registered"),
            ));
        }
        self.adapters.insert(id, adapter);
        Ok(())
    }

    pub fn register_or_replace(&mut self, adapter: Arc<dyn TransportAdapter>) -> Result<()> {
        let id = adapter.descriptor().transport_id.trim().to_string();
        if id.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "empty_transport_id",
                "transport_id must not be empty",
            ));
        }
        self.adapters.insert(id, adapter);
        Ok(())
    }

    pub fn get(&self, transport_id: &str) -> Option<Arc<dyn TransportAdapter>> {
        self.adapters.get(transport_id).cloned()
    }

    pub fn find_by_capability(&self, capability: &str) -> Vec<TransportDescriptor> {
        self.adapters
            .values()
            .filter(|a| a.supports_capability(capability))
            .map(|a| a.descriptor().clone())
            .collect()
    }

    pub fn list_descriptors(&self) -> Vec<TransportDescriptor> {
        self.adapters
            .values()
            .map(|a| a.descriptor().clone())
            .collect()
    }

    /// Invoke a registered adapter through its Pattern 62 circuit breaker.
    pub fn invoke_guarded(
        &self,
        transport_id: &str,
        req: &TransportRequest,
        now_ms: u64,
    ) -> Result<TransportResponse> {
        let adapter = self.adapters.get(transport_id).cloned().ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::AdapterNotFound,
                "adapter_not_found",
                format!("no transport adapter registered with id '{transport_id}'"),
            )
            .with_context(json!({ "transport_id": transport_id }))
        })?;

        {
            let mut breakers = self.breakers.lock().unwrap_or_else(|e| e.into_inner());
            breakers.allow_request(transport_id, now_ms)?;
        }

        match adapter.invoke(req) {
            Ok(resp) => {
                let mut breakers = self.breakers.lock().unwrap_or_else(|e| e.into_inner());
                breakers.record_success(transport_id);
                Ok(resp)
            }
            Err(err) => {
                let is_permanent = !err.is_retryable();
                let mut breakers = self.breakers.lock().unwrap_or_else(|e| e.into_inner());
                breakers.record_failure(transport_id, now_ms, is_permanent);
                Err(err)
            }
        }
    }

    pub fn breaker_snapshots(&self, now_ms: u64) -> Vec<CircuitBreakerSnapshot> {
        let breakers = self.breakers.lock().unwrap_or_else(|e| e.into_inner());
        breakers.snapshot_all(now_ms)
    }
}
