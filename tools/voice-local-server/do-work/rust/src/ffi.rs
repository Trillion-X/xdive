//! C-ABI JSON-in / JSON-out FFI exports for `voice_local_client` (`cdylib`).

use crate::config::VoiceClientConfig;
use crate::error::VoiceClientError;
use crate::speak_client::VoiceServerClient;
use crate::speech_speed::{
    apply_speed_action, command_body, compute_native_and_stretch, format_reply, parse,
    NativeSpeedRange, SpeechSpeedData, SpeedCommand,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn to_c_string(val: &Value) -> *mut c_char {
    let text = serde_json::to_string(val)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"serialize"}"#.into());
    CString::new(text)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn err_json(err: &VoiceClientError) -> Value {
    json!({
        "ok": false,
        "code": err.code_string(),
        "error": err.to_string(),
        "retryable": err.is_retryable(),
        "fatal": err.is_fatal(),
        "remediation": err.remediation(),
    })
}

fn read_input(ptr: *const c_char) -> Result<String, VoiceClientError> {
    if ptr.is_null() {
        return Err(VoiceClientError::InvalidConfig {
            reason: "null input pointer".to_string(),
        });
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str()
        .map(str::to_string)
        .map_err(|e| VoiceClientError::InvalidConfig {
            reason: format!("invalid utf-8: {e}"),
        })
}

#[derive(Deserialize)]
struct ParseReq {
    text: String,
    #[serde(default)]
    seat_names: Vec<String>,
    data: SpeechSpeedData,
}

#[no_mangle]
pub extern "C" fn voice_speed_parse_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, VoiceClientError> {
        let raw = read_input(input_json)?;
        let req: ParseReq = serde_json::from_str(&raw)?;
        let cmd = parse(&req.text, &req.seat_names, &req.data);
        let body = cmd.as_ref().map(command_body);
        Ok(json!({ "ok": true, "command": cmd, "body": body }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ReplyReq {
    command: SpeedCommand,
    data: SpeechSpeedData,
    speed: Option<f64>,
}

#[no_mangle]
pub extern "C" fn voice_speed_reply_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, VoiceClientError> {
        let raw = read_input(input_json)?;
        let req: ReplyReq = serde_json::from_str(&raw)?;
        let text = format_reply(&req.command, &req.data, req.speed);
        Ok(json!({ "ok": true, "reply": text }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ComputeSpeedReq {
    current_speed: f64,
    action: String,
    value: Option<f64>,
    #[serde(default = "default_step")]
    step: f64,
    min_bound: Option<f64>,
    max_bound: Option<f64>,
    native: Option<NativeSpeedRange>,
}

fn default_step() -> f64 {
    1.25
}

#[no_mangle]
pub extern "C" fn voice_speed_compute_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, VoiceClientError> {
        let raw = read_input(input_json)?;
        let req: ComputeSpeedReq = serde_json::from_str(&raw)?;
        let next = apply_speed_action(
            req.current_speed,
            &req.action,
            req.value,
            req.step,
            req.min_bound,
            req.max_bound,
        )?;
        let native_cfg = req.native.unwrap_or_default();
        let (native_speed, stretch) = compute_native_and_stretch(next, &native_cfg)?;
        Ok(json!({
            "ok": true,
            "speed": next,
            "native_speed": native_speed,
            "stretch_factor": stretch,
        }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct SayReq {
    base_url: String,
    text: String,
    voice: Option<String>,
    config: Option<VoiceClientConfig>,
}

#[no_mangle]
pub extern "C" fn voice_client_say_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, VoiceClientError> {
        let raw = read_input(input_json)?;
        let req: SayReq = serde_json::from_str(&raw)?;
        let mut cfg = req.config.unwrap_or_default();
        cfg.base_url = req.base_url;
        let client = VoiceServerClient::new(cfg)?;
        let out = client.say::<fn(&_)>( &req.text, req.voice.as_deref(), None)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ControlReq {
    base_url: String,
    op: String,
    path: Option<String>,
    body: Option<Value>,
    config: Option<VoiceClientConfig>,
}

#[no_mangle]
pub extern "C" fn voice_client_control_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, VoiceClientError> {
        let raw = read_input(input_json)?;
        let req: ControlReq = serde_json::from_str(&raw)?;
        let mut cfg = req.config.unwrap_or_default();
        cfg.base_url = req.base_url;
        let client = VoiceServerClient::new(cfg)?;
        let result = match req.op.as_str() {
            "hold" => client.hold()?,
            "resume" => client.resume()?,
            "stop" => {
                client.stop();
                json!({ "stopped": true })
            }
            "playback_status" => json!(client.playback_status()),
            "voices" => json!(client.voices()),
            "speed_at" => {
                let p = req.path.as_deref().unwrap_or("speech");
                json!({ "speed": client.speed_at(p)? })
            }
            "speed_set" => {
                let b = req.body.unwrap_or_else(|| json!({}));
                client.speed_set(&b)?
            }
            other => {
                return Err(VoiceClientError::InvalidConfig {
                    reason: format!("unknown control op: '{other}'"),
                });
            }
        };
        Ok(json!({ "ok": true, "result": result }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[no_mangle]
pub extern "C" fn voice_client_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}
