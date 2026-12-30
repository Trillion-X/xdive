//! Continuous intentions in the screen draft store and live capability discovery.

use crate::state::{ServiceError, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;

const ACTIVITY_SCHEMA: &str = "activity-field.v1";
const CAPABILITIES_SCHEMA: &str = "capabilities.v1";

#[derive(Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum IntentionStatus {
    #[default]
    Evolving,
    Active,
    Paused,
    Settled,
}

#[derive(Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum Involvement {
    #[default]
    Solo,
    Assist,
    Collaborate,
    Delegate,
    Observe,
}

#[derive(Debug, Deserialize, Serialize, PartialEq)]
struct Fragment {
    id: String,
    capability_id: String,
    modality: String,
    at_ms: u64,
    committed: bool,
    #[serde(flatten)]
    data: Map<String, Value>,
}

#[derive(Debug, Serialize)]
pub(crate) struct ActiveIntention {
    schema: &'static str,
    intention_id: String,
    status: IntentionStatus,
    locus: Map<String, Value>,
    fragments: Vec<Fragment>,
    active_direct_bindings: Vec<Map<String, Value>>,
    perception_routes: Vec<Map<String, Value>>,
    participants: Vec<Value>,
    involvement: Involvement,
    revision: u64,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct ContextUpdate {
    status: Option<IntentionStatus>,
    locus: Option<Map<String, Value>>,
    active_direct_bindings: Option<Vec<Map<String, Value>>>,
    perception_routes: Option<Vec<Map<String, Value>>>,
    participants: Option<Vec<Value>>,
    involvement: Option<Involvement>,
}

impl ActiveIntention {
    fn new(intention_id: &str) -> Self {
        Self {
            schema: ACTIVITY_SCHEMA,
            intention_id: intention_id.to_owned(),
            status: IntentionStatus::default(),
            locus: Map::new(),
            fragments: Vec::new(),
            active_direct_bindings: Vec::new(),
            perception_routes: Vec::new(),
            participants: Vec::new(),
            involvement: Involvement::default(),
            revision: 0,
        }
    }

    fn update_context(&mut self, update: ContextUpdate) {
        if let Some(status) = update.status {
            self.status = status;
        }
        if let Some(locus) = update.locus {
            self.locus.extend(locus);
        }
        if let Some(bindings) = update.active_direct_bindings {
            self.active_direct_bindings = bindings;
        }
        if let Some(routes) = update.perception_routes {
            self.perception_routes = routes;
        }
        if let Some(participants) = update.participants {
            self.participants = participants;
        }
        if let Some(involvement) = update.involvement {
            self.involvement = involvement;
        }
        self.revision += 1;
    }

    fn append_fragment(&mut self, fragment: Fragment) -> Result<bool, ServiceError> {
        nonempty(&fragment.id, "fragment.id")?;
        nonempty(&fragment.capability_id, "fragment.capability_id")?;
        nonempty(&fragment.modality, "fragment.modality")?;
        if let Some(previous) = self
            .fragments
            .iter()
            .find(|previous| previous.id == fragment.id)
        {
            return if previous == &fragment {
                Ok(false)
            } else {
                Err(bad_request("fragment id already has different content"))
            };
        }
        self.fragments.push(fragment);
        self.revision += 1;
        Ok(true)
    }

