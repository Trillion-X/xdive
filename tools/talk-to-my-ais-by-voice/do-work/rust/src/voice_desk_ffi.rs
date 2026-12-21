//! C ABI JSON-in/JSON-out dispatchers and comprehensive tests for all Bucket 2 Lane 5
//! `talk-to-my-ais-by-voice` voice-desk modules.

use crate::barge_in_gate::{pcm16_rms, BargeInGate};
use crate::hardware_button_router::{ButtonEvent, HardwareButtonRouter};
use crate::known_click::{known_element, known_ref_press, ClickElementTable};
use crate::live_desk::{EvaluateOptions, LiveDesk};
use crate::memory_store::{format_screen_summary, MemoryStore};
use crate::realtime_visual::{
    condense_just_enough, line_directs_attention, RealtimeVisualPolicy,
};
use crate::stack_instructions::{StackInstructionsLoader, DEFAULT_MAX_FILE_BYTES};
use crate::sub1ms_classifiers::{
    extract_slop_features, extract_turn_features, SlopLinearModel,
};
use crate::talk_mode::TalkModeStateMachine;
use base64::Engine as _;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

fn global_barge_in() -> Result<&'static Mutex<BargeInGate>, String> {
    static GATE: OnceLock<Result<Mutex<BargeInGate>, String>> = OnceLock::new();
    GATE.get_or_init(|| {
        BargeInGate::new(None, None, 0.0, Some("head".to_string()), false)
            .map(Mutex::new)
            .map_err(|e| e.to_string())
    })
    .as_ref()
    .map_err(Clone::clone)
}

fn global_hw_router() -> Result<&'static Mutex<HardwareButtonRouter>, String> {
    static ROUTER: OnceLock<Result<Mutex<HardwareButtonRouter>, String>> = OnceLock::new();
    ROUTER
        .get_or_init(|| {
            HardwareButtonRouter::new(None)
                .map(Mutex::new)
                .map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(Clone::clone)
}

fn global_talk_mode() -> Result<&'static Mutex<TalkModeStateMachine>, String> {
    static SM: OnceLock<Result<Mutex<TalkModeStateMachine>, String>> = OnceLock::new();
    SM.get_or_init(|| {
        TalkModeStateMachine::new(None, None)
            .map(Mutex::new)
            .map_err(|e| e.to_string())
    })
    .as_ref()
    .map_err(Clone::clone)
}

fn global_live_desk() -> Result<&'static Mutex<LiveDesk>, String> {
    static DESK: OnceLock<Result<Mutex<LiveDesk>, String>> = OnceLock::new();
    DESK.get_or_init(|| {
        LiveDesk::new(None)
            .map(Mutex::new)
            .map_err(|e| e.to_string())
    })
    .as_ref()
    .map_err(Clone::clone)
}

pub fn handle_barge_in_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("state");
    let mutex = match global_barge_in() {
        Ok(m) => m,
        Err(e) => return json!({"ok": false, "code": "INVALID_CONFIG", "error": e}),
    };
    let mut gate = mutex.lock().unwrap_or_else(|e| e.into_inner());
    match op {
        "begin_playback" => {
            let rl = req.get("route_latency_ms").and_then(|v| v.as_f64());
            let ot = req
                .get("output_transport")
                .map(|v| v.as_str().map(String::from));
            let aec = req.get("aec_active").and_then(|v| v.as_bool());
            let epoch = gate.begin_playback(rl, ot, aec);
            json!({"ok": true, "epoch": epoch, "state": gate.state.as_str()})
        }
        "end_playback" => {
            gate.end_playback();
            json!({"ok": true, "epoch": gate.epoch, "state": gate.state.as_str()})
        }
        "accept_playback_chunk" => {
            let ce = req.get("chunk_epoch").and_then(|v| v.as_u64()).unwrap_or(0);
            json!({"ok": true, "accepted": gate.accept_playback_chunk(ce), "epoch": gate.epoch})
        }
        "feed_frame" => {
            let b64 = req.get("pcm16_base64").and_then(|v| v.as_str()).unwrap_or("");
            let pcm = base64::engine::general_purpose::STANDARD
                .decode(b64)
                .unwrap_or_default();
            let ts_ms = req.get("ts_ms").and_then(|v| v.as_f64());
            let action = gate.feed_frame(&pcm, ts_ms);
            json!({"ok": true, "state": gate.state.as_str(), "rms": pcm16_rms(&pcm), "action": action})
        }
        "state" => json!({
            "ok": true,
            "state": gate.state.as_str(),
            "epoch": gate.epoch,
            "allowed_operations": gate.state.allowed_operations(),
        }),
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown barge_in op: {other}")}),
    }
}

