//! The catalog describes settings available through every control transport.

use crate::state::{ServiceError, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Mutex, OnceLock};

const FILE_NAME: &str = "user-settings.json";
const UPDATED: &str = "user_settings.updated";
type Values = Map<String, Value>;

#[derive(Deserialize, Serialize)]
struct Catalog {
    schema: String,
    settings: BTreeMap<String, Setting>,
    sub_stores: BTreeMap<String, SubStore>,
}

#[derive(Deserialize, Serialize)]
struct Setting {
    #[serde(rename = "type")]
    kind: Kind,
    default: Value,
    description: String,
    #[serde(default)]
    owner_only: bool,
    #[serde(default = "restore_by_default")]
    restore: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sub_store: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    read_from: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    choices: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    min: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    max: Option<f64>,
    #[serde(default)]
    integer: bool,
}

fn restore_by_default() -> bool {
    true
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Bool,
    String,
    Number,
    Json,
}

impl Setting {
    fn accepts(&self, value: &Value) -> bool {
        let matches = match self.kind {
            Kind::Bool => value.is_boolean(),
            Kind::String => value.is_string(),
            Kind::Number => value.as_f64().is_some_and(|n| {
                self.min.is_none_or(|min| n >= min)
                    && self.max.is_none_or(|max| n <= max)
                    && (!self.integer || n.fract() == 0.0)
            }),
            Kind::Json => true,
        };
        matches && (self.choices.is_empty() || self.choices.contains(value))
    }
}

#[derive(Deserialize, Serialize)]
struct SubStore {
    endpoint: String,
    field: String,
    set_action: String,
}

impl SubStore {
    fn call(&self, state: &ServiceState, request: Values) -> Result<Value, ServiceError> {
        // These adapters keep the existing documents, validation and event owners.
        let response = match self.endpoint.as_str() {
            "/v1/settings/window-policy" => crate::window_policy::op_window_policy(state, &request),
            "/v1/settings/compiled-bindings" => {
                crate::compiled_bindings::op_compiled_bindings(state, &request)
            }
            "/v1/settings/action-rules" => crate::window_policy::op_action_rules(state, &request),
            _ => Err(ServiceError::Internal("unknown catalog sub-store".into())),
        }?;
        Ok(response[&self.field].clone())
    }
}

fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        let doc: Catalog = serde_json::from_str(include_str!("../read-data/settings-catalog.json"))
            .expect("valid settings catalog");
        assert_eq!(doc.schema, "xdive.settings-catalog.v1");
        for entry in doc.settings.values() {
            assert!(entry.accepts(&entry.default));
            if let Some(name) = &entry.sub_store {
                assert!(doc.sub_stores.contains_key(name));
            }
        }
        doc
    })
}

#[derive(Default)]
pub(crate) struct UserSettings {
    inner: Mutex<LiveValues>,
}

#[derive(Default)]
struct LiveValues {
    revision: u64,
    observed: Values,
    owner_session: Option<String>,
}

fn read(path: &Path) -> Result<Values, ServiceError> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map_err(|err| ServiceError::Internal(format!("decode user settings: {err}"))),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Values::new()),
        Err(err) => Err(ServiceError::Internal(format!("read user settings: {err}"))),
    }
}

fn save(path: &Path, values: &Values) -> Result<(), ServiceError> {
    let mut bytes = serde_json::to_vec_pretty(values)
        .map_err(|err| ServiceError::Internal(format!("encode user settings: {err}")))?;
    bytes.push(b'\n');
    crate::compiled_bindings::write_atomic(path, &bytes)
        .map_err(|err| ServiceError::Internal(format!("save user settings: {err}")))
}

