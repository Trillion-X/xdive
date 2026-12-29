//! Open-Registered Wire Dialects (`Pattern 81`) + Non-Blocking Concurrent `ToolWorkerPool`.
//!
//! Dialects registered in `default_transport_registry()`:
//! - `local_cascade_inproc`   — 100% offline $0/min local duplex pipeline bridge
//! - `openai_realtime_ws`     — DATA-driven codec serving `gpt_live`, `qwen_omni_ws`,
//!                              `local_omni_ws`, `amphion_live`, `gander`, and any runtime-injected
//!                              adapter sharing `wire_dialect: "openai_realtime_ws"`
//! - `gemini_bidi_ws`         — `BidiGenerateContent` with `NON_BLOCKING` tools, `goAway` rotation,
//!                              and `!std::mem::take(&mut self.interrupted)` `turnComplete` race guard
//! - `gemini_interactions_ws` — Live Interactions with `store: false`, 100 ms `Condvar` zero-PCM
//!                              silence keepalive, duplex barge-in synthesis, and race guard

use super::transport::{
    AudioChunk, AudioRing, CircuitBreaker, CredentialProvider, LatestFrameMailbox, LiveToolSpec,
    LiveUsageDelta, RealtimeEvent, RealtimeEventReceiver, RealtimeSessionMetrics,
    RealtimeTransport, ToolCallDedup, TransportAdapterDescriptor, TransportCatalog,
    TransportError, TransportRegistry, TxWakeup, VideoFrame,
};
use super::ws_client::{
    base64_decode, base64_encode, connect_ws, read_server_ws_frame, spawn_tls_io_actor,
    ClientWsStream, ControlCmd, Pattern60Sender, Pattern60WriterConfig, WsMessage,
};
use crate::voice::clause_fsm::TurnCancelToken;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Wire Dialect Codec Trait (Zero Closed Vendor Enums)
// ---------------------------------------------------------------------------

pub trait DialectCodec: Send + Sync {
    fn setup_message(
        &self,
        desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        resume_handle: Option<&str>,
    ) -> Value;

