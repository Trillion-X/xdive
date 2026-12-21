//! C ABI JSON-in/JSON-out dispatchers and integration tests for all Bucket 2 Lane 5
//! `capture-and-play-live-audio` capabilities.

use crate::botless_recorder::BotlessMeetingRecorder;
use crate::chimes::{
    decode_wav_bytes_to_pcm, encode_wav_bytes, list_sound_design_engines,
    load_chimes_catalog_value, load_sound_design_catalog_value, resolve_chime,
    resolve_sound_design_recipe, resolve_sound_policy, synthesize_chime_pcm,
    validate_loopback_endpoint,
};
use crate::early::{
    check_mode, early_enabled, earlybird_enabled, load_turn_detectors_config, rms_dbfs,
};
use crate::output_device::{
    all_output_routes, compute_route_latency_ms, output_route_info, output_transport,
};
use crate::silent_words::{classify_motion_take, evaluate_answer_value, SilentWordsModel};
use crate::speak::{enforce_voice_policy, VoiceTiersPolicy};
use crate::speech_speed::{self, SpeechSpeedData};
use crate::stt::{
    language_name, loopback_url, normalize_language, pcm_seconds, pcm_to_wav, probe_local,
    voice_stays_local, DataDrivenHttpStt, StdHttpTransport, SttProviderSpec,
};
use base64::Engine as _;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::Arc;

/// Maximum PCM buffer size accepted across JSON FFI boundaries (16 MiB).
pub const MAX_FFI_PCM_BYTES: usize = 16 * 1024 * 1024;
/// Maximum base64 string length accepted for a 16 MiB PCM buffer.
const MAX_FFI_BASE64_BYTES: usize = ((MAX_FFI_PCM_BYTES + 2) / 3) * 4 + 16;

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

