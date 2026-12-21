//! Native arm64 Rust engine for Unified Multimodal Actor Profiles & Dynamic Moment Tour
//! persistence (`src/xdive/server/profiles_and_moment_tours.py`).
//!
//! Covers:
//! - Deterministic `slugify` & fail-closed recursive forbidden-key guard
//! - Default gesture bindings & 5 returnable setup definitions
//! - `create_profile`, `update_calibration`, `set_custom_gesture`, `list_returnable_setups`
//! - Atomic JSON persistence for `actor-profiles.json` and `moment-tours.json`

use crate::harness_attach::atomic_write_text;
use crate::state::now_iso_utc;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

const FORBIDDEN_KEYS: &[&str] = &[
    "__proto__",
    "constructor",
    "prototype",
    "exec",
    "shell",
    "eval",
];

pub fn default_gesture_bindings() -> Value {
    json!({
        "pinch-confirm": {
            "gesture_id": "pinch-confirm",
            "label": "Pinch to confirm",
            "action": "approve_active_suggestion",
            "trigger_modality": "hand_gesture",
            "enabled": true,
            "custom": false,
            "params": {}
        },
        "open-palm-stop": {
            "gesture_id": "open-palm-stop",
            "label": "Open palm to pause mic & speech",
            "action": "pause_mic",
            "trigger_modality": "hand_gesture",
            "enabled": true,
            "custom": false,
            "params": {}
        },
        "two-finger-tap-next": {
            "gesture_id": "two-finger-tap-next",
            "label": "Two-finger tap to advance tour or step",
            "action": "tour_advance",
            "trigger_modality": "hand_gesture",
            "enabled": true,
            "custom": false,
            "params": {}
        },
        "point-and-hold-select": {
            "gesture_id": "point-and-hold-select",
            "label": "Point and hold to pin target on screen",
            "action": "put_pointed_item",
            "trigger_modality": "hand_gesture",
            "enabled": true,
            "custom": false,
            "params": {}
        },
        "wrist-flick-dismiss": {
            "gesture_id": "wrist-flick-dismiss",
            "label": "Wrist flick to dismiss suggestion",
            "action": "dismiss_active_suggestion",
            "trigger_modality": "hand_gesture",
            "enabled": true,
            "custom": false,
            "params": {}
        }
    })
}

struct ReturnableSetupDef {
    id: &'static str,
    kind: &'static str,
    label: &'static str,
    description: &'static str,
    linked_tool: &'static str,
}

const RETURNABLE_SETUP_DEFS: &[ReturnableSetupDef] = &[
    ReturnableSetupDef {
        id: "setup:voice-signature",
        kind: "voice_signature",
        label: "Voice signature & local TTS",
        description: "Measure Nuraphone-style harmonic bands and pick your local voice engine.",
        linked_tool: "tool:person-profile",
    },
    ReturnableSetupDef {
        id: "setup:silent-speech",
        kind: "silent_speech",
        label: "Silent speech (AirPods head motion)",
        description: "Train and link your silently mouthed words model via headphone motion.",
        linked_tool: "tool:read-silently-mouthed-words-from-headphone-motion",
    },
    ReturnableSetupDef {
        id: "setup:face-gaze",
        kind: "face_gaze",
        label: "Face & gaze calibration",
        description: "Fit your screen-space affine gaze matrix with a verified accuracy receipt.",
        linked_tool: "tool:person-profile",
    },
    ReturnableSetupDef {
        id: "setup:hand-gestures",
        kind: "hand_gestures",
        label: "Hand gesture bindings",
        description: "Verify preconfigured gestures and customize bindings for your profile.",
        linked_tool: "tool:person-profile",
    },
    ReturnableSetupDef {
        id: "setup:talk-shortcut",
        kind: "talk_shortcut",
        label: "Talk shortcut",
        description: "Set your push-to-talk or toggle key.",
        linked_tool: "tool:person-profile",
    },
];

pub fn slugify(value: &str, max_len: usize) -> String {
    let lower = value.trim().to_ascii_lowercase();
    let mut out = String::with_capacity(lower.len());
    let mut prev_dash = false;
    for ch in lower.chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_matches('-');
    let clipped: String = trimmed.chars().take(max_len).collect();
    if clipped.is_empty() {
        "person".to_string()
    } else {
        clipped
    }
}