    fn encode_audio(&self, desc: &TransportAdapterDescriptor, chunk: &AudioChunk) -> Option<String>;
    fn encode_video(&self, desc: &TransportAdapterDescriptor, frame: &VideoFrame) -> Option<String>;
    fn encode_text(&self, desc: &TransportAdapterDescriptor, text: &str) -> Option<String>;
    fn encode_tool_result(
        &self,
        desc: &TransportAdapterDescriptor,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Vec<String>;
    fn encode_cancel(&self, desc: &TransportAdapterDescriptor, reason: &str) -> Option<String>;
    fn build_keepalive(&self, desc: &TransportAdapterDescriptor) -> Option<String>;

    /// Decode one inbound JSON text frame into 0..N normalized `RealtimeEvent`s, optionally
    /// updating `state.resume_handle` or signalling `state.needs_reconnect`.
    fn decode_text(
        &self,
        desc: &TransportAdapterDescriptor,
        raw: &str,
        state: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent>;
}

#[derive(Debug, Default)]
pub struct DialectDecodeState {
    pub interrupted: bool,
    pub resume_handle: Option<String>,
    pub needs_reconnect: bool,
    pub reconnect_reason: Option<String>,
    pub audio_appended: bool,
    pub sent_image_item_ids: Vec<String>,
    pub next_item_seq: u64,
}

impl DialectDecodeState {
    /// Guard against trailing `turnComplete` arriving right after `interrupted`
    /// (`!std::mem::take(&mut self.interrupted)` invariant from DeskDive `gemini_live.rs`).
    pub fn should_emit_turn_complete(&mut self) -> bool {
        !std::mem::take(&mut self.interrupted)
    }
}

fn build_auth_headers(
    desc: &TransportAdapterDescriptor,
    creds: &Arc<dyn CredentialProvider>,
) -> Result<Vec<(String, String)>, TransportError> {
    let key_name = desc.endpoint.credential_name.trim();
    let header = desc.endpoint.auth_header.trim();
    if header.is_empty() || desc.endpoint.auth_scheme.eq_ignore_ascii_case("none") {
        return Ok(Vec::new());
    }
    if key_name.is_empty() {
        return Ok(Vec::new());
    }
    let secret = creds.resolve(key_name)?;
    let value = match desc.endpoint.auth_scheme.to_ascii_lowercase().as_str() {
        "bearer" => format!("Bearer {secret}"),
        _ => secret,
    };
    Ok(vec![(header.to_string(), value)])
}

// ---------------------------------------------------------------------------
// 1. OpenAI Realtime WS Dialect (also serves Qwen / Local Omni / Amphion / Gander / custom DATA)
// ---------------------------------------------------------------------------

pub struct OpenAiRealtimeDialect;

impl DialectCodec for OpenAiRealtimeDialect {
    fn setup_message(
        &self,
        desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        _resume_handle: Option<&str>,
    ) -> Value {
        let ev_type = if desc.session_policy.setup_event_type.is_empty() {
            "session.update"
        } else {
            desc.session_policy.setup_event_type.as_str()
        };
        let tool_defs: Vec<Value> = tools
            .iter()
            .map(|t| {
                json!({
                    "type": "function",
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                })
            })
            .collect();
        let mut session = json!({
            "instructions": system_prompt,
            "modalities": ["audio", "text"],
            "input_audio_format": "pcm16",
            "output_audio_format": "pcm16",
            "tools": tool_defs,
            "tool_choice": "auto",
            "turn_detection": {
                "type": "server_vad",
                "silence_duration_ms": desc.session_policy.server_vad_silence_ms.unwrap_or(300),
            }
        });
        if let Some(ref model) = desc.session_policy.input_transcription_model {
            session["input_audio_transcription"] = json!({ "model": model });
        }
        json!({
            "type": ev_type,
            "session": session,
        })
    }

    fn encode_audio(&self, _desc: &TransportAdapterDescriptor, chunk: &AudioChunk) -> Option<String> {
        Some(
            json!({
                "type": "input_audio_buffer.append",
                "audio": base64_encode(&chunk.pcm16_le),
            })
            .to_string(),
        )
    }

    fn encode_video(&self, desc: &TransportAdapterDescriptor, frame: &VideoFrame) -> Option<String> {
        let b64 = base64_encode(&frame.jpeg_bytes);
        if let Some(ref append_ev) = desc.session_policy.image_append_event {
            if !append_ev.is_empty() {
                return Some(
                    json!({
                        "type": append_ev,
                        "image": b64,
                    })
                    .to_string(),
                );
            }
        }
        Some(
            json!({
                "type": "conversation.item.create",
                "item": {
                    "type": "message",
                    "role": "user",
                    "content": [{
                        "type": "input_image",
                        "image_url": format!("data:{};base64,{b64}", frame.mime_type),
                    }]
                }
            })
            .to_string(),
        )
    }

    fn encode_text(&self, _desc: &TransportAdapterDescriptor, text: &str) -> Option<String> {
        Some(
            json!({
                "type": "conversation.item.create",
                "item": {
                    "type": "message",
                    "role": "user",
                    "content": [{ "type": "input_text", "text": text }]
                }
            })
            .to_string(),
        )
    }

    fn encode_tool_result(
        &self,
        desc: &TransportAdapterDescriptor,
        call_id: &str,
        _name: &str,
        result: &Value,
        is_error: bool,
    ) -> Vec<String> {
        let output = if is_error {
            json!({ "ok": false, "error": result }).to_string()
        } else {
            result.to_string()
        };
        let mut out = vec![json!({
            "type": "conversation.item.create",
            "item": {
                "type": "function_call_output",
                "call_id": call_id,
                "output": output,
            }
        })
        .to_string()];
        if desc.session_policy.send_response_create_on_tool_result {
            out.push(json!({ "type": "response.create" }).to_string());
        }
        out
    }

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, _reason: &str) -> Option<String> {
        Some(json!({ "type": "response.cancel" }).to_string())
    }

    fn build_keepalive(&self, _desc: &TransportAdapterDescriptor) -> Option<String> {
        None
    }

    fn decode_text(
        &self,
        desc: &TransportAdapterDescriptor,
        raw: &str,
        state: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent> {
        let Ok(v) = serde_json::from_str::<Value>(raw) else {
            return Vec::new();
        };
        let ev_type = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
        let custom_fc = desc
            .session_policy
            .function_call_event
            .as_deref()
            .unwrap_or("response.function_call_arguments.done");

        if ev_type == custom_fc || ev_type == "response.function_call_arguments.done" {
            let call_id = v
                .get("call_id")
                .or_else(|| v.get("id"))
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string();
            let name = v
                .get("name")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string();
            let args = match v.get("arguments") {
                Some(Value::String(s)) => serde_json::from_str(s).unwrap_or_else(|_| json!({ "raw": s })),
                Some(other) => other.clone(),
                None => json!({}),
            };
            if !call_id.is_empty() && !name.is_empty() {
                return vec![RealtimeEvent::ToolCall { call_id, name, args }];
            }
            return Vec::new();
        }

        match ev_type {
            "session.created" | "session.updated" => {
                let sref = v
                    .get("session")
                    .and_then(|s| s.get("id"))
                    .and_then(|x| x.as_str())
                    .map(String::from);
                vec![RealtimeEvent::SessionReady {
                    session_ref: sref,
                    resumed: false,
                }]
            }
            "response.audio.delta" | "response.output_audio.delta" => {
                if let Some(b64) = v.get("delta").and_then(|x| x.as_str()) {
                    if let Ok(pcm) = base64_decode(b64) {
                        return vec![RealtimeEvent::AudioOut {
                            pcm16_le: pcm,
                            sample_rate_hz: desc.output_audio_rate,
                        }];
                    }
                }
                Vec::new()
            }
            "response.audio_transcript.delta" | "response.output_audio_transcript.delta" => {
                let text = v.get("delta").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if text.is_empty() {
                    Vec::new()
                } else {
                    vec![RealtimeEvent::TranscriptOut {
                        text,
                        is_final: false,
                    }]
                }
            }
            "response.audio_transcript.done" | "response.output_audio_transcript.done" => {
                let text = v
                    .get("transcript")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                if text.is_empty() {
                    Vec::new()
                } else {
                    vec![RealtimeEvent::TranscriptOut {
                        text,
                        is_final: true,
                    }]
                }
            }
            "conversation.item.input_audio_transcription.completed" => {
                let text = v
                    .get("transcript")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                if text.is_empty() {
                    Vec::new()
                } else {
                    vec![RealtimeEvent::TranscriptIn {
                        text,
                        is_final: true,
                    }]
                }
            }
            "input_audio_buffer.speech_started" => {
                state.interrupted = true;
                vec![
                    RealtimeEvent::UserActivity { active: true },
                    RealtimeEvent::Interrupted {
                        source: "server".to_string(),
                    },
                ]
            }
            "input_audio_buffer.speech_stopped" => {
                vec![RealtimeEvent::UserActivity { active: false }]
            }
            "response.cancelled" | "response.interrupted" => {
                state.interrupted = true;
                vec![RealtimeEvent::Interrupted {
                    source: "server".to_string(),
                }]
            }
            // It has heard them and can't answer. Its maker says why, for example that the account has no credit.
            "response.done" if v["response"]["status"] == "failed" => {
                state.should_emit_turn_complete();
                let why = &v["response"]["status_details"]["error"];
                vec![RealtimeEvent::Error {
                    code: why["code"].as_str().or(why["type"].as_str()).unwrap_or("E_UPSTREAM").to_string(),
                    message: why["message"].as_str().unwrap_or("upstream error").to_string(),
                    retryable: false,
                    fatal: false,
                }]
            }
            "response.done" => {
                if state.should_emit_turn_complete() {
                    let mut events = Vec::new();
                    if let Some(u) = v.get("response").and_then(|r| r.get("usage")) {
                        events.push(RealtimeEvent::Usage {
                            delta: LiveUsageDelta {
                                in_text: u.get("input_tokens").and_then(|x| x.as_u64()).unwrap_or(0),
                                out_text: u.get("output_tokens").and_then(|x| x.as_u64()).unwrap_or(0),
                                ..Default::default()
                            },
                        });
                    }
                    events.push(RealtimeEvent::TurnComplete);
                    events
                } else {
                    Vec::new()
                }
            }
            "error" => {
                let msg = v
                    .get("error")
                    .and_then(|e| e.get("message"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("upstream error")
                    .to_string();
                let code = v
                    .get("error")
                    .and_then(|e| e.get("code"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("E_UPSTREAM")
                    .to_string();
                vec![RealtimeEvent::Error {
                    code,
                    message: msg,
                    retryable: true,
                    fatal: false,
                }]
            }
            _ => Vec::new(),
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Gemini BidiGenerateContent WS Dialect
// ---------------------------------------------------------------------------

pub struct GeminiBidiDialect;

impl DialectCodec for GeminiBidiDialect {
    fn setup_message(
        &self,
        desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        resume_handle: Option<&str>,
    ) -> Value {
        let model = desc.model_name();
        let behavior = desc
            .tool_policy
            .declaration_behavior
            .as_deref()
            .unwrap_or("NON_BLOCKING");
        let decls: Vec<Value> = tools
            .iter()
            .map(|t| {
                json!({
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                    "behavior": t.behavior.as_deref().unwrap_or(behavior),
                })
            })
            .collect();
        let mut setup = json!({
            "model": if model.starts_with("models/") { model } else { format!("models/{model}") },
            "systemInstruction": { "parts": [{ "text": system_prompt }] },
            "generationConfig": {
                "responseModalities": ["AUDIO"],
            },
            "tools": [{ "functionDeclarations": decls }],
        });
        if desc.session_policy.enable_context_compression {
            setup["contextWindowCompression"] = json!({ "slidingWindow": {} });
        }
        if desc.session_policy.enable_session_resumption {
            setup["sessionResumption"] = match resume_handle {
                Some(h) if !h.is_empty() => json!({ "handle": h }),
                _ => json!({}),
            };
        }
        if let Some(ref ah) = desc.session_policy.activity_handling {
            setup["realtimeInputConfig"] = json!({ "activityHandling": ah });
        }
        json!({ "setup": setup })
    }

    fn encode_audio(&self, desc: &TransportAdapterDescriptor, chunk: &AudioChunk) -> Option<String> {
        let rate = if chunk.sample_rate_hz > 0 {
            chunk.sample_rate_hz
        } else {
            desc.audio_rate
        };
        Some(
            json!({
                "realtimeInput": {
                    "audio": {
                        "data": base64_encode(&chunk.pcm16_le),
                        "mimeType": format!("audio/pcm;rate={rate}"),
                    }
                }
            })
            .to_string(),
        )
    }

    fn encode_video(&self, _desc: &TransportAdapterDescriptor, frame: &VideoFrame) -> Option<String> {
        Some(
            json!({
                "realtimeInput": {
                    "video": {
                        "data": base64_encode(&frame.jpeg_bytes),
                        "mimeType": frame.mime_type,
                    }
                }
            })
            .to_string(),
        )
    }

    fn encode_text(&self, _desc: &TransportAdapterDescriptor, text: &str) -> Option<String> {
        Some(
            json!({
                "clientContent": {
                    "turns": [{
                        "role": "user",
                        "parts": [{ "text": text }]
                    }],
                    "turnComplete": true,
                }
            })
            .to_string(),
        )
    }

    fn encode_tool_result(
        &self,
        _desc: &TransportAdapterDescriptor,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Vec<String> {
        let resp = if is_error {
            json!({ "ok": false, "error": result })
        } else {
            result.clone()
        };
        vec![json!({
            "toolResponse": {
                "functionResponses": [{
                    "id": call_id,
                    "name": name,
                    "response": resp,
                }]
            }
        })
        .to_string()]
    }

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, _reason: &str) -> Option<String> {
        None
    }

    fn build_keepalive(&self, _desc: &TransportAdapterDescriptor) -> Option<String> {
        None
    }

    fn decode_text(
        &self,
        desc: &TransportAdapterDescriptor,
        raw: &str,
        state: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent> {
        let Ok(v) = serde_json::from_str::<Value>(raw) else {
            return Vec::new();
        };
        let mut events = Vec::new();

        if v.get("setupComplete").is_some() {
            events.push(RealtimeEvent::SessionReady {
                session_ref: state.resume_handle.clone(),
                resumed: state.resume_handle.is_some(),
            });
        }

        if let Some(sr) = v.get("sessionResumptionUpdate") {
            if let Some(h) = sr.get("newHandle").and_then(|x| x.as_str()) {
                if !h.is_empty() {
                    state.resume_handle = Some(h.to_string());
                }
            }
        }

        if v.get("goAway").is_some() {
            state.needs_reconnect = true;
            state.reconnect_reason = Some("goAway".to_string());
            events.push(RealtimeEvent::Reconnecting {
                attempt: 1,
                reason: "goAway".to_string(),
            });
        }

        if let Some(tc) = v.get("toolCall").and_then(|x| x.get("functionCalls")).and_then(|x| x.as_array()) {
            for fc in tc {
                let call_id = fc.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let name = fc.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let args = fc.get("args").cloned().unwrap_or_else(|| json!({}));
                if !call_id.is_empty() && !name.is_empty() {
                    events.push(RealtimeEvent::ToolCall { call_id, name, args });
                }
            }
        }

        if let Some(ids) = v
            .get("toolCallCancellation")
            .and_then(|x| x.get("ids"))
            .and_then(|x| x.as_array())
        {
            let call_ids: Vec<String> = ids
                .iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect();
            if !call_ids.is_empty() {
                events.push(RealtimeEvent::ToolCancel { call_ids });
            }
        }

        if let Some(sc) = v.get("serverContent") {
            if sc.get("interrupted").and_then(|x| x.as_bool()).unwrap_or(false) {
                state.interrupted = true;
                events.push(RealtimeEvent::Interrupted {
                    source: "server".to_string(),
                });
            }
            if let Some(txt) = sc
                .get("inputTranscription")
                .and_then(|t| t.get("text"))
                .and_then(|x| x.as_str())
                .filter(|s| !s.is_empty())
            {
                events.push(RealtimeEvent::TranscriptIn {
                    text: txt.to_string(),
                    is_final: sc
                        .get("inputTranscription")
                        .and_then(|t| t.get("finished"))
                        .and_then(|x| x.as_bool())
                        .unwrap_or(false),
                });
            }
            if let Some(txt) = sc
                .get("outputTranscription")
                .and_then(|t| t.get("text"))
                .and_then(|x| x.as_str())
                .filter(|s| !s.is_empty())
            {
                events.push(RealtimeEvent::TranscriptOut {
                    text: txt.to_string(),
                    is_final: false,
                });
            }
            if let Some(parts) = sc
                .get("modelTurn")
                .and_then(|m| m.get("parts"))
                .and_then(|p| p.as_array())
            {
                for part in parts {
                    if let Some(inline) = part.get("inlineData") {
                        if let Some(b64) = inline.get("data").and_then(|x| x.as_str()) {
                            if let Ok(pcm) = base64_decode(b64) {
                                events.push(RealtimeEvent::AudioOut {
                                    pcm16_le: pcm,
                                    sample_rate_hz: desc.output_audio_rate,
                                });
                            }
                        }
                    }
                    if let Some(txt) = part.get("text").and_then(|x| x.as_str()).filter(|s| !s.is_empty()) {
                        events.push(RealtimeEvent::TranscriptOut {
                            text: txt.to_string(),
                            is_final: false,
                        });
                    }
                }
            }
            // Race guard: suppress trailing `turnComplete` if `interrupted` fired right before it!
            if sc.get("turnComplete").and_then(|x| x.as_bool()).unwrap_or(false)
                && state.should_emit_turn_complete()
            {
                events.push(RealtimeEvent::TurnComplete);
            }
        }

        events
    }
}

// ---------------------------------------------------------------------------
// 3. Gemini Live Interactions WS Dialect (`gemini_interactions_ws`)
// ---------------------------------------------------------------------------

pub struct GeminiInteractionsDialect;

impl DialectCodec for GeminiInteractionsDialect {
    fn setup_message(
        &self,
        desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        resume_handle: Option<&str>,
    ) -> Value {
        if let Some(id) = resume_handle.filter(|s| !s.is_empty()) {
            let ev = if desc.session_policy.reconnect_event_type.is_empty() {
                "interaction.connect"
            } else {
                desc.session_policy.reconnect_event_type.as_str()
            };
            return json!({
                "type": ev,
                "id": id,
            });
        }
        let ev = if desc.session_policy.setup_event_type.is_empty() {
            "interaction.create"
        } else {
            desc.session_policy.setup_event_type.as_str()
        };
        let behavior = desc
            .tool_policy
            .declaration_behavior
            .as_deref()
            .unwrap_or("NON_BLOCKING");
        let tool_defs: Vec<Value> = tools
            .iter()
            .map(|t| {
                json!({
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                    "behavior": t.behavior.as_deref().unwrap_or(behavior),
                })
            })
            .collect();
        json!({
            "type": ev,
            "model": desc.model_name(),
            "store": desc.session_policy.store.unwrap_or(false),
            "system_instruction": system_prompt,
            "tools": tool_defs,
        })
    }

    fn encode_audio(&self, desc: &TransportAdapterDescriptor, chunk: &AudioChunk) -> Option<String> {
        let rate = if chunk.sample_rate_hz > 0 {
            chunk.sample_rate_hz
        } else {
            desc.audio_rate
        };
        Some(
            json!({
                "type": "input.audio.append",
                "data": base64_encode(&chunk.pcm16_le),
                "mime_type": format!("audio/pcm;rate={rate}"),
            })
            .to_string(),
        )
    }

    fn encode_video(&self, desc: &TransportAdapterDescriptor, frame: &VideoFrame) -> Option<String> {
        let ev = if desc.video_policy.wire_event_type.is_empty() {
            "input.video.append"
        } else {
            desc.video_policy.wire_event_type.as_str()
        };
        Some(
            json!({
                "type": ev,
                "data": base64_encode(&frame.jpeg_bytes),
                "mime_type": frame.mime_type,
            })
            .to_string(),
        )
    }

    fn encode_text(&self, desc: &TransportAdapterDescriptor, text: &str) -> Option<String> {
        if !desc.session_policy.supports_text_turns {
            return None;
        }
        Some(
            json!({
                "type": "input.text.append",
                "text": text,
            })
            .to_string(),
        )
    }

    fn encode_tool_result(
        &self,
        _desc: &TransportAdapterDescriptor,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Vec<String> {
        vec![json!({
            "type": "input.tool_result",
            "call_id": call_id,
            "name": name,
            "result": if is_error { json!({ "ok": false, "error": result }) } else { result.clone() },
        })
        .to_string()]
    }

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, _reason: &str) -> Option<String> {
        None
    }

    /// 100 ms zero-PCM silence keepalive for `gemini_interactions_ws` (prevents 60 s idle timeout).
    fn build_keepalive(&self, desc: &TransportAdapterDescriptor) -> Option<String> {
        let ms = desc.session_policy.silence_keepalive_ms;
        if ms == 0 {
            return None;
        }
        let samples = ((desc.audio_rate as u64).saturating_mul(ms) / 1000).max(160) as usize;
        let zeros = vec![0u8; samples * 2];
        Some(
            json!({
                "type": "input.audio.append",
                "data": base64_encode(&zeros),
                "mime_type": format!("audio/pcm;rate={}", desc.audio_rate),
            })
            .to_string(),
        )
    }

    fn decode_text(
        &self,
        desc: &TransportAdapterDescriptor,
        raw: &str,
        state: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent> {
        let Ok(v) = serde_json::from_str::<Value>(raw) else {
            return Vec::new();
        };
        let ev_type = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
        let reconnect_ev = if desc.session_policy.reconnect_trigger_event.is_empty() {
            "interaction.requires_reconnection"
        } else {
            desc.session_policy.reconnect_trigger_event.as_str()
        };

        if ev_type == reconnect_ev {
            state.needs_reconnect = true;
            state.reconnect_reason = Some(reconnect_ev.to_string());
            return vec![RealtimeEvent::Reconnecting {
                attempt: 1,
                reason: reconnect_ev.to_string(),
            }];
        }

        match ev_type {
            "interaction.created" | "interaction.connected" => {
                if let Some(id) = v.get("id").and_then(|x| x.as_str()) {
                    if !id.is_empty() {
                        state.resume_handle = Some(id.to_string());
                    }
                }
                vec![RealtimeEvent::SessionReady {
                    session_ref: state.resume_handle.clone(),
                    resumed: ev_type == "interaction.connected",
                }]
            }
            "output.audio.delta" => {
                if let Some(b64) = v.get("data").and_then(|x| x.as_str()) {
                    if let Ok(pcm) = base64_decode(b64) {
                        return vec![RealtimeEvent::AudioOut {
                            pcm16_le: pcm,
                            sample_rate_hz: desc.output_audio_rate,
                        }];
                    }
                }
                Vec::new()
            }
            "output.transcript.start" => {
                let source = v.get("source").and_then(|x| x.as_str()).unwrap_or("");
                if source == "user" && desc.session_policy.duplex_barge_in_on_user_transcript {
                    // Synthesize client duplex barge-in since Interactions API emits no server interrupted event.
                    state.interrupted = true;
                    return vec![
                        RealtimeEvent::UserActivity { active: true },
                        RealtimeEvent::Interrupted {
                            source: "client_duplex_vad".to_string(),
                        },
                    ];
                }
                Vec::new()
            }
            "output.transcript.delta" => {
                let source = v.get("source").and_then(|x| x.as_str()).unwrap_or("model");
                let text = v.get("text").and_then(|x| x.as_str()).unwrap_or("").to_string();
                if text.is_empty() {
                    Vec::new()
                } else if source == "user" {
                    vec![RealtimeEvent::TranscriptIn {
                        text,
                        is_final: false,
                    }]
                } else {
                    vec![RealtimeEvent::TranscriptOut {
                        text,
                        is_final: false,
                    }]
                }
            }
            "output.tool_call" | "tool_call" => {
                let call_id = v
                    .get("call_id")
                    .or_else(|| v.get("id"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                let name = v.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let args = v
                    .get("args")
                    .or_else(|| v.get("arguments"))
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                if !call_id.is_empty() && !name.is_empty() {
                    vec![RealtimeEvent::ToolCall { call_id, name, args }]
                } else {
                    Vec::new()
                }
            }
            "output.interrupted" => {
                state.interrupted = true;
                vec![RealtimeEvent::Interrupted {
                    source: "server".to_string(),
                }]
            }
            "output.turn_complete" | "turn.complete" => {
                if state.should_emit_turn_complete() {
                    vec![RealtimeEvent::TurnComplete]
                } else {
                    Vec::new()
                }
            }
            _ => Vec::new(),
        }
    }
}

// ---------------------------------------------------------------------------
// Generic WebSocket RealtimeTransport Wrapper (Pattern 60 + 61 + 62 + Rotation)
// ---------------------------------------------------------------------------

struct WsTransportState {
    sender: Mutex<Option<Pattern60Sender>>,
    dedup: ToolCallDedup,
    connected: AtomicBool,
    resume_handle: Mutex<Option<String>>,
    system_prompt: Mutex<String>,
    tools: Mutex<Vec<LiveToolSpec>>,
}

pub struct WsRealtimeTransport {
    desc: TransportAdapterDescriptor,
    codec: Arc<dyn DialectCodec>,
    breaker: Arc<CircuitBreaker>,
    metrics: Arc<RealtimeSessionMetrics>,
    inner: Mutex<Option<Arc<WsTransportState>>>,
    connected: AtomicBool,
}

impl WsRealtimeTransport {
    pub fn new(
        desc: TransportAdapterDescriptor,
        codec: Arc<dyn DialectCodec>,
        breaker: Arc<CircuitBreaker>,
    ) -> Self {
        Self {
            desc,
            codec,
            breaker,
            metrics: Arc::new(RealtimeSessionMetrics::default()),
            inner: Mutex::new(None),
            connected: AtomicBool::new(false),
        }
    }

    fn writer_cfg(&self) -> Pattern60WriterConfig {
        let desc_a = self.desc.clone();
        let codec_a = Arc::clone(&self.codec);
        let desc_v = self.desc.clone();
        let codec_v = Arc::clone(&self.codec);
        let desc_k = self.desc.clone();
        let codec_k = Arc::clone(&self.codec);
        let keepalive_ms = self.desc.session_policy.silence_keepalive_ms;
        let keepalive_builder = if keepalive_ms > 0 {
            Some(Arc::new(move || {
                codec_k
                    .build_keepalive(&desc_k)
                    .filter(|s| !s.is_empty())
            }) as Arc<dyn Fn() -> Option<String> + Send + Sync>)
        } else {
            None
        };
        Pattern60WriterConfig {
            control_cap: self.desc.backpressure.control_queue_cap,
            audio_cap: self.desc.backpressure.audio_ring_cap,
            replay_max_ms: self.desc.backpressure.reconnect_mic_replay_ms,
            silence_keepalive_ms: keepalive_ms,
            keepalive_builder,
            audio_encoder: Arc::new(move |chunk| codec_a.encode_audio(&desc_a, chunk)),
            video_encoder: Arc::new(move |frame| codec_v.encode_video(&desc_v, frame)),
        }
    }
}

impl RealtimeTransport for WsRealtimeTransport {
    fn adapter_id(&self) -> &str {
        &self.desc.id
    }

    fn descriptor(&self) -> &TransportAdapterDescriptor {
        &self.desc
    }

    fn connect(
        &self,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        creds: Arc<dyn CredentialProvider>,
        cancel: TurnCancelToken,
    ) -> Result<RealtimeEventReceiver, TransportError> {
        let url = self.desc.resolve_ws_url()?;
        let headers = build_auth_headers(&self.desc, &creds)?;
        let ws = connect_ws(&url, &headers, Duration::from_secs(5))?;
        let (ev_tx, ev_rx) = mpsc::channel::<RealtimeEvent>();

        let setup_json = self
            .codec
            .setup_message(&self.desc, system_prompt, tools, None)
            .to_string();
        let max_frame_bytes = self.desc.endpoint.max_frame_bytes.max(1024 * 1024);
        let dedup_cap = self.desc.tool_policy.idempotency_cache_size.max(16);

        let st = Arc::new(WsTransportState {
            sender: Mutex::new(None),
            dedup: ToolCallDedup::new(dedup_cap),
            connected: AtomicBool::new(true),
            resume_handle: Mutex::new(None),
            system_prompt: Mutex::new(system_prompt.to_string()),
            tools: Mutex::new(tools.to_vec()),
        });

        let desc_rd = self.desc.clone();
        let codec_rd = Arc::clone(&self.codec);
        let metrics_rd = Arc::clone(&self.metrics);
        let st_rd = Arc::clone(&st);
        let breaker_rd = Arc::clone(&self.breaker);

        let sender = match ws {
            ClientWsStream::Plain { mut reader, writer } => {
                let p60 = Pattern60Sender::spawn_plain(
                    writer,
                    self.writer_cfg(),
                    Arc::clone(&self.metrics),
                );
                let _ = p60.send_control(ControlCmd::Text(setup_json));

                let ev_tx_bg = ev_tx.clone();
                let cancel_bg = cancel.clone();
                let creds_bg = Arc::clone(&creds);
                let url_bg = url.clone();
                let audio_ring_bg = Arc::clone(&p60.audio_ring);
                let ctrl_tx_swap = p60.control_tx_clone_helper();
                thread::Builder::new()
                    .name(format!("xdive-rt-rx-{}", desc_rd.id))
                    .spawn(move || {
                        let mut dstate = DialectDecodeState::default();
                        let mut frag_opcode = None;
                        let mut frag_buf = Vec::new();
                        let max_reconnects = desc_rd.session_policy.max_reconnects.unwrap_or(3);
                        let mut reconnect_attempts = 0u32;

                        while !cancel_bg.is_cancelled() && st_rd.connected.load(Ordering::Acquire) {
                            match read_server_ws_frame(
                                &mut reader,
                                max_frame_bytes,
                                &mut frag_opcode,
                                &mut frag_buf,
                            ) {
                                Ok(Some(WsMessage::Ping(p))) => {
                                    let _ = ctrl_tx_swap.try_send(ControlCmd::Pong(p));
                                }
                                Ok(Some(WsMessage::Pong(_))) => continue,
                                Ok(Some(WsMessage::Close(code, reason))) => {
                                    let _ = ev_tx_bg.send(RealtimeEvent::Closed { code, reason });
                                    break;
                                }
                                Ok(Some(WsMessage::Text(txt))) => {
                                    let events = codec_rd.decode_text(&desc_rd, &txt, &mut dstate);
                                    if let Some(ref rh) = dstate.resume_handle {
                                        if let Ok(mut g) = st_rd.resume_handle.lock() {
                                            *g = Some(rh.clone());
                                        }
                                    }
                                    for ev in events {
                                        if let RealtimeEvent::ToolCall { ref call_id, ref name, .. } = ev {
                                            metrics_rd.tool_calls.fetch_add(1, Ordering::Relaxed);
                                            if let Some(cached) = st_rd.dedup.get(call_id) {
                                                metrics_rd.tool_dedup_hits.fetch_add(1, Ordering::Relaxed);
                                                for out in codec_rd.encode_tool_result(&desc_rd, call_id, name, &cached, false) {
                                                    let _ = ctrl_tx_swap.try_send(ControlCmd::Text(out));
                                                }
                                                continue;
                                            }
                                        }
                                        let _ = ev_tx_bg.send(ev);
                                    }
                                    if dstate.needs_reconnect && reconnect_attempts < max_reconnects {
                                        dstate.needs_reconnect = false;
                                        reconnect_attempts += 1;
                                        metrics_rd.reconnects.fetch_add(1, Ordering::Relaxed);
                                        if let Ok(fresh_headers) = build_auth_headers(&desc_rd, &creds_bg) {
                                            if let Ok(ClientWsStream::Plain {
                                                reader: new_rd,
                                                writer: new_wr,
                                            }) = connect_ws(&url_bg, &fresh_headers, Duration::from_secs(5))
                                            {
                                                let prompt = st_rd.system_prompt.lock().map(|g| g.clone()).unwrap_or_default();
                                                let tools_now = st_rd.tools.lock().map(|g| g.clone()).unwrap_or_default();
                                                let resume = st_rd.resume_handle.lock().ok().and_then(|g| g.clone());
                                                let setup_rot = codec_rd
                                                    .setup_message(&desc_rd, &prompt, &tools_now, resume.as_deref())
                                                    .to_string();
                                                let _ = ctrl_tx_swap.try_send(ControlCmd::SwapPlainWriter(new_wr));
                                                let _ = ctrl_tx_swap.try_send(ControlCmd::Text(setup_rot));
                                                // Replay bounded mic audio so speech spoken during rotation isn't lost!
                                                for chunk in audio_ring_bg.drain_replay() {
                                                    if let Some(encoded) = codec_rd.encode_audio(&desc_rd, &chunk) {
                                                        let _ = ctrl_tx_swap.try_send(ControlCmd::Text(encoded));
                                                    }
                                                }
                                                reader = new_rd;
                                                frag_opcode = None;
                                                frag_buf.clear();
                                            }
                                        }
                                    }
                                }
                                Ok(Some(WsMessage::Binary(_))) => {}
                                Ok(None) => {
                                    let _ = ev_tx_bg.send(RealtimeEvent::Closed {
                                        code: 1006,
                                        reason: "eof".to_string(),
                                    });
                                    break;
                                }
                                Err(ref e)
                                    if e.kind() == io::ErrorKind::WouldBlock
                                        || e.kind() == io::ErrorKind::TimedOut => {}
                                Err(e) => {
                                    breaker_rd.record_failure(&TransportError::transient(
                                        "E_WS_IO",
                                        e.to_string(),
                                        "Reconnect",
                                    ));
                                    let _ = ev_tx_bg.send(RealtimeEvent::Error {
                                        code: "E_WS_IO".to_string(),
                                        message: e.to_string(),
                                        retryable: true,
                                        fatal: true,
                                    });
                                    break;
                                }
                            }
                        }
                        st_rd.connected.store(false, Ordering::Release);
                    })
                    .ok();

                p60
            }
            ClientWsStream::Tls(tls_box) => {
                let mut dstate = DialectDecodeState::default();
                let ev_tx_bg = ev_tx.clone();
                let desc_cb = desc_rd.clone();
                let codec_cb = Arc::clone(&codec_rd);
                let metrics_cb = Arc::clone(&metrics_rd);
                let st_cb = Arc::clone(&st_rd);
                let creds_cb = Arc::clone(&creds);
                let url_cb = url.clone();
                let max_reconnects = desc_rd.session_policy.max_reconnects.unwrap_or(3);
                let mut reconnect_attempts = 0u32;
                let ctrl_slot: Arc<std::sync::OnceLock<mpsc::SyncSender<ControlCmd>>> =
                    Arc::new(std::sync::OnceLock::new());
                let ctrl_slot_cb = Arc::clone(&ctrl_slot);
                let ring_slot: Arc<std::sync::OnceLock<Arc<AudioRing>>> =
                    Arc::new(std::sync::OnceLock::new());
                let ring_slot_cb = Arc::clone(&ring_slot);
                let (p60, _handle) = spawn_tls_io_actor(
                    tls_box,
                    self.writer_cfg(),
                    max_frame_bytes,
                    Arc::clone(&self.metrics),
                    Box::new(move |msg| {
                        if cancel.is_cancelled() || !st_cb.connected.load(Ordering::Acquire) {
                            return false;
                        }
                        match msg {
                            WsMessage::Close(code, reason) => {
                                let _ = ev_tx_bg.send(RealtimeEvent::Closed { code, reason });
                                st_cb.connected.store(false, Ordering::Release);
                                false
                            }
                            WsMessage::Text(txt) => {
                                let events = codec_cb.decode_text(&desc_cb, &txt, &mut dstate);
                                if let Some(ref rh) = dstate.resume_handle {
                                    if let Ok(mut g) = st_cb.resume_handle.lock() {
                                        *g = Some(rh.clone());
                                    }
                                }
                                for ev in events {
                                    if let RealtimeEvent::ToolCall {
                                        ref call_id,
                                        ref name,
                                        ..
                                    } = ev
                                    {
                                        metrics_cb.tool_calls.fetch_add(1, Ordering::Relaxed);
                                        if let Some(cached) = st_cb.dedup.get(call_id) {
                                            metrics_cb
                                                .tool_dedup_hits
                                                .fetch_add(1, Ordering::Relaxed);
                                            if let Some(ctrl_tx) = ctrl_slot_cb.get() {
                                                for out in codec_cb.encode_tool_result(
                                                    &desc_cb, call_id, name, &cached, false,
                                                ) {
                                                    let _ = ctrl_tx.try_send(ControlCmd::Text(out));
                                                }
                                            }
                                            continue;
                                        }
                                    }
                                    let _ = ev_tx_bg.send(ev);
                                }
                                if dstate.needs_reconnect && reconnect_attempts < max_reconnects {
                                    dstate.needs_reconnect = false;
                                    reconnect_attempts += 1;
                                    metrics_cb.reconnects.fetch_add(1, Ordering::Relaxed);
                                    if let (Ok(fresh_headers), Some(ctrl_tx)) = (
                                        build_auth_headers(&desc_cb, &creds_cb),
                                        ctrl_slot_cb.get(),
                                    ) {
                                        if let Ok(ClientWsStream::Tls(new_tls)) =
                                            connect_ws(&url_cb, &fresh_headers, Duration::from_secs(5))
                                        {
                                            let prompt = st_cb
                                                .system_prompt
                                                .lock()
                                                .map(|g| g.clone())
                                                .unwrap_or_default();
                                            let tools_now = st_cb
                                                .tools
                                                .lock()
                                                .map(|g| g.clone())
                                                .unwrap_or_default();
                                            let resume = st_cb
                                                .resume_handle
                                                .lock()
                                                .ok()
                                                .and_then(|g| g.clone());
                                            let setup_rot = codec_cb
                                                .setup_message(
                                                    &desc_cb,
                                                    &prompt,
                                                    &tools_now,
                                                    resume.as_deref(),
                                                )
                                                .to_string();
                                            let _ = ctrl_tx
                                                .try_send(ControlCmd::SwapTlsStream(new_tls));
                                            let _ = ctrl_tx.try_send(ControlCmd::Text(setup_rot));
                                            if let Some(ring) = ring_slot_cb.get() {
                                                for chunk in ring.drain_replay() {
                                                    if let Some(encoded) =
                                                        codec_cb.encode_audio(&desc_cb, &chunk)
                                                    {
                                                        let _ = ctrl_tx
                                                            .try_send(ControlCmd::Text(encoded));
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                true
                            }
                            _ => true,
                        }
                    }),
                )
                .map_err(|e| {
                    TransportError::transient(
                        "E_TLS_ACTOR_SPAWN",
                        format!("spawn TLS I/O actor failed: {e}"),
                        "Retry connection",
                    )
                })?;
                let _ = ctrl_slot.set(p60.control_tx_clone_helper());
                let _ = ring_slot.set(Arc::clone(&p60.audio_ring));
                let _ = p60.send_control(ControlCmd::Text(setup_json));
                p60
            }
        };

        if let Ok(mut sg) = st.sender.lock() {
            *sg = Some(sender);
        }
        if let Ok(mut g) = self.inner.lock() {
            *g = Some(st);
        }
        self.connected.store(true, Ordering::Release);
        Ok(ev_rx)
    }

    fn wait_for_audio_space(&self, timeout: Duration) -> bool {
        let ring = {
            let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = state.as_ref() else { return false };
            let sender = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            let Some(writer) = sender.as_ref() else { return false };
            Arc::clone(&writer.audio_ring)
        };
        ring.wait_for_space(timeout)
    }

    fn try_send_audio(&self, chunk: AudioChunk) -> Result<(), TransportError> {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let st = g.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "transport not connected", "Call connect()")
        })?;
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let s = sg.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "writer not running", "Call connect()")
        })?;
        s.try_send_audio(chunk)
    }

    fn offer_frame(&self, frame: VideoFrame) -> bool {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(st) = g.as_ref() else { return false };
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let Some(s) = sg.as_ref() else { return false };
        s.offer_frame(frame)
    }

    fn send_text(&self, text: &str) -> Result<(), TransportError> {
        let Some(payload) = self.codec.encode_text(&self.desc, text) else {
            return Ok(());
        };
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let st = g.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "transport not connected", "Call connect()")
        })?;
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let s = sg.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "writer not running", "Call connect()")
        })?;
        s.send_control(ControlCmd::Text(payload))
    }

    fn send_tool_result(
        &self,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Result<(), TransportError> {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let st = g.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "transport not connected", "Call connect()")
        })?;
        st.dedup.insert(call_id, result.clone());
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let s = sg.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "writer not running", "Call connect()")
        })?;
        for msg in self.codec.encode_tool_result(&self.desc, call_id, name, result, is_error) {
            s.send_control(ControlCmd::Text(msg))?;
        }
        Ok(())
    }

    fn cancel_response(&self, reason: &str) -> Result<(), TransportError> {
        self.metrics.cancelled_responses.fetch_add(1, Ordering::Relaxed);
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(st) = g.as_ref() else { return Ok(()) };
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let Some(s) = sg.as_ref() else { return Ok(()) };
        s.bump_generation_and_flush_audio();
        if let Some(cancel_json) = self.codec.encode_cancel(&self.desc, reason) {
            let _ = s.send_control(ControlCmd::Text(cancel_json));
        }
        Ok(())
    }

    fn close(&self, code: u16, reason: &str) {
        self.connected.store(false, Ordering::Release);
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(st) = g.take() {
            st.connected.store(false, Ordering::Release);
            let mut sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(s) = sg.take() {
                let _ = s.send_control(ControlCmd::Close(code, reason.to_string()));
                s.shutdown();
            }
        }
    }

    fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Acquire)
    }

