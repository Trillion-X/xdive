//! C-ABI JSON-in / JSON-out FFI exports for `voice_local_client` (`cdylib`).

use crate::config::VoiceClientConfig;
use crate::error::VoiceClientError;
use crate::speak_client::VoiceServerClient;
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