pub fn check_forbidden_keys(val: &Value, label: &str) -> Result<(), String> {
    match val {
        Value::Array(arr) => {
            for (i, item) in arr.iter().enumerate() {
                check_forbidden_keys(item, &format!("{label}[{i}]"))?;
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                if FORBIDDEN_KEYS.contains(&k.as_str()) {
                    return Err(format!("Forbidden key \"{k}\" refused in {label}"));
                }
                check_forbidden_keys(v, &format!("{label}.{k}"))?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn title_case_slug(slug: &str) -> String {
    slug.split('-')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                None => String::new(),
            }
        })
        .collect::<Vec<String>>()
        .join(" ")
}

pub fn create_profile(req: &Map<String, Value>) -> Result<Value, String> {
    let name = req
        .get("display_name")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if name.is_empty() {
        return Err("display_name is required".to_string());
    }
    let actor_kind = req
        .get("actor_kind")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("human")
        .to_string();
    let actor_id = req
        .get("actor_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| format!("{actor_kind}:{}", slugify(&name, 48)));

    let now = now_iso_utc();
    let talk_shortcut_opt = req
        .get("talk_shortcut")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty());

    let mut completed = Map::new();
    if let Some(ts) = talk_shortcut_opt {
        completed.insert(
            "talk_shortcut".to_string(),
            json!({
                "completed_at": now,
                "revision": 1,
                "re_calibratable": true,
                "summary": format!("{ts} (hold_or_tap)"),
            }),
        );
    }

    let preferred_tts_engine = req
        .get("preferred_tts_engine")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("caramel-2");
    let tts_tone = req
        .get("tts_tone")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("warm");

    Ok(json!({
        "schema_version": "1.0.0",
        "actor_id": actor_id,
        "display_name": name,
        "actor_kind": actor_kind,
        "talk_shortcut": talk_shortcut_opt.unwrap_or("⌃⌥"),
        "talk_shortcut_mode": "hold_or_tap",
        "voice_signature": {
            "calibrated": false,
            "harmonic_bands": [],
            "fundamental_hz": Value::Null,
            "preferred_tts_engine": preferred_tts_engine,
            "tts_tone": tts_tone,
            "tts_config": {
                "id": "caramel-2",
                "label": "Caramel 2 (Local MLX 1.1B)",
                "license": "Apache-2.0",
                "ttfa_seconds": 0.2,
                "local_only": true,
            }
        },
        "silent_speech_model_ref": {
            "tool_id": "tool:read-silently-mouthed-words-from-headphone-motion",
            "calibrated": false,
            "model_ref": Value::Null,
            "trained_words": [],
            "confidence_threshold": 0.8,
        },
        "face_gaze_calibration": {
            "calibrated": false,
            "affine_matrix": Value::Null,
            "accuracy_receipt": Value::Null,
        },
        "gesture_bindings": default_gesture_bindings(),
        "completed_calibrations": completed,
        "created_at": now,
        "updated_at": now,
    }))
}

pub fn update_calibration(
    profile: &Map<String, Value>,
    kind: &str,
    data: &Value,
) -> Result<Value, String> {
    check_forbidden_keys(data, &format!("calibration.{kind}"))?;
    let empty_map = Map::new();
    let data_map = data.as_object().unwrap_or(&empty_map);

    let mut nxt = profile.clone();
    let now = now_iso_utc();
    let mut completed = nxt
        .get("completed_calibrations")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let prev_rev = completed
        .get(kind)
        .and_then(|v| v.as_object())
        .and_then(|o| o.get("revision"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let rev = prev_rev + 1;

    let summary: String;
    match kind {
        "voice_signature" => {
            let mut vs = nxt
                .get("voice_signature")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            if let Some(bands) = data_map.get("harmonic_bands").and_then(|v| v.as_array()) {
                if !bands.is_empty() {
                    vs.insert("harmonic_bands".to_string(), Value::Array(bands.clone()));
                }
            }
            if let Some(hz) = data_map.get("fundamental_hz") {
                if !hz.is_null() {
                    vs.insert("fundamental_hz".to_string(), hz.clone());
                }
            }
            if let Some(eng) = data_map.get("preferred_tts_engine").and_then(|v| v.as_str()) {
                if !eng.is_empty() {
                    vs.insert(
                        "preferred_tts_engine".to_string(),
                        Value::String(eng.to_string()),
                    );
                }
            }
            if let Some(tone) = data_map.get("tts_tone").and_then(|v| v.as_str()) {
                if !tone.is_empty() {
                    vs.insert("tts_tone".to_string(), Value::String(tone.to_string()));
                }
            }
            vs.insert("calibrated".to_string(), Value::Bool(true));
            nxt.insert("voice_signature".to_string(), Value::Object(vs));
            summary = data_map
                .get("summary")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Voice signature calibrated")
                .to_string();
        }
        "silent_speech" => {
            let mut ss = nxt
                .get("silent_speech_model_ref")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            for k in ["model_ref", "trained_words", "confidence_threshold"] {
                if let Some(v) = data_map.get(k) {
                    ss.insert(k.to_string(), v.clone());
                }
            }
            ss.insert("calibrated".to_string(), Value::Bool(true));
            let words_len = ss
                .get("trained_words")
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            nxt.insert("silent_speech_model_ref".to_string(), Value::Object(ss));
            summary = if words_len > 0 {
                format!("{words_len} silent words")
            } else {
                "Headphone motion calibrated".to_string()
            };
        }
        "face_gaze" => {
            let mut fg = nxt
                .get("face_gaze_calibration")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            if let Some(matrix) = data_map.get("affine_matrix") {
                if !matrix.is_null() {
                    let valid = matrix
                        .as_array()
                        .map(|rows| {
                            (rows.len() == 2 || rows.len() == 3)
                                && rows.iter().all(|r| {
                                    r.as_array().map(|c| c.len() == 3).unwrap_or(false)
                                })
                        })
                        .unwrap_or(false);
                    if !valid {
                        return Err(
                            "face_gaze affine_matrix must be a 2x3 or 3x3 numeric matrix"
                                .to_string(),
                        );
                    }
                }
            }
            for (k, v) in data_map {
                fg.insert(k.clone(), v.clone());
            }
            fg.insert("calibrated".to_string(), Value::Bool(true));
            nxt.insert("face_gaze_calibration".to_string(), Value::Object(fg));
            summary = data_map
                .get("summary")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Face & gaze calibrated")
                .to_string();
        }
        "hand_gestures" => {
            let mut gestures = nxt
                .get("gesture_bindings")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            if let Some(gb) = data_map.get("gesture_bindings").and_then(|v| v.as_object()) {
                for (gid, spec) in gb {
                    check_forbidden_keys(spec, &format!("gesture.{gid}"))?;
                    let mut merged = Map::new();
                    merged.insert("gesture_id".to_string(), Value::String(gid.clone()));
                    if let Some(spec_obj) = spec.as_object() {
                        for (sk, sv) in spec_obj {
                            merged.insert(sk.clone(), sv.clone());
                        }
                    }
                    gestures.insert(gid.clone(), Value::Object(merged));
                }
            }
            let enabled_count = gestures
                .values()
                .filter(|g| {
                    g.as_object()
                        .map(|o| o.get("enabled") != Some(&Value::Bool(false)))
                        .unwrap_or(false)
                })
                .count();
            nxt.insert("gesture_bindings".to_string(), Value::Object(gestures));
            summary = format!("{enabled_count} active gestures");
        }
        "talk_shortcut" => {
            let shortcut = data_map
                .get("shortcut")
                .or_else(|| data_map.get("talk_shortcut"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if shortcut.is_empty() {
                return Err("talk_shortcut requires a non-empty shortcut string".to_string());
            }
            let mode = data_map
                .get("mode")
                .or_else(|| data_map.get("talk_shortcut_mode"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("hold_or_tap")
                .to_string();
            nxt.insert("talk_shortcut".to_string(), Value::String(shortcut.clone()));
            nxt.insert("talk_shortcut_mode".to_string(), Value::String(mode.clone()));
            summary = format!("{shortcut} ({mode})");
        }
        other => return Err(format!("unknown calibration kind: {other}")),
    }

    completed.insert(
        kind.to_string(),
        json!({
            "completed_at": now,
            "revision": rev,
            "re_calibratable": true,
            "summary": summary,
        }),
    );
    nxt.insert("completed_calibrations".to_string(), Value::Object(completed));
    nxt.insert("updated_at".to_string(), Value::String(now));
    Ok(Value::Object(nxt))
}

pub fn set_custom_gesture(
    profile: &Map<String, Value>,
    gesture_id: &str,
    action_spec: &Value,
) -> Result<Value, String> {
    check_forbidden_keys(action_spec, &format!("gesture.{gesture_id}"))?;
    let clean_id = slugify(gesture_id, 64);
    if clean_id.is_empty() {
        return Err("gestureId must be a non-empty slug".to_string());
    }
    let empty_map = Map::new();
    let spec = action_spec.as_object().unwrap_or(&empty_map);

    let mut nxt = profile.clone();
    let mut gestures = nxt
        .get("gesture_bindings")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    let label = spec
        .get("label")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| title_case_slug(&clean_id));
    let action = spec
        .get("action")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("noop")
        .to_string();
    let trigger_modality = spec
        .get("trigger_modality")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("hand_gesture")
        .to_string();
    let enabled = spec
        .get("enabled")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let params = spec
        .get("params")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    gestures.insert(
        clean_id.clone(),
        json!({
            "gesture_id": clean_id,
            "label": label,
            "action": action,
            "trigger_modality": trigger_modality,
            "enabled": enabled,
            "custom": true,
            "params": params,
        }),
    );
    nxt.insert("gesture_bindings".to_string(), Value::Object(gestures));
    nxt.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    Ok(Value::Object(nxt))
}

pub fn list_returnable_setups(profile: &Map<String, Value>) -> Value {
    let completed_map = profile
        .get("completed_calibrations")
        .and_then(|v| v.as_object());

    let mut setups: Vec<Value> = Vec::with_capacity(RETURNABLE_SETUP_DEFS.len());
    let mut completed_count: usize = 0;

    for def in RETURNABLE_SETUP_DEFS {
        let entry = completed_map
            .and_then(|m| m.get(def.kind))
            .and_then(|v| v.as_object());
        let done = entry
            .and_then(|e| e.get("completed_at"))
            .and_then(|v| v.as_str())
            .map(|s| !s.is_empty())
            .unwrap_or(false);
        if done {
            completed_count += 1;
        }
        let revision = if done {
            entry
                .and_then(|e| e.get("revision"))
                .and_then(|v| v.as_i64())
                .unwrap_or(0)
        } else {
            0
        };
        let completed_at = if done {
            entry
                .and_then(|e| e.get("completed_at"))
                .cloned()
                .unwrap_or(Value::Null)
        } else {
            Value::Null
        };
        let summary = if done {
            entry
                .and_then(|e| e.get("summary"))
                .cloned()
                .unwrap_or(Value::Null)
        } else {
            Value::Null
        };

        setups.push(json!({
            "id": def.id,
            "kind": def.kind,
            "label": def.label,
            "description": def.description,
            "linked_tool": def.linked_tool,
            "status": if done { "complete" } else { "needs_calibration" },
            "completed": done,
            "re_calibratable": true,
            "revision": revision,
            "completed_at": completed_at,
            "summary": summary,
        }));
    }

    let total_count = setups.len();
    let progress_ratio = if total_count > 0 {
        ((completed_count as f64 / total_count as f64) * 10000.0).round() / 10000.0
    } else {
        1.0
    };

    json!({
        "actor_id": profile.get("actor_id").cloned().unwrap_or(Value::Null),
        "display_name": profile.get("display_name").cloned().unwrap_or(Value::Null),
        "actor_kind": profile.get("actor_kind").and_then(|v| v.as_str()).unwrap_or("human"),
        "completed_count": completed_count,
        "total_count": total_count,
        "progress_ratio": progress_ratio,
        "all_complete": completed_count == total_count,
        "setups": setups,
    })
}

// ------------------------------------------------------------------ Atomic JSON File Persistence

pub fn load_profiles_file(path: &Path) -> Result<Value, String> {
    if !path.exists() {
        return Ok(json!({
            "ok": true,
            "profiles": {},
            "active_profile_id": Value::Null,
            "voice_gate_enabled": Value::Null,
        }));
    }
    let raw_str = fs::read_to_string(path).map_err(|e| format!("read profiles error: {e}"))?;
    let raw: Value =
        serde_json::from_str(&raw_str).map_err(|e| format!("invalid profiles json: {e}"))?;
    let Some(obj) = raw.as_object() else {
        return Ok(json!({
            "ok": true,
            "profiles": {},
            "active_profile_id": Value::Null,
            "voice_gate_enabled": Value::Null,
        }));
    };

    let mut clean_profiles = Map::new();
    if let Some(p_obj) = obj.get("profiles").and_then(|v| v.as_object()) {
        for (k, v) in p_obj {
            if v.is_object() {
                clean_profiles.insert(k.clone(), v.clone());
            }
        }
    }
    let active = obj
        .get("active_profile_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(|s| Value::String(s.to_string()))
        .unwrap_or(Value::Null);
    let voice_gate = match obj.get("voice_gate_enabled") {
        Some(Value::Bool(b)) => Value::Bool(*b),
        _ => Value::Null,
    };

    Ok(json!({
        "ok": true,
        "profiles": clean_profiles,
        "active_profile_id": active,
        "voice_gate_enabled": voice_gate,
    }))
}

pub fn save_profiles_file(
    path: &Path,
    profiles: &Value,
    active_profile_id: Option<&str>,
    voice_gate_enabled: Option<bool>,
) -> Result<Value, String> {
    let mut payload = Map::new();
    payload.insert("profiles".to_string(), profiles.clone());
    payload.insert(
        "active_profile_id".to_string(),
        active_profile_id
            .map(|s| Value::String(s.to_string()))
            .unwrap_or(Value::Null),
    );
    if let Some(vge) = voice_gate_enabled {
        payload.insert("voice_gate_enabled".to_string(), Value::Bool(vge));
    }
    let rendered = serde_json::to_string_pretty(&Value::Object(payload))
        .map_err(|e| format!("serialize profiles error: {e}"))?;
    atomic_write_text(path, &rendered, 0o600)?;
    Ok(json!({ "ok": true }))
}

pub fn load_dynamic_tours_file(path: &Path) -> Result<Value, String> {
    if !path.exists() {
        return Ok(json!({ "ok": true, "tours": {} }));
    }
    let raw_str = fs::read_to_string(path).map_err(|e| format!("read dynamic tours error: {e}"))?;
    let raw: Value =
        serde_json::from_str(&raw_str).map_err(|e| format!("invalid dynamic tours json: {e}"))?;
    let mut clean_tours = Map::new();
    if let Some(t_obj) = raw
        .as_object()
        .and_then(|o| o.get("tours"))
        .and_then(|v| v.as_object())
    {
        for (k, v) in t_obj {
            if v.is_object() {
                clean_tours.insert(k.clone(), v.clone());
            }
        }
    }
    Ok(json!({ "ok": true, "tours": clean_tours }))
}

pub fn save_dynamic_tours_file(path: &Path, tours: &Value) -> Result<Value, String> {
    let rendered = serde_json::to_string_pretty(&json!({ "tours": tours }))
        .map_err(|e| format!("serialize dynamic tours error: {e}"))?;
    atomic_write_text(path, &rendered, 0o600)?;
    Ok(json!({ "ok": true }))
}

// ------------------------------------------------------------------ JSON Dispatch Entry

pub fn dispatch_profile_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "profile_slugify" => {
            let value = req.get("value").and_then(|v| v.as_str()).unwrap_or("");
            let max_len = req.get("max_len").and_then(|v| v.as_u64()).unwrap_or(48) as usize;
            Some(json!({ "ok": true, "slug": slugify(value, max_len) }))
        }
        "profile_now_iso" => Some(json!({ "ok": true, "iso": now_iso_utc() })),
        "profile_check_forbidden_keys" => {
            let obj = req.get("obj").unwrap_or(&Value::Null);
            let label = req.get("label").and_then(|v| v.as_str()).unwrap_or("input");
            match check_forbidden_keys(obj, label) {
                Ok(()) => Some(json!({ "ok": true })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_create_fallback" => {
            let Some(inner) = req.get("req").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "req object is required" }));
            };
            match create_profile(inner) {
                Ok(profile) => Some(json!({ "ok": true, "profile": profile })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_update_calibration_fallback" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let data = req.get("data").unwrap_or(&Value::Null);
            match update_calibration(profile, kind, data) {
                Ok(updated) => Some(json!({ "ok": true, "profile": updated })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_set_gesture_fallback" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let gesture_id = req.get("gesture_id").and_then(|v| v.as_str()).unwrap_or("");
            let action_spec = req.get("action_spec").unwrap_or(&Value::Null);
            match set_custom_gesture(profile, gesture_id, action_spec) {
                Ok(updated) => Some(json!({ "ok": true, "profile": updated })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_list_setups_fallback" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            Some(json!({ "ok": true, "setups": list_returnable_setups(profile) }))
        }
        "profile_load_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match load_profiles_file(Path::new(path)) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_save_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            let profiles = req.get("profiles").cloned().unwrap_or_else(|| json!({}));
            let active = req.get("active_profile_id").and_then(|v| v.as_str());
            let voice_gate = req.get("voice_gate_enabled").and_then(|v| v.as_bool());
            match save_profiles_file(Path::new(path), &profiles, active, voice_gate) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "dynamic_tours_load_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match load_dynamic_tours_file(Path::new(path)) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "dynamic_tours_save_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            let tours = req.get("tours").cloned().unwrap_or_else(|| json!({}));
            match save_dynamic_tours_file(Path::new(path), &tours) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_summarize" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let voice_prints = req.get("voice_prints").and_then(|v| v.as_object());
            let face_prints = req.get("face_prints").and_then(|v| v.as_object());
            let active_profile_id = req.get("active_profile_id").and_then(|v| v.as_str());
            let voice_gate_enabled = req
                .get("voice_gate_enabled")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            Some(json!({
                "ok": true,
                "summary": summarize_profile(
                    profile,
                    voice_prints,
                    face_prints,
                    active_profile_id,
                    voice_gate_enabled,
                ),
            }))
        }
        "profile_create" => {
            let Some(inner) = req.get("req").and_then(|v| v.as_object()).or_else(|| req.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile input must be an object" }));
            };
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            match create_profile_canonical(inner, rdd) {
                Ok(profile) => Some(json!({ "ok": true, "profile": profile })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_update_calibration" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let data = req.get("data").unwrap_or(&Value::Null);
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            match update_calibration_canonical(profile, kind, data, rdd) {
                Ok(updated) => Some(json!({ "ok": true, "profile": updated })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_set_gesture" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let gesture_id = req.get("gesture_id").and_then(|v| v.as_str()).unwrap_or("");
            let action_spec = req.get("action_spec").unwrap_or(&Value::Null);
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            match set_custom_gesture_canonical(profile, gesture_id, action_spec, rdd) {
                Ok(updated) => Some(json!({ "ok": true, "profile": updated })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_list_setups" => {
            let Some(profile) = req.get("profile").and_then(|v| v.as_object()) else {
                return Some(json!({ "ok": false, "error": "profile object is required" }));
            };
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            match list_returnable_setups_canonical(profile, rdd) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "profile_validate" => {
            let profile = req.get("profile").unwrap_or(&Value::Null);
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            Some(json!({ "ok": true, "result": validate_profile_canonical(profile, rdd) }))
        }
        "profile_tts_config" => {
            let engine_id = req.get("engine_id").and_then(|v| v.as_str()).unwrap_or("caramel-2");
            let rdd = req.get("read_data_dir").and_then(|v| v.as_str());
            match get_tts_engine_config(engine_id, rdd) {
                Ok(engine) => Some(json!({ "ok": true, "engine": engine })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

pub fn profile_slug(profile: &Map<String, Value>) -> String {
    let actor_id = profile
        .get("actor_id")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if let Some((_, rhs)) = actor_id.split_once(':') {
        return rhs.trim().to_lowercase();
    }
    let name = profile
        .get("display_name")
        .and_then(|v| v.as_str())
        .unwrap_or("person");
    slugify(name, 48)
}

fn round4(v: f64) -> f64 {
    (v * 10000.0).round() / 10000.0
}

pub fn samples_to_bands(samples: Option<&Value>, count: usize) -> Vec<f64> {
    let Some(arr) = samples.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    if arr.is_empty() || count == 0 {
        return Vec::new();
    }
    let valid: Vec<Vec<f64>> = arr
        .iter()
        .filter_map(|row| {
            let r = row.as_array()?;
            if r.is_empty() {
                return None;
            }
            let nums: Vec<f64> = r.iter().filter_map(|x| x.as_f64()).collect();
            if nums.len() == r.len() {
                Some(nums)
            } else {
                None
            }
        })
        .collect();
    if valid.is_empty() {
        return Vec::new();
    }
    let dim = valid.iter().map(|r| r.len()).min().unwrap_or(0);
    if dim == 0 {
        return Vec::new();
    }
    let n = valid.len() as f64;
    let mut mean = vec![0.0f64; dim];
    for row in &valid {
        for (i, v) in row.iter().take(dim).enumerate() {
            mean[i] += *v;
        }
    }
    for v in &mut mean {
        *v /= n;
    }
    let mut buckets = Vec::with_capacity(count);
    for b in 0..count {
        let lo = (b * dim) / count;
        let hi = (lo + 1).max(((b + 1) * dim) / count).min(dim);
        let span = hi.saturating_sub(lo).max(1);
        let energy: f64 = mean[lo..hi].iter().map(|v| v.abs()).sum::<f64>() / (span as f64);
        buckets.push(energy);
    }
    let peak = buckets.iter().copied().fold(0.0f64, f64::max);
    if peak <= 1e-9 {
        return Vec::new();
    }
    buckets
        .into_iter()
        .map(|val| round4((0.22 + 0.78 * (val / peak)).clamp(0.0, 1.0)))
        .collect()
}

pub fn summarize_profile(
    profile: &Map<String, Value>,
    voice_prints: Option<&Map<String, Value>>,
    face_prints: Option<&Map<String, Value>>,
    active_profile_id: Option<&str>,
    voice_gate_enabled: bool,
) -> Value {
    let pid = profile
        .get("actor_id")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let name = profile
        .get("display_name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| if !pid.is_empty() { Some(pid) } else { None })
        .unwrap_or("Profile");
    let slug = profile_slug(profile);
    let name_slug = slugify(name, 48);

    let v_rec = voice_prints
        .and_then(|vp| vp.get(&slug).or_else(|| vp.get(&name_slug)))
        .and_then(|v| v.as_object());
    let f_rec = face_prints
        .and_then(|fp| fp.get(&slug).or_else(|| fp.get(&name_slug)))
        .and_then(|v| v.as_object());

    let voice_samples = v_rec
        .and_then(|r| r.get("samples"))
        .and_then(|v| v.as_array())
        .map(|a| a.len())
        .unwrap_or(0);
    let face_samples = f_rec
        .and_then(|r| r.get("samples"))
        .and_then(|v| v.as_array())
        .map(|a| a.len())
        .unwrap_or(0);

    let completed = profile
        .get("completed_calibrations")
        .and_then(|v| v.as_object());

    let voice_cal = completed
        .and_then(|c| c.get("voice_signature"))
        .and_then(|v| v.as_object());
    let has_completed_at = |cal: Option<&Map<String, Value>>| -> bool {
        cal.and_then(|c| c.get("completed_at"))
            .map(|v| match v {
                Value::String(s) => !s.is_empty(),
                Value::Bool(b) => *b,
                Value::Null => false,
                _ => true,
            })
            .unwrap_or(false)
    };
    let voice_done = voice_samples > 0 || has_completed_at(voice_cal);
    let voice_summary = if voice_done { "Ready" } else { "Not set up" };

    let face_cal = completed
        .and_then(|c| c.get("face_gaze"))
        .and_then(|v| v.as_object());
    let face_done = face_samples > 0 || has_completed_at(face_cal);
    let face_summary = if face_done { "Ready" } else { "Not set up" };

    let silent_cal = completed
        .and_then(|c| c.get("silent_speech"))
        .and_then(|v| v.as_object());
    let silent_done = has_completed_at(silent_cal);
    let silent_summary = if silent_done { "Ready" } else { "Not set up" };

    let mut gestures_list: Vec<Value> = Vec::new();
    let mut enabled_gestures = 0usize;
    if let Some(gmap) = profile.get("gesture_bindings").and_then(|v| v.as_object()) {
        for (gid, gval) in gmap {
            let Some(g) = gval.as_object() else {
                continue;
            };
            let enabled = g.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
            if enabled {
                enabled_gestures += 1;
            }
            gestures_list.push(json!({
                "id": g.get("gesture_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(gid),
                "label": g.get("label").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(gid),
                "action": g.get("action").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("noop"),
                "trigger_modality": g.get("trigger_modality").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("hand_gesture"),
                "enabled": enabled,
                "custom": g.get("custom").and_then(|v| v.as_bool()).unwrap_or(false),
            }));
        }
    }
    let gest_cal = completed
        .and_then(|c| c.get("hand_gestures"))
        .and_then(|v| v.as_object());
    let gest_done = enabled_gestures > 0 || has_completed_at(gest_cal);
    let gest_summary = if gest_done { "Ready" } else { "Not set up" };

    let raw_harmonics = voice_cal
        .and_then(|c| c.get("harmonic_bands"))
        .and_then(|v| v.as_array());
    let voice_sig_bands: Vec<f64> = if let Some(harm) = raw_harmonics {
        let nums: Vec<f64> = harm.iter().filter_map(|v| v.as_f64()).collect();
        if nums.iter().any(|v| v.abs() > 1e-6) {
            nums.into_iter()
                .map(|v| round4(((v + 6.0) / 12.0).clamp(0.0, 1.0)))
                .collect()
        } else if let Some(vr) = v_rec {
            samples_to_bands(vr.get("samples"), 12)
        } else {
            Vec::new()
        }
    } else if let Some(vr) = v_rec {
        samples_to_bands(vr.get("samples"), 12)
    } else {
        Vec::new()
    };

    let face_sig_vector = f_rec
        .map(|fr| samples_to_bands(fr.get("samples"), 12))
        .unwrap_or_default();

    let silent_cues: Vec<String> = silent_cal
        .and_then(|c| c.get("trained_words"))
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| match v {
                    Value::String(s) if !s.trim().is_empty() => Some(s.clone()),
                    Value::Null => None,
                    other => {
                        let s = other.to_string();
                        if !s.trim().is_empty() {
                            Some(s)
                        } else {
                            None
                        }
                    }
                })
                .collect()
        })
        .unwrap_or_default();

    let actor_kind = profile
        .get("actor_kind")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("human");

    json!({
        "id": pid,
        "actor_id": pid,
        "name": name,
        "display_name": name,
        "actor_kind": actor_kind,
        "active": active_profile_id == Some(pid),
        "voice_samples_count": voice_samples,
        "face_samples_count": face_samples,
        "voice_gate_enabled": voice_gate_enabled,
        "signature": {
            "voice_bands": voice_sig_bands,
            "face_vector": face_sig_vector,
            "silent_speech_cues": silent_cues,
        },
        "setups": {
            "voice_signature": {
                "status": if voice_done { "complete" } else { "needs_calibration" },
                "completed": voice_done,
                "summary": voice_summary,
                "samples_count": voice_samples,
            },
            "face_recognition": {
                "status": if face_done { "complete" } else { "needs_calibration" },
                "completed": face_done,
                "summary": face_summary,
                "samples_count": face_samples,
            },
            "silent_speech": {
                "status": if silent_done { "complete" } else { "needs_calibration" },
                "completed": silent_done,
                "summary": silent_summary,
            },
            "custom_gestures": {
                "status": if gest_done { "complete" } else { "needs_calibration" },
                "completed": gest_done,
                "summary": gest_summary,
                "count": enabled_gestures,
            },
        },
        "gestures": gestures_list,
        "profile": Value::Object(profile.clone()),
    })
}

// ------------------------------------------------------------------ Canonical Schema-Driven Engine (V80-4, zero Node spawns)

fn default_profile_schema_json() -> Value {
    json!({
        "schema_version": "1.0.0",
        "calibration_kinds": ["voice_signature", "silent_speech", "face_gaze", "hand_gestures", "talk_shortcut"],
        "default_talk_shortcut": "⌥Space",
        "talk_shortcut_modes": ["push_to_talk", "toggle", "hold_or_tap"],
        "silent_speech_tool_id": "tool:read-silently-mouthed-words-from-headphone-motion",
        "default_tts_engine": "caramel-2",
        "tts_engines": {
            "caramel-2": {
                "id": "caramel-2",
                "label": "Caramel 2 (Local MLX 1.1B)",
                "license": "Apache-2.0",
                "runtime": "mlx",
                "model_size": "1.1B",
                "sample_rate_hz": 48000,
                "tones": ["neutral", "warm", "crisp", "calm", "energetic", "whisper"],
                "pause_syntax": "<p:ms>",
                "ttfa_seconds": 0.2,
                "local_only": true,
                "default_tone": "warm"
            },
            "kokoro-local": {
                "id": "kokoro-local",
                "label": "Kokoro Local",
                "license": "Apache-2.0",
                "runtime": "onnx-or-mlx",
                "model_size": "82M",
                "sample_rate_hz": 24000,
                "tones": ["neutral"],
                "pause_syntax": Value::Null,
                "ttfa_seconds": 0.15,
                "local_only": true,
                "default_tone": "neutral"
            },
            "macos-say": {
                "id": "macos-say",
                "label": "macOS Built-in Voice",
                "license": "platform",
                "runtime": "avspeech",
                "model_size": "system",
                "sample_rate_hz": 22050,
                "tones": ["neutral"],
                "pause_syntax": Value::Null,
                "ttfa_seconds": 0.1,
                "local_only": true,
                "default_tone": "neutral"
            }
        },
        "default_harmonic_band_centers_hz": [125, 250, 500, 1000, 2000, 4000, 8000],
        "default_gesture_bindings": default_gesture_bindings(),
        "returnable_setups": [
            {
                "id": "setup:voice-signature",
                "kind": "voice_signature",
                "label": "Voice signature & local TTS",
                "description": "Measure Nuraphone-style harmonic bands and pick your local voice engine (default: Apache-2.0 caramel-2 at 0.2s TTFA).",
                "linked_tool": "tool:person-profile",
                "re_calibratable": true
            },
            {
                "id": "setup:silent-speech",
                "kind": "silent_speech",
                "label": "Silent speech (AirPods head motion)",
                "description": "Train and link your silently mouthed words model via canonical read-silently-mouthed-words-from-headphone-motion.",
                "linked_tool": "tool:read-silently-mouthed-words-from-headphone-motion",
                "re_calibratable": true
            },
            {
                "id": "setup:face-gaze",
                "kind": "face_gaze",
                "label": "Face & gaze calibration",
                "description": "Fit your screen-space affine gaze matrix with a verified accuracy receipt.",
                "linked_tool": "tool:person-profile",
                "re_calibratable": true
            },
            {
                "id": "setup:hand-gestures",
                "kind": "hand_gestures",
                "label": "Hand gesture bindings",
                "description": "Verify preconfigured gestures and customize bindings for your profile.",
                "linked_tool": "tool:person-profile",
                "re_calibratable": true
            },
            {
                "id": "setup:talk-shortcut",
                "kind": "talk_shortcut",
                "label": "Talk shortcut",
                "description": "Set your push-to-talk or toggle key (e.g. ⌥X, Fn, ⌥Space).",
                "linked_tool": "tool:person-profile",
                "re_calibratable": true
            }
        ],
        "forbidden_keys": ["__proto__", "constructor", "prototype", "exec", "shell", "eval"]
    })
}

fn json_file_cache() -> &'static Mutex<HashMap<String, (u128, Value)>> {
    static CACHE: OnceLock<Mutex<HashMap<String, (u128, Value)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn load_cached_json(path: &Path) -> Option<Value> {
    let meta = fs::metadata(path).ok()?;
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let key = path.to_string_lossy().to_string();
    if let Ok(guard) = json_file_cache().lock() {
        if let Some((m, v)) = guard.get(&key) {
            if *m == mtime_ns {
                return Some(v.clone());
            }
        }
    }
    let raw = fs::read_to_string(path).ok()?;
    let parsed: Value = serde_json::from_str(&raw).ok()?;
    if let Ok(mut guard) = json_file_cache().lock() {
        guard.insert(key, (mtime_ns, parsed.clone()));
    }
    Some(parsed)
}

fn load_profile_schema(read_data_dir: Option<&str>) -> Value {
    if let Some(dir) = read_data_dir.filter(|s| !s.trim().is_empty()) {
        if let Some(v) = load_cached_json(&Path::new(dir).join("profile-schema.json")) {
            return v;
        }
    }
    default_profile_schema_json()
}

fn load_starter_base(read_data_dir: Option<&str>) -> Map<String, Value> {
    if let Some(dir) = read_data_dir.filter(|s| !s.trim().is_empty()) {
        if let Some(sp) = load_cached_json(&Path::new(dir).join("starter-packs.json")) {
            let def_id = sp
                .get("default_base_id")
                .and_then(|v| v.as_str())
                .unwrap_or("base:default");
            if let Some(base) = sp
                .get("bases")
                .and_then(|v| v.get(def_id))
                .and_then(|v| v.as_object())
            {
                return base.clone();
            }
        }
    }
    Map::new()
}

fn slugify_strict(value: &str, max_len: usize) -> String {
    let lower = value.trim().to_ascii_lowercase();
    let mut out = String::with_capacity(lower.len());
    let mut prev_dash = false;
    for ch in lower.chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    out.trim_matches('-').chars().take(max_len).collect()
}

fn deep_merge_val(base: &Value, overlay: &Value) -> Value {
    if overlay.is_null() {
        return base.clone();
    }
    if let Some(ov_map) = overlay.as_object() {
        if ov_map.get("$replace").and_then(|v| v.as_bool()) == Some(true) {
            let mut replaced = ov_map.clone();
            replaced.remove("$replace");
            return Value::Object(replaced);
        }
        let Some(base_map) = base.as_object() else {
            return overlay.clone();
        };
        let mut out = base_map.clone();
        for (k, v) in ov_map {
            if k == "$replace" {
                continue;
            }
            if let Some(vm) = v.as_object() {
                if vm.get("$delete").and_then(|x| x.as_bool()) == Some(true)
                    || vm.get("$remove").and_then(|x| x.as_bool()) == Some(true)
                {
                    out.remove(k);
                    continue;
                }
            }
            let merged = if let Some(prev) = out.get(k) {
                deep_merge_val(prev, v)
            } else {
                v.clone()
            };
            out.insert(k.clone(), merged);
        }
        return Value::Object(out);
    }
    overlay.clone()
}

fn round_dp(v: f64, factor: f64) -> f64 {
    (v * factor).round() / factor
}

pub fn get_tts_engine_config(engine_id: &str, read_data_dir: Option<&str>) -> Result<Value, String> {
    let schema = load_profile_schema(read_data_dir);
    let def_id = schema
        .get("default_tts_engine")
        .and_then(|v| v.as_str())
        .unwrap_or("caramel-2");
    let clean = engine_id.trim();
    let id = if clean.is_empty() { def_id } else { clean };
    let engines = schema.get("tts_engines").and_then(|v| v.as_object());
    if let Some(cfg) = engines.and_then(|m| m.get(id)) {
        return Ok(cfg.clone());
    }
    let avail: Vec<&str> = engines
        .map(|m| m.keys().map(String::as_str).collect())
        .unwrap_or_default();
    Err(format!(
        "Unknown TTS engine \"{id}\"; available engines: {}",
        avail.join(", ")
    ))
}

fn validate_gesture_spec_canonical(
    gesture_id: &str,
    action_spec: &Value,
    mark_custom: bool,
) -> Result<Value, String> {
    let clean_id = slugify_strict(gesture_id, 64);
    if clean_id.is_empty() {
        return Err("gestureId must be a non-empty slug".to_string());
    }
    let Some(obj) = action_spec.as_object() else {
        return Err(format!("gesture \"{clean_id}\" actionSpec must be an object"));
    };
    check_forbidden_keys(action_spec, &format!("gesture({clean_id})"))?;
    let action = obj
        .get("action")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    if action.is_empty() {
        return Err(format!("gesture \"{clean_id}\" requires a non-empty action string"));
    }
    let params = match obj.get("params") {
        None => Value::Object(Map::new()),
        Some(v) if v.is_object() => v.clone(),
        Some(_) => return Err(format!("gesture \"{clean_id}\" params must be an object")),
    };
    let label = obj
        .get("label")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| clean_id.replace('-', " "));
    let trigger_modality = obj
        .get("trigger_modality")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("hand_gesture")
        .to_string();
    let enabled = obj.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let custom = if mark_custom {
        true
    } else {
        obj.get("custom").and_then(|v| v.as_bool()).unwrap_or(false)
    };
    Ok(json!({
        "gesture_id": clean_id,
        "label": label,
        "action": action,
        "trigger_modality": trigger_modality,
        "enabled": enabled,
        "custom": custom,
        "params": params,
    }))
}

pub fn validate_profile_canonical(profile: &Value, read_data_dir: Option<&str>) -> Value {
    let schema = load_profile_schema(read_data_dir);
    let mut errors: Vec<String> = Vec::new();
    let Some(obj) = profile.as_object() else {
        return json!({ "valid": false, "errors": ["profile must be an object"] });
    };
    if let Err(e) = check_forbidden_keys(profile, "profile") {
        errors.push(e);
    }
    if obj.get("display_name").and_then(|v| v.as_str()).map(str::trim).unwrap_or("").is_empty() {
        errors.push("display_name is required".to_string());
    }
    if obj.get("actor_id").and_then(|v| v.as_str()).map(str::trim).unwrap_or("").is_empty() {
        errors.push("actor_id is required".to_string());
    }
    if slugify_strict(obj.get("actor_kind").and_then(|v| v.as_str()).unwrap_or(""), 48).is_empty() {
        errors.push("actor_kind must be a non-empty slug".to_string());
    }
    if let Some(vs) = obj.get("voice_signature").and_then(|v| v.as_object()) {
        let eng = vs.get("preferred_tts_engine").and_then(|v| v.as_str()).map(str::trim).unwrap_or("");
        let known = schema
            .get("tts_engines")
            .and_then(|v| v.as_object())
            .map(|m| m.contains_key(eng))
            .unwrap_or(false);
        if eng.is_empty() || !known {
            errors.push(format!("voice_signature.preferred_tts_engine \"{eng}\" is unknown"));
        }
    } else {
        errors.push("voice_signature must be an object".to_string());
    }
    let expected_ss_tool = schema
        .get("silent_speech_tool_id")
        .and_then(|v| v.as_str())
        .unwrap_or("tool:read-silently-mouthed-words-from-headphone-motion");
    if let Some(ss) = obj.get("silent_speech_model_ref").and_then(|v| v.as_object()) {
        if ss.get("tool_id").and_then(|v| v.as_str()) != Some(expected_ss_tool) {
            errors.push(format!("silent_speech_model_ref.tool_id must be \"{expected_ss_tool}\""));
        }
    } else {
        errors.push("silent_speech_model_ref must be an object".to_string());
    }
    if !obj.get("face_gaze_calibration").map(|v| v.is_object()).unwrap_or(false) {
        errors.push("face_gaze_calibration must be an object".to_string());
    }
    if !obj.get("gesture_bindings").map(|v| v.is_object()).unwrap_or(false) {
        errors.push("gesture_bindings must be an object".to_string());
    }
    if obj.get("talk_shortcut").and_then(|v| v.as_str()).map(str::trim).unwrap_or("").is_empty() {
        errors.push("talk_shortcut must be a non-empty string".to_string());
    }
    if !obj.get("completed_calibrations").map(|v| v.is_object()).unwrap_or(false) {
        errors.push("completed_calibrations must be an object".to_string());
    }
    json!({ "valid": errors.is_empty(), "errors": errors })
}

pub fn create_profile_canonical(
    input: &Map<String, Value>,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let input_val = Value::Object(input.clone());
    check_forbidden_keys(&input_val, "createProfile")?;
    let schema = load_profile_schema(read_data_dir);
    let starter = load_starter_base(read_data_dir);

    let display_name = input
        .get("display_name")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    if display_name.is_empty() {
        return Err("display_name is required".to_string());
    }
    let actor_kind = match input.get("actor_kind") {
        None | Some(Value::Null) => "human".to_string(),
        Some(v) => slugify_strict(v.as_str().unwrap_or(""), 48),
    };
    if actor_kind.is_empty() {
        return Err("actor_kind must be a non-empty slug".to_string());
    }
    let raw_actor_id = input
        .get("actor_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let actor_slug = slugify_strict(
        if raw_actor_id.is_empty() { &display_name } else { &raw_actor_id },
        48,
    );
    if actor_slug.is_empty() {
        return Err("actor_id or display_name must produce a valid identifier".to_string());
    }
    let actor_id = if raw_actor_id.is_empty() {
        format!("{actor_kind}:{actor_slug}")
    } else {
        raw_actor_id
    };

    let tts_engine_id = input
        .get("preferred_tts_engine")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            schema
                .get("default_tts_engine")
                .and_then(|v| v.as_str())
                .unwrap_or("caramel-2")
        });
    let tts_config = get_tts_engine_config(tts_engine_id, read_data_dir)?;
    let def_tone = tts_config
        .get("default_tone")
        .and_then(|v| v.as_str())
        .unwrap_or("warm");
    let tone = input
        .get("tts_tone")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(def_tone)
        .to_string();
    let allowed_tones: Vec<&str> = tts_config
        .get("tones")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    if !allowed_tones.contains(&tone.as_str()) {
        return Err(format!(
            "invalid tone \"{tone}\" for TTS engine \"{}\"; allowed: {}",
            tts_config.get("id").and_then(|v| v.as_str()).unwrap_or(tts_engine_id),
            allowed_tones.join(", ")
        ));
    }

    let raw_talk_sc = input
        .get("talk_shortcut")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let default_talk_sc = schema
        .get("default_talk_shortcut")
        .and_then(|v| v.as_str())
        .unwrap_or("⌥Space");
    let talk_shortcut = if raw_talk_sc.is_empty() {
        default_talk_sc.to_string()
    } else {
        raw_talk_sc.clone()
    };
    let talk_mode = input
        .get("talk_shortcut_mode")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("hold_or_tap")
        .to_string();
    let allowed_modes: Vec<&str> = schema
        .get("talk_shortcut_modes")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_else(|| vec!["push_to_talk", "toggle", "hold_or_tap"]);
    if !allowed_modes.contains(&talk_mode.as_str()) {
        return Err(format!(
            "invalid talk_shortcut_mode \"{talk_mode}\"; allowed: {}",
            allowed_modes.join(", ")
        ));
    }

    let mut gesture_bindings = schema
        .get("default_gesture_bindings")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_else(|| default_gesture_bindings().as_object().cloned().unwrap_or_default());
    if let Some(in_gb) = input.get("gesture_bindings").and_then(|v| v.as_object()) {
        for (gid, spec) in in_gb {
            let mark_custom = spec.get("custom").and_then(|v| v.as_bool()).unwrap_or(true);
            let norm = validate_gesture_spec_canonical(gid, spec, mark_custom)?;
            let norm_id = norm["gesture_id"].as_str().unwrap_or(gid).to_string();
            gesture_bindings.insert(norm_id, norm);
        }
    }

    let now = now_iso_utc();
    let mut completed_calibrations = Map::new();
    if !raw_talk_sc.is_empty() {
        completed_calibrations.insert(
            "talk_shortcut".to_string(),
            json!({
                "completed_at": now,
                "revision": 1,
                "re_calibratable": true,
                "summary": format!("{talk_shortcut} ({talk_mode})"),
            }),
        );
    }

    let base_val = |k: &str, fallback: Value| starter.get(k).cloned().unwrap_or(fallback);
    let merge_obj = |k: &str, fallback: Value| -> Value {
        let base = base_val(k, fallback);
        match input.get(k) {
            Some(v) if v.is_object() => deep_merge_val(&base, v),
            _ => base,
        }
    };
    let mut identity_facet = merge_obj("identity", json!({}))
        .as_object()
        .cloned()
        .unwrap_or_default();
    identity_facet.insert("actor_id".to_string(), Value::String(actor_id.clone()));
    identity_facet.insert("display_name".to_string(), Value::String(display_name.clone()));
    identity_facet.insert("actor_kind".to_string(), Value::String(actor_kind.clone()));

    let ss_tool_id = schema
        .get("silent_speech_tool_id")
        .and_then(|v| v.as_str())
        .unwrap_or("tool:read-silently-mouthed-words-from-headphone-motion");

    let profile = json!({
        "schema_version": schema.get("schema_version").and_then(|v| v.as_str()).unwrap_or("1.0.0"),
        "display_name": display_name,
        "actor_id": actor_id,
        "actor_kind": actor_kind,
        "identity": Value::Object(identity_facet),
        "trigger_bindings": input.get("trigger_bindings").cloned().unwrap_or_else(|| base_val("trigger_bindings", json!([]))),
        "naming_and_presence": merge_obj("naming_and_presence", json!({})),
        "cold_start_dispatch": merge_obj("cold_start_dispatch", json!({})),
        "spatial_chrome": merge_obj("spatial_chrome", json!({})),
        "chimes_and_audio": merge_obj("chimes_and_audio", json!({})),
        "schedules": input.get("schedules").cloned().unwrap_or_else(|| base_val("schedules", json!([]))),
        "safety_and_privacy": merge_obj("safety_and_privacy", json!({})),
        "memory_scope": merge_obj("memory_scope", json!({})),
        "inheritance": merge_obj("inheritance", json!({ "extends": [], "overlay_order": [], "portable_format_version": "2.0.0" })),
        "voice_signature": {
            "calibrated": false,
            "harmonic_bands": [],
            "fundamental_hz": Value::Null,
            "preferred_tts_engine": tts_config.get("id").cloned().unwrap_or_else(|| Value::String(tts_engine_id.to_string())),
            "tts_tone": tone,
            "tts_config": tts_config,
        },
        "silent_speech_model_ref": {
            "calibrated": false,
            "tool_id": ss_tool_id,
            "model_ref": Value::Null,
            "trained_words": [],
            "bud_loc": "default",
            "confidence_threshold": 0.85,
            "accuracy_receipt": Value::Null,
        },
        "face_gaze_calibration": {
            "calibrated": false,
            "affine_matrix": Value::Null,
            "accuracy_receipt": Value::Null,
        },
        "gesture_bindings": Value::Object(gesture_bindings),
        "talk_shortcut": talk_shortcut,
        "talk_shortcut_mode": talk_mode,
        "completed_calibrations": Value::Object(completed_calibrations),
        "created_at": now,
        "updated_at": now,
    });

    let check = validate_profile_canonical(&profile, read_data_dir);
    if check["valid"].as_bool() != Some(true) {
        let errs: Vec<&str> = check["errors"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
            .unwrap_or_default();
        return Err(format!("Invalid profile: {}", errs.join("; ")));
    }
    Ok(profile)
}

pub fn update_calibration_canonical(
    profile: &Map<String, Value>,
    kind: &str,
    data: &Value,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let schema = load_profile_schema(read_data_dir);
    let profile_val = Value::Object(profile.clone());
    let check = validate_profile_canonical(&profile_val, read_data_dir);
    if check["valid"].as_bool() != Some(true) {
        let errs: Vec<&str> = check["errors"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
            .unwrap_or_default();
        return Err(format!("Invalid profile: {}", errs.join("; ")));
    }

    let clean_kind = kind.trim();
    let allowed_kinds: Vec<&str> = schema
        .get("calibration_kinds")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_else(|| vec!["voice_signature", "silent_speech", "face_gaze", "hand_gestures", "talk_shortcut"]);
    if !allowed_kinds.contains(&clean_kind) {
        return Err(format!(
            "Invalid calibration kind \"{clean_kind}\"; allowed: {}",
            allowed_kinds.join(", ")
        ));
    }
    let Some(data_map) = data.as_object() else {
        return Err("calibration data must be an object".to_string());
    };
    check_forbidden_keys(data, &format!("calibration({clean_kind})"))?;

    let mut nxt = profile.clone();
    let now = now_iso_utc();
    let mut completed = nxt
        .get("completed_calibrations")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let prev_rev = completed
        .get(clean_kind)
        .and_then(|v| v.get("revision"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let next_rev = prev_rev + 1;
    let summary: String;

    match clean_kind {
        "voice_signature" => {
            let Some(raw_bands) = data_map.get("harmonic_bands").and_then(|v| v.as_array()) else {
                return Err("voice_signature requires a non-empty harmonic_bands array".to_string());
            };
            if raw_bands.is_empty() {
                return Err("voice_signature requires a non-empty harmonic_bands array".to_string());
            }
            let default_centers: Vec<f64> = schema
                .get("default_harmonic_band_centers_hz")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_f64()).collect())
                .unwrap_or_else(|| vec![125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0]);
            let mut bands: Vec<Value> = Vec::with_capacity(raw_bands.len());
            for (idx, b) in raw_bands.iter().enumerate() {
                if let Some(num) = b.as_f64() {
                    if !num.is_finite() {
                        return Err(format!("harmonic_bands[{idx}] must be a finite number"));
                    }
                    let center = default_centers
                        .get(idx)
                        .copied()
                        .unwrap_or_else(|| (125.0 * 2.0f64.powi(idx as i32)).round());
                    bands.push(json!({ "hz": center, "gain_db": round_dp(num, 1000.0) }));
                } else if let Some(bm) = b.as_object() {
                    let hz = bm.get("hz").and_then(|v| v.as_f64()).unwrap_or(f64::NAN);
                    let gain = bm.get("gain_db").and_then(|v| v.as_f64()).unwrap_or(f64::NAN);
                    if !hz.is_finite() || hz <= 0.0 || hz > 48000.0 {
                        return Err(format!("harmonic_bands[{idx}].hz must be a finite frequency in (0, 48000]"));
                    }
                    if !gain.is_finite() || gain < -60.0 || gain > 60.0 {
                        return Err(format!("harmonic_bands[{idx}].gain_db must be a finite number in [-60, 60]"));
                    }
                    bands.push(json!({ "hz": round_dp(hz, 100.0), "gain_db": round_dp(gain, 1000.0) }));
                } else {
                    return Err(format!("harmonic_bands[{idx}] must be {{ hz, gain_db }} or a finite number"));
                }
            }
            let prev_vs = nxt.get("voice_signature").and_then(|v| v.as_object());
            let eng_id = data_map
                .get("preferred_tts_engine")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| prev_vs.and_then(|v| v.get("preferred_tts_engine")).and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| schema.get("default_tts_engine").and_then(|v| v.as_str()).unwrap_or("caramel-2"));
            let tts_config = get_tts_engine_config(eng_id, read_data_dir)?;
            let tone = data_map
                .get("tts_tone")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| prev_vs.and_then(|v| v.get("tts_tone")).and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| tts_config.get("default_tone").and_then(|v| v.as_str()).unwrap_or("warm"))
                .to_string();
            let allowed_tones: Vec<&str> = tts_config
                .get("tones")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
                .unwrap_or_default();
            if !allowed_tones.contains(&tone.as_str()) {
                return Err(format!(
                    "Invalid tts_tone \"{tone}\" for engine \"{}\"; allowed: {}",
                    tts_config.get("id").and_then(|v| v.as_str()).unwrap_or(eng_id),
                    allowed_tones.join(", ")
                ));
            }
            let mut fundamental_hz = prev_vs
                .and_then(|v| v.get("fundamental_hz"))
                .cloned()
                .unwrap_or(Value::Null);
            if let Some(f0_val) = data_map.get("fundamental_hz") {
                if !f0_val.is_null() {
                    let f0 = f0_val.as_f64().unwrap_or(f64::NAN);
                    if !f0.is_finite() || f0 < 40.0 || f0 > 1200.0 {
                        return Err("voice_signature.fundamental_hz must be a finite Hz value in [40, 1200]".to_string());
                    }
                    fundamental_hz = json!(round_dp(f0, 100.0));
                }
            }
            let ttfa = tts_config.get("ttfa_seconds").and_then(|v| v.as_f64()).unwrap_or(0.2);
            let tid = tts_config.get("id").and_then(|v| v.as_str()).unwrap_or(eng_id).to_string();
            let summary_tid = tid.clone();
            nxt.insert(
                "voice_signature".to_string(),
                json!({
                    "calibrated": true,
                    "harmonic_bands": bands,
                    "fundamental_hz": fundamental_hz,
                    "preferred_tts_engine": tid,
                    "tts_tone": tone,
                    "tts_config": tts_config,
                    "calibrated_at": now,
                }),
            );
            summary = format!(
                "{} harmonic bands, TTS={} ({}, {}s TTFA)",
                raw_bands.len(),
                summary_tid,
                tone,
                ttfa
            );
        }
        "silent_speech" => {
            let model_ref = data_map
                .get("model_ref")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            if model_ref.is_empty() {
                return Err("silent_speech calibration requires non-empty model_ref".to_string());
            }
            let mut trained_words: Vec<String> = Vec::new();
            let mut seen: HashSet<String> = HashSet::new();
            if let Some(arr) = data_map.get("trained_words").and_then(|v| v.as_array()) {
                for w in arr {
                    if let Some(s) = w.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        if seen.insert(s.to_string()) {
                            trained_words.push(s.to_string());
                        }
                    }
                }
            }
            let threshold = match data_map.get("confidence_threshold") {
                None => 0.85,
                Some(v) => v.as_f64().unwrap_or(f64::NAN),
            };
            if !threshold.is_finite() || threshold <= 0.0 || threshold > 1.0 {
                return Err("silent_speech confidence_threshold must be in (0, 1]".to_string());
            }
            let bud_loc = data_map
                .get("bud_loc")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("default")
                .to_string();
            if !matches!(bud_loc.as_str(), "left" | "right" | "default" | "unknown") {
                return Err(format!(
                    "silent_speech bud_loc \"{bud_loc}\" must be left, right, default, or unknown"
                ));
            }
            let receipt = data_map
                .get("accuracy_receipt")
                .filter(|v| v.is_object())
                .cloned()
                .unwrap_or(Value::Null);
            let ss_tool_id = schema
                .get("silent_speech_tool_id")
                .and_then(|v| v.as_str())
                .unwrap_or("tool:read-silently-mouthed-words-from-headphone-motion");
            summary = format!("model={model_ref} ({} words, bar={threshold})", trained_words.len());
            nxt.insert(
                "silent_speech_model_ref".to_string(),
                json!({
                    "calibrated": true,
                    "tool_id": ss_tool_id,
                    "model_ref": model_ref,
                    "trained_words": trained_words,
                    "bud_loc": bud_loc,
                    "confidence_threshold": threshold,
                    "accuracy_receipt": receipt,
                    "calibrated_at": now,
                }),
            );
        }
        "face_gaze" => {
            let calibrator_kind = data_map
                .get("calibrator_kind")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(if data_map.contains_key("weights") {
                    "ridge_poly2_headpose"
                } else {
                    "affine_9pt"
                })
                .to_string();

            let mut validated_affine: Option<Vec<Vec<f64>>> = None;
            let mut validated_ridge: Option<Value> = None;

            if let Some(rows) = data_map.get("affine_matrix").and_then(|v| v.as_array()) {
                if rows.len() != 2 && rows.len() != 3 {
                    return Err("face_gaze affine_matrix must be a 2x3 or 3x3 numeric matrix".to_string());
                }
                let mut matrix: Vec<Vec<f64>> = Vec::with_capacity(rows.len());
                for (r_idx, row) in rows.iter().enumerate() {
                    let Some(cols) = row.as_array() else {
                        return Err(format!("face_gaze affine_matrix row {r_idx} must have exactly 3 finite numbers"));
                    };
                    if cols.len() != 3 {
                        return Err(format!("face_gaze affine_matrix row {r_idx} must have exactly 3 finite numbers"));
                    }
                    let mut mrow = Vec::with_capacity(3);
                    for (c_idx, val) in cols.iter().enumerate() {
                        let n = val.as_f64().unwrap_or(f64::NAN);
                        if !n.is_finite() {
                            return Err(format!("face_gaze affine_matrix[{r_idx}][{c_idx}] must be a finite number"));
                        }
                        mrow.push(n);
                    }
                    matrix.push(mrow);
                }
                validated_affine = Some(matrix);
            } else if data_map.contains_key("weights") || calibrator_kind == "ridge_poly2_headpose" {
                // Validate JSON-only Ridge calibration arrays (columns, degree, mean, scale, weights, low, high)
                let cols = data_map
                    .get("columns")
                    .and_then(|v| v.as_array())
                    .filter(|a| a.len() >= 2 && a.len() <= 34)
                    .ok_or_else(|| "face_gaze ridge calibration requires 2..=34 feature columns".to_string())?;
                let degree = data_map
                    .get("degree")
                    .and_then(|v| v.as_i64())
                    .filter(|&d| d == 1 || d == 2)
                    .ok_or_else(|| "face_gaze ridge calibration degree must be 1 or 2".to_string())?;
                let weights = data_map
                    .get("weights")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| "face_gaze ridge calibration requires numeric weights matrix".to_string())?;
                let expected_rows = 1 + cols.len() + if degree == 2 { 3 } else { 0 };
                if weights.len() != expected_rows {
                    return Err(format!(
                        "face_gaze ridge weights must have {expected_rows} rows, got {}",
                        weights.len()
                    ));
                }
                for (r_idx, row) in weights.iter().enumerate() {
                    let pair = row
                        .as_array()
                        .filter(|p| p.len() == 2)
                        .ok_or_else(|| format!("face_gaze ridge weights[{r_idx}] must have 2 finite numbers"))?;
                    for (c_idx, val) in pair.iter().enumerate() {
                        let n = val.as_f64().unwrap_or(f64::NAN);
                        if !n.is_finite() {
                            return Err(format!("face_gaze ridge weights[{r_idx}][{c_idx}] must be a finite number"));
                        }
                    }
                }
                validated_ridge = Some(json!({
                    "columns": cols,
                    "degree": degree,
                    "mean": data_map.get("mean").cloned().unwrap_or(Value::Null),
                    "scale": data_map.get("scale").cloned().unwrap_or(Value::Null),
                    "weights": weights,
                    "low": data_map.get("low").cloned().unwrap_or(Value::Null),
                    "high": data_map.get("high").cloned().unwrap_or(Value::Null),
                }));
            } else if data_map.contains_key("affine_matrix") {
                return Err("face_gaze affine_matrix must be a 2x3 or 3x3 numeric matrix".to_string());
            } else {
                return Err("face_gaze requires affine_matrix (2x3 or 3x3) or JSON ridge_poly2_headpose weights".to_string());
            }

            let Some(receipt_val) = data_map.get("accuracy_receipt") else {
                return Err("face_gaze requires an accuracy_receipt object".to_string());
            };
            let Some(rec_obj) = receipt_val.as_object() else {
                return Err("face_gaze requires an accuracy_receipt object".to_string());
            };
            check_forbidden_keys(receipt_val, "face_gaze.accuracy_receipt")?;
            let sc = rec_obj
                .get("sample_count")
                .and_then(|v| v.as_i64())
                .filter(|&n| n >= 1)
                .ok_or_else(|| "face_gaze accuracy_receipt.sample_count must be an integer >= 1".to_string())?;
            let err_px = rec_obj.get("mean_error_px").map(|v| v.as_f64().unwrap_or(f64::NAN));
            let err_deg = rec_obj.get("mean_error_deg").map(|v| v.as_f64().unwrap_or(f64::NAN));
            if err_px.is_none() && err_deg.is_none() {
                return Err("face_gaze accuracy_receipt requires mean_error_px or mean_error_deg".to_string());
            }
            if let Some(ep) = err_px {
                if !ep.is_finite() || ep < 0.0 {
                    return Err("face_gaze accuracy_receipt.mean_error_px must be a finite number >= 0".to_string());
                }
            }
            if let Some(ed) = err_deg {
                if !ed.is_finite() || ed < 0.0 {
                    return Err("face_gaze accuracy_receipt.mean_error_deg must be a finite number >= 0".to_string());
                }
            }
            let mut rec_out = Map::new();
            rec_out.insert("sample_count".to_string(), json!(sc));
            if let Some(ep) = err_px {
                rec_out.insert("mean_error_px".to_string(), json!(ep));
            }
            if let Some(ed) = err_deg {
                rec_out.insert("mean_error_deg".to_string(), json!(ed));
            }
            if let Some(ss) = rec_obj.get("screen_size").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                rec_out.insert("screen_size".to_string(), Value::String(ss.to_string()));
            }
            let cal_at = rec_obj
                .get("calibrated_at")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| now.clone());
            rec_out.insert("calibrated_at".to_string(), Value::String(cal_at));
            let metric = if let Some(ep) = err_px {
                format!("{ep}px")
            } else {
                format!("{}deg", err_deg.unwrap_or(0.0))
            };
            let mut fg_out = Map::new();
            fg_out.insert("calibrated".to_string(), Value::Bool(true));
            fg_out.insert("calibrator_kind".to_string(), Value::String(calibrator_kind.clone()));
            if let Some(matrix) = validated_affine {
                summary = format!("{}x3 affine ({sc} samples, err={metric})", matrix.len());
                fg_out.insert("affine_matrix".to_string(), json!(matrix));
            } else if let Some(ridge) = validated_ridge {
                summary = format!("{calibrator_kind} ({sc} samples, err={metric})");
                fg_out.insert("ridge_model".to_string(), ridge);
            } else {
                summary = format!("{calibrator_kind} ({sc} samples, err={metric})");
            }
            fg_out.insert("accuracy_receipt".to_string(), Value::Object(rec_out));
            fg_out.insert("calibrated_at".to_string(), Value::String(now.clone()));
            nxt.insert("face_gaze_calibration".to_string(), Value::Object(fg_out));
        }
        "hand_gestures" => {
            let mut gestures = nxt
                .get("gesture_bindings")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            if let Some(gb) = data_map.get("gesture_bindings").and_then(|v| v.as_object()) {
                for (gid, spec) in gb {
                    let mark_custom = spec.get("custom").and_then(|v| v.as_bool()).unwrap_or(true);
                    let norm = validate_gesture_spec_canonical(gid, spec, mark_custom)?;
                    let norm_id = norm["gesture_id"].as_str().unwrap_or(gid).to_string();
                    gestures.insert(norm_id, norm);
                }
            }
            let enabled_count = gestures
                .values()
                .filter(|g| g.get("enabled") != Some(&Value::Bool(false)))
                .count();
            nxt.insert("gesture_bindings".to_string(), Value::Object(gestures));
            summary = format!("{enabled_count} active gestures");
        }
        "talk_shortcut" => {
            let shortcut = data_map
                .get("shortcut")
                .or_else(|| data_map.get("talk_shortcut"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            if shortcut.is_empty() || shortcut.chars().count() > 32 {
                return Err("talk_shortcut calibration requires a non-empty shortcut string (<= 32 chars)".to_string());
            }
            let mode = data_map
                .get("mode")
                .or_else(|| data_map.get("talk_shortcut_mode"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| nxt.get("talk_shortcut_mode").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
                .unwrap_or("hold_or_tap")
                .to_string();
            let allowed_modes: Vec<&str> = schema
                .get("talk_shortcut_modes")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
                .unwrap_or_else(|| vec!["push_to_talk", "toggle", "hold_or_tap"]);
            if !allowed_modes.contains(&mode.as_str()) {
                return Err(format!(
                    "invalid talk_shortcut mode \"{mode}\"; allowed: {}",
                    allowed_modes.join(", ")
                ));
            }
            nxt.insert("talk_shortcut".to_string(), Value::String(shortcut.clone()));
            nxt.insert("talk_shortcut_mode".to_string(), Value::String(mode.clone()));
            summary = format!("{shortcut} ({mode})");
        }
        _ => return Err(format!("Invalid calibration kind \"{clean_kind}\"")),
    }

    completed.insert(
        clean_kind.to_string(),
        json!({
            "completed_at": now,
            "revision": next_rev,
            "re_calibratable": true,
            "summary": summary,
        }),
    );
    nxt.insert("completed_calibrations".to_string(), Value::Object(completed));
    nxt.insert("updated_at".to_string(), Value::String(now));
    Ok(Value::Object(nxt))
}

pub fn set_custom_gesture_canonical(
    profile: &Map<String, Value>,
    gesture_id: &str,
    action_spec: &Value,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let profile_val = Value::Object(profile.clone());
    let check = validate_profile_canonical(&profile_val, read_data_dir);
    if check["valid"].as_bool() != Some(true) {
        let errs: Vec<&str> = check["errors"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
            .unwrap_or_default();
        return Err(format!("Invalid profile: {}", errs.join("; ")));
    }
    let clean_id = slugify_strict(gesture_id, 64);
    if clean_id.is_empty() {
        return Err("gestureId must be a non-empty slug".to_string());
    }
    let norm = validate_gesture_spec_canonical(&clean_id, action_spec, true)?;
    let mut nxt = profile.clone();
    let mut gestures = nxt
        .get("gesture_bindings")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    gestures.insert(clean_id, norm);
    nxt.insert("gesture_bindings".to_string(), Value::Object(gestures));
    nxt.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    Ok(Value::Object(nxt))
}

pub fn list_returnable_setups_canonical(
    profile: &Map<String, Value>,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let schema = load_profile_schema(read_data_dir);
    let profile_val = Value::Object(profile.clone());
    let check = validate_profile_canonical(&profile_val, read_data_dir);
    if check["valid"].as_bool() != Some(true) {
        let errs: Vec<&str> = check["errors"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
            .unwrap_or_default();
        return Err(format!("Invalid profile: {}", errs.join("; ")));
    }
    let defs = schema
        .get("returnable_setups")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let completed_map = profile.get("completed_calibrations").and_then(|v| v.as_object());
    let mut setups = Vec::with_capacity(defs.len());
    let mut completed_count = 0usize;
    for def in &defs {
        let kind = def.get("kind").and_then(|v| v.as_str()).unwrap_or("");
        let entry = completed_map.and_then(|m| m.get(kind)).and_then(|v| v.as_object());
        let done = entry
            .and_then(|e| e.get("completed_at"))
            .and_then(|v| v.as_str())
            .map(|s| !s.is_empty())
            .unwrap_or(false);
        if done {
            completed_count += 1;
        }
        setups.push(json!({
            "id": def.get("id").cloned().unwrap_or(Value::Null),
            "kind": kind,
            "label": def.get("label").cloned().unwrap_or(Value::Null),
            "description": def.get("description").cloned().unwrap_or(Value::Null),
            "linked_tool": def.get("linked_tool").cloned().unwrap_or(Value::Null),
            "status": if done { "complete" } else { "needs_calibration" },
            "completed": done,
            "re_calibratable": true,
            "revision": if done { entry.and_then(|e| e.get("revision")).and_then(|v| v.as_i64()).unwrap_or(0) } else { 0 },
            "completed_at": if done { entry.and_then(|e| e.get("completed_at")).cloned().unwrap_or(Value::Null) } else { Value::Null },
            "summary": if done { entry.and_then(|e| e.get("summary")).cloned().unwrap_or(Value::Null) } else { Value::Null },
        }));
    }
    let total_count = setups.len();
    let progress_ratio = if total_count > 0 {
        round_dp(completed_count as f64 / total_count as f64, 10000.0)
    } else {
        1.0
    };
    Ok(json!({
        "actor_id": profile.get("actor_id").cloned().unwrap_or(Value::Null),
        "display_name": profile.get("display_name").cloned().unwrap_or(Value::Null),
        "actor_kind": profile.get("actor_kind").and_then(|v| v.as_str()).unwrap_or("human"),
        "completed_count": completed_count,
        "total_count": total_count,
        "progress_ratio": progress_ratio,
        "all_complete": completed_count == total_count,
        "setups": setups,
    }))
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slugify_and_forbidden_keys_match_contract() {
        assert_eq!(slugify("Ana Ruiz", 48), "ana-ruiz");
        assert_eq!(slugify("  !!! ", 48), "person");
        assert!(check_forbidden_keys(&json!({"a": {"shell": "rm -rf"}}), "test").is_err());
        assert!(check_forbidden_keys(&json!({"a": {"action": "pause_mic"}}), "test").is_ok());
    }

    #[test]
    fn profile_lifecycle_calibrations_gestures_and_setups() {
        let req = json!({
            "display_name": "Ana Ruiz",
            "actor_kind": "human",
            "talk_shortcut": "⌥X"
        });
        let p = create_profile(req.as_object().unwrap()).unwrap();
        assert_eq!(p["actor_id"], "human:ana-ruiz");
        assert_eq!(p["talk_shortcut"], "⌥X");
        assert_eq!(p["voice_signature"]["preferred_tts_engine"], "caramel-2");

        let setups1 = list_returnable_setups(p.as_object().unwrap());
        assert_eq!(setups1["completed_count"], 1);
        assert_eq!(setups1["total_count"], 5);
        assert_eq!(setups1["all_complete"], false);

        // Bad affine matrix rejected fail-closed
        let bad = update_calibration(
            p.as_object().unwrap(),
            "face_gaze",
            &json!({"affine_matrix": [[1, 2]]}),
        );
        assert!(bad.is_err());

        // Valid calibration updates revision & setup counts
        let p2 = update_calibration(
            p.as_object().unwrap(),
            "face_gaze",
            &json!({"affine_matrix": [[1.0, 0.0, 5.0], [0.0, 1.0, -3.0]]}),
        )
        .unwrap();
        assert_eq!(p2["face_gaze_calibration"]["calibrated"], true);
        let setups2 = list_returnable_setups(p2.as_object().unwrap());
        assert_eq!(setups2["completed_count"], 2);

        // Custom gesture binding
        let p3 = set_custom_gesture(
            p2.as_object().unwrap(),
            "snap-mute",
            &json!({"label": "Snap to mute", "action": "pause_mic"}),
        )
        .unwrap();
        assert_eq!(p3["gesture_bindings"]["snap-mute"]["custom"], true);
    }

    #[test]
    fn profiles_and_dynamic_tours_atomic_roundtrip() {
        let dir = std::env::temp_dir().join(format!("xdive-profiles-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let p_path = dir.join("actor-profiles.json");
        save_profiles_file(
            &p_path,
            &json!({"human:ana": {"actor_id": "human:ana"}}),
            Some("human:ana"),
            Some(false),
        )
        .unwrap();
        let loaded = load_profiles_file(&p_path).unwrap();
        assert_eq!(loaded["active_profile_id"], "human:ana");
        assert_eq!(loaded["voice_gate_enabled"], false);
        assert!(loaded["profiles"]["human:ana"].is_object());

        let t_path = dir.join("moment-tours.json");
        save_dynamic_tours_file(&t_path, &json!({"moment:demo": {"id": "moment:demo"}})).unwrap();
        let loaded_t = load_dynamic_tours_file(&t_path).unwrap();
        assert_eq!(loaded_t["tours"]["moment:demo"]["id"], "moment:demo");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn summarize_profile_computes_bands_and_setup_statuses() {
        let profile = create_profile(
            json!({ "display_name": "Alex Mercer", "actor_id": "human:alex-mercer" })
                .as_object()
                .unwrap(),
        )
        .unwrap();
        let voice_prints = json!({
            "alex-mercer": {
                "samples": [vec![1.0; 24], vec![0.5; 24]]
            }
        });
        let face_prints = json!({
            "alex-mercer": {
                "samples": [vec![0.1; 24]]
            }
        });
        let summary = summarize_profile(
            profile.as_object().unwrap(),
            voice_prints.as_object(),
            face_prints.as_object(),
            Some("human:alex-mercer"),
            true,
        );
        assert_eq!(summary["active"], true);
        assert_eq!(summary["voice_samples_count"], 2);
        assert_eq!(summary["face_samples_count"], 1);
        assert_eq!(summary["setups"]["voice_signature"]["status"], "complete");
        assert_eq!(summary["setups"]["face_recognition"]["status"], "complete");
        assert_eq!(summary["signature"]["voice_bands"].as_array().unwrap().len(), 12);
        assert_eq!(summary["signature"]["face_vector"].as_array().unwrap().len(), 12);
    }

    #[test]
    fn face_gaze_calibration_accepts_json_ridge_poly2_headpose_without_affine_lock() {
        let profile = create_profile(
            json!({ "display_name": "Gaze Tester", "actor_id": "human:gaze-tester" })
                .as_object()
                .unwrap(),
        )
        .unwrap();
        let ridge_payload = json!({
            "calibrator_kind": "ridge_poly2_headpose",
            "columns": [0, 1, 6, 7],
            "degree": 2,
            "mean": [0.0, 0.0, 0.0, 0.0],
            "scale": [0.1, 0.1, 5.0, 5.0],
            "weights": [
                [0.5, 0.5],
                [0.2, 0.0],
                [0.0, 0.2],
                [0.01, 0.0],
                [0.0, 0.01],
                [0.001, 0.0],
                [0.0, 0.001],
                [0.0, 0.0]
            ],
            "low": [-0.5, -0.5, -35.0, -28.0],
            "high": [0.5, 0.5, 35.0, 28.0],
            "accuracy_receipt": {
                "sample_count": 12,
                "mean_error_px": 41.2,
                "mean_error_deg": 1.32,
                "screen_size": "1728x1117"
            }
        });
        let updated = update_calibration_canonical(
            profile.as_object().unwrap(),
            "face_gaze",
            &ridge_payload,
            None,
        )
        .expect("ridge_poly2_headpose calibration should pass strict validation");
        assert_eq!(updated["face_gaze_calibration"]["calibrated"], true);
        assert_eq!(
            updated["face_gaze_calibration"]["calibrator_kind"],
            "ridge_poly2_headpose"
        );
        assert!(updated["face_gaze_calibration"]["ridge_model"].is_object());
        assert!(
            updated["completed_calibrations"]["face_gaze"]["summary"]
                .as_str()
                .unwrap_or("")
                .contains("ridge_poly2_headpose")
        );
    }
}