    fn metrics(&self) -> Value {
        self.metrics.snapshot_json()
    }
}

// Helper for Pattern60Sender to expose a cloned control sender inside `connect()`.
impl Pattern60Sender {
    fn control_tx_clone_helper(&self) -> mpsc::SyncSender<ControlCmd> {
        self.control_tx_ref().clone()
    }
}

// ---------------------------------------------------------------------------
// 4. Local Offline Cascaded Duplex Transport (`local_cascade_inproc`)
// ---------------------------------------------------------------------------

pub struct LocalCascadeTransport {
    desc: TransportAdapterDescriptor,
    connected: AtomicBool,
    metrics: Arc<RealtimeSessionMetrics>,
    ev_tx: Mutex<Option<mpsc::Sender<RealtimeEvent>>>,
    audio_ring: Arc<AudioRing>,
    video_mailbox: Arc<LatestFrameMailbox>,
}

impl LocalCascadeTransport {
    #[cfg(test)]
    pub(crate) fn take_audio(&self) -> Option<AudioChunk> {
        self.audio_ring.pop_front()
    }

    pub fn new(desc: TransportAdapterDescriptor) -> Self {
        let wake = Arc::new(TxWakeup::new());
        Self {
            audio_ring: Arc::new(AudioRing::new(
                desc.backpressure.audio_ring_cap.max(1),
                0,
                Arc::clone(&wake),
            )),
            video_mailbox: Arc::new(LatestFrameMailbox::new(wake)),
            desc,
            connected: AtomicBool::new(false),
            metrics: Arc::new(RealtimeSessionMetrics::default()),
            ev_tx: Mutex::new(None),
        }
    }
}