    fn undo_last_fragment(&mut self) -> Result<(), ServiceError> {
        self.fragments
            .pop()
            .ok_or_else(|| bad_request("there is no fragment to undo"))?;
        self.revision += 1;
        Ok(())
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum Freedom {
    Expression,
    Perception,
    Action,
    Participation,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum TelemetryState {
    Unavailable,
    Available,
    Enabled,
    Tracking,
    Recognizing,
    Acting,
    Interrupted,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum LatencyClass {
    HardwareDirect,
    FastIntelligence,
}

#[derive(Debug, Deserialize, Serialize)]
struct Capability {
    schema: String,
    capability_id: String,
    freedom: Freedom,
    kind: String,
    label: String,
    device_id: String,
    #[serde(default)]
    signals_out: Vec<String>,
    #[serde(default)]
    signals_in: Vec<String>,
    telemetry_state: TelemetryState,
    #[serde(skip_serializing_if = "Option::is_none")]
    telemetry_reason: Option<String>,
    latency_class: LatencyClass,
    #[serde(flatten)]
    data: Map<String, Value>,
}

#[derive(Debug, Default)]
pub(crate) struct CapabilityRegistry {
    entries: BTreeMap<String, Value>,
}

impl CapabilityRegistry {
    fn upsert(
        &mut self,
        id: &str,
        mut descriptor: Map<String, Value>,
    ) -> Result<(Value, bool), ServiceError> {
        if let Some(schema) = descriptor.remove("schema") {
            if schema.as_str() != Some(CAPABILITIES_SCHEMA) {
                return Err(bad_request("capability schema must be capabilities.v1"));
            }
        }
        let previous = self.entries.get(id);
        let mut merged = previous
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        if descriptor.contains_key("telemetry_state") {
            // A report about a new state must not carry an earlier state's reason.
            merged.remove("telemetry_reason");
        }
        merged.extend(descriptor);
        merged.insert("schema".into(), json!(CAPABILITIES_SCHEMA));
        merged.insert("capability_id".into(), json!(id));
        let entry: Capability = decode(Value::Object(merged))?;
        nonempty(&entry.kind, "kind")?;
        nonempty(&entry.label, "label")?;
        nonempty(&entry.device_id, "device_id")?;
        let entry = json!(entry);
        let changed = previous != Some(&entry);
        if changed {
            self.entries.insert(id.to_owned(), entry.clone());
        }
        Ok((entry, changed))
    }
}

fn bad_request(message: impl Into<String>) -> ServiceError {
    ServiceError::BadRequest(message.into())
}

fn nonempty<'a>(value: &'a str, field: &str) -> Result<&'a str, ServiceError> {
    if value.trim().is_empty() {
        return Err(bad_request(format!("{field} must be a nonempty string")));
    }
    Ok(value)
}

fn decode<T: serde::de::DeserializeOwned>(value: Value) -> Result<T, ServiceError> {
    serde_json::from_value(value).map_err(|error| bad_request(error.to_string()))
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum IntentionChange {
    Upsert { context: ContextUpdate },
    AppendFragment { fragment: Fragment },
    UndoLastFragment,
}

fn action(req: &Map<String, Value>) -> Result<&str, ServiceError> {
    match req.get("action") {
        Some(Value::String(action)) => Ok(action),
        None => Ok("get"),
        _ => Err(bad_request("action must be a string")),
    }
}

fn read_id<'a>(req: &'a Map<String, Value>, field: &str) -> Result<Option<&'a str>, ServiceError> {
    req.get(field)
        .map(|value| nonempty(value.as_str().unwrap_or_default(), field))
        .transpose()
}

fn publish(state: &ServiceState, kind: &str, data: Value) {
    state.broadcast_ws(&json!({ "type": kind, "data": data }));
    state.computer_rpc().tell_app(kind, data);
}

pub(crate) fn op_activity_field(
    state: &ServiceState,
    req: &Map<String, Value>,
) -> Result<Value, ServiceError> {
    let id = read_id(req, "intention_id")?;
    if action(req)? == "get" {
        let store = state
            .screen_drafts_store()
            .read()
            .unwrap_or_else(|e| e.into_inner());
        return match id {
            Some(id) => store
                .intentions
                .get(id)
                .map(|intention| json!({ "ok": true, "intention": intention }))
                .ok_or_else(|| ServiceError::NotFound("intention not found".into())),
            None => Ok(
                json!({ "ok": true, "schema": ACTIVITY_SCHEMA, "intentions": store.intentions.values().collect::<Vec<_>>() }),
            ),
        };
    }

    let id = id.ok_or_else(|| bad_request("intention_id is required"))?;
    let change: IntentionChange = decode(json!(req))?;
    let expected_revision = req
        .get("expected_revision")
        .cloned()
        .map(decode::<u64>)
        .transpose()?;
    if matches!(change, IntentionChange::UndoLastFragment) && expected_revision.is_none() {
        return Err(bad_request(
            "expected_revision is required to undo a fragment",
        ));
    }
    let mut store = state
        .screen_drafts_store()
        .write()
        .unwrap_or_else(|e| e.into_inner());
    let existing = store.intentions.get_mut(id);
    let revision = existing.as_ref().map_or(0, |intention| intention.revision);
    if expected_revision.is_some_and(|expected| expected != revision) {
        return Err(bad_request(format!(
            "intention revision is {revision}; refresh before updating"
        )));
    }
    let (intention, changed) = match change {
        IntentionChange::Upsert { context } => {
            let intention = store
                .intentions
                .entry(id.to_owned())
                .or_insert_with(|| ActiveIntention::new(id));
            intention.update_context(context);
            (intention, true)
        }
        IntentionChange::AppendFragment { fragment } => {
            let intention =
                existing.ok_or_else(|| ServiceError::NotFound("intention not found".into()))?;
            let changed = intention.append_fragment(fragment)?;
            (intention, changed)
        }
        IntentionChange::UndoLastFragment => {
            let intention =
                existing.ok_or_else(|| ServiceError::NotFound("intention not found".into()))?;
            intention.undo_last_fragment()?;
            (intention, true)
        }
    };
    let data = json!({ "intention_id": id, "revision": intention.revision });
    let result = json!({ "ok": true, "changed": changed, "intention": intention });
    drop(store);
    if changed {
        publish(state, "intention.updated", data);
    }
    Ok(result)
}

pub(crate) fn op_capabilities(
    state: &ServiceState,
    req: &Map<String, Value>,
) -> Result<Value, ServiceError> {
    let id = read_id(req, "capability_id")?;
    let mut registry = state.capabilities.lock().unwrap_or_else(|e| e.into_inner());
    match action(req)? {
        "get" => match id {
            Some(id) => registry
                .entries
                .get(id)
                .map(|entry| json!({ "ok": true, "capability": entry }))
                .ok_or_else(|| ServiceError::NotFound("capability not found".into())),
            None => Ok(
                json!({ "ok": true, "schema": CAPABILITIES_SCHEMA, "capabilities": registry.entries.values().collect::<Vec<_>>() }),
            ),
        },
        "upsert" => {
            let id = id.ok_or_else(|| bad_request("capability_id is required"))?;
            let descriptor = req
                .get("descriptor")
                .and_then(Value::as_object)
                .cloned()
                .ok_or_else(|| bad_request("descriptor must be an object"))?;
            let (capability, changed) = registry.upsert(id, descriptor)?;
            drop(registry);
            if changed {
                publish(
                    state,
                    "capabilities.updated",
                    json!({ "capability_id": id }),
                );
            }
            Ok(json!({ "ok": true, "changed": changed, "capability": capability }))
        }
        _ => Err(bad_request("expected capabilities action get or upsert")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    const ID: &str = "intent:test";

    fn apply(state: &ServiceState, request: Value) -> Value {
        op_activity_field(state, request.as_object().unwrap()).unwrap()
    }

    fn create(state: &ServiceState) -> Value {
        apply(
            state,
            json!({
                "action": "upsert", "intention_id": ID, "expected_revision": 0,
                "context": {
                    "participants": [], "locus": { "device_id": "mac-1" },
                    "perception_routes": [{ "device_id": "projector-1", "kind": "display_output" }]
                }
            }),
        )["intention"]
            .clone()
    }

    fn append(state: &ServiceState, id: &str, modality: &str, data: Value) -> Value {
        let mut fragment = data.as_object().unwrap().clone();
        fragment.extend(Map::from_iter([
            ("id".into(), json!(id)),
            ("modality".into(), json!(modality)),
            (
                "capability_id".into(),
                json!(format!("cap:test:{modality}")),
            ),
            ("at_ms".into(), json!(123)),
            ("committed".into(), json!(true)),
        ]));
        apply(
            state,
            json!({ "action": "append_fragment", "intention_id": ID, "fragment": fragment }),
        )
    }

    fn with_state(test: impl FnOnce(&ServiceState)) {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "xdive-activity-field-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(ServiceConfig {
            socket_path: dir.join("c.sock"),
            auto_approve_rules_path: dir.join("rules.json"),
            enable_native_engines: false,
            ..ServiceConfig::default()
        });
        test(&state);
        drop(state);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn solo_intention_keeps_an_empty_participant_list() {
        with_state(|state| {
            let intention = create(state);
            assert_eq!(intention["schema"], ACTIVITY_SCHEMA);
            assert_eq!(intention["participants"], json!([]));
            assert_eq!(intention["involvement"], "solo");
            assert_eq!(
                intention["perception_routes"][0]["device_id"],
                "projector-1"
            );
            assert_eq!(apply(state, json!({}))["intentions"], json!([intention]));
        });
    }

    #[test]
    fn typed_spoken_and_circled_fragments_append_to_one_intention() {
        with_state(|state| {
            create(state);
            let typed = append(
                state,
                "f1",
                "typed",
                json!({ "text": "Move the red chair" }),
            );
            let spoken = append(
                state,
                "f2",
                "voice",
                json!({ "text": "three feet to the left" }),
            );
            let mark = append(
                state,
                "f3",
                "mark",
                json!({ "mark_id": "m14", "shape": "circle" }),
            );
            let fragments = mark["intention"]["fragments"].as_array().unwrap();
            assert_eq!(fragments.len(), 3);
            assert_eq!(fragments[0], typed["intention"]["fragments"][0]);
            assert_eq!(fragments[1], spoken["intention"]["fragments"][1]);
            assert_eq!(fragments[2]["shape"], "circle");
            assert_eq!(mark["intention"]["revision"], 4);

            let replay = append(
                state,
                "f3",
                "mark",
                json!({ "mark_id": "m14", "shape": "circle" }),
            );
            assert_eq!(replay["changed"], false);
            assert_eq!(replay["intention"], mark["intention"]);

            let novel = append(state, "f4", "custom_touch", json!({ "pressure": 0.5 }));
            assert_eq!(novel["intention"]["fragments"][3]["pressure"], 0.5);
            let moved = apply(
                state,
                json!({
                    "action": "upsert", "intention_id": ID,
                    "context": { "locus": { "display_id": 2 }, "perception_routes": [] }
                }),
            );
            assert_eq!(
                moved["intention"]["locus"],
                json!({ "device_id": "mac-1", "display_id": 2 })
            );
            assert_eq!(
                moved["intention"]["fragments"],
                novel["intention"]["fragments"]
            );
        });
    }

    #[test]
    fn undo_restores_fragments_and_advances_revision() {
        with_state(|state| {
            create(state);
            let prior = append(state, "f1", "typed", json!({ "text": "Keep this" }));
            append(state, "f2", "voice", json!({ "text": "Undo this" }));
            let request = json!({ "action": "undo_last_fragment", "intention_id": ID, "expected_revision": 3 });
            let undone = apply(state, request.clone());
            let mut restored = prior["intention"].clone();
            restored["revision"] = json!(4);
            assert_eq!(undone["intention"], restored);
            assert!(op_activity_field(state, request.as_object().unwrap()).is_err());
            assert_eq!(
                apply(state, json!({ "intention_id": ID }))["intention"],
                restored
            );
        });
    }

    #[test]
    fn all_freedoms_accept_custom_capability_kinds_and_live_telemetry() {
        let mut registry = CapabilityRegistry::default();
        for freedom in ["expression", "perception", "action", "participation"] {
            let id = format!("cap:test:{freedom}");
            let kind = format!("custom_{freedom}");
            let descriptor = json!({
                "freedom": freedom, "kind": kind, "label": "Custom capability",
                "device_id": "test", "telemetry_state": "unavailable",
                "telemetry_reason": "Device off", "latency_class": "hardware_direct",
                "signals_out": ["custom_signal"], "provider_data": { "version": 2 }
            });
            let (entry, changed) = registry
                .upsert(&id, descriptor.as_object().unwrap().clone())
                .unwrap();
            assert!(changed);
            assert_eq!(entry["schema"], CAPABILITIES_SCHEMA);
            assert_eq!(entry["telemetry_reason"], "Device off");

            for telemetry in [
                "available",
                "enabled",
                "tracking",
                "recognizing",
                "acting",
                "interrupted",
            ] {
                let update = json!({ "telemetry_state": telemetry });
                let (entry, changed) = registry
                    .upsert(&id, update.as_object().unwrap().clone())
                    .unwrap();
                assert!(changed);
                assert_eq!(entry["telemetry_state"], telemetry);
                assert_eq!(entry["freedom"], freedom);
                assert_eq!(entry["kind"], kind);
                assert_eq!(entry["signals_out"], json!(["custom_signal"]));
                assert_eq!(entry["provider_data"], json!({ "version": 2 }));
                assert!(entry.get("telemetry_reason").is_none());
            }
            let invalid = json!({ "telemetry_state": "faked" });
            assert!(registry
                .upsert(&id, invalid.as_object().unwrap().clone())
                .is_err());
            assert_eq!(registry.entries[&id]["telemetry_state"], "interrupted");
        }
        assert_eq!(registry.entries.len(), 4);
    }

    #[test]
    fn both_websocket_fanouts_receive_change_notices() {
        with_state(|state| {
            let (ws_id, ws) = state.subscribe_ws();
            let (session_tx, session) = std::sync::mpsc::channel();
            state
                .computer_rpc()
                .attach_session_owned("test", true, session_tx);
            create(state);
            let capability_id = "cap:test:speaker";
            let request = json!({
                "action": "upsert", "capability_id": capability_id,
                "descriptor": {
                    "freedom": "perception", "kind": "custom_speaker", "label": "Speaker",
                    "device_id": "test", "telemetry_state": "available", "latency_class": "hardware_direct"
                }
            });
            op_capabilities(state, request.as_object().unwrap()).unwrap();
            for rx in [ws, session] {
                for (kind, data) in [
                    (
                        "intention.updated",
                        json!({ "intention_id": ID, "revision": 1 }),
                    ),
                    (
                        "capabilities.updated",
                        json!({ "capability_id": capability_id }),
                    ),
                ] {
                    let event: Value =
                        serde_json::from_str(&rx.recv_timeout(Duration::from_secs(2)).unwrap())
                            .unwrap();
                    assert_eq!(event["type"], kind);
                    assert_eq!(event["data"], data);
                }
            }
            state.unsubscribe_ws(ws_id);
        });
    }
}
