//! Shared direct-plane bindings stored in `~/.xdive/compiled-bindings.json`.

use crate::state::{DaemonError, DaemonState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

const FILE_NAME: &str = "compiled-bindings.json";
const SCHEMA: &str = "compiled-binding.v1";
const UPDATED: &str = "compiled_bindings.updated";
static STORE: Mutex<()> = Mutex::new(());
static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompiledBindingTransfer {
    gain: f64,
    deadzone: f64,
    margin_inset: f64,
    mirror_x: bool,
    min_cutoff_hz: f64,
    beta: f64,
    fidelity: String,
    anticipate_abort_safe: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompiledBinding {
    id: String,
    label: String,
    enabled: bool,
    source_feature: String,
    target_action: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    window_bundle_filter: Option<String>,
    transfer: CompiledBindingTransfer,
    capability_level: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct CompiledBindingsDocument {
    schema: String,
    bindings: Vec<CompiledBinding>,
}

fn starter() -> &'static CompiledBindingsDocument {
    static STARTER: OnceLock<CompiledBindingsDocument> = OnceLock::new();
    STARTER.get_or_init(|| {
        serde_json::from_str(include_str!("../read-data/compiled-bindings.json"))
            .expect("starter compiled bindings parse")
    })
}

fn load(path: &Path) -> Result<CompiledBindingsDocument, DaemonError> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(starter().clone()),
        Err(e) => {
            return Err(DaemonError::Internal(format!(
                "read compiled bindings: {e}"
            )))
        }
    };
    let doc: CompiledBindingsDocument = serde_json::from_slice(&bytes)
        .map_err(|e| DaemonError::Internal(format!("decode compiled bindings: {e}")))?;
    if doc.schema != SCHEMA {
        return Err(DaemonError::Internal(format!(
            "unsupported compiled bindings schema '{}': expected {SCHEMA}",
            doc.schema
        )));
    }
    Ok(doc)
}

fn save_atomic(path: &Path, doc: &CompiledBindingsDocument) -> Result<(), DaemonError> {
    let mut bytes = serde_json::to_vec_pretty(doc)
        .map_err(|e| DaemonError::Internal(format!("encode compiled bindings: {e}")))?;
    bytes.push(b'\n');
    write_atomic(path, &bytes)
        .map_err(|e| DaemonError::Internal(format!("save compiled bindings: {e}")))
}

pub(crate) fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let (temp, mut file) = loop {
        let seq = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
        let temp = path.with_extension(format!("json.tmp.{}.{seq}", std::process::id()));
        match OpenOptions::new().write(true).create_new(true).open(&temp) {
            Ok(file) => break (temp, file),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    };
    let written = file.write_all(bytes).and_then(|()| file.sync_all());
    drop(file);
    let result = written.and_then(|()| fs::rename(&temp, path));
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

fn requested_id(req: &Map<String, Value>) -> Result<&str, DaemonError> {
    req.get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.trim().is_empty())
        .ok_or_else(|| DaemonError::BadRequest("a non-empty id is required".into()))
}