impl RealtimeTransport for LocalCascadeTransport {
    fn adapter_id(&self) -> &str {
        &self.desc.id
    }

    fn descriptor(&self) -> &TransportAdapterDescriptor {
        &self.desc
    }

    fn connect(
        &self,
        _system_prompt: &str,
        _tools: &[LiveToolSpec],
        _creds: Arc<dyn CredentialProvider>,
        _cancel: TurnCancelToken,
    ) -> Result<RealtimeEventReceiver, TransportError> {
        let (tx, rx) = mpsc::channel();
        let _ = tx.send(RealtimeEvent::SessionReady {
            session_ref: Some(format!("local-cascade-{}", self.desc.id)),
            resumed: false,
        });
        if let Ok(mut g) = self.ev_tx.lock() {
            *g = Some(tx);
        }
        self.connected.store(true, Ordering::Release);
        Ok(rx)
    }

    fn wait_for_audio_space(&self, timeout: Duration) -> bool {
        self.audio_ring.wait_for_space(timeout)
    }

    fn try_send_audio(&self, chunk: AudioChunk) -> Result<(), TransportError> {
        if !self.is_connected() {
            return Err(TransportError::transient(
                "E_NOT_CONNECTED",
                "local cascade not connected",
                "Call connect()",
            ));
        }
        let dropped = self.audio_ring.push_drop_oldest(chunk);
        if dropped {
            self.metrics.audio_dropped.fetch_add(1, Ordering::Relaxed);
        }
        self.metrics.audio_chunks_sent.fetch_add(1, Ordering::Relaxed);
        self.metrics.frames_sent.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    fn offer_frame(&self, frame: VideoFrame) -> bool {
        if !self.is_connected() {
            return false;
        }
        self.video_mailbox.publish(frame);
        self.metrics.video_frames_sent.fetch_add(1, Ordering::Relaxed);
        true
    }

    fn send_text(&self, text: &str) -> Result<(), TransportError> {
        if let Ok(g) = self.ev_tx.lock() {
            if let Some(ref tx) = *g {
                let _ = tx.send(RealtimeEvent::TranscriptIn {
                    text: text.to_string(),
                    is_final: true,
                });
            }
        }
        Ok(())
    }

    fn send_tool_result(
        &self,
        _call_id: &str,
        _name: &str,
        _result: &Value,
        _is_error: bool,
    ) -> Result<(), TransportError> {
        self.metrics.tool_calls.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    fn cancel_response(&self, reason: &str) -> Result<(), TransportError> {
        self.metrics.cancelled_responses.fetch_add(1, Ordering::Relaxed);
        self.audio_ring.clear();
        if let Ok(g) = self.ev_tx.lock() {
            if let Some(ref tx) = *g {
                let _ = tx.send(RealtimeEvent::Interrupted {
                    source: reason.to_string(),
                });
            }
        }
        Ok(())
    }

    fn close(&self, code: u16, reason: &str) {
        self.connected.store(false, Ordering::Release);
        self.video_mailbox.close();
        if let Ok(mut g) = self.ev_tx.lock() {
            if let Some(tx) = g.take() {
                let _ = tx.send(RealtimeEvent::Closed {
                    code,
                    reason: reason.to_string(),
                });
            }
        }
    }

    fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Acquire)
    }