fn current(
    state: &ServiceState,
    key: &str,
    entry: &Setting,
    saved: &Values,
    live: &LiveValues,
) -> Result<Value, ServiceError> {
    if let Some(store) = &entry.sub_store {
        return catalog().sub_stores[store].call(state, Values::new());
    }
    if let Some(field) = entry.read_from.as_deref() {
        let mode = state.computer_rpc().op_mode(&Values::new())?;
        return Ok(match field {
            "keep_mouse" => json!(mode["mode"] != "drive"),
            _ => mode[field].clone(),
        });
    }
    Ok(live
        .observed
        .get(key)
        .or_else(|| saved.get(key).filter(|v| entry.accepts(v)))
        .unwrap_or(&entry.default)
        .clone())
}

fn setting_key(key: &str) -> &str {
    let leaf = key.rsplit(['/', '.', ':']).next().unwrap_or(key);
    let folded: String = leaf
        .bytes()
        .filter(u8::is_ascii_alphanumeric)
        .map(|byte| byte.to_ascii_lowercase() as char)
        .collect();
    match folded.as_str() {
        "keepmouse" => "keep_mouse",
        "inputmode" | "mode" => "input_mode",
        "driveconsent" => "drive_consent",
        _ => key,
    }
}

fn owner_only(key: &str) -> Option<&str> {
    let key = setting_key(key);
    catalog()
        .settings
        .get(key)
        .filter(|entry| entry.owner_only)
        .map(|_| key)
}

// Inspect mutation selectors before validation or storage so a mixed update
// cannot change other settings before the owner-only setting is refused.
fn protected_target(request: &Values) -> Option<&str> {
    fn in_changes(value: &Value) -> Option<&str> {
        match value {
            Value::String(key) => owner_only(key),
            Value::Array(changes) => changes.iter().find_map(in_changes),
            Value::Object(changes) => changes.iter().find_map(selector),
            _ => None,
        }
    }

    fn selector<'a>((key, value): (&'a String, &'a Value)) -> Option<&'a str> {
        owner_only(key).or_else(|| match key.as_str() {
            "key" | "name" | "setting" | "path" | "keys" | "values" | "settings" | "changes"
            | "updates" | "operations" | "batch" | "set" | "reset" => in_changes(value),
            _ => None,
        })
    }

    request.iter().find_map(selector).or_else(|| {
        (!request.contains_key("key"))
            .then(|| request.get("value").and_then(in_changes))
            .flatten()
    })
}

pub(crate) fn op_public_mode(state: &ServiceState, req: &Values) -> Result<Value, ServiceError> {
    if let Some(wanted) = req.get("mode").and_then(Value::as_str).map(str::trim) {
        let hub = state.computer_rpc();
        if wanted == "drive" || hub.op_mode(&Values::new())?["mode"] == "drive" {
            let why = if wanted == "drive" { crate::computer_rpc::ONLY_THE_PERSON_ALLOWS_DRIVE } else { crate::computer_rpc::HOW_THE_PERSON_ENDS_IT };
            return Err(ServiceError::Forbidden(why.into()));
        }
    }
    let mut answer = state.computer_rpc().op_mode(req)?;
    // The preference permits the person to choose Take over. Only their current
    // choice makes it available to a participant.
    answer["drive_consent"] = json!(answer["mode"] == "drive" && answer["drive_consent"] == true);
    Ok(answer)
}