/// The caller holds STORE across read, write and publication so events follow commit order.
fn apply_locked(
    path: &Path,
    req: &Map<String, Value>,
) -> Result<(CompiledBindingsDocument, bool), DaemonError> {
    let action = match req.get("action") {
        Some(value) => value
            .as_str()
            .ok_or_else(|| DaemonError::BadRequest("action must be a string".into()))?,
        None => "get",
    };
    if action == "reset" {
        let doc = starter().clone();
        save_atomic(path, &doc)?;
        return Ok((doc, true));
    }

    let mut doc = load(path)?;
    let changed = match action {
        "get" => false,
        "replace" => {
            let bindings = req.get("bindings")
                .ok_or_else(|| DaemonError::BadRequest("bindings are required for replace".into()))?;
            let bindings = Vec::<CompiledBinding>::deserialize(bindings)
                .map_err(|err| DaemonError::BadRequest(format!("invalid bindings: {err}")))?;
            let mut ids = std::collections::HashSet::new();
            if bindings.iter().any(|binding| binding.id.trim().is_empty() || !ids.insert(&binding.id)) {
                return Err(DaemonError::BadRequest("binding IDs must be non-empty and unique".into()));
            }
            let changed = bindings != doc.bindings;
            doc.bindings = bindings;
            changed
        }
        "upsert" => {
            let value = req
                .get("binding")
                .ok_or_else(|| DaemonError::BadRequest("binding is required for upsert".into()))?;
            let binding = CompiledBinding::deserialize(value)
                .map_err(|e| DaemonError::BadRequest(format!("invalid binding: {e}")))?;
            if binding.id.trim().is_empty() {
                return Err(DaemonError::BadRequest(
                    "binding.id must be non-empty".into(),
                ));
            }
            match doc.bindings.iter_mut().find(|slot| slot.id == binding.id) {
                Some(slot) if *slot == binding => false,
                Some(slot) => {
                    *slot = binding;
                    true
                }
                None => {
                    doc.bindings.push(binding);
                    true
                }
            }
        }
        "set_enabled" => {
            let id = requested_id(req)?;
            let enabled = req
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| DaemonError::BadRequest("enabled must be a boolean".into()))?;
            if let Some(binding) = doc
                .bindings
                .iter_mut()
                .find(|b| b.id == id && b.enabled != enabled)
            {
                binding.enabled = enabled;
                true
            } else {
                false
            }
        }
        "remove" => {
            let id = requested_id(req)?;
            let before = doc.bindings.len();
            doc.bindings.retain(|binding| binding.id != id);
            doc.bindings.len() != before
        }
        other => {
            return Err(DaemonError::BadRequest(format!(
                "unknown compiled_bindings action '{other}' (expected get, upsert, set_enabled, remove, replace, or reset)"
            )));
        }
    };
    if changed {
        save_atomic(path, &doc)?;
    }
    Ok((doc, changed))
}