    fn metrics(&self) -> Value {
        self.metrics.snapshot_json()
    }
}

// ---------------------------------------------------------------------------
// Default Open Registry Builder
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// 1b. OpenAI Live Sessions v1 Dialect (`openai_live_sessions_v1` — `gpt-live-1.2`)
// ---------------------------------------------------------------------------

pub struct OpenAiLiveSessionsDialect;

impl DialectCodec for OpenAiLiveSessionsDialect {
    fn setup_message(
        &self,
        desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        resume_handle: Option<&str>,
    ) -> Value {
        let ev_type = if desc.session_policy.setup_event_type.is_empty() {
            "session.update"
        } else {
            desc.session_policy.setup_event_type.as_str()
        };
        let tool_defs: Vec<Value> = tools
            .iter()
            .map(|t| {
                json!({
                    "type": "function",
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                })
            })
            .collect();
        let mut session = json!({
            "modalities": ["audio", "text"],
            "input_audio_format": "pcm16",
            "output_audio_format": "pcm16",
            "speech_eagerness": "medium",
            "delegation": {
                "type": "client",
            },
            "tools": tool_defs,
            "tool_choice": "auto",
            "turn_detection": {
                "type": "server_vad",
                "silence_duration_ms": desc.session_policy.server_vad_silence_ms.unwrap_or(300),
            }
        });
        if !system_prompt.trim().is_empty() {
            session["instructions"] = json!(system_prompt);
        }
        if let Some(rh) = resume_handle.filter(|s| !s.trim().is_empty()) {
            session["resume_session_id"] = json!(rh);
        }
        json!({
            "type": ev_type,
            "session": session,
        })
    }