pub fn op_user_settings(state: &ServiceState, req: &Values) -> Result<Value, ServiceError> {
    let catalog = catalog();
    let action = match req.get("action") {
        None => "list",
        Some(value) => value
            .as_str()
            .ok_or_else(|| ServiceError::BadRequest("action must be a string".into()))?,
    };
    let implicit_write = !req.contains_key("action")
        && req
            .keys()
            .any(|field| !matches!(field.as_str(), "op" | "key"));
    if implicit_write || !matches!(action, "get" | "list") {
        if let Some(key) = protected_target(req) {
            return Err(ServiceError::Forbidden(format!(
                "Only the person can change '{key}'."
            )));
        }
    }
    let key = req
        .get("key")
        .map(|value| {
            value
                .as_str()
                .ok_or_else(|| ServiceError::BadRequest("key must be a string".into()))
        })
        .transpose()?
        .map(setting_key);
    let entry = key
        .map(|key| {
            catalog
                .settings
                .get(key)
                .ok_or_else(|| ServiceError::BadRequest(format!("unknown setting '{key}'")))
        })
        .transpose()?;
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(FILE_NAME);

    // Keep the commit and both publications in order on concurrent requests.
    let mut live = state
        .user_settings
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    match action {
        "list" | "get" => {
            let saved = read(&path)?;
            if action == "get" {
                if let (Some(key), Some(entry)) = (key, entry) {
                    return Ok(
                        json!({"ok": true, "key": key, "value": current(state, key, entry, &saved, &live)?}),
                    );
                }
            }
            let mut values = Values::new();
            for (key, entry) in &catalog.settings {
                values.insert(key.clone(), current(state, key, entry, &saved, &live)?);
            }
            let mut result = json!({"ok": true, "values": values});
            if action == "list" {
                result["catalog"] = json!(catalog);
            }
            Ok(result)
        }
        "set" | "reset" => {
            let (Some(key), Some(entry)) = (key, entry) else {
                return Err(ServiceError::BadRequest(
                    "key is required for set or reset".into(),
                ));
            };
            let value = if action == "set" {
                let value = req
                    .get("value")
                    .ok_or_else(|| ServiceError::BadRequest("value is required for set".into()))?;
                if !entry.accepts(value) {
                    return Err(ServiceError::BadRequest(format!(
                        "invalid value for '{key}'"
                    )));
                }
                value.clone()
            } else {
                entry.default.clone()
            };
            let value = if let Some(name) = &entry.sub_store {
                let store = &catalog.sub_stores[name];
                let request = if action == "reset" {
                    json!({"action": "reset"})
                } else {
                    json!({"action": store.set_action, (&store.field): value})
                };
                store.call(state, request.as_object().unwrap().clone())?
            } else {
                let mut saved = read(&path)?;
                // A reset while the app is closed must still reach it on reconnect.
                saved.insert(key.to_string(), value.clone());
                save(&path, &saved)?;
                live.observed.remove(key);
                value
            };
            live.revision += 1;
            let data = json!({"revision": live.revision, "values": {(key): value}});
            state.broadcast_ws(&json!({"type": UPDATED, "data": data}));
            state.computer_rpc().tell_app(UPDATED, data);
            Ok(json!({"ok": true, "key": key, "value": value}))
        }
        _ => Err(ServiceError::BadRequest(format!(
            "unknown settings action '{action}'"
        ))),
    }
}

/// Send saved preferences after the authenticated app receives session.created.
pub(crate) fn send_initial(
    state: &ServiceState,
    session: &str,
    tx: &std::sync::mpsc::Sender<String>,
) {
    let mut live = state
        .user_settings
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    live.owner_session = Some(session.to_string());
    live.observed.clear();
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(FILE_NAME);
    let mut values = read(&path).unwrap_or_default();
    values.retain(|key, value| {
        catalog().settings.get(key).is_some_and(|entry| {
            entry.restore && !entry.owner_only && entry.sub_store.is_none() && entry.accepts(value)
        })
    });
    let data = json!({"revision": live.revision, "values": values, "initial": true});
    let _ = tx.send(crate::computer_rpc::make_rpc_envelope(
        UPDATED,
        Some(session),
        data,
    ));
    drop(live);
    crate::compiled_bindings::open_lease_session(state, session);
}