pub fn op_compiled_bindings(
    state: &DaemonState,
    req: &Map<String, Value>,
) -> Result<Value, DaemonError> {
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(FILE_NAME);
    let _guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    let (doc, changed) = apply_locked(&path, req)?;
    if changed {
        let data = json!(doc);
        state.broadcast_ws(&json!({ "type": UPDATED, "data": data }));
        state.computer_rpc().tell_app(UPDATED, data);
    }
    Ok(json!({
        "ok": true,
        "changed": changed,
        "path": path.display().to_string(),
        "schema": doc.schema,
        "bindings": doc.bindings,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::DaemonConfig;
    use std::path::PathBuf;
    use std::sync::mpsc;
    use std::time::Duration;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let seq = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "xdive-compiled-bindings-{}-{seq}",
                std::process::id()
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn state(&self) -> DaemonState {
            DaemonState::new(DaemonConfig {
                auto_approve_rules_path: self.0.join("auto-approve-rules.json"),
                enable_native_engines: false,
                ..DaemonConfig::default()
            })
        }

        fn path(&self) -> PathBuf {
            self.0.join(FILE_NAME)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn dispatch(state: &DaemonState, request: Value) -> Result<Value, DaemonError> {
        crate::socket::dispatch_op(
            state,
            "compiled_bindings",
            request.as_object().unwrap(),
            None,
            None,
        )
    }

    #[test]
    fn starter_round_trips_with_swift_wire_names() {
        let fixture: Value =
            serde_json::from_str(include_str!("../read-data/compiled-bindings.json")).unwrap();
        assert_eq!(json!(starter()), fixture);
        assert_eq!(starter().schema, SCHEMA);
        assert_eq!(
            fixture["bindings"]
                .as_array()
                .unwrap()
                .iter()
                .map(|binding| binding["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            [
                "hand-point-to-pointer",
                "hand-pinch-to-click-drag",
                "eye-double-blink-to-click"
            ]
        );
        let mut binding = fixture["bindings"][0].clone();
        assert!(binding.get("windowBundleFilter").is_none());
        binding["windowBundleFilter"] = json!("org.example.editor");
        let decoded: CompiledBinding = serde_json::from_value(binding.clone()).unwrap();
        assert_eq!(json!(decoded), binding);
    }

    #[test]
    fn operations_persist_and_report_changes() {
        let dir = TestDir::new();
        let state = dir.state();
        let initial = dispatch(&state, json!({})).unwrap();
        assert_eq!(initial["changed"], false);
        assert_eq!(initial["bindings"], json!(starter().bindings));
        assert!(!dir.path().exists());

        let mut binding = initial["bindings"][0].clone();
        binding["id"] = json!("custom-point");
        binding["sourceFeature"] = json!("custom.feature");
        binding["targetAction"] = json!("custom.action");
        let upsert = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(upsert["changed"], true);
        assert_eq!(upsert["bindings"][3], binding);
        binding["label"] = json!("Updated custom point");
        let replace = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(replace["bindings"][3], binding);
        assert_eq!(replace["bindings"].as_array().unwrap().len(), 4);
        let repeated = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(repeated["changed"], false);

        let toggle = json!({ "action": "set_enabled", "id": "custom-point", "enabled": false });
        assert_eq!(dispatch(&state, toggle.clone()).unwrap()["changed"], true);
        assert_eq!(dispatch(&state, toggle).unwrap()["changed"], false);
        let saved = load(&dir.path()).unwrap();
        assert!(!saved.bindings[3].enabled);
        assert_eq!(saved.bindings[3].label, "Updated custom point");

        let remove = json!({ "action": "remove", "id": "custom-point" });
        assert_eq!(dispatch(&state, remove.clone()).unwrap()["changed"], true);
        assert_eq!(dispatch(&state, remove).unwrap()["changed"], false);
        assert_eq!(
            dispatch(&state, json!({ "action": "reset" })).unwrap()["changed"],
            true
        );
        assert_eq!(&load(&dir.path()).unwrap(), starter());
    }

    #[test]
    fn invalid_input_preserves_file_and_reset_recovers_a_bad_document() {
        let dir = TestDir::new();
        let state = dir.state();
        dispatch(&state, json!({ "action": "reset" })).unwrap();
        let original = fs::read(dir.path()).unwrap();
        for invalid in [
            json!({ "action": "upsert", "binding": { "id": "incomplete" } }),
            json!({ "action": "set_enabled", "id": "hand-point-to-pointer", "enabled": "false" }),
            json!({ "action": "remove", "id": " " }),
            json!({ "action": 3 }),
            json!({ "action": "replace" }),
        ] {
            assert!(matches!(
                dispatch(&state, invalid),
                Err(DaemonError::BadRequest(_))
            ));
            assert_eq!(fs::read(dir.path()).unwrap(), original);
        }

        for invalid in [
            b"broken JSON".as_slice(),
            br#"{"schema":"compiled-binding.v2","bindings":[]}"#.as_slice(),
        ] {
            fs::write(dir.path(), invalid).unwrap();
            assert!(matches!(
                dispatch(&state, json!({})),
                Err(DaemonError::Internal(_))
            ));
            assert!(dispatch(
                &state,
                json!({ "action": "remove", "id": "hand-point-to-pointer" })
            )
            .is_err());
            assert_eq!(fs::read(dir.path()).unwrap(), invalid);
            dispatch(&state, json!({ "action": "reset" })).unwrap();
            assert_eq!(&load(&dir.path()).unwrap(), starter());
        }
    }

    #[test]
    fn concurrent_upserts_preserve_every_binding() {
        let dir = TestDir::new();
        let state = dir.state();
        std::thread::scope(|threads| {
            for index in 0..8 {
                let state = &state;
                threads.spawn(move || {
                    let mut binding = starter().bindings[0].clone();
                    binding.id = format!("custom-{index}");
                    dispatch(state, json!({ "action": "upsert", "binding": binding })).unwrap();
                });
            }
        });
        let doc = load(&dir.path()).unwrap();
        assert_eq!(doc.bindings.len(), starter().bindings.len() + 8);
        for index in 0..8 {
            assert!(doc
                .bindings
                .iter()
                .any(|binding| binding.id == format!("custom-{index}")));
        }
        assert!(fs::read_dir(&dir.0).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .contains(".json.tmp.")
        }));
    }

    #[test]
    fn publishes_the_saved_document_on_both_transports() {
        let dir = TestDir::new();
        let state = dir.state();
        let (_, ws) = state.subscribe_ws();
        let (tx, app) = mpsc::channel();
        state.computer_rpc().attach_session("test-app", tx);
        let toggle = json!({
            "action": "set_enabled", "id": "hand-point-to-pointer", "enabled": false
        });
        dispatch(&state, toggle.clone()).unwrap();
        let expected = json!(load(&dir.path()).unwrap());
        for receiver in [&ws, &app] {
            let event: Value = loop {
                let message = receiver.recv_timeout(Duration::from_secs(1)).unwrap();
                let message: Value = serde_json::from_str(&message).unwrap();
                if message["type"] == UPDATED {
                    break message;
                }
            };
            assert_eq!(event["data"], expected);
        }
        dispatch(&state, toggle).unwrap();
        for receiver in [&ws, &app] {
            assert!(receiver.try_iter().all(|message| {
                serde_json::from_str::<Value>(&message).unwrap()["type"] != UPDATED
            }));
        }
    }
}