pub fn handle_hw_button_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("handle_event");
    let mutex = match global_hw_router() {
        Ok(m) => m,
        Err(e) => return json!({"ok": false, "code": "INVALID_CONFIG", "error": e}),
    };
    let mut router = mutex.lock().unwrap_or_else(|e| e.into_inner());
    match op {
        "rows" => json!({"ok": true, "rows": router.rows()}),
        "register_row" => match req
            .get("row")
            .cloned()
            .ok_or_else(|| "missing row".to_string())
            .and_then(|v| serde_json::from_value(v).map_err(|e| e.to_string()))
        {
            Ok(row) => match router.register_row(row) {
                Ok(()) => json!({"ok": true}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            },
            Err(e) => json!({"ok": false, "code": "INVALID_JSON", "error": e}),
        },
        "handle_event" => {
            let ev_val = req.get("event").cloned().unwrap_or(req);
            match serde_json::from_value::<ButtonEvent>(ev_val) {
                Ok(ev) => match router.handle_event(&ev) {
                    Ok(act) => json!({"ok": true, "action": act}),
                    Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
                },
                Err(e) => json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
            }
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown hardware_button op: {other}")}),
    }
}

pub fn handle_talk_mode_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("choices");
    let mutex = match global_talk_mode() {
        Ok(m) => m,
        Err(e) => return json!({"ok": false, "code": "INVALID_CONFIG", "error": e}),
    };
    let mut sm = mutex.lock().unwrap_or_else(|e| e.into_inner());
    match op {
        "choices" => json!({
            "ok": true,
            "active_mode": sm.active_mode(),
            "mic_open": sm.mic_open(),
            "menu_bar_choices": sm.menu_bar_choices(),
            "default_row": sm.read_default_row(),
        }),
        "select_mode" => {
            let mid = req.get("mode_id").and_then(|v| v.as_str()).unwrap_or("");
            let persist = req.get("persist").and_then(|v| v.as_bool()).unwrap_or(false);
            match sm.select_mode(mid, persist) {
                Ok(v) => json!({"ok": true, "result": v}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "record_default_with_quote" => {
            let mid = req.get("mode_id").and_then(|v| v.as_str()).unwrap_or("");
            let qw = req.get("quoted_words").and_then(|v| v.as_str()).unwrap_or("");
            let sr = req.get("source_ref").and_then(|v| v.as_str()).unwrap_or("");
            let persist = req.get("persist").and_then(|v| v.as_bool()).unwrap_or(false);
            match sm.record_default_with_quote(mid, qw, sr, persist) {
                Ok(row) => json!({"ok": true, "default_row": row}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "handle_event" => {
            let ev = req.get("event").and_then(|v| v.as_str()).unwrap_or("");
            match sm.handle_event(ev) {
                Ok(out) => json!({"ok": true, "outcome": out}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown talk_mode op: {other}")}),
    }
}

pub fn handle_voice_desk_utility_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("");
    match op {
        "realtime_visual_condense" => {
            let pol = match RealtimeVisualPolicy::load_default() {
                Ok(p) => p,
                Err(e) => return json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            };
            let line = req.get("line").and_then(|v| v.as_str()).unwrap_or("");
            json!({
                "ok": true,
                "cue": condense_just_enough(line, &pol),
                "directs_attention": line_directs_attention(line, &pol),
            })
        }
        "live_desk_evaluate" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let mut opts = EvaluateOptions::voice_live();
            if let Some(m) = req.get("modality").and_then(|v| v.as_str()) {
                opts.modality = m.to_string();
            }
            if let Some(s) = req.get("source").and_then(|v| v.as_str()) {
                opts.source = s.to_string();
            }
            if let Some(a) = req.get("actor").and_then(|v| v.as_str()) {
                opts.actor = a.to_string();
            }
            opts.addressed_actor = req
                .get("addressed_actor")
                .and_then(|v| v.as_str())
                .map(String::from);
            opts.known_actors = req
                .get("known_actors")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            opts.obs_live = req.get("obs_live").and_then(|v| v.as_bool()).unwrap_or(false);
            opts.camera_gaze = req
                .get("camera_gaze")
                .and_then(|v| v.as_str())
                .map(String::from);
            opts.worker_busy = req
                .get("worker_busy")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            opts.supports_steer = req
                .get("supports_steer")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if let Some(fobj) = req.get("features").and_then(|v| v.as_object()) {
                opts.features = fobj.clone();
            }
            let mutex = match global_live_desk() {
                Ok(m) => m,
                Err(e) => return json!({"ok": false, "code": "INVALID_CONFIG", "error": e}),
            };
            let mut desk = mutex.lock().unwrap_or_else(|e| e.into_inner());
            let dec = desk.evaluate(text, &opts);
            json!({"ok": true, "decision": dec})
        }
        "live_desk_status" => {
            let mutex = match global_live_desk() {
                Ok(m) => m,
                Err(e) => return json!({"ok": false, "code": "INVALID_CONFIG", "error": e}),
            };
            let mut desk = mutex.lock().unwrap_or_else(|e| e.into_inner());
            json!({"ok": true, "status": desk.status()})
        }
        "memory_recall" => {
            let data_dir = req.get("data_dir").and_then(|v| v.as_str()).unwrap_or("");
            if data_dir.is_empty() {
                return json!({"ok": false, "code": "INVALID_CONFIG", "error": "missing data_dir"});
            }
            let query = req.get("query").and_then(|v| v.as_str()).unwrap_or("");
            let since_hours = req.get("since_hours").and_then(|v| v.as_f64());
            let limit = req.get("limit").and_then(|v| v.as_u64()).unwrap_or(10) as usize;
            let include_cold = req.get("include_cold").and_then(|v| v.as_bool());
            let sources_vec: Option<Vec<String>> = req
                .get("sources")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .collect()
                });
            let mut store = MemoryStore::new(data_dir, None, None, None, false, None);
            let res = store.recall_memory(
                query,
                since_hours,
                limit,
                include_cold,
                sources_vec.as_deref(),
            );
            store.close();
            res
        }
        "format_screen_summary" => {
            let ctx = req.get("ctx").unwrap_or(&Value::Null);
            json!({"ok": true, "summary": format_screen_summary(ctx)})
        }
        "known_click" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let allow_coords = req
                .get("allow_coordinate_fallback")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let table: ClickElementTable = match req
                .get("table")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
            {
                Some(t) => t,
                None => return json!({"ok": false, "code": "INVALID_JSON", "error": "missing valid table"}),
            };
            let matched_id = known_element(text, &table);
            // NEVER fake-allow an AX press over FFI when no live OS AX backend is attached!
            match known_ref_press(text, &table, None, allow_coords, None::<fn(&str) -> bool>) {
                Ok(res) => json!({"ok": true, "known_element": matched_id, "result": res}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "sub1ms_features" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let slop_feats = extract_slop_features(text);
            let turn_feats = extract_turn_features(text);
            let mut out = json!({
                "ok": true,
                "slop_features": slop_feats.to_vec(),
                "turn_features": turn_feats.to_vec(),
            });
            if let Some(wp) = req.get("slop_weights_path").and_then(|v| v.as_str()) {
                if let Ok(model) = SlopLinearModel::load_from_path(wp) {
                    out["slop_score"] =
                        serde_json::to_value(model.score(text, None)).unwrap_or(Value::Null);
                }
            }
            out
        }
        "stack_instructions_index" | "stack_instructions_read" | "stack_instructions_read_skill" => {
            let inst_files: Option<Vec<String>> = req
                .get("instruction_files")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
            let skill_roots: Option<Vec<String>> = req
                .get("skill_roots")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
            let ws = req
                .get("workspace_root")
                .and_then(|v| v.as_str())
                .map(PathBuf::from);
            let discover = req
                .get("discover_workspace")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let max_file_bytes = req
                .get("max_bytes")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_MAX_FILE_BYTES);
            let mut loader = StackInstructionsLoader::new(
                inst_files,
                skill_roots,
                ws,
                discover,
                None,
                None,
                max_file_bytes,
            );
            if op == "stack_instructions_read" {
                let target = req.get("target").and_then(|v| v.as_str()).unwrap_or("");
                loader.read_instructions(target)
            } else if op == "stack_instructions_read_skill" {
                let name = req.get("name").and_then(|v| v.as_str()).unwrap_or("");
                loader.read_skill(name)
            } else {
                json!({
                    "ok": true,
                    "index": loader.index(),
                    "summary": loader.prompt_summary(80, 4000),
                })
            }
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown voice_desk op: {other}")}),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn barge_in_gate_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_barge_in_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn hardware_button_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_hw_button_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn talk_mode_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_talk_mode_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `turn_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn voice_desk_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_voice_desk_utility_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::barge_in_gate::BargeInState;
    use crate::known_click::ClickElement;
    use crate::live_desk::{cosine_similarity, LiveDesk};
    use crate::memory_store::{build_fts_queries, ColdSeedsReader, MemoryHit};
    use crate::realtime_visual::{RealtimeVisualPresenter, RecordingCursorSink};
    use crate::sub1ms_classifiers::{
        build_splash_escalation_request, parse_splash_escalation_response,
    };
    use std::collections::BTreeMap;
    use std::sync::Arc;

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!(
            "turn-router-lane5-{name}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn tone_frame_24k_20ms(amp: i16) -> Vec<u8> {
        let mut out = Vec::with_capacity(480 * 2);
        for i in 0..480 {
            let s = (((i as f64) * 0.15).sin() * (amp as f64)) as i16;
            out.extend_from_slice(&s.to_le_bytes());
        }
        out
    }

    #[test]
    fn barge_in_gate_cough_resume_same_epoch_and_speech_stop_increments_epoch() {
        let mut gate =
            BargeInGate::new(None, None, 12.5, Some("blue".to_string()), false).unwrap();
        let ep1 = gate.begin_playback(None, None, None);
        assert_eq!(ep1, 1);
        assert!(gate.accept_playback_chunk(1));

        let loud = tone_frame_24k_20ms(12000);
        let quiet = vec![0u8; 480 * 2];

        // 1. Brief cough (2 loud frames = 40ms <= 140ms cough threshold, then quiet to 200ms) -> RESUME same epoch!
        let hold = gate.feed_frame(&loud, Some(100.0));
        assert_eq!(hold.kind, "hold");
        assert_eq!(hold.within_budget, Some(true));
        assert!(!gate.accept_playback_chunk(1)); // held rejects playback chunks
        let _ = gate.feed_frame(&loud, Some(120.0));
        let mut resumed = None;
        for step in 2..12 {
            let act = gate.feed_frame(&quiet, Some(100.0 + (step as f64) * 20.0));
            if act.kind == "resume" {
                resumed = Some(act);
                break;
            }
        }
        let res = resumed.expect("cough must resume");
        assert_eq!(res.epoch, 1);
        assert_eq!(gate.state, BargeInState::Playing);
        assert!(gate.accept_playback_chunk(1));

        // 2. Sustained speech (10 loud frames = 200ms) -> STOP + increment epoch!
        let _ = gate.feed_frame(&quiet, Some(480.0)); // preroll
        let h2 = gate.feed_frame(&loud, Some(500.0));
        assert_eq!(h2.kind, "hold");
        let mut stopped = None;
        for step in 1..12 {
            let act = gate.feed_frame(&loud, Some(500.0 + (step as f64) * 20.0));
            if act.kind == "stop" {
                stopped = Some(act);
                break;
            }
        }
        let st = stopped.expect("sustained speech must stop");
        assert_eq!(st.epoch, 2);
        assert_eq!(gate.state, BargeInState::Stopped);
        assert!(!st.heard_pcm.is_empty());
        assert!(!gate.accept_playback_chunk(1)); // stale epoch rejected

        // 3. Loudspeaker without AEC refuses self-trigger
        gate.begin_playback(Some(5.0), Some(Some("bltn".to_string())), Some(false));
        let ignored = gate.feed_frame(&loud, Some(900.0));
        assert_eq!(ignored.kind, "none");
        assert_eq!(ignored.reason, "loudspeaker_without_aec");
    }

    #[test]
    fn hardware_button_router_handles_edges_debounce_double_and_long_press() {
        let mut router = HardwareButtonRouter::new(None).unwrap();
        assert!(router.rows().len() >= 4);

        // Press & double press on earpiece-stem
        let ev = |kind: &str, ts: f64| ButtonEvent {
            event_kind: kind.to_string(),
            ts_ms: ts,
            row_id: Some("input:button:earpiece-stem".to_string()),
            signal_code: None,
            transport_class: None,
            actor_id: "actor:person".to_string(),
            extra: Default::default(),
        };
        let d1 = router.handle_event(&ev("down", 100.0)).unwrap();
        assert!(!d1.matched);
        let u1 = router.handle_event(&ev("up", 180.0)).unwrap();
        assert!(u1.matched);
        assert_eq!(u1.gesture.as_deref(), Some("press"));
        assert_eq!(u1.action.as_deref(), Some("pause_resume"));

        // Debounced bounce within 40ms
        let bounce = router.handle_event(&ev("down", 200.0)).unwrap();
        assert!(bounce.debounced);

        // Second tap within 350ms -> double_press
        let _ = router.handle_event(&ev("down", 260.0)).unwrap();
        let u2 = router.handle_event(&ev("up", 320.0)).unwrap();
        assert!(u2.matched);
        assert_eq!(u2.gesture.as_deref(), Some("double_press"));
        assert_eq!(u2.action.as_deref(), Some("attention_claim"));

        // Long press (>= 600ms) -> stop_all
        let _ = router.handle_event(&ev("down", 1000.0)).unwrap();
        let u3 = router.handle_event(&ev("up", 1700.0)).unwrap();
        assert_eq!(u3.gesture.as_deref(), Some("long_press"));
        assert_eq!(u3.action.as_deref(), Some("stop_all"));
    }

    #[test]
    fn talk_mode_fsm_modes_quoted_default_and_atomic_persistence() {
        let dir = temp_dir("talk-mode");
        let state_file = dir.join("talk-mode.json");
        let mut sm = TalkModeStateMachine::new(Some(state_file.clone()), None).unwrap();
        assert_eq!(sm.menu_bar_choices().len(), 3);
        assert_eq!(sm.active_mode(), "press_once");

        // press_once toggles on button_down
        let o1 = sm.handle_event("button_down").unwrap();
        assert!(o1.mic_open);
        assert_eq!(o1.action, "open_mic");
        let o2 = sm.handle_event("button_down").unwrap();
        assert!(!o2.mic_open);
        assert_eq!(o2.action, "close_and_commit");

        // hold_to_talk closes on button_up
        sm.select_mode("hold_to_talk", true).unwrap();
        assert!(sm.handle_event("button_down").unwrap().mic_open);
        let r = sm.handle_event("button_up").unwrap();
        assert!(!r.mic_open);
        assert_eq!(r.action, "close_and_commit");

        // per_press closes on end_of_speech
        sm.select_mode("per_press", true).unwrap();
        assert!(sm.handle_event("button_down").unwrap().mic_open);
        let eos = sm.handle_event("end_of_speech").unwrap();
        assert!(!eos.mic_open);
        assert_eq!(eos.action, "close_and_commit");

        // Quoted default validation + persistence
        assert_eq!(
            sm.record_default_with_quote("hold_to_talk", "", "ref:1", true)
                .unwrap_err()
                .code_string(),
            "MISSING_QUOTED_WORDS"
        );
        let row = sm
            .record_default_with_quote("hold_to_talk", "make hold the default", "row:123", true)
            .unwrap();
        assert!(row.confirmed);

        // Reload persisted state
        let sm2 = TalkModeStateMachine::new(Some(state_file), None).unwrap();
        assert_eq!(sm2.active_mode(), "hold_to_talk");
        assert_eq!(sm2.read_default_row().quoted_words, "make hold the default");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn realtime_visual_condense_dedup_and_sub1ms_dispatch() {
        let dir = temp_dir("visual");
        let sink = RecordingCursorSink::default();
        let mut pres = RealtimeVisualPresenter::new(sink, None, Some(dir.clone())).unwrap();

        let r1 = pres.present_spoken_line(
            "codex",
            "You know, um, basically click the green deploy button over here right now",
            Some((420.0, 180.0)),
            None,
        );
        assert_eq!(r1.op, "point");
        assert!(r1.directs_attention);
        assert!(!r1.deduped);
        assert!(r1.cue.chars().count() <= 56);
        assert!(!r1.cue.to_lowercase().contains("basically"));

        // Exact duplicate suppressed
        let r2 = pres.present_spoken_line(
            "codex",
            "You know, um, basically click the green deploy button over here right now",
            Some((420.0, 180.0)),
            None,
        );
        assert!(r2.deduped);
        assert_eq!(r2.op, "noop");
        assert_eq!(pres.cursor_sink.events.lock().unwrap().len(), 1);
        assert!(dir.join("timing").join("realtime-visual.jsonl").is_file());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn live_desk_hot_ring_nuance_gate_livestream_and_proactive_triggers() {
        let mut desk = LiveDesk::new(None).unwrap();
        assert!((cosine_similarity(&[1.0, 0.0], &[1.0, 0.0]).unwrap() - 1.0).abs() < 1e-6);

        // 1. Unaddressed ambient stays quiet
        let mut opts = EvaluateOptions::voice_live();
        opts.known_actors = vec!["Codex".to_string(), "Claude".to_string()];
        let d_quiet = desk.evaluate("just thinking about lunch later", &opts);
        assert_eq!(d_quiet.effect, "stay_quiet");
        assert!(!d_quiet.should_wake);

        // 2. Addressed by name wakes & opens monotonic conversation window
        let d_wake = desk.evaluate("Hey Codex check the unit tests", &opts);
        assert_eq!(d_wake.effect, "act_now");
        assert!(d_wake.should_wake);
        assert_eq!(d_wake.addressed_actor.as_deref(), Some("Codex"));
        assert!(d_wake.hot_context.is_some());

        // 3. Follow-up inside conversation window wakes without repeating name
        let d_follow = desk.evaluate("also check release build", &opts);
        assert_eq!(d_follow.effect, "act_now");
        assert!(d_follow.should_wake);

        // 4. Livestream + camera lens monologue stays quiet even inside conversation window
        let mut live_opts = opts.clone();
        live_opts.obs_live = true;
        live_opts.camera_gaze = Some("lens".to_string());
        let d_mono = desk.evaluate("chat welcome back to the stream!", &live_opts);
        assert_eq!(d_mono.effect, "stay_quiet");
        assert!(!d_mono.should_wake);

        // 5. Cancel phrase closes conversation window
        let d_cancel = desk.evaluate("stop that", &opts);
        assert_eq!(d_cancel.effect, "cancel_worker");
        assert!(!d_cancel.conversation_active);

        // 6. Dispatch via open effect registry
        let dispatched = desk.dispatch(&d_wake, &json!({})).unwrap();
        assert_eq!(dispatched["dispatched"], true);
    }

    struct StubColdReader;
    impl ColdSeedsReader for StubColdReader {
        fn query_seeds(&self, query: &str, _limit: usize) -> Result<Vec<MemoryHit>, crate::error::VoiceDeskError> {
            Ok(vec![MemoryHit {
                id: "seed:42".to_string(),
                at: "2026-12-20T10:00:00Z".to_string(),
                ts_epoch: 1_797_760_800.0,
                age_s: Some(100.0),
                source: "public.seeds".to_string(),
                speaker: "person".to_string(),
                actor: String::new(),
                text: format!("cold seed match for {query}"),
                tier: "cold".to_string(),
                score: -1.0,
                meta: json!({"seed_id": "42"}),
            }])
        }
    }

    #[test]
    fn memory_store_3_tier_hot_warm_fts5_jsonl_sync_and_cold_seeds() {
        let dir = temp_dir("memory-store");
        assert_eq!(
            build_fts_queries(r#""deploy pipeline" rust"#),
            vec![
                r#""deploy pipeline" AND "rust""#.to_string(),
                r#""deploy pipeline" OR "rust""#.to_string()
            ]
        );

        // Reject content-free screen noise
        assert_eq!(
            format_screen_summary(&json!({"title": "display 0 changed"})),
            ""
        );
        let summary = format_screen_summary(&json!({
            "frontmost_app": "Dia",
            "window_title": "Pull Request #42",
            "active_url": "https://github.com/org/repo/pull/42"
        }));
        assert!(summary.contains("App: Dia"));
        assert!(summary.contains("URL: https://github.com"));

        // Write a conversation JSONL file for incremental Warm FTS5 sync
        let conv_dir = dir.join("conversation");
        std::fs::create_dir_all(&conv_dir).unwrap();
        std::fs::write(
            conv_dir.join("2026-12-20.jsonl"),
            r#"{"at":"2026-12-20T12:00:00Z","speaker":"person","name":"codex","how":"spoken","text":"Migrate the audio chimes synthesizer to pure Rust"}"#,
        )
        .unwrap();

        let mut store = MemoryStore::new(
            &dir,
            None,
            None,
            None,
            true,
            Some(Arc::new(StubColdReader)),
        );
        store.observe_turn("person", Some("codex"), "Check the SQLite FTS5 memory store", "spoken", None, None);
        assert!(store.observe_screen(&json!({"frontmost_app": "Xcode", "window_title": "AppNotesModel.swift"}), None, None, None).is_some());

        let recall = store.recall_memory("chimes synthesizer", None, 10, Some(true), None);
        assert_eq!(recall["ok"], true);
        assert_eq!(recall["cold_status"], "ok");
        let hits = recall["hits"].as_array().unwrap();
        assert!(hits.iter().any(|h| h["tier"] == "warm" && h["text"].as_str().unwrap().contains("chimes")));
        assert!(hits.iter().any(|h| h["tier"] == "cold"));
        assert!(store.warm.count().unwrap() >= 3);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn known_click_ax_ref_press_and_coordinate_exclusion() {
        let mut elements = BTreeMap::new();
        elements.insert(
            1,
            ClickElement {
                role: Some("AXButton".to_string()),
                title: Some("Deploy".to_string()),
                enabled: Some(true),
                ax_ref: Some("axref:deploy-1".to_string()),
                ..Default::default()
            },
        );
        elements.insert(
            2,
            ClickElement {
                role: Some("AXButton".to_string()),
                title: Some("Delete".to_string()),
                enabled: Some(false),
                ax_ref: Some("axref:del-2".to_string()),
                ..Default::default()
            },
        );
        let table = ClickElementTable { elements };
        assert_eq!(known_element("click the \"Deploy\" button", &table), Some(1));
        assert_eq!(known_element("click #1", &table), Some(1));
        assert_eq!(known_element("click Delete", &table), None);

        // Global coordinate fallback refused fail-closed!
        let err = known_ref_press("click Deploy", &table, None, true, None::<fn(&str) -> bool>)
            .unwrap_err();
        assert_eq!(err.code_string(), "GLOBAL_COORDINATE_CLICK_EXCLUDED");

        // Valid AX ref press succeeds without global coords
        let mut pressed_ref = String::new();
        let res = known_ref_press(
            "click Deploy",
            &table,
            None,
            false,
            Some(|r: &str| {
                pressed_ref = r.to_string();
                true
            }),
        )
        .unwrap();
        assert!(res.pressed);
        assert!(!res.used_global_coords);
        assert_eq!(pressed_ref, "axref:deploy-1");
    }

    #[test]
    fn sub1ms_classifiers_features_slop_model_and_stack_instructions() {
        let slop_feats = extract_slop_features("Furthermore, let us delve into this comprehensive tapestry!");
        assert!(slop_feats[12] >= 3.0); // ai_filler count
        let turn_feats = extract_turn_features("Hey xdive stop everything right now!");
        assert_eq!(turn_feats[0], 1.0); // wake_start
        assert!(turn_feats[7] >= 1.0); // stop_imperative

        // Score against shipped slop_lexical_linear.json
        let model_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../read-data/models/slop_lexical_linear.json");
        if model_path.is_file() {
            let model = SlopLinearModel::load_from_path(&model_path).unwrap();
            let s_slop = model.score(
                "Furthermore, it is worth noting that we can seamlessly leverage this robust paradigm. Hope this helps!",
                None,
            );
            let s_human = model.score("yeah looks good ship it", None);
            assert!(s_slop.prob > s_human.prob);
            assert!(s_slop.latency_ms < 5.0);
        }

        let req = build_splash_escalation_request("open safari", "test-model", None);
        assert_eq!(req["model"], "test-model");
        assert_eq!(
            parse_splash_escalation_response(&json!({
                "choices": [{"message": {"content": "real_work"}}]
            })),
            Some("real work")
        );

        // StackInstructionsLoader progressive disclosure + mtime cache
        let dir = temp_dir("stack-inst");
        let agents = dir.join("AGENTS.md");
        std::fs::write(&agents, "# Core Rules\nShip clean Rust code.\n").unwrap();
        let skill_dir = dir.join("skills").join("voice-polish");
        std::fs::create_dir_all(&skill_dir).unwrap();
        std::fs::write(
            skill_dir.join("SKILL.md"),
            "---\nname: voice-polish\ndescription: >\n  Keep voice replies crisp\n  and under 1ms.\n---\n# Body\nDetails here.\n",
        )
        .unwrap();

        let mut loader = StackInstructionsLoader::new(
            Some(vec![agents.display().to_string()]),
            Some(vec![dir.join("skills").display().to_string()]),
            Some(dir.clone()),
            false,
            None,
            None,
            DEFAULT_MAX_FILE_BYTES,
        );
        let idx = loader.index();
        assert_eq!(idx.instruction_files.len(), 1);
        assert_eq!(idx.skills.len(), 1);
        assert_eq!(idx.skills[0].name, "voice-polish");
        assert!(idx.skills[0].description.contains("under 1ms"));

        let s1 = loader.read_skill("voice-polish");
        assert_eq!(s1["ok"], true);
        assert_eq!(s1["cached"], true); // already cached by index()!
        let r1 = loader.read_instructions("AGENTS.md");
        assert_eq!(r1["ok"], true);
        assert_eq!(loader.read_instructions("/etc/passwd")["ok"], false);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hostile_utf8_tail_slicing_and_ffi_known_click_fail_closed() {
        use crate::live_desk::HotRingBuffer;

        // 1. Hostile multi-byte UTF-8 (`…`, emoji, CJK) tail truncation must NEVER panic!
        let mut ring = HotRingBuffer::new(32, 60_000, 500, 64_000);
        ring.append(
            "person",
            "voice",
            "🚀 Checking multi-byte ellipsis……and emoji 🔥🎉✨ across every single boundary…end",
            None,
            &[],
            None,
        );
        for max_chars in [1usize, 3, 7, 10, 15, 25, 40] {
            let ctx = ring.recent_context(None, None, 10, max_chars, None);
            let s = ctx["summary"].as_str().unwrap();
            assert!(s.chars().count() <= max_chars);
        }

        // Also exercise through C ABI voice_desk_op_json with multi-byte text
        let req = CString::new(
            json!({
                "op": "live_desk_evaluate",
                "text": "Hey codex check this ellipsis……🔥🎉✨",
                "known_actors": ["codex"]
            })
            .to_string(),
        )
        .unwrap();
        let ptr = unsafe { voice_desk_op_json(req.as_ptr()) };
        assert!(!ptr.is_null());
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { crate::turn_router_free_string(ptr) };
        let parsed: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(parsed["ok"], true);

        // 2. FFI known_click MUST fail closed with pressed=false, reason="ax_backend_unattached"
        let click_req = json!({
            "op": "known_click",
            "text": "click Deploy",
            "table": {
                "elements": {
                    "1": {"role": "AXButton", "title": "Deploy", "enabled": true, "ref": "axref:deploy-1"}
                }
            }
        })
        .to_string();
        let click_out = handle_voice_desk_utility_op_json(&click_req);
        assert_eq!(click_out["ok"], true);
        assert_eq!(click_out["result"]["pressed"], false);
        assert_eq!(click_out["result"]["reason"], "ax_backend_unattached");
    }

    #[test]
    fn live_desk_fail_closed_unregistered_scorer_timeout_http_classifier_warm_sink_and_worker_event() {
        use crate::live_desk::{extract_label_probs, NuanceScorer, ScorerInput, ScorerResult};
        use std::sync::atomic::{AtomicUsize, Ordering};

        // 1. Unregistered enabled DATA scorer MUST fail closed (never silently skipped!)
        let mut desk_unreg = LiveDesk::new(Some(json!({
            "nuance_scorers": {
                "chain": [
                    {"id": "missing_ml", "kind": "unregistered_custom_kind", "enabled": true, "order": 10}
                ]
            }
        })))
        .unwrap();
        let warm_hits = Arc::new(AtomicUsize::new(0));
        let warm_hits_c = Arc::clone(&warm_hits);
        desk_unreg.set_warm_sink(Some(Arc::new(move |_ev, _dec| {
            warm_hits_c.fetch_add(1, Ordering::SeqCst);
        })));
        let mut opts = EvaluateOptions::voice_live();
        opts.known_actors = vec!["codex".to_string()];
        let dec = desk_unreg.evaluate("Hey codex run the tests", &opts);
        assert!(!dec.should_wake);
        assert_eq!(dec.effect, "stay_quiet");
        assert_eq!(dec.reason, "scorer_error");
        assert_eq!(warm_hits.load(Ordering::SeqCst), 1);

        // 2. Scorer timeout MUST fail closed with fail_closed:timeout
        struct SlowScorer;
        impl NuanceScorer for SlowScorer {
            fn score(&self, _inp: &ScorerInput) -> Result<ScorerResult, crate::error::VoiceDeskError> {
                std::thread::sleep(std::time::Duration::from_millis(60));
                Ok(ScorerResult {
                    verdict: Some("wake".to_string()),
                    confidence: Some(0.99),
                    ..Default::default()
                })
            }
        }
        let mut desk_to = LiveDesk::new(Some(json!({
            "nuance_scorers": {
                "chain": [
                    {"id": "slow_one", "kind": "slow_one", "enabled": true, "order": 10, "timeout_ms": 15.0}
                ]
            }
        })))
        .unwrap();
        desk_to.register_nuance_scorer("slow_one", Arc::new(SlowScorer), json!({"timeout_ms": 15.0}), 10);
        let dec_to = desk_to.evaluate("Hey codex wake up", &opts);
        assert!(!dec_to.should_wake);
        assert_eq!(dec_to.reason, "scorer_timeout");
        assert_eq!(dec_to.metadata["provenance"], "fail_closed:timeout");

        // 3. HttpOrLocalClassifierScorer via local features["classifier_response"] + extract_label_probs
        let probs = extract_label_probs(&json!({"probs": [0.92, 0.05, 0.03]}));
        assert!((probs["device_directed"] - 0.92).abs() < 1e-6);

        let mut desk_cls = LiveDesk::new(Some(json!({
            "nuance_scorers": {
                "chain": [
                    {
                        "id": "cls",
                        "kind": "http_or_local_classifier",
                        "enabled": true,
                        "order": 10,
                        "wake_threshold": 0.75,
                        "monologue_threshold": 0.70,
                        "timeout_ms": 500.0
                    }
                ]
            }
        })))
        .unwrap();
        let mut cls_opts = EvaluateOptions::voice_live();
        cls_opts.features.insert(
            "classifier_response".to_string(),
            json!({"probs": {"device_directed": 0.91, "monologue": 0.05}}),
        );
        let dec_cls = desk_cls.evaluate("check the build", &cls_opts);
        assert!(dec_cls.should_wake);

        // 4. modality == "worker_event" delegates to evaluate_proactive_trigger & respects DATA camera_gaze_lens_values
        let mut desk_pro = LiveDesk::new(Some(json!({
            "proactive_triggers": {
                "enabled": true,
                "camera_gaze_lens_values": ["custom_lens_tag"],
                "worker_events": {
                    "build_failed": {"enabled": true, "effect": "act_now", "interrupt_monologue": false}
                }
            }
        })))
        .unwrap();
        let mut w_opts = EvaluateOptions::voice_live();
        w_opts.modality = "worker_event".to_string();
        w_opts.camera_gaze = Some("custom_lens_tag".to_string());
        w_opts
            .features
            .insert("worker_event".to_string(), Value::String("build_failed".to_string()));
        let dec_def = desk_pro.evaluate("Build failed on CI", &w_opts);
        assert!(!dec_def.should_wake);
        assert!(dec_def.reason.contains("deferred_livestream"));
    }

    #[test]
    fn sub1ms_checked_safetensors_turn_linear_splash_http_and_high_med_fixes() {
        use crate::barge_in_gate::BargeInConfig;
        use crate::hardware_button_router::HardwareButtonsConfig;
        use crate::memory_store::parse_timestamp_epoch;
        use crate::sub1ms_classifiers::{escalate_turn_splash, TurnLinearModel, ZeroDepPotion32M};
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicBool, Ordering};

        // 1. Hostile safetensors header length u64::MAX must return Err, NEVER overflow-panic!
        let dir = temp_dir("hostile-st");
        std::fs::write(dir.join("tokenizer.json"), r#"{"model":{"vocab":{"hello":1}}}"#).unwrap();
        let mut bad_st = Vec::new();
        bad_st.extend_from_slice(&u64::MAX.to_le_bytes());
        bad_st.extend_from_slice(b"{}");
        std::fs::write(dir.join("model.safetensors"), &bad_st).unwrap();
        assert!(ZeroDepPotion32M::load(&dir).is_err());

        // 2. Concrete TurnLinearModel softmax + margin
        let turn_model = TurnLinearModel {
            labels: vec!["answer now".to_string(), "real work".to_string(), "stay_quiet".to_string()],
            weights: vec![vec![2.0; 16], vec![0.1; 16], vec![-1.0; 16]],
            bias: vec![0.5, 0.0, 0.0],
            feature_mean: Vec::new(),
            feature_scale: Vec::new(),
            model_ref: "test-turn-linear".to_string(),
            min_margin: 0.1,
        };
        let cls = turn_model.classify_turn("Hey xdive what time is it?", None);
        assert_eq!(cls.label, "answer now");
        assert!(cls.confident);
        assert!(cls.confidence > 0.5);

        // 3. Concrete HTTP escalate_turn_splash against ephemeral loopback TCP server
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let body = r#"{"choices":[{"message":{"content":"answer_now"}}]}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
            let _ = stream.flush();
            let _ = stream.shutdown(std::net::Shutdown::Write);
        });
        let verdict = escalate_turn_splash(
            "what time is it",
            &format!("http://127.0.0.1:{}/v1/chat/completions", addr.port()),
            "splash-mini",
            2.0,
            None,
        )
        .unwrap();
        server.join().unwrap();
        assert_eq!(verdict, Some("answer now"));

        // 4. Naive ISO-8601 timestamp parsed as UTC + MemoryStore::close() & cold_enabled() + audio meta
        let ts = parse_timestamp_epoch(Some(&Value::String("2026-12-20T12:00:00".to_string())), Some(0.0));
        assert!(ts > 1_700_000_000.0);
        let mut ms = MemoryStore::new(&dir, None, None, None, true, None);
        assert!(ms.cold_enabled(None));
        assert!(!ms.cold_enabled(Some(false)));
        let ev = ms
            .observe_turn_with_audio("person", Some("jibran"), "check audio ref", "spoken", None, None, Some("clip-1.wav"))
            .unwrap();
        assert_eq!(ev.meta["audio"], "clip-1.wav");
        ms.close();

        // 5. RealtimeVisualPresenter sample_ts_ns + on_pixel_committed callback
        let committed = Arc::new(AtomicBool::new(false));
        let committed_c = Arc::clone(&committed);
        let mut vis = RealtimeVisualPresenter::new(RecordingCursorSink::default(), None, None)
            .unwrap()
            .with_on_pixel_committed(Arc::new(move |_r| {
                committed_c.store(true, Ordering::SeqCst);
            }));
        let now_ns = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let receipt = vis.present_spoken_line_with_sample_ts(
            "codex",
            "Look at the deploy button",
            Some((100.0, 200.0)),
            None,
            Some(now_ns.saturating_sub(200_000)),
        );
        assert!(committed.load(Ordering::SeqCst));
        assert!(receipt.sample_to_pixel_ms >= 0.1);

        // 6. BargeInConfig & HardwareButtonsConfig reject NaN / Inf in validate()
        let mut bcfg = BargeInConfig::load_default().unwrap();
        bcfg.speech_threshold = f64::NAN;
        assert!(bcfg.validate().is_err());

        let mut hcfg = HardwareButtonsConfig::load_default().unwrap();
        hcfg.defaults.double_press_window_ms = f64::INFINITY;
        assert!(hcfg.validate().is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