    fn encode_audio(&self, desc: &TransportAdapterDescriptor, chunk: &AudioChunk) -> Option<String> {
        OpenAiRealtimeDialect.encode_audio(desc, chunk)
    }

    fn encode_video(&self, _desc: &TransportAdapterDescriptor, frame: &VideoFrame) -> Option<String> {
        Some(
            json!({
                "type": "input_video_buffer.append",
                "image": base64_encode(&frame.jpeg_bytes),
                "mime_type": frame.mime_type,
            })
            .to_string(),
        )
    }

    fn encode_text(&self, desc: &TransportAdapterDescriptor, text: &str) -> Option<String> {
        OpenAiRealtimeDialect.encode_text(desc, text)
    }

    fn encode_tool_result(
        &self,
        _desc: &TransportAdapterDescriptor,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Vec<String> {
        let output = if is_error {
            json!({ "ok": false, "error": result }).to_string()
        } else {
            result.to_string()
        };
        vec![json!({
            "type": "delegation.client.result",
            "call_id": call_id,
            "name": name,
            "output": output,
            "is_error": is_error,
        })
        .to_string()]
    }

    fn encode_cancel(&self, desc: &TransportAdapterDescriptor, reason: &str) -> Option<String> {
        OpenAiRealtimeDialect.encode_cancel(desc, reason)
    }

    fn build_keepalive(&self, desc: &TransportAdapterDescriptor) -> Option<String> {
        OpenAiRealtimeDialect.build_keepalive(desc)
    }

    fn decode_text(
        &self,
        desc: &TransportAdapterDescriptor,
        raw: &str,
        state: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent> {
        if let Ok(v) = serde_json::from_str::<Value>(raw) {
            let ev_type = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
            if ev_type == "delegation.client.request" || ev_type == "delegation.request" {
                let call_id = v
                    .get("call_id")
                    .or_else(|| v.get("id"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                let name = v
                    .get("name")
                    .or_else(|| v.get("tool"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("delegate")
                    .to_string();
                let args = match v.get("arguments").or_else(|| v.get("input")) {
                    Some(Value::String(s)) => {
                        serde_json::from_str(s).unwrap_or_else(|_| json!({ "raw": s }))
                    }
                    Some(other) => other.clone(),
                    None => json!({}),
                };
                return vec![RealtimeEvent::ToolCall {
                    call_id,
                    name,
                    args,
                }];
            }
        }
        OpenAiRealtimeDialect.decode_text(desc, raw, state)
    }
}

pub fn default_transport_registry(catalog: TransportCatalog) -> TransportRegistry {
    let mut reg = TransportRegistry::new(catalog);
    reg.register_dialect(
        "local_cascade_inproc",
        Arc::new(|desc, _cb| Arc::new(LocalCascadeTransport::new(desc))),
    );
    reg.register_dialect(
        "openai_realtime_ws",
        Arc::new(|desc, cb| {
            Arc::new(WsRealtimeTransport::new(
                desc,
                Arc::new(OpenAiRealtimeDialect),
                cb,
            ))
        }),
    );
    reg.register_dialect(
        "openai_live_sessions_v1",
        Arc::new(|desc, cb| {
            Arc::new(WsRealtimeTransport::new(
                desc,
                Arc::new(OpenAiLiveSessionsDialect),
                cb,
            ))
        }),
    );
    reg.register_dialect(
        "gemini_bidi_ws",
        Arc::new(|desc, cb| {
            Arc::new(WsRealtimeTransport::new(
                desc,
                Arc::new(GeminiBidiDialect),
                cb,
            ))
        }),
    );
    reg.register_dialect(
        "gemini_interactions_ws",
        Arc::new(|desc, cb| {
            Arc::new(WsRealtimeTransport::new(
                desc,
                Arc::new(GeminiInteractionsDialect),
                cb,
            ))
        }),
    );
    reg
}

// ---------------------------------------------------------------------------
// Bounded Concurrent Tool Worker Pool (N=8, act_lock, denial_epoch, LRU(128))
// ---------------------------------------------------------------------------

pub struct ToolCallOutcome {
    pub call_id: String,
    pub name: String,
    pub result: Value,
    pub is_error: bool,
    pub dedup_hit: bool,
    pub skipped_due_to_denial: bool,
}

struct MutatingFifoState {
    next_ticket: u64,
    serving_ticket: u64,
    skipped: BTreeSet<u64>,
}

/// Strict FIFO ticket gate for mutating tools (`act`, `draw`) so submission order is always
/// preserved regardless of OS thread scheduling, while non-mutating tools execute concurrently.
struct MutatingFifo {
    state: Mutex<MutatingFifoState>,
    cvar: Condvar,
}

impl MutatingFifo {
    fn new() -> Self {
        Self {
            state: Mutex::new(MutatingFifoState {
                next_ticket: 0,
                serving_ticket: 0,
                skipped: BTreeSet::new(),
            }),
            cvar: Condvar::new(),
        }
    }

    fn take_ticket(&self) -> u64 {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let ticket = g.next_ticket;
        g.next_ticket += 1;
        ticket
    }

    fn wait_turn(&self, ticket: u64) -> MutatingTicketGuard<'_> {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        while g.serving_ticket != ticket {
            g = self.cvar.wait(g).unwrap_or_else(|e| e.into_inner());
        }
        MutatingTicketGuard { fifo: self, ticket }
    }

    fn finish_or_skip(&self, ticket: u64) {
        let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if g.serving_ticket == ticket {
            g.serving_ticket += 1;
            while {
                let next = g.serving_ticket;
                g.skipped.remove(&next)
            } {
                g.serving_ticket += 1;
            }
            self.cvar.notify_all();
        } else if ticket > g.serving_ticket {
            g.skipped.insert(ticket);
        }
    }
}

struct MutatingTicketGuard<'a> {
    fifo: &'a MutatingFifo,
    ticket: u64,
}

impl Drop for MutatingTicketGuard<'_> {
    fn drop(&mut self) {
        self.fifo.finish_or_skip(self.ticket);
    }
}

/// Bounded concurrent pool (`N=8`) executing non-mutating live voice tools in parallel while
/// strictly FIFO-serializing mutating tools (`act`, `draw`) under `MutatingFifo` + `denial_epoch`
/// + `LRU(128)` dedup and hierarchical `TurnCancelToken::child_token()`.
pub struct ToolWorkerPool {
    max_workers: usize,
    in_flight: Arc<std::sync::atomic::AtomicUsize>,
    mutating_fifo: Arc<MutatingFifo>,
    denial_epoch: Arc<AtomicU64>,
    dedup: Arc<ToolCallDedup>,
    active_tokens: Arc<Mutex<HashMap<String, TurnCancelToken>>>,
    mutating_tools: Vec<String>,
    root_cancel: TurnCancelToken,
}

impl ToolWorkerPool {
    pub fn new(
        max_workers: usize,
        dedup_cap: usize,
        mutating_tools: Vec<String>,
        root_cancel: TurnCancelToken,
    ) -> Self {
        Self {
            max_workers: max_workers.max(1),
            in_flight: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
            mutating_fifo: Arc::new(MutatingFifo::new()),
            denial_epoch: Arc::new(AtomicU64::new(0)),
            dedup: Arc::new(ToolCallDedup::new(dedup_cap)),
            active_tokens: Arc::new(Mutex::new(HashMap::new())),
            mutating_tools,
            root_cancel,
        }
    }

    pub fn denial_epoch(&self) -> u64 {
        self.denial_epoch.load(Ordering::Acquire)
    }

    pub fn cancel_call(&self, call_id: &str, reason: &str) {
        if let Ok(mut g) = self.active_tokens.lock() {
            if let Some(tok) = g.remove(call_id) {
                tok.cancel(reason);
            }
        }
    }

    pub fn cancel_all(&self, reason: &str) {
        if let Ok(mut g) = self.active_tokens.lock() {
            for (_, tok) in g.drain() {
                tok.cancel(reason);
            }
        }
    }

    pub fn dispatch<F, C>(
        &self,
        call_id: String,
        name: String,
        args: Value,
        exec: F,
        on_done: C,
    ) where
        F: FnOnce(&str, &Value, &TurnCancelToken) -> Result<Value, (String, bool)> + Send + 'static,
        C: FnOnce(ToolCallOutcome) + Send + 'static,
    {
        // Idempotent replay check before consuming a worker slot.
        if let Some(cached) = self.dedup.get(&call_id) {
            on_done(ToolCallOutcome {
                call_id,
                name,
                result: cached,
                is_error: false,
                dedup_hit: true,
                skipped_due_to_denial: false,
            });
            return;
        }

        let cur = self.in_flight.fetch_add(1, Ordering::AcqRel);
        if cur >= self.max_workers {
            self.in_flight.fetch_sub(1, Ordering::AcqRel);
            on_done(ToolCallOutcome {
                call_id,
                name,
                result: json!({ "ok": false, "error": "tool_pool_saturated" }),
                is_error: true,
                dedup_hit: false,
                skipped_due_to_denial: false,
            });
            return;
        }

        let is_mutating = self.mutating_tools.iter().any(|m| m == &name);
        let my_epoch = self.denial_epoch.load(Ordering::Acquire);
        let mutating_ticket = if is_mutating {
            Some(self.mutating_fifo.take_ticket())
        } else {
            None
        };
        let child_tok = self.root_cancel.child_token();
        if let Ok(mut g) = self.active_tokens.lock() {
            g.insert(call_id.clone(), child_tok.clone());
        }

        let in_flight_bg = Arc::clone(&self.in_flight);
        let fifo_bg = Arc::clone(&self.mutating_fifo);
        let fifo_err = Arc::clone(&self.mutating_fifo);
        let denial_bg = Arc::clone(&self.denial_epoch);
        let dedup_bg = Arc::clone(&self.dedup);
        let tokens_bg = Arc::clone(&self.active_tokens);
        let call_id_err = call_id.clone();

        let spawn_res = thread::Builder::new()
            .name(format!("xdive-tool-{}", name))
            .spawn(move || {
                let outcome = if let Some(ticket) = mutating_ticket {
                    // Wait strictly in FIFO submission order before checking cancellation/denial_epoch.
                    let _ticket_guard = fifo_bg.wait_turn(ticket);
                    if child_tok.is_cancelled() {
                        ToolCallOutcome {
                            call_id: call_id.clone(),
                            name: name.clone(),
                            result: json!({ "ok": false, "cancelled": true }),
                            is_error: true,
                            dedup_hit: false,
                            skipped_due_to_denial: false,
                        }
                    } else if denial_bg.load(Ordering::Acquire) != my_epoch {
                        ToolCallOutcome {
                            call_id: call_id.clone(),
                            name: name.clone(),
                            result: json!({ "ok": false, "skipped": "skipped: an earlier action was denied" }),
                            is_error: true,
                            dedup_hit: false,
                            skipped_due_to_denial: true,
                        }
                    } else {
                        match exec(&name, &args, &child_tok) {
                            Ok(val) => {
                                dedup_bg.insert(&call_id, val.clone());
                                ToolCallOutcome {
                                    call_id: call_id.clone(),
                                    name: name.clone(),
                                    result: val,
                                    is_error: false,
                                    dedup_hit: false,
                                    skipped_due_to_denial: false,
                                }
                            }
                            Err((msg, is_denial)) => {
                                if is_denial {
                                    denial_bg.fetch_add(1, Ordering::AcqRel);
                                }
                                let val = json!({ "ok": false, "error": msg, "denied": is_denial });
                                ToolCallOutcome {
                                    call_id: call_id.clone(),
                                    name: name.clone(),
                                    result: val,
                                    is_error: true,
                                    dedup_hit: false,
                                    skipped_due_to_denial: false,
                                }
                            }
                        }
                    }
                } else {
                    match exec(&name, &args, &child_tok) {
                        Ok(val) => {
                            dedup_bg.insert(&call_id, val.clone());
                            ToolCallOutcome {
                                call_id: call_id.clone(),
                                name: name.clone(),
                                result: val,
                                is_error: false,
                                dedup_hit: false,
                                skipped_due_to_denial: false,
                            }
                        }
                        Err((msg, _)) => ToolCallOutcome {
                            call_id: call_id.clone(),
                            name: name.clone(),
                            result: json!({ "ok": false, "error": msg }),
                            is_error: true,
                            dedup_hit: false,
                            skipped_due_to_denial: false,
                        },
                    }
                };

                if let Ok(mut g) = tokens_bg.lock() {
                    g.remove(&call_id);
                }
                in_flight_bg.fetch_sub(1, Ordering::AcqRel);
                on_done(outcome);
            });
        if spawn_res.is_err() {
            if let Some(ticket) = mutating_ticket {
                fifo_err.finish_or_skip(ticket);
            }
            if let Ok(mut g) = self.active_tokens.lock() {
                g.remove(&call_id_err);
            }
            self.in_flight.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

// Keep unused imports suppressed cleanly when Duration/Instant are used only in certain paths.
#[allow(dead_code)]
fn _touch_instant(_: Instant) {}

#[cfg(test)]
mod live_sessions_tests {
    use super::*;

    #[test]
    fn openai_live_sessions_v1_dialect_is_registered_and_handles_client_delegation() {
        let raw_adapters = include_str!(
            "../../../../tools/talk-to-my-ais-by-voice/read-data/transport-adapters.json"
        );
        let catalog = TransportCatalog::from_json_str(raw_adapters)
            .expect("transport-adapters.json must parse");
        let desc = catalog
            .adapters
            .get("openai_live_sessions")
            .expect("openai_live_sessions adapter must exist in transport-adapters.json")
            .clone();
        assert_eq!(desc.wire_dialect.as_deref(), Some("openai_live_sessions_v1"));

        let reg = default_transport_registry(catalog);
        let built = reg.resolve(Some("openai_live_sessions"));
        assert!(
            built.is_ok(),
            "default_transport_registry must resolve openai_live_sessions_v1: {:?}",
            built.err()
        );

        let setup = OpenAiLiveSessionsDialect.setup_message(
            &desc,
            "You are Emma.",
            &[],
            Some("sess_prev"),
        );
        assert_eq!(setup["session"]["delegation"]["type"], "client");
        assert_eq!(setup["session"]["speech_eagerness"], "medium");
        assert_eq!(setup["session"]["resume_session_id"], "sess_prev");

        let mut st = DialectDecodeState::default();
        let events = OpenAiLiveSessionsDialect.decode_text(
            &desc,
            r#"{"type":"delegation.client.request","call_id":"c_99","name":"delegate_peer","arguments":"{\"peer\":\"codex\"}"}"#,
            &mut st,
        );
        assert_eq!(events.len(), 1);
        match &events[0] {
            RealtimeEvent::ToolCall { call_id, name, args } => {
                assert_eq!(call_id, "c_99");
                assert_eq!(name, "delegate_peer");
                assert_eq!(args["peer"], "codex");
            }
            other => panic!("expected ToolCall, got {other:?}"),
        }
    }
}