pub fn handle_chimes_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("resolve");
    let cat = match load_chimes_catalog_value(None) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
    };
    let sd_cat = match load_sound_design_catalog_value(None) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
    };

    match op {
        "resolve" => {
            let actor_id = req.get("actor_id").and_then(|v| v.as_str()).unwrap_or("*");
            let event_kind = req.get("event_kind").and_then(|v| v.as_str()).unwrap_or("*");
            let groups: Vec<String> = req
                .get("actor_groups")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let pan = req.get("pan").and_then(|v| v.as_f64());
            let res = resolve_chime(
                actor_id,
                event_kind,
                req.get("profile_chimes"),
                req.get("availability"),
                &groups,
                pan,
                &cat,
                &sd_cat,
            );
            json!({ "ok": true, "resolution": res })
        }
        "synthesize" => {
            let spec = req.get("spec").cloned().unwrap_or_else(|| {
                let preset_id = req
                    .get("preset")
                    .and_then(|v| v.as_str())
                    .unwrap_or("chime:soft-marimba");
                cat.get("presets")
                    .and_then(|p| p.get(preset_id))
                    .cloned()
                    .unwrap_or_else(|| json!({}))
            });
            let sr = req
                .get("sample_rate")
                .and_then(|v| v.as_u64())
                .unwrap_or(48_000) as u32;
            let vol = req.get("volume").and_then(|v| v.as_f64()).unwrap_or(0.55);
            let pan = req.get("pan").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let stereo = req.get("stereo").and_then(|v| v.as_bool()).unwrap_or(false);
            let include_wav = req
                .get("include_wav_base64")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            match synthesize_chime_pcm(&spec, sr, vol, pan, stereo) {
                Ok((pcm, rate, channels)) => {
                    let mut out = json!({
                        "ok": true,
                        "sample_rate": rate,
                        "channels": channels,
                        "pcm_bytes": pcm.len(),
                        "pcm_base64": base64::engine::general_purpose::STANDARD.encode(&pcm),
                    });
                    if include_wav {
                        let wav = encode_wav_bytes(&pcm, rate, channels);
                        out["wav_base64"] =
                            Value::String(base64::engine::general_purpose::STANDARD.encode(&wav));
                    }
                    out
                }
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "list_engines" => {
            let cap = req.get("capability").and_then(|v| v.as_str());
            let compliant = req
                .get("compliant_only")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            json!({
                "ok": true,
                "engines": list_sound_design_engines(&sd_cat, cap, compliant),
            })
        }
        "resolve_policy" => {
            json!({
                "ok": true,
                "policy": resolve_sound_policy(req.get("profile_chimes"), &sd_cat),
            })
        }
        "resolve_recipe" => {
            let rid = req.get("recipe_id").and_then(|v| v.as_str()).unwrap_or("");
            json!({
                "ok": true,
                "recipe": resolve_sound_design_recipe(rid, &sd_cat),
            })
        }
        "validate_loopback" => {
            let ep = req.get("endpoint").and_then(|v| v.as_str()).unwrap_or("");
            match validate_loopback_endpoint(ep) {
                Ok(u) => json!({ "ok": true, "endpoint": u }),
                Err(e) => json!({ "ok": false, "code": e.code_string(), "error": e.to_string() }),
            }
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown chimes op: {other}")}),
    }
}

pub fn handle_output_route_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("default");
    match op {
        "default" => {
            let dev = req
                .get("device_id")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32);
            json!({ "ok": true, "route": output_route_info(dev) })
        }
        "all" => json!({ "ok": true, "routes": all_output_routes() }),
        "transport" => json!({ "ok": true, "transport": output_transport() }),
        "estimate_latency" => {
            let dev_lat = req.get("device_latency_frames").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let safety = req.get("safety_offset_frames").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let buf = req.get("buffer_frames").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let stream = req.get("stream_latency_frames").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let sr = req.get("sample_rate_hz").and_then(|v| v.as_f64()).unwrap_or(48_000.0);
            let (total_frames, latency_ms) =
                compute_route_latency_ms(dev_lat, safety, buf, stream, sr);
            json!({
                "ok": true,
                "total_frames": total_frames,
                "output_latency_ms": latency_ms,
            })
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown output_route op: {other}")}),
    }
}

pub fn handle_voice_ops_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
    };
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("");
    match op {
        "normalize_language" => {
            let code = req.get("code").and_then(|v| v.as_str());
            match (normalize_language(code), language_name(code)) {
                (Ok(norm), Ok(name)) => json!({"ok": true, "code": norm, "name": name}),
                (Err(e), _) | (_, Err(e)) => {
                    json!({"ok": false, "code": e.code_string(), "error": e.to_string()})
                }
            }
        }
        "loopback_url" => {
            let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
            match loopback_url(url) {
                Ok(u) => json!({"ok": true, "url": u}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "voice_stays_local" => {
            let spec = req.get("stt").and_then(|v| v.as_str()).unwrap_or("");
            let locals: Vec<String> = req
                .get("local_vendors")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            json!({"ok": true, "local": voice_stays_local(spec, &locals)})
        }
        "stt_preview_request" => {
            let spec: SttProviderSpec = match req
                .get("spec")
                .cloned()
                .ok_or_else(|| "missing spec".to_string())
                .and_then(|v| serde_json::from_value(v).map_err(|e| e.to_string()))
            {
                Ok(s) => s,
                Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e}),
            };
            let rate_u64 = req.get("rate").and_then(|v| v.as_u64()).unwrap_or(16_000);
            if !(8_000..=192_000).contains(&rate_u64) {
                return json!({
                    "ok": false,
                    "code": "INVALID_SAMPLE_RATE",
                    "error": format!("rate {rate_u64} out of safe range 8000..=192000")
                });
            }
            let rate = rate_u64 as u32;
            let pcm_len_u64 = req.get("pcm_bytes").and_then(|v| v.as_u64()).unwrap_or(3200);
            if pcm_len_u64 as usize > MAX_FFI_PCM_BYTES || pcm_len_u64 > MAX_FFI_PCM_BYTES as u64 {
                return json!({
                    "ok": false,
                    "code": "CONFIG_VALIDATION",
                    "error": format!("pcm_bytes {pcm_len_u64} exceeds FFI cap {MAX_FFI_PCM_BYTES}")
                });
            }
            let pcm = vec![0u8; pcm_len_u64 as usize];
            match DataDrivenHttpStt::new(spec, Arc::new(StdHttpTransport))
                .and_then(|c| c.preview_request(&pcm, rate))
            {
                Ok(prev) => json!({"ok": true, "preview": prev}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "probe_local" => {
            let base_url = req.get("base_url").and_then(|v| v.as_str()).unwrap_or("");
            let timeout_s = req.get("timeout_s").and_then(|v| v.as_f64()).unwrap_or(1.0);
            json!({ "ok": true, "status": probe_local(base_url, timeout_s) })
        }
        "turn_detectors_config" => {
            let path = req.get("path").and_then(|v| v.as_str()).map(Path::new);
            match load_turn_detectors_config(path) {
                Ok(cfg) => json!({ "ok": true, "config": cfg }),
                Err(e) => json!({ "ok": false, "code": e.code_string(), "error": e.to_string() }),
            }
        }
        "speech_speed_heard" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let base_url = req.get("base_url").and_then(|v| v.as_str()).unwrap_or("");
            let seats: Vec<String> = req
                .get("seat_names")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let seats_path = req.get("seats_path").and_then(|v| v.as_str()).map(Path::new);
            let data: SpeechSpeedData = req
                .get("data")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            let timeout_s = req.get("timeout_s").and_then(|v| v.as_f64()).unwrap_or(5.0);
            match speech_speed::heard(text, base_url, &seats, seats_path, &data, timeout_s) {
                Ok(Some(rep)) => json!({"ok": true, "matched": true, "reply": rep}),
                Ok(None) => json!({"ok": true, "matched": false}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "enforce_voice_policy" => {
            let req_voice = req.get("voice").and_then(|v| v.as_str()).unwrap_or("");
            let default_voice = req
                .get("default_voice")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let picked = req
                .get("picked_by_user")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let tiers: VoiceTiersPolicy = req
                .get("tiers")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            let (effective, event) = enforce_voice_policy(req_voice, default_voice, picked, &tiers);
            json!({"ok": true, "effective_voice": effective, "event": event})
        }
        "early_check" => {
            let mode = req.get("mode").and_then(|v| v.as_str());
            let stt_spec = req.get("stt").and_then(|v| v.as_str()).unwrap_or("");
            let eb_flag = req
                .get("earlybird")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let eb_env = req.get("earlybird_env").and_then(|v| v.as_str());
            match (check_mode(mode), early_enabled(mode, stt_spec, &[])) {
                (Ok(m), Ok(en)) => json!({
                    "ok": true,
                    "mode": m,
                    "early_enabled": en,
                    "earlybird_enabled": earlybird_enabled(eb_flag, eb_env),
                }),
                (Err(e), _) | (_, Err(e)) => {
                    json!({"ok": false, "code": e.code_string(), "error": e.to_string()})
                }
            }
        }
        "speech_speed_parse" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let seats: Vec<String> = req
                .get("seat_names")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let data: SpeechSpeedData = req
                .get("data")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            let speed = req.get("speed").and_then(|v| v.as_f64());
            match speech_speed::parse(text, &seats, &data) {
                Some(cmd) => json!({
                    "ok": true,
                    "matched": true,
                    "command": cmd,
                    "body": speech_speed::body(&cmd),
                    "reply": speech_speed::reply(&cmd, &data, speed),
                }),
                None => json!({"ok": true, "matched": false}),
            }
        }
        "silent_words_evaluate" => {
            if let Some(ans) = req.get("answer") {
                match evaluate_answer_value(ans) {
                    Ok(words) => json!({"ok": true, "words": words}),
                    Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
                }
            } else if let (Some(feats_v), Some(model_v)) = (req.get("features"), req.get("model")) {
                let feats: Vec<f64> = feats_v
                    .as_array()
                    .map(|a| a.iter().filter_map(|x| x.as_f64()).collect())
                    .unwrap_or_default();
                let model: SilentWordsModel = match serde_json::from_value(model_v.clone()) {
                    Ok(m) => m,
                    Err(e) => return json!({"ok": false, "code": "INVALID_JSON", "error": e.to_string()}),
                };
                let reading = classify_motion_take(&feats, &model);
                json!({"ok": true, "reading": reading})
            } else {
                json!({"ok": false, "code": "INVALID_JSON", "error": "expected 'answer' or ('features' + 'model')"})
            }
        }
        "botless_record_one_shot" => {
            let sid = req.get("session_id").and_then(|v| v.as_str()).unwrap_or("sess-1");
            let title = req.get("meeting_title").and_then(|v| v.as_str()).unwrap_or("Meeting");
            let join_bot = req
                .get("join_meeting_bot")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let output_wav = req.get("output_wav").and_then(|v| v.as_str()).unwrap_or("");
            let consent = req.get("consent_grant").cloned();
            let mut rec = match BotlessMeetingRecorder::new(sid, title, consent, join_bot, None) {
                Ok(r) => r,
                Err(e) => return json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            };
            if let Some(frames) = req.get("frames").and_then(|v| v.as_array()) {
                let mut total_pcm_bytes = 0usize;
                for f in frames {
                    let role = f.get("channel_role").and_then(|v| v.as_str()).unwrap_or("");
                    let b64 = f.get("pcm16_base64").and_then(|v| v.as_str()).unwrap_or("");
                    if b64.len() > MAX_FFI_BASE64_BYTES {
                        return json!({
                            "ok": false,
                            "code": "CONFIG_VALIDATION",
                            "error": format!("frame pcm16_base64 exceeds FFI cap {MAX_FFI_PCM_BYTES}")
                        });
                    }
                    let bytes = base64::engine::general_purpose::STANDARD
                        .decode(b64)
                        .unwrap_or_default();
                    total_pcm_bytes = total_pcm_bytes.saturating_add(bytes.len());
                    if total_pcm_bytes > MAX_FFI_PCM_BYTES {
                        return json!({
                            "ok": false,
                            "code": "CONFIG_VALIDATION",
                            "error": format!("total frames exceed FFI cap {MAX_FFI_PCM_BYTES}")
                        });
                    }
                    if let Err(e) = rec.ingest_pcm16_frame(role, &bytes) {
                        return json!({"ok": false, "code": e.code_string(), "error": e.to_string()});
                    }
                }
            }
            if output_wav.is_empty() {
                return json!({"ok": true, "active": rec.is_active()});
            }
            match rec.finalize_to_wav(output_wav) {
                Ok(res) => json!({"ok": true, "result": res}),
                Err(e) => json!({"ok": false, "code": e.code_string(), "error": e.to_string()}),
            }
        }
        "rms_dbfs" => {
            let b64 = req.get("pcm16_base64").and_then(|v| v.as_str()).unwrap_or("");
            if b64.len() > MAX_FFI_BASE64_BYTES {
                return json!({
                    "ok": false,
                    "code": "CONFIG_VALIDATION",
                    "error": format!("pcm16_base64 exceeds FFI cap {MAX_FFI_PCM_BYTES}")
                });
            }
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(b64)
                .unwrap_or_default();
            let rate = req.get("rate").and_then(|v| v.as_u64()).unwrap_or(16_000) as u32;
            let wav = pcm_to_wav(&bytes, rate);
            let decoded_ok = decode_wav_bytes_to_pcm(&wav).is_ok();
            json!({
                "ok": true,
                "rms_dbfs": rms_dbfs(&bytes),
                "seconds": pcm_seconds(&bytes, rate),
                "wav_roundtrip_ok": decoded_ok,
            })
        }
        other => json!({"ok": false, "code": "UNKNOWN_OPERATION", "error": format!("unknown voice op: {other}")}),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `live_audio_dsp_free_string`.
#[no_mangle]
pub unsafe extern "C" fn live_audio_chimes_op_json(req_json: *const c_char) -> *mut c_char {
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
        handle_chimes_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `live_audio_dsp_free_string`.
#[no_mangle]
pub unsafe extern "C" fn live_audio_output_route_json(req_json: *const c_char) -> *mut c_char {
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
        handle_output_route_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `live_audio_dsp_free_string`.
#[no_mangle]
pub unsafe extern "C" fn live_audio_voice_op_json(req_json: *const c_char) -> *mut c_char {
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
        handle_voice_ops_json(raw).to_string()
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
    use crate::chimes::{ChimePlayer, RecordingPlaybackBackend};
    use crate::early::{EarlyTranscriber, EarlybirdStream, LineJoin};
    use crate::silent_words::MotionTemplate;
    use crate::speak::{RecordingTtsBackend, Speaker};
    use crate::stt::{FakeStt, OffStt, SttHttpTransport, SttProvider, SttProviderRegistry};
    use std::time::Duration;

    #[test]
    fn chimes_matrix_synthesis_48khz_policy_and_async_player() {
        let cat = load_chimes_catalog_value(None).unwrap();
        let sd_cat = load_sound_design_catalog_value(None).unwrap();

        let profile = json!({
            "master_volume": 0.8,
            "matrix": [
                {"actor": "*", "event": "done", "sound": "chime:soft-marimba"},
                {"actor": "team:voice", "event": "done", "sound": "chime:gentle-bell"},
                {"actor": "actor:codex", "event": "done", "sound": "chime:water-drop", "pan": -0.5}
            ]
        });

        // Specificity: exact actor > group > wildcard
        let res = resolve_chime(
            "actor:codex",
            "done",
            Some(&profile),
            None,
            &["team:voice".to_string()],
            None,
            &cat,
            &sd_cat,
        );
        assert!(res.should_play);
        assert_eq!(res.sound_ref.as_deref(), Some("chime:water-drop"));
        assert_eq!(res.pan, -0.5);

        // DND suppresses playback
        let dnd = resolve_chime(
            "actor:codex",
            "done",
            Some(&profile),
            Some(&json!({"state": "dnd", "allow_chimes": false})),
            &[],
            None,
            &cat,
            &sd_cat,
        );
        assert!(!dnd.should_play);
        assert_eq!(dnd.reason, "availability_suppressed");

        // real_sound_only blocks procedural chimes
        let strict_profile = json!({
            "sound_policy": "real_sound_only",
            "default_sound": "chime:soft-marimba"
        });
        let blocked = resolve_chime(
            "actor:a",
            "done",
            Some(&strict_profile),
            None,
            &[],
            None,
            &cat,
            &sd_cat,
        );
        assert!(!blocked.should_play);
        assert_eq!(blocked.reason, "real_sound_policy_blocked_procedural");

        // 48kHz stereo chime synthesis + WAV roundtrip
        let spec = res.spec.as_ref().unwrap();
        let (pcm, sr, ch) = synthesize_chime_pcm(spec, 48_000, 0.7, -0.5, false).unwrap();
        assert_eq!(sr, 48_000);
        assert_eq!(ch, 2);
        assert!(pcm.len() > 4000);
        let wav = encode_wav_bytes(&pcm, sr, ch);
        let (dec_pcm, dec_sr, dec_ch) = decode_wav_bytes_to_pcm(&wav).unwrap();
        assert_eq!(dec_sr, 48_000);
        assert_eq!(dec_ch, 2);
        assert_eq!(dec_pcm, pcm);

        // Non-blocking ChimePlayer
        let backend = Arc::new(RecordingPlaybackBackend::default());
        let player = ChimePlayer::new(
            Some(cat),
            Some(sd_cat),
            backend.clone(),
            16,
            Some(48_000),
        )
        .unwrap();
        let played = player
            .play_for_event("actor:codex", "done", Some(&profile), None, &[], None, true)
            .unwrap();
        assert_eq!(played["queued"], true);
        assert!(player.wait_idle(Duration::from_secs(1)));
        assert_eq!(backend.played.lock().unwrap().len(), 1);
        player.close();

        // Loopback SSRF check
        assert!(validate_loopback_endpoint("http://127.0.0.1:8001/release_task").is_ok());
        assert_eq!(
            validate_loopback_endpoint("https://evil.example.com/sfx")
                .unwrap_err()
                .code_string(),
            "NON_LOOPBACK_ENDPOINT"
        );
    }

    #[test]
    fn botless_recorder_enforces_consent_no_bot_and_writes_provenance() {
        // Refuses missing consent
        let err = BotlessMeetingRecorder::new("s1", "Sync", None, false, None).unwrap_err();
        assert_eq!(err.code_string(), "CONSENT_REQUIRED");

        // Refuses bot join fail-closed
        let consent = json!({
            "consent_grant_id": "grant-123",
            "granted_by_actor_id": "actor:jibran",
            "scope": "meeting_recording"
        });
        let bot_err =
            BotlessMeetingRecorder::new("s1", "Sync", Some(consent.clone()), true, None)
                .unwrap_err();
        assert_eq!(bot_err.code_string(), "BOT_JOIN_FORBIDDEN");

        // Valid dual-stream capture + stereo WAV + provenance
        let mut rec =
            BotlessMeetingRecorder::new("s1", "Design Sync", Some(consent), false, None).unwrap();
        let mic_frame = vec![0x10u8, 0x01, 0x20, 0x02];
        let loop_frame = vec![0x30u8, 0x03, 0x40, 0x04, 0x50, 0x05];
        rec.ingest_pcm16_frame("local_mic", &mic_frame).unwrap();
        rec.ingest_pcm16_frame("system_loopback", &loop_frame).unwrap();
        rec.record_turn("local_mic", "actor:jibran", 0.0, 500.0, "Ship it")
            .unwrap();

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("botless-test-{}-{nanos}", std::process::id()));
        let wav_path = dir.join("meeting.wav");
        let summary = rec.finalize_to_wav(&wav_path).unwrap();
        assert_eq!(summary["bot_joined"], false);
        assert!(wav_path.is_file());
        let prov_path = std::path::PathBuf::from(format!("{}.made-from.json", wav_path.display()));
        assert!(prov_path.is_file());
        let wav_bytes = std::fs::read(&wav_path).unwrap();
        let (pcm, sr, ch) = decode_wav_bytes_to_pcm(&wav_bytes).unwrap();
        assert_eq!(sr, 16_000);
        assert_eq!(ch, 2);
        assert_eq!(pcm.len(), 3 * 4);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn output_device_latency_estimator_and_coreaudio_probe() {
        let (total, ms) = compute_route_latency_ms(240, 64, 512, 144, 48_000.0);
        assert_eq!(total, 960);
        assert!((ms - 20.0).abs() < 1e-6);

        // Live macOS CoreAudio probe must never panic even on headless runners
        let _routes = all_output_routes();
        let _default = output_route_info(None);
        let _tran = output_transport();
    }

    struct MockHttpTransport {
        status: u16,
        body: Vec<u8>,
    }

    impl SttHttpTransport for MockHttpTransport {
        fn post(
            &self,
            _url: &str,
            _headers: &[(String, String)],
            _content_type: &str,
            _body: &[u8],
            _timeout: Duration,
        ) -> Result<(u16, Vec<u8>), crate::error::LiveAudioError> {
            Ok((self.status, self.body.clone()))
        }
    }

    #[test]
    fn stt_open_data_registry_loopback_and_protocols() {
        assert_eq!(normalize_language(Some("pt_BR")).unwrap(), "pt");
        assert_eq!(normalize_language(Some("auto")).unwrap(), "");
        assert!(normalize_language(Some("english-us")).is_err());
        assert_eq!(language_name(Some("es")).unwrap(), "Spanish");

        assert_eq!(
            loopback_url("http://127.0.0.1:8080/v1/").unwrap(),
            "http://127.0.0.1:8080/v1"
        );
        // Literal IP only: localhost must be refused (matches stt.py)
        assert_eq!(
            loopback_url("http://localhost:8080/v1")
                .unwrap_err()
                .code_string(),
            "NON_LOOPBACK_ENDPOINT"
        );
        assert!(voice_stays_local("whisper-local:small", &[]));
        assert!(voice_stays_local("parakeet:v3", &[]));
        assert!(!voice_stays_local("openai:gpt-4o-mini-transcribe", &[]));

        let mut reg = SttProviderRegistry::new();
        assert_eq!(
            reg.get("off")
                .unwrap()
                .transcribe(&[0u8; 320], 16_000)
                .unwrap_err()
                .code_string(),
            "SPEECH_OFF"
        );

        let mock = Arc::new(MockHttpTransport {
            status: 200,
            body: br#"{"text":"hello from mock whisper"}"#.to_vec(),
        });
        let spec = SttProviderSpec {
            id: "local-w".to_string(),
            vendor: "whisper-local".to_string(),
            model: "whisper-1".to_string(),
            protocol: "loopback_whisper".to_string(),
            base_url: "http://127.0.0.1:9001/v1".to_string(),
            path: String::new(),
            api_key: None,
            keyless: true,
            language: "en".to_string(),
            max_seconds: None,
            timeout_s: 10.0,
            extra: Default::default(),
        };
        reg.register_from_spec(spec, Some(mock)).unwrap();
        let tr = reg
            .get("local-w")
            .unwrap()
            .transcribe(&vec![0u8; 48_000], 24_000)
            .unwrap();
        assert_eq!(tr.text, "hello from mock whisper");

        // Capped duration guard before upload
        let capped = DataDrivenHttpStt::new(
            SttProviderSpec {
                id: "cap".to_string(),
                vendor: "deepseek".to_string(),
                model: "asr".to_string(),
                protocol: "capped_multipart".to_string(),
                base_url: "http://127.0.0.1:9999".to_string(),
                path: String::new(),
                api_key: Some("k".to_string()),
                keyless: false,
                language: String::new(),
                max_seconds: Some(1.0),
                timeout_s: 5.0,
                extra: Default::default(),
            },
            Arc::new(MockHttpTransport {
                status: 200,
                body: b"{}".to_vec(),
            }),
        )
        .unwrap();
        let too_long = capped.transcribe(&vec![0u8; 64_000], 16_000).unwrap_err();
        assert_eq!(too_long.code_string(), "AUDIO_TOO_LONG");

        let _ = OffStt.name();
    }

    #[test]
    fn speak_voice_tier_policy_hold_release_and_echo_check() {
        let backend = Arc::new(RecordingTtsBackend::default());
        let mut spk = Speaker::new(
            "http://127.0.0.1:8787",
            "record:voice:kokoro-af_alloy",
            backend.clone(),
            None,
        )
        .unwrap();

        // Paid voice without picked_by_user falls back to local free voice
        spk.say("Hello world from mac", Some("elevenlabs:rachel"), false, Some("codex"))
            .unwrap();
        let ev = spk.last_voice_policy_event.as_ref().unwrap();
        assert!(!ev.allowed);
        assert_eq!(ev.effective_voice, "record:voice:kokoro-af_alloy");

        // Own voice echo detection catches spoken line
        assert!(spk.own_voice("hello world from mac", None));
        assert!(!spk.own_voice("completely different person request", None));

        // Hold queues lines, release replays in FIFO order
        spk.hold().unwrap();
        assert!(!spk.say("First queued", None, false, None).unwrap());
        assert!(!spk.say("Second queued", None, false, None).unwrap());
        let replayed = spk.release().unwrap();
        assert_eq!(replayed, 2);
        assert_eq!(backend.calls.lock().unwrap().len(), 3);
    }

    #[test]
    fn early_transcriber_line_join_speech_speed_and_silent_words() {
        assert!(early_enabled(Some("auto"), "whisper-local:small", &[]).unwrap());
        assert!(!early_enabled(Some("auto"), "openai:whisper-1", &[]).unwrap());
        assert!(early_enabled(Some("on"), "openai:whisper-1", &[]).unwrap());
        assert!(!early_enabled(Some("off"), "whisper-local:small", &[]).unwrap());

        let fake = Arc::new(FakeStt::new("open the terminal window now"));
        let mut et = EarlyTranscriber::new(fake.clone(), 16_000).with_pause_ms(60);
        // Loud 60ms burst followed by 90ms silence
        let loud: Vec<u8> = (0..960)
            .flat_map(|i| {
                let s = (((i as f64) * 0.2).sin() * 12000.0) as i16;
                s.to_le_bytes()
            })
            .collect();
        let quiet = vec![0u8; 1600 * 2];
        let mut full = loud.clone();
        assert!(et.feed(&loud, &full).is_none());
        full.extend_from_slice(&quiet);
        let _ = et.feed(&quiet, &full);
        assert!(et.is_pending());
        let taken = et.take().unwrap();
        assert!(!taken.is_empty());
        assert_eq!(et.stats.used, 1);

        // EarlybirdStream (80 ms chunk threshold -> 60ms buffers, 120ms emits)
        let mut eb = EarlybirdStream::new(fake, 80, 2);
        assert!(eb.feed_pcm16(&loud, 16_000).is_empty());
        let u1 = eb.feed_pcm16(&loud, 16_000);
        assert!(!u1.is_empty());
        let fin = eb.finish(16_000);
        assert!(fin.committed);

        // LineJoin
        let mut lj = LineJoin::new(2.0);
        lj.hold("check", vec![1, 2], 10.0);
        assert_eq!(lj.wait_s(10.5), Some(1.5));
        let (joined_txt, joined_pcm) = lj.join("the build", &[3, 4]);
        assert_eq!(joined_txt, "check the build");
        assert_eq!(joined_pcm, vec![1, 2, 3, 4]);

        // Speech speed grammar
        let data = SpeechSpeedData::default();
        let seats = vec!["Codex".to_string(), "Claude".to_string()];
        let cmd = speech_speed::parse("Hey Codex speak at 2.5x", &seats, &data).unwrap();
        assert_eq!(cmd.path, "speech.seat.Codex");
        assert_eq!(cmd.action, "set");
        assert_eq!(cmd.value, Some(2.5));
        assert_eq!(
            speech_speed::reply(&cmd, &data, Some(2.5)),
            "Codex now speaks at 2.5 times natural speed."
        );

        let join_cmd = speech_speed::parse("put claude in the fast group", &seats, &data).unwrap();
        assert_eq!(join_cmd.kind, "join");
        assert_eq!(join_cmd.group.as_deref(), Some("speech.group.fast"));

        // Silent words
        let model = SilentWordsModel {
            threshold: 0.90,
            templates: vec![MotionTemplate {
                label: "stop".to_string(),
                words: "stop everything".to_string(),
                centroid: vec![1.0, 0.0, 0.0],
            }],
        };
        let accepted = classify_motion_take(&[0.99, 0.05, 0.0], &model);
        assert!(accepted.accepted);
        assert_eq!(accepted.words.as_deref(), Some("stop everything"));
        let rejected = classify_motion_take(&[0.0, 1.0, 0.0], &model);
        assert!(!rejected.accepted);
    }

    #[test]
    fn ffi_bounds_prevent_oom_and_nan_panics() {
        // 1. Oversized pcm_bytes rejected before allocation
        let oom_req = json!({
            "op": "stt_preview_request",
            "spec": {
                "id": "w", "vendor": "whisper-local", "model": "whisper-1",
                "protocol": "loopback_whisper", "base_url": "http://127.0.0.1:9001/v1"
            },
            "pcm_bytes": 100_000_000u64
        })
        .to_string();
        let out = handle_voice_ops_json(&oom_req);
        assert_eq!(out["ok"], false);
        assert_eq!(out["code"], "CONFIG_VALIDATION");

        // 2. Oversized chime duration rejected before Vec allocation
        let huge_spec = json!({
            "notes": [{"freq_hz": 440.0, "start_ms": 0.0, "duration_ms": 120_000.0}]
        });
        assert!(synthesize_chime_pcm(&huge_spec, 48_000, 0.5, 0.0, false).is_err());

        // 3. Out-of-bounds chime sample_rate rejected
        let ok_spec = json!({"notes": [{"freq_hz": 440.0, "duration_ms": 50.0}]});
        assert!(synthesize_chime_pcm(&ok_spec, 1_000_000, 0.5, 0.0, false).is_err());
        assert!(synthesize_chime_pcm(&ok_spec, 100, 0.5, 0.0, false).is_err());

        // 4. NaN / Inf timeout_s clamped safely without panic
        let d_nan = crate::stt::safe_timeout_duration(f64::NAN);
        assert_eq!(d_nan, Duration::from_secs(30));
        let d_inf = crate::stt::safe_timeout_duration(f64::INFINITY);
        assert_eq!(d_inf, Duration::from_secs(30));
        let d_hi = crate::stt::safe_timeout_duration(99999.0);
        assert_eq!(d_hi, Duration::from_secs(600));
    }

    #[test]
    fn speaker_preserves_picked_by_user_reply_playback_line_clock_and_data_echo_policy() {
        use crate::speak::{EchoSuppressionPolicy, LineClock, ReplyPlayback};

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("speak-v22-test-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();

        let backend = Arc::new(RecordingTtsBackend::default());
        let playback = Arc::new(ReplyPlayback::in_data_dir(&dir));
        let mut policy = EchoSuppressionPolicy::default();
        policy.thresholds.lexical_share_default = 0.80;

        let mut spk = Speaker::new(
            "http://127.0.0.1:8787",
            "record:voice:kokoro-af_alloy",
            backend.clone(),
            None,
        )
        .unwrap()
        .with_playback(playback.clone())
        .with_timing_dir(&dir)
        .with_echo_policy(policy);

        // Preserve voice_picked_by_user across hold() -> release()!
        spk.hold().unwrap();
        assert!(!spk
            .say("Paid line while held", Some("elevenlabs:rachel"), true, Some("lead"))
            .unwrap());
        let replayed = spk.release().unwrap();
        assert_eq!(replayed, 1);
        let calls = backend.calls.lock().unwrap();
        assert_eq!(calls[0].1.as_deref(), Some("elevenlabs:rachel"));
        drop(calls);

        // LineClock writes say_sent, say_headers, timing JSONL row
        let mut clock = LineClock::new("line-1");
        assert!(spk
            .say_with_options("Timed line", None, false, None, None, Some(&mut clock))
            .unwrap());
        assert!(clock.has_mark("say_sent"));
        assert!(clock.has_mark("say_headers"));
        assert!(dir.join("timing").join("lines.jsonl").is_file());

        // ReplyPlayback multi-device attention handoff (iphone holds -> mac waits -> touch("mac") drains & acks)
        playback.touch("iphone").unwrap();
        assert!(!spk
            .say_with_options("Part one", None, false, None, Some("rep-1"), None)
            .unwrap());
        assert!(playback.next_part("rep-1").is_some());
        let drained = spk.touch("mac").unwrap();
        assert_eq!(drained, 1);
        assert!(playback.next_part("rep-1").is_none());

        // DATA-driven EchoSuppressionPolicy LocalVQE barge-in override
        let barge = spk.check_echo(
            "Timed line",
            Some(&json!({"speaker_rms": 0.1, "mic_rms": 0.2, "local_vqe_active": true})),
        );
        assert!(!barge.is_echo);
        assert_eq!(barge.decision, "allow_barge_in");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn loopback_http_tts_chime_generator_probe_local_chunked_and_speed_heard() {
        use crate::chimes::{ChimeGenerator, LoopbackHttpChimeGenerator};
        use crate::speak::{HttpTtsBackend, TtsBackend};
        use crate::stt::decode_chunked_body;
        use std::io::{Read, Write};
        use std::net::TcpListener;

        // Verify chunked decoder directly
        let decoded = decode_chunked_body(b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n").unwrap();
        assert_eq!(decoded, b"hello world");

        // Spin up a real ephemeral loopback HTTP/1.1 server handling 5 sequential requests
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let base_url = format!("http://127.0.0.1:{}", addr.port());

        let server = std::thread::spawn(move || {
            for _ in 0..5 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                let (status, body, chunked) = if first_line.starts_with("GET /models") {
                    ("200 OK", r#"{"data":[{"id":"whisper-1"}]}"#.to_string(), false)
                } else if first_line.starts_with("POST /v1/audio/say") {
                    ("200 OK", r#"{"spoken":true,"detail":"ok"}"#.to_string(), true)
                } else if first_line.starts_with("GET /v1/audio/voices") {
                    (
                        "200 OK",
                        r#"{"voices":[{"id":"kokoro-af","name":"Alloy","default":true}]}"#.to_string(),
                        false,
                    )
                } else if first_line.starts_with("POST /v1/audio/speed/set") {
                    ("200 OK", r#"{"ok":true,"speed":2.0}"#.to_string(), false)
                } else if first_line.starts_with("POST /gen") {
                    let wav = encode_wav_bytes(&[0u8; 64], 24_000, 1);
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        wav.len()
                    );
                    let _ = stream.write_all(resp.as_bytes());
                    let _ = stream.write_all(&wav);
                    let _ = stream.flush();
                    let _ = stream.shutdown(std::net::Shutdown::Write);
                    continue;
                } else {
                    ("404 Not Found", "{}".to_string(), false)
                };
                if chunked {
                    let resp = format!(
                        "HTTP/1.1 {status}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{body}\r\n0\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes());
                } else {
                    let resp = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes());
                }
                let _ = stream.flush();
                let _ = stream.shutdown(std::net::Shutdown::Write);
            }
        });

        // 1. probe_local
        let probe = probe_local(&base_url, 2.0);
        assert!(probe.starts_with("answers at "), "got: {probe}");

        // 2. HttpTtsBackend say (chunked response!) & voices
        let tts = HttpTtsBackend::new(3.0);
        let (spoken, detail) = tts.say(&base_url, "Hello loopback", Some("kokoro-af")).unwrap();
        assert!(spoken && detail == "ok");
        let voices = tts.voices(&base_url).unwrap();
        assert_eq!(voices.len(), 1);
        assert_eq!(voices[0].id, "kokoro-af");

        // 3. speech_speed::heard HTTP apply
        let speed_rep = speech_speed::heard(
            "Codex speak at 2x",
            &base_url,
            &["Codex".to_string()],
            None,
            &SpeechSpeedData::default(),
            3.0,
        )
        .unwrap()
        .expect("should match speed command");
        assert!(speed_rep.text.contains("2 times"));

        // 4. LoopbackHttpChimeGenerator
        let gen = LoopbackHttpChimeGenerator::new(Some(format!("{base_url}/gen")), 3.0);
        let mat = gen.generate(&json!({"prompt": "soft wood click"})).unwrap();
        assert_eq!(mat.sample_rate, 24_000);
        assert_eq!(mat.pcm.len(), 64);

        server.join().unwrap();
    }

    #[test]
    fn early_transcriber_is_non_blocking_and_silent_words_fails_closed_when_unattached() {
        struct SlowStt;
        impl SttProvider for SlowStt {
            fn name(&self) -> String {
                "slow".to_string()
            }
            fn key_missing(&self) -> bool {
                false
            }
            fn transcribe(&self, _pcm: &[u8], _rate: u32) -> Result<crate::stt::SttTranscript, crate::error::LiveAudioError> {
                std::thread::sleep(Duration::from_millis(80));
                Ok(crate::stt::SttTranscript {
                    text: "background transcript".to_string(),
                    provider: "slow".to_string(),
                    latency_ms: 80.0,
                    audio_seconds: 0.2,
                    language: "en".to_string(),
                })
            }
        }

        let mut et = EarlyTranscriber::new(Arc::new(SlowStt), 16_000).with_pause_ms(60);
        let loud: Vec<u8> = (0..960)
            .flat_map(|i| ((((i as f64) * 0.2).sin() * 12000.0) as i16).to_le_bytes())
            .collect();
        let quiet = vec![0u8; 1600 * 2];
        let mut full = loud.clone();
        et.feed(&loud, &full);
        full.extend_from_slice(&quiet);

        let t0 = std::time::Instant::now();
        let _ = et.feed(&quiet, &full);
        // Must return far faster than SlowStt's 80 ms sleep!
        assert!(
            t0.elapsed() < Duration::from_millis(40),
            "feed() blocked audio frame path: {:?}",
            t0.elapsed()
        );
        let taken = et.take().expect("take() joins background worker");
        assert_eq!(taken, "background transcript");

        // Silent words unattached runner fails closed
        let sw_err = crate::silent_words::read_silent_words("model.json", 2.0, None).unwrap_err();
        assert_eq!(sw_err.code_string(), "SILENT_WORDS_REJECTED");

        // Turn detectors config default loads cleanly
        let td = load_turn_detectors_config(None).unwrap();
        assert_eq!(td.smart_turn.sample_rate, 16_000);
        assert_eq!(td.earlybird.chunk_ms, 80);
    }
}