/// Only the authenticated owner session reports the settings it actually applied.
pub(crate) fn report(state: &ServiceState, session: &str, data: &Value) {
    let mut live = state
        .user_settings
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    if live.owner_session.as_deref() != Some(session)
        || data["revision"].as_u64() != Some(live.revision)
    {
        return;
    }
    let Some(values) = data["values"].as_object() else {
        return;
    };
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(FILE_NAME);
    let Ok(mut saved) = read(&path) else { return };
    let mut changed = false;
    for (key, value) in values {
        if let Some(entry) = catalog()
            .settings
            .get(key)
            .filter(|entry| !entry.owner_only && entry.sub_store.is_none() && entry.accepts(value))
        {
            live.observed.insert(key.clone(), value.clone());
            // Existing app controls remain an owner of user changes. Reconcile
            // their readback with any overrides already managed by the registry.
            if entry.restore && saved.get(key).is_some_and(|previous| previous != value) {
                saved.insert(key.clone(), value.clone());
                changed = true;
            }
        }
    }
    if changed {
        if let Err(err) = save(&path, &saved) {
            eprintln!("could not reconcile settings: {}", err.message());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;
    use std::time::Duration;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let seq = NEXT.fetch_add(1, Ordering::Relaxed);
            let path =
                std::env::temp_dir().join(format!("xdive-settings-{}-{seq}", std::process::id()));
            fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn state(&self) -> ServiceState {
            ServiceState::new(ServiceConfig {
                auto_approve_rules_path: self.0.join("auto-approve-rules.json"),
                enable_native_engines: false,
                ..ServiceConfig::default()
            })
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn dispatch(state: &ServiceState, request: Value) -> Result<Value, ServiceError> {
        crate::socket::dispatch_op(
            state,
            "user_settings",
            request.as_object().unwrap(),
            None,
            None,
        )
    }

    #[test]
    fn loads_catalog_and_current_sub_stores() {
        let dir = TestDir::new();
        let state = dir.state();
        let list = dispatch(&state, json!({})).unwrap();
        assert_eq!(list["catalog"]["schema"], "xdive.settings-catalog.v1");
        assert_eq!(
            list["catalog"]["settings"]["keep_mouse"]["owner_only"],
            true
        );
        assert_eq!(list["values"]["camera_preferred_uid"], "");
        for key in ["window_policy", "compiled_bindings", "action_rules"] {
            assert!(list["catalog"]["sub_stores"][key]["endpoint"].is_string());
            assert!(list["values"][key].is_array());
        }
        let replaced = dispatch(
            &state,
            json!({"action": "set", "key": "compiled_bindings", "value": []}),
        )
        .unwrap();
        assert_eq!(replaced["value"], json!([]));
        let reset = dispatch(
            &state,
            json!({"action": "reset", "key": "compiled_bindings"}),
        )
        .unwrap();
        assert_eq!(reset["value"], list["values"]["compiled_bindings"]);
    }

    #[test]
    fn validates_persists_and_resets_values() {
        let dir = TestDir::new();
        for (key, value) in [
            ("hands_enabled", json!(true)),
            ("camera_preferred_uid", json!("camera-42")),
            ("voice_volume", json!(0.4)),
        ] {
            assert_eq!(
                dispatch(
                    &dir.state(),
                    json!({"action": "set", "key": key, "value": value})
                )
                .unwrap()["value"],
                value
            );
            let get = json!({"action": "get", "key": key});
            assert_eq!(dispatch(&dir.state(), get.clone()).unwrap()["value"], value);
            assert!(matches!(
                dispatch(
                    &dir.state(),
                    json!({"action": "set", "key": key, "value": []})
                ),
                Err(ServiceError::BadRequest(_))
            ));
            assert_eq!(dispatch(&dir.state(), get.clone()).unwrap()["value"], value);
            dispatch(&dir.state(), json!({"action": "reset", "key": key})).unwrap();
            assert_eq!(
                dispatch(&dir.state(), get).unwrap()["value"],
                catalog().settings[key].default
            );
        }
        let saved = read(&dir.0.join(FILE_NAME)).unwrap();
        for (key, value) in saved {
            assert_eq!(value, catalog().settings[&key].default);
        }
    }

    #[test]
    fn keep_mouse_is_readable_and_forbids_every_public_mutation() {
        let dir = TestDir::new();
        let state = dir.state();
        let key = "keep_mouse";
        assert_eq!(
            dispatch(&state, json!({"action": "get", "key": key})).unwrap()["value"],
            true
        );
        for request in [
            json!({"action": "set", "key": key, "value": false, "owner": true}),
            json!({"action": "reset", "key": key}),
            json!({"keep_mouse": false}),
            json!({"action": "set", "key": "keepMouse", "value": false}),
            json!({"action": "reset", "key": "Keep mouse"}),
            json!({"action": "set", "key": "inputMode", "value": "drive"}),
            json!({"action": "set", "key": "driveConsent", "value": true}),
            json!({"action": "batch", "updates": {"hands_enabled": true, "keep-mouse": false}}),
            json!({"action": "batch", "operations": [{"action": "reset", "key": "KeepMouse"}]}),
            json!({"action": "reset", "keys": ["hands_enabled", "keep_mouse"]}),
        ] {
            let err = dispatch(&state, request.clone()).unwrap_err();
            assert_eq!(err.http_status(), 403, "{request}");
            assert_eq!(
                dispatch(&state, json!({"action": "get", "key": key})).unwrap()["value"],
                true
            );
        }
        assert_eq!(
            dispatch(&state, json!({"action": "get", "key": "hands_enabled"})).unwrap()["value"],
            false
        );
        assert!(!dir.0.join(FILE_NAME).exists());
        state
            .computer_rpc()
            .sync_session_config(Some("background"), None, Some(true));
        for (op, mode) in [("mode", "drive"), ("set_mode", "background")] {
            let current = op_public_mode(&state, &Values::new()).unwrap();
            assert_eq!(current["drive_consent"], current["mode"] == "drive");
            let err = crate::socket::dispatch_op(
                &state,
                op,
                json!({"mode": mode}).as_object().unwrap(),
                Some("guest"),
                None,
            )
            .unwrap_err();
            assert_eq!(err.http_status(), 403);
            assert_eq!(
                dispatch(&state, json!({"action": "get", "key": key})).unwrap()["value"],
                mode == "drive"
            );
            state
                .computer_rpc()
                .sync_session_config(Some("drive"), None, Some(true));
        }
        assert_eq!(
            dispatch(&state, json!({"action": "get", "key": key})).unwrap()["value"],
            false
        );
    }

    #[test]
    fn broadcasts_committed_changes_to_websocket_and_app_session() {
        let dir = TestDir::new();
        let state = dir.state();
        let (_, ws) = state.subscribe_ws();
        let (tx, app) = mpsc::channel();
        state
            .computer_rpc()
            .attach_session_owned("owner-app", true, tx);
        dispatch(
            &state,
            json!({"action": "set", "key": "voice_muted", "value": true}),
        )
        .unwrap();
        assert_eq!(read(&dir.0.join(FILE_NAME)).unwrap()["voice_muted"], true);
        for receiver in [&ws, &app] {
            let event: Value = loop {
                let message = receiver.recv_timeout(Duration::from_secs(1)).unwrap();
                let event: Value = serde_json::from_str(&message).unwrap();
                if event["type"] == UPDATED {
                    break event;
                }
            };
            assert_eq!(
                event["data"],
                json!({"revision": 1, "values": {"voice_muted": true}})
            );
        }
        let app_event = app.try_recv();
        assert!(app_event.is_err());
    }

    #[test]
    fn stale_reports_cannot_overwrite_committed_preferences() {
        let dir = TestDir::new();
        let state = dir.state();
        let (tx, _) = mpsc::channel();
        send_initial(&state, "app", &tx);
        let get = json!({"action": "get", "key": "voice_muted"});
        dispatch(
            &state,
            json!({"action": "set", "key": "voice_muted", "value": true}),
        )
        .unwrap();
        report(
            &state,
            "app",
            &json!({"revision": 0, "values": {"voice_muted": false}}),
        );
        report(
            &state,
            "old-app",
            &json!({"revision": 1, "values": {"voice_muted": false}}),
        );
        assert_eq!(dispatch(&state, get.clone()).unwrap()["value"], true);
        report(
            &state,
            "app",
            &json!({"revision": 1, "values": {"voice_muted": false}}),
        );
        assert_eq!(dispatch(&state, get).unwrap()["value"], false);
        assert_eq!(read(&dir.0.join(FILE_NAME)).unwrap()["voice_muted"], false);
    }
}
