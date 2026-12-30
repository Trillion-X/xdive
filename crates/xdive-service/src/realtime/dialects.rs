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
    LiveUsageDelta, OmniAudio, OmniEvent, OmniEventQueue, OmniEventReceiver, OmniInputLifetime,
    OmniSessionScope, OmniUnit,
    RealtimeEvent, RealtimeEventReceiver, RealtimeSessionMetrics,
    valid_omni_input_id, RealtimeTransport, ToolCallDedup, TransportAdapterDescriptor, TransportCatalog,
    TransportError, TransportRegistry, TxWakeup, VideoFrame,
};
use super::ws_client::{
    base64_decode, base64_encode, connect_ws_cancellable, connect_ws_scoped, read_server_ws_frame,
    spawn_tls_io_actor, ClientWsStream, ControlCmd, Pattern60Sender, Pattern60WriterConfig, WsMessage,
    WsUrl,
};
use crate::voice::clause_fsm::TurnCancelToken;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::io;
use std::net::{Shutdown, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Wire Dialect Codec Trait (Zero Closed Vendor Enums)
// ---------------------------------------------------------------------------

pub trait DialectCodec: Send + Sync {
    fn uses_omni_units(&self) -> bool { false }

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
    /// `answer` is the one to stop, by the name its server gives it, when it's known. A stop may arrive when the next one has begun.
    fn encode_cancel(&self, desc: &TransportAdapterDescriptor, answer: Option<&str>) -> Option<String>;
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
    /// The answer that is coming now, by the name its server gives it. Empty for a server that gives none.
    pub answer: Option<String>,
    /// The one that came last, also when it's over.
    pub last: Option<String>,
    /// The answers that were told to stop. What still comes of them is thrown away.
    pub hushed: Vec<String>,
    /// When that was. None once the server has heard something new.
    pub stopped: Option<Instant>,
    /// Whose message was read last, and whether that answer begins or is over with it.
    pub message_of: String,
    pub answer_begins: bool,
    pub answer_over: bool,
    /// What a stopped answer still wanted to have done.
    pub not_done: Vec<String>,
}

/// What a server hears about a tool call of an answer they stopped.
const THEY_STOPPED_IT: &str = "Not done: they stopped you.";

/// The source of `Interrupted` when an answer that xdive itself told to stop is over.
pub const HUSHED: &str = "hushed";

/// What comes this soon after an answer was stopped still belongs to it, whatever its name is, unless the server has heard something new.
const SAME_BREATH: Duration = Duration::from_secs(1);

impl DialectDecodeState {
    /// Guard against trailing `turnComplete` arriving right after `interrupted`
    /// (`!std::mem::take(&mut self.interrupted)` invariant from DeskDive `gemini_live.rs`).
    pub fn should_emit_turn_complete(&mut self) -> bool {
        !std::mem::take(&mut self.interrupted)
    }

    /// Since `at` the answer that came last is thrown away, the next one isn't. One that is over may still ask for something, if it has a name.
    pub fn hush(&mut self, at: Instant) {
        if self.answer.is_some() {
            self.stopped = Some(at);
        }
        self.hushed.extend(self.last.clone().filter(|name| self.answer.is_some() || !name.is_empty()));
    }

    /// What a message says once everything of a hushed answer is taken out.
    pub fn still_wanted(&mut self, events: Vec<RealtimeEvent>) -> Vec<RealtimeEvent> {
        let (mut of, is_over) = (std::mem::take(&mut self.message_of), std::mem::take(&mut self.answer_over));
        if of.is_empty() {
            of = self.answer.clone().unwrap_or_default();
        }
        let is_said = |ev: &RealtimeEvent| matches!(ev, RealtimeEvent::AudioOut { .. } | RealtimeEvent::TranscriptOut { .. });
        // The server has heard them to the end, so what it says next is an answer to that.
        if events.iter().any(|ev| matches!(ev, RealtimeEvent::UserActivity { active: false } | RealtimeEvent::TranscriptIn { .. })) {
            self.stopped = None;
        }
        let begins = std::mem::take(&mut self.answer_begins) || (events.iter().any(is_said) && self.answer.as_ref() != Some(&of));
        if begins && !is_over {
            // Some servers only close the answer when they are told to stop, and say the rest of it under a new name.
            let is_the_rest = self.stopped.take().is_some_and(|at| at.elapsed() < SAME_BREATH);
            self.hushed.retain(|name| !name.is_empty() && *name != of);
            self.hushed.extend(is_the_rest.then(|| of.clone()));
            (self.answer, self.last) = (Some(of.clone()), Some(of.clone()));
        }
        let is_hushed = self.hushed.iter().any(|name| *name == of || (is_over && name.is_empty()));
        // Without a name, or with a new one, a tool call in the same breath belongs to it, too.
        let does_nothing = is_hushed || (self.answer.is_none() && self.stopped.is_some_and(|at| at.elapsed() < SAME_BREATH));
        self.not_done.extend(events.iter().filter_map(|ev| match ev {
            RealtimeEvent::ToolCall { call_id, .. } if does_nothing => Some(call_id.clone()),
            _ => None,
        }));
        if is_over {
            self.answer = None;
            self.hushed.retain(|name| !name.is_empty());
        }
        if self.needs_reconnect {
            (self.answer, self.last, self.stopped) = (None, None, None); // the new connection begins with a new answer
            self.hushed.clear();
        }
        if !is_hushed { return events; }
        events.into_iter().filter(|ev| !is_said(ev)).map(|ev| match ev {
            RealtimeEvent::Interrupted { .. } => RealtimeEvent::Interrupted { source: HUSHED.to_string() },
            RealtimeEvent::TurnComplete if is_over => RealtimeEvent::Interrupted { source: HUSHED.to_string() },
            other => other,
        }).collect()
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
            .map(|t| crate::shared_tools::format_live_tool_spec_for_dialect(t, desc))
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

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, answer: Option<&str>) -> Option<String> {
        Some(match answer {
            Some(name) => json!({ "type": "response.cancel", "response_id": name }),
            None => json!({ "type": "response.cancel" }),
        }.to_string())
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
        state.message_of = v["response_id"].as_str().or_else(|| v["response"]["id"].as_str()).unwrap_or("").to_string();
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
            "response.created" => {
                state.answer_begins = true;
                Vec::new()
            }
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
                state.interrupted |= state.answer.is_some(); // else the next one that is over would go unnoticed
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
                if state.answer.is_none() { return Vec::new(); } // nothing was under way, so no end of it comes either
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
                state.answer_over = true;
                if state.should_emit_turn_complete() {
                    // The server gave way by itself, so what the app still has of it must not be played either.
                    if v["response"]["status"] == "cancelled" {
                        return vec![RealtimeEvent::Interrupted { source: "server".to_string() }];
                    }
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
        let decls: Vec<Value> = tools
            .iter()
            .map(|t| crate::shared_tools::format_live_tool_spec_for_dialect(t, desc))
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

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, _answer: Option<&str>) -> Option<String> {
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
            let says = |what: &str| sc.get(what).and_then(|x| x.as_bool()).unwrap_or(false);
            state.answer_over = says("interrupted") || says("turnComplete");
            if says("interrupted") {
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
            if says("turnComplete")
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
        let tool_defs: Vec<Value> = tools
            .iter()
            .map(|t| crate::shared_tools::format_live_tool_spec_for_dialect(t, desc))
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

    fn encode_cancel(&self, _desc: &TransportAdapterDescriptor, _answer: Option<&str>) -> Option<String> {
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
                    state.answer_over = true;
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
                state.answer_over = true;
                vec![RealtimeEvent::Interrupted {
                    source: "server".to_string(),
                }]
            }
            "output.turn_complete" | "turn.complete" => {
                state.answer_over = true;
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

/// OpenBMB/llama.cpp-omni de250a94, direct /backend FC duplex protocol.
pub struct LlamaCppOmniFcDialect;

impl DialectCodec for LlamaCppOmniFcDialect {
    fn uses_omni_units(&self) -> bool {
        true
    }

    fn setup_message(
        &self,
        _desc: &TransportAdapterDescriptor,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        _resume_handle: Option<&str>,
    ) -> Value {
        let tools: Vec<_> = tools.iter().map(|tool| json!({
            "type": "function",
            "function": {
                "name": tool.name, "description": tool.description, "parameters": tool.parameters
            }
        })).collect();
        json!({
            "type": "session.init",
            "payload": {
                "mode": "full_duplex",
                "fc_duplex": true,
                "input_mode": "omni",
                "generate_audio": true,
                "system": { "segments": [{"kind": "text", "text": system_prompt}], "tools": tools },
                "config": { "decoding_policy": "constrained_decoding", "keep_output": false }
            }
        })
    }

    fn encode_audio(&self, _: &TransportAdapterDescriptor, _: &AudioChunk) -> Option<String> {
        None
    }
    fn encode_video(&self, _: &TransportAdapterDescriptor, _: &VideoFrame) -> Option<String> {
        None
    }
    fn encode_text(&self, _: &TransportAdapterDescriptor, _: &str) -> Option<String> {
        None
    }
    fn encode_tool_result(
        &self,
        _: &TransportAdapterDescriptor,
        _: &str,
        _: &str,
        _: &Value,
        _: bool,
    ) -> Vec<String> {
        Vec::new()
    }
    fn encode_cancel(&self, _: &TransportAdapterDescriptor, _: Option<&str>) -> Option<String> {
        None
    }
    fn build_keepalive(&self, _: &TransportAdapterDescriptor) -> Option<String> {
        None
    }
    fn decode_text(
        &self,
        _: &TransportAdapterDescriptor,
        _: &str,
        _: &mut DialectDecodeState,
    ) -> Vec<RealtimeEvent> {
        Vec::new()
    }
}

const FC_SAMPLES_PER_UNIT: usize = 16_000;
const FC_MAX_JPEG_BYTES: usize = 4 * 1024 * 1024;
const FC_MAX_OUTSTANDING_CALLS: usize = 32;
const FC_MAX_OUTPUT_AUDIO_BYTES: usize = 192_000;
const FC_MAX_OUTPUT_TEXT_BYTES: usize = 8_192;
const FC_MAX_TOOL_ARGUMENT_BYTES: usize = 4_096;

fn fc_input_error(message: &str) -> TransportError {
    TransportError::permanent(
        "E_OMNI_INPUT",
        message,
        "Supply one aligned and masked omni unit",
    )
}

fn fc_append(input_id: &str, unit: &OmniUnit) -> Result<String, TransportError> {
    let [frame] = unit.masked_jpegs.as_slice() else {
        return Err(fc_input_error(
            "an omni unit requires exactly one masked JPEG",
        ));
    };
    let jpeg = &frame.jpeg_bytes;
    if frame.mime_type != "image/jpeg"
        || jpeg.len() <= 4
        || jpeg.len() > FC_MAX_JPEG_BYTES
        || !jpeg.starts_with(&[0xff, 0xd8])
        || !jpeg.ends_with(&[0xff, 0xd9])
    {
        return Err(fc_input_error("invalid or oversized omni JPEG"));
    }
    let pcm = match &unit.audio {
        Some(OmniAudio::Float32Le(pcm)) if valid_omni_pcm(pcm) => pcm.clone(),
        Some(OmniAudio::MicAbsent) => vec![0; FC_SAMPLES_PER_UNIT * size_of::<f32>()],
        Some(OmniAudio::Captured(chunk))
            if chunk.sample_rate_hz == 16_000
                && chunk.pcm16_le.len() == FC_SAMPLES_PER_UNIT * size_of::<i16>() =>
        {
            chunk
                .pcm16_le
                .chunks_exact(2)
                .flat_map(|sample| {
                    (f32::from(i16::from_le_bytes([sample[0], sample[1]])) / 32768.0).to_le_bytes()
                })
                .collect()
        }
        _ => return Err(fc_input_error(
            "an omni unit requires one second of 16 kHz mono PCM or an explicit mic-absent marker",
        )),
    };
    Ok(json!({
        "type": "input.append",
        "input": { "input_id": input_id, "audio": base64_encode(&pcm), "video_frames": [base64_encode(jpeg)] }
    }).to_string())
}

pub(crate) fn valid_omni_pcm(pcm: &[u8]) -> bool {
    pcm.len() == FC_SAMPLES_PER_UNIT * size_of::<f32>()
        && pcm.chunks_exact(4).all(|sample| {
            let sample = f32::from_le_bytes(sample.try_into().expect("four bytes"));
            (-1.0..=1.0).contains(&sample)
        })
}

fn fc_tools(tools: &[LiveToolSpec]) -> Result<Vec<LiveToolSpec>, TransportError> {
    let mut names = BTreeSet::new();
    tools
        .iter()
        .map(|tool| {
            let mut tool = tool.clone();
            if tool.mutates_ui
                || tool.name.is_empty()
                || !names.insert(tool.name.clone())
                || tool.parameters["type"] != "object"
                || !tool.parameters["properties"].is_object()
            {
                return Err(TransportError::permanent(
                    "E_OMNI_TOOL",
                    "invalid or mutating omni tool declaration",
                    "Pass only trusted observation and proposal tools with object schemas",
                ));
            }
            tool.parameters["additionalProperties"] = json!(false);
            Ok(tool)
        })
        .collect()
}

struct FcUnit {
    id: String,
    index: u64,
    lifetime: OmniInputLifetime,
    sent: bool,
    started: bool,
    calls: Vec<(String, String, Value)>,
}

struct FcResultRoute {
    wire_id: String,
    name: String,
    lifetime: OmniInputLifetime,
}

struct FcPending {
    id: String,
    lifetime: OmniInputLifetime,
    payload: String,
}

#[derive(Default)]
struct FcCorrelation {
    session_id: Option<String>,
    next_index: u64,
    last_call_index: Option<u64>,
    in_flight: Option<FcUnit>,
    latest_pending: Option<FcPending>,
    last_committed: Option<FcUnit>,
    results: HashMap<String, FcResultRoute>,
}

struct FcSession {
    socket: TcpStream,
    cancel: TurnCancelToken,
    tools: Vec<LiveToolSpec>,
    correlation: FcCorrelation,
    events: Arc<OmniEventQueue>,
    receipt_pong: Option<([u8; 8], mpsc::SyncSender<()>)>,
    closed: bool,
}

impl FcSession {
    fn live(&self) -> bool {
        !self.closed && self.events.is_current()
    }

    fn close(&mut self) {
        if !self.closed {
            self.events.revoke();
            self.closed = true;
            self.correlation = FcCorrelation::default();
            self.receipt_pong = None;
            let _ = self.socket.shutdown(Shutdown::Both);
        }
    }

    fn pong(&mut self, payload: &[u8]) {
        if self.live() && self.receipt_pong.as_ref().is_some_and(|(id, _)| id.as_slice() == payload) {
            if let Some((_, signal)) = self.receipt_pong.take() {
                let _ = signal.try_send(());
            }
        }
    }

    fn terminal(&mut self, event: RealtimeEvent) {
        self.close();
        self.events.push(OmniEvent::Event(event), None);
    }

    fn read(&mut self, raw: &str) {
        if !self.live() {
            self.close();
        } else if self.decode(raw).is_none() {
            self.terminal(RealtimeEvent::Error {
                code: "E_OMNI_PROTOCOL".into(),
                message: "Invalid, overflowing or uncorrelated FC unit; session discarded".into(),
                retryable: false,
                fatal: true,
            });
        }
    }

    fn decode(&mut self, raw: &str) -> Option<()> {
        let event: Value = serde_json::from_str(raw).ok()?;
        let kind = event["type"].as_str()?;
        let state = &mut self.correlation;
        if kind == "session.closed" {
            self.terminal(RealtimeEvent::Closed {
                code: 1000,
                reason: "omni session closed".into(),
            });
            return Some(());
        }
        if kind == "session.created" {
            let id = event["session_id"]
                .as_str()
                .filter(|id| !id.is_empty() && id.len() <= 128)?;
            let config = &event["session_config"];
            if state.session_id.is_some()
                || event["mode"] != "full_duplex"
                || config["input_mode"] != "omni"
                || config["decoding_policy"] != "constrained_decoding"
                || config["unit_policy"]["unit_sec"].as_f64() != Some(1.0)
            {
                return None;
            }
            state.session_id = Some(id.to_owned());
            return self.events.push(OmniEvent::Event(RealtimeEvent::SessionReady {
                session_ref: Some(id.into()),
                resumed: false,
            }), None).then_some(());
        }
        let session = state.session_id.as_deref()?;
        if event
            .get("session_id")
            .is_some_and(|id| id.as_str() != Some(session))
        {
            return None;
        }
        let mut events = Vec::new();
        // These events provide metrics or non-spoken traces, never actions or audio.
        match kind {
            "response.unit.metrics"
            | "response.warning"
            | "response.think.begin"
            | "response.think.delta"
            | "response.think.end"
            | "response.non_spoken.end"
            | "response.tool_call.begin"
            | "response.tool_call.delta" => return Some(()),
            _ => {}
        }
        let index = event["unit_index"].as_u64()?;
        // The pinned server can deliver TTS for the previous unit after its commit.
        let late_speech = kind == "response.spoken.delta"
            && state
                .last_committed
                .as_ref()
                .is_some_and(|unit| unit.index == index)
            && event.get("audio").is_some();
        let unit = if late_speech {
            state.last_committed.as_mut()?
        } else {
            state.in_flight.as_mut()?
        };
        if unit.index != index
            || !unit.lifetime.is_current()
            || event
                .get("input_id")
                .is_some_and(|id| id.as_str() != Some(&unit.id))
        {
            return None;
        }
        if kind == "response.unit.started" {
            if !unit.sent || unit.started || event["input_id"].as_str() != Some(&unit.id) {
                return None;
            }
            unit.started = true;
            return Some(());
        }
        if !unit.started {
            return None;
        }
        let lifetime = unit.lifetime.clone();
        let mut committed_input = None;
        match kind {
            "response.tool_call.done" => {
                let id = event["tool_call_id"].as_str()?;
                let seq: u64 = id.strip_prefix("fc_call_")?.parse().ok()?;
                if id != format!("fc_call_{seq:06}")
                    || state.last_call_index.is_some_and(|last| seq <= last)
                    || event.get("error").is_some()
                    || unit.calls.len() + state.results.len() >= FC_MAX_OUTSTANDING_CALLS
                {
                    return None;
                }
                let name = event["call"]["name"].as_str()?;
                let tool = self.tools.iter().find(|tool| tool.name == name)?;
                let args = event["call"]["arguments"].as_object()?;
                if serde_json::to_vec(args).ok()?.len() > FC_MAX_TOOL_ARGUMENT_BYTES
                    || args.keys()
                    .any(|key| tool.parameters["properties"].get(key).is_none())
                    || tool.parameters["required"]
                        .as_array()
                        .is_some_and(|required| {
                            required
                                .iter()
                                .any(|key| key.as_str().is_none_or(|key| !args.contains_key(key)))
                        })
                {
                    return None;
                }
                state.last_call_index = Some(seq);
                unit.calls
                    .push((id.into(), name.into(), Value::Object(args.clone())));
            }
            "response.unit.committed" => {
                let mut committed = state.in_flight.take()?;
                state.next_index = index.checked_add(1)?;
                for (wire_id, name, args) in committed.calls.drain(..) {
                    let call_id = format!("{}/{wire_id}", committed.id);
                    state.results.insert(
                        call_id.clone(),
                        FcResultRoute {
                            wire_id,
                            name: name.clone(),
                            lifetime: committed.lifetime.clone(),
                        },
                    );
                    events.push(RealtimeEvent::ToolCall {
                        call_id,
                        name,
                        args,
                    });
                }
                committed_input = Some(committed.id.clone());
                state.last_committed = Some(committed);
            }
            "response.spoken.delta" => {
                if let Some(audio) = event.get("audio") {
                    let raw = audio.as_str()?;
                    let bytes = base64_decode(raw).ok()?;
                    let rate = event["sample_rate"].as_u64()?;
                    if !(8_000..=48_000).contains(&rate)
                        || bytes.is_empty()
                        || bytes.len() % 4 != 0
                        || bytes.len() > FC_MAX_OUTPUT_AUDIO_BYTES
                        || base64_encode(&bytes) != raw
                    {
                        return None;
                    }
                    let mut pcm = Vec::with_capacity(bytes.len() / 2);
                    for sample in bytes.chunks_exact(4) {
                        let sample = f32::from_le_bytes(sample.try_into().ok()?);
                        if !sample.is_finite() {
                            return None;
                        }
                        pcm.extend_from_slice(
                            &((sample * 32768.0).clamp(-32768.0, 32767.0) as i16).to_le_bytes(),
                        );
                    }
                    events.push(RealtimeEvent::AudioOut {
                        pcm16_le: pcm,
                        sample_rate_hz: rate as u32,
                    });
                } else {
                    let steps = event["steps"].as_array()?;
                    if steps.len() > 16 {
                        return None;
                    }
                    for step in steps {
                        if step["kind"] != "text" {
                            return None;
                        }
                        events.push(RealtimeEvent::TranscriptOut {
                            text: step["text"].as_str().filter(|text| text.len() <= FC_MAX_OUTPUT_TEXT_BYTES)?.into(),
                            is_final: false,
                        });
                    }
                }
            }
            "response.spoken.end" if event["reason"] == "turn_eos" => {
                events.push(RealtimeEvent::TurnComplete)
            }
            "response.spoken.end" => {}
            _ => return None,
        }
        let commit = committed_input.map(|input_id| OmniEvent::Committed { input_id });
        self.events.push_unit(events.into_iter().map(OmniEvent::Event).chain(commit), lifetime)
            .then_some(())
    }
}

struct FcReadGuard(Option<Arc<Mutex<FcSession>>>);

impl Drop for FcReadGuard {
    fn drop(&mut self) {
        if let Some(fc) = &self.0 {
            let mut fc = fc.lock().unwrap_or_else(|e| e.into_inner());
            fc.close();
            fc.events.finish();
        }
    }
}

fn fc_enqueue(
    scope: &Arc<Mutex<FcSession>>,
    state: &mut FcSession,
    writer: &Pattern60Sender,
    next: FcPending,
) -> Result<(), TransportError> {
    let FcPending {
        id,
        lifetime,
        payload,
    } = next;
    state.correlation.in_flight = Some(FcUnit {
        id: id.clone(),
        index: state.correlation.next_index,
        lifetime,
        sent: false,
        started: false,
        calls: Vec::new(),
    });
    let queued = writer.send_control(fc_unit_command(Arc::clone(scope), id, payload));
    if queued.is_err() {
        state.correlation.in_flight = None;
    }
    queued
}

fn fc_unit_command(scope: Arc<Mutex<FcSession>>, id: String, payload: String) -> ControlCmd {
    ControlCmd::ScopedText(
        payload,
        Box::new(move |write| {
            let mut state = scope.lock().unwrap_or_else(|e| e.into_inner());
            if !state.live() {
                return None;
            }
            let cancel = state.cancel.clone();
            let unit = state
                .correlation
                .in_flight
                .as_mut()
                .filter(|unit| unit.id == id)?;
            // Hold both the session lock and the input cancellation guards
            // through the actual socket write.
            let result = unit.lifetime.while_current(&cancel, write);
            match &result {
                Some(Ok(())) => unit.sent = true,
                _ => state.close(),
            }
            result
        }),
    )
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
    /// When the answer that is coming now was told to stop. Whoever reads the next message throws the rest of it away.
    hush: Mutex<Option<Instant>>,
    /// Something was typed since. What comes next may answer that.
    typed: AtomicBool,
    /// The answer that came last, by its name.
    last: Mutex<Option<String>>,
    fc: Option<Arc<Mutex<FcSession>>>,
}

impl WsTransportState {
    fn setup_command(&self, payload: String) -> ControlCmd {
        let Some(fc) = &self.fc else { return ControlCmd::Text(payload) };
        let fc = Arc::clone(fc);
        ControlCmd::ScopedText(payload, Box::new(move |write| {
            let state = fc.lock().unwrap_or_else(|e| e.into_inner());
            if !state.live() {
                return None;
            }
            TurnCancelToken::while_current([&state.cancel], write)
        }))
    }

    fn close_fc(&self) {
        if let Some(fc) = &self.fc {
            fc.lock().unwrap_or_else(|e| e.into_inner()).close();
        }
    }

    fn fc_terminal(&self, event: RealtimeEvent) -> Option<RealtimeEvent> {
        let Some(fc) = &self.fc else { return Some(event) };
        fc.lock().unwrap_or_else(|e| e.into_inner()).terminal(event);
        None
    }

    fn read_fc(&self, raw: &str) -> Option<bool> {
        let fc = self.fc.as_ref()?;
        let mut state = fc.lock().unwrap_or_else(|e| e.into_inner());
        state.read(raw);
        if state.correlation.in_flight.is_none() {
            if let Some(next) = state.correlation.latest_pending.take().filter(|next| next.lifetime.is_current()) {
                let sender = self.sender.lock().unwrap_or_else(|e| e.into_inner());
                let queued = sender.as_ref().ok_or_else(fc_closed)
                    .and_then(|writer| fc_enqueue(fc, &mut state, writer, next));
                if queued.is_err() {
                    state.terminal(RealtimeEvent::Closed { code: 1011, reason: "omni writer unavailable".into() });
                }
            }
        }
        Some(state.live())
    }

    fn read(&self, codec: &dyn DialectCodec, desc: &TransportAdapterDescriptor, raw: &str, state: &mut DialectDecodeState) -> Vec<RealtimeEvent> {
        if let Some(at) = self.hush.lock().unwrap_or_else(|e| e.into_inner()).take() {
            state.hush(at);
        }
        if self.typed.swap(false, Ordering::AcqRel) {
            state.stopped = None;
        }
        let events = codec.decode_text(desc, raw, state);
        let events = state.still_wanted(events);
        self.last.lock().unwrap_or_else(|e| e.into_inner()).clone_from(&state.last);
        for call_id in state.not_done.drain(..).filter(|call_id| self.dedup.get(call_id).is_none()) {
            self.dedup.insert(&call_id, json!({ "ok": false, "error": THEY_STOPPED_IT }));
        }
        events
    }

    /// What the server hears about a tool call that has its answer already. None when it still has to be carried out.
    fn answered(&self, codec: &dyn DialectCodec, desc: &TransportAdapterDescriptor, call_id: &str, name: &str) -> Option<Vec<String>> {
        let result = self.dedup.get(call_id)?;
        let mut says = codec.encode_tool_result(desc, call_id, name, &result, false);
        if result["error"] == THEY_STOPPED_IT {
            says.truncate(1); // what follows would ask for another answer, and nobody wants one
        }
        Some(says)
    }
}

pub struct WsRealtimeTransport {
    desc: TransportAdapterDescriptor,
    codec: Arc<dyn DialectCodec>,
    breaker: Arc<CircuitBreaker>,
    metrics: Arc<RealtimeSessionMetrics>,
    inner: Mutex<Option<Arc<WsTransportState>>>,
    connected: AtomicBool,
    omni_connect: Mutex<()>,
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
            omni_connect: Mutex::new(()),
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
    fn connect_session(
        &self,
        scope: Option<OmniSessionScope>,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        creds: Arc<dyn CredentialProvider>,
        cancel: TurnCancelToken,
    ) -> Result<(RealtimeEventReceiver, Option<OmniEventReceiver>), TransportError> {
        let omni = self.codec.uses_omni_units();
        let _connect = omni.then(|| self.omni_connect.lock().unwrap_or_else(|e| e.into_inner()));
        let url = self.desc.resolve_ws_url()?;
        let loopback_only = if omni {
            let parsed = WsUrl::parse(&url)?;
            let allowed = match &scope {
                None | Some(OmniSessionScope::LocalOnly) => parsed.private_loopback(),
                Some(OmniSessionScope::Cloud { endpoint }) => parsed.is_tls && *endpoint == url,
            };
            if !allowed || parsed.path_and_query != "/backend" {
                return Err(TransportError::permanent(
                    "E_OMNI_SCOPE", "FC requires an authorized /backend endpoint", "Use private loopback or grant this exact TLS endpoint",
                ));
            }
            if scope.is_none() {
                return Err(TransportError::permanent(
                    "E_OMNI_UNSUPPORTED", "FC requires the aligned session boundary", "Connect an aligned-unit session",
                ));
            }
            self.close(1000, "omni session replaced");
            matches!(scope, Some(OmniSessionScope::LocalOnly))
        } else {
            false
        };
        let scoped_tools = omni.then(|| fc_tools(tools)).transpose()?;
        let tools = scoped_tools.as_deref().unwrap_or(tools);
        let headers = build_auth_headers(&self.desc, &creds)?;
        let ws = connect_ws_scoped(&url, &headers, Duration::from_secs(5), &cancel, loopback_only)?;
        let (ev_tx, ev_rx) = mpsc::channel::<RealtimeEvent>();

        let setup_json = self
            .codec
            .setup_message(&self.desc, system_prompt, tools, None)
            .to_string();
        let max_frame_bytes = if omni {
            self.desc.endpoint.max_frame_bytes.clamp(1024 * 1024, 8 * 1024 * 1024)
        } else {
            self.desc.endpoint.max_frame_bytes.max(1024 * 1024)
        };
        let dedup_cap = self.desc.tool_policy.idempotency_cache_size.max(16);
        let mut omni_rx = None;
        let fc = if omni {
            let socket = match &ws {
                ClientWsStream::Plain { reader, .. } => reader,
                ClientWsStream::Tls(tls) => &tls.sock,
            }.try_clone().map_err(|_| TransportError::transient("E_WS_IO", "could not guard the omni socket", "Reconnect"))?;
            let (events, receiver) = OmniEventQueue::new(cancel.clone());
            omni_rx = Some(receiver);
            Some(Arc::new(Mutex::new(FcSession {
                socket, cancel: cancel.clone(), tools: tools.to_vec(),
                correlation: FcCorrelation::default(), events, receipt_pong: None, closed: false,
            })))
        } else {
            None
        };

        let st = Arc::new(WsTransportState {
            sender: Mutex::new(None),
            dedup: ToolCallDedup::new(dedup_cap),
            connected: AtomicBool::new(true),
            resume_handle: Mutex::new(None),
            system_prompt: Mutex::new(system_prompt.to_string()),
            tools: Mutex::new(tools.to_vec()),
            hush: Mutex::new(None),
            typed: AtomicBool::new(false),
            last: Mutex::default(),
            fc,
        });

        let desc_rd = self.desc.clone();
        let codec_rd = Arc::clone(&self.codec);
        let metrics_rd = Arc::clone(&self.metrics);
        let st_rd = Arc::clone(&st);
        let breaker_rd = Arc::clone(&self.breaker);
        let fc_guard = FcReadGuard(st.fc.clone());

        let sender = match ws {
            ClientWsStream::Plain { mut reader, writer } => {
                let p60 = Pattern60Sender::spawn_plain(
                    writer,
                    self.writer_cfg(),
                    Arc::clone(&self.metrics),
                );
                p60.send_control(st.setup_command(setup_json))?;

                let ev_tx_bg = ev_tx.clone();
                let cancel_bg = cancel.clone();
                let creds_bg = Arc::clone(&creds);
                let url_bg = url.clone();
                let audio_ring_bg = Arc::clone(&p60.audio_ring);
                let ctrl_tx_swap = p60.control_tx_clone_helper();
                thread::Builder::new()
                    .name(format!("xdive-rt-rx-{}", desc_rd.id))
                    .spawn(move || {
                        let _fc_guard = fc_guard;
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
                                Ok(Some(WsMessage::Pong(payload))) => {
                                    if let Some(fc) = &st_rd.fc {
                                        fc.lock().unwrap_or_else(|e| e.into_inner()).pong(&payload);
                                    }
                                }
                                Ok(Some(WsMessage::Close(code, mut reason))) => {
                                    if st_rd.fc.is_some() { reason = "omni socket closed".into(); }
                                    if let Some(event) = st_rd.fc_terminal(RealtimeEvent::Closed { code, reason }) {
                                        let _ = ev_tx_bg.send(event);
                                    }
                                    break;
                                }
                                Ok(Some(WsMessage::Text(txt))) => {
                                    if let Some(live) = st_rd.read_fc(&txt) {
                                        if !live { break; }
                                        continue;
                                    }
                                    let events = st_rd.read(&*codec_rd, &desc_rd, &txt, &mut dstate);
                                    if let Some(ref rh) = dstate.resume_handle {
                                        if let Ok(mut g) = st_rd.resume_handle.lock() {
                                            *g = Some(rh.clone());
                                        }
                                    }
                                    for ev in events {
                                        if let RealtimeEvent::ToolCall { ref call_id, ref name, .. } = ev {
                                            metrics_rd.tool_calls.fetch_add(1, Ordering::Relaxed);
                                            if let Some(says) = st_rd.answered(&*codec_rd, &desc_rd, call_id, name) {
                                                metrics_rd.tool_dedup_hits.fetch_add(1, Ordering::Relaxed);
                                                for out in says {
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
                                            }) = connect_ws_cancellable(&url_bg, &fresh_headers, Duration::from_secs(5), &cancel_bg)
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
                                                    let _ = ctrl_tx_swap.try_send(ControlCmd::ReplayAudio(chunk));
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
                                    if let Some(event) = st_rd.fc_terminal(RealtimeEvent::Closed {
                                        code: 1006, reason: "eof".into(),
                                    }) {
                                        let _ = ev_tx_bg.send(event);
                                    }
                                    break;
                                }
                                Err(ref e)
                                    if e.kind() == io::ErrorKind::WouldBlock
                                        || e.kind() == io::ErrorKind::TimedOut => {}
                                Err(e) => {
                                    st_rd.close_fc();
                                    breaker_rd.record_failure(&TransportError::transient(
                                        "E_WS_IO",
                                        e.to_string(),
                                        "Reconnect",
                                    ));
                                    if let Some(event) = st_rd.fc_terminal(RealtimeEvent::Error {
                                        code: "E_WS_IO".into(),
                                        message: "Realtime socket read failed".into(),
                                        retryable: true,
                                        fatal: true,
                                    }) {
                                        let _ = ev_tx_bg.send(event);
                                    }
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
                    omni.then(|| cancel.clone()),
                    Box::new(move |msg| {
                        let _fc_guard = &fc_guard;
                        if cancel.is_cancelled() || !st_cb.connected.load(Ordering::Acquire) {
                            return false;
                        }
                        match msg {
                            WsMessage::Close(code, mut reason) => {
                                if st_cb.fc.is_some() { reason = "omni socket closed".into(); }
                                if let Some(event) = st_cb.fc_terminal(RealtimeEvent::Closed { code, reason }) {
                                    let _ = ev_tx_bg.send(event);
                                }
                                st_cb.connected.store(false, Ordering::Release);
                                false
                            }
                            WsMessage::Text(txt) => {
                                if let Some(live) = st_cb.read_fc(&txt) {
                                    return live;
                                }
                                let events = st_cb.read(&*codec_cb, &desc_cb, &txt, &mut dstate);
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
                                        if let Some(says) = st_cb.answered(&*codec_cb, &desc_cb, call_id, name) {
                                            metrics_cb
                                                .tool_dedup_hits
                                                .fetch_add(1, Ordering::Relaxed);
                                            if let Some(ctrl_tx) = ctrl_slot_cb.get() {
                                                for out in says {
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
                                            connect_ws_cancellable(&url_cb, &fresh_headers, Duration::from_secs(5), &cancel)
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
                                                    let _ = ctrl_tx.try_send(ControlCmd::ReplayAudio(chunk));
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
                p60.send_control(st.setup_command(setup_json))?;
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
        Ok((ev_rx, omni_rx))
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
        self.connect_session(None, system_prompt, tools, creds, cancel).map(|(events, _)| events)
    }

    fn connect_omni(
        &self,
        scope: OmniSessionScope,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        creds: Arc<dyn CredentialProvider>,
        cancel: TurnCancelToken,
    ) -> Result<OmniEventReceiver, TransportError> {
        if !self.codec.uses_omni_units() {
            return Err(TransportError::permanent(
                "E_OMNI_UNSUPPORTED",
                "aligned media is unsupported",
                "Select a qualified omni route",
            ));
        }
        self.connect_session(Some(scope), system_prompt, tools, creds, cancel)
            .map(|(_, aligned)| aligned.expect("FC creates an aligned event queue"))
    }

    fn flush_omni_receipt(&self, timeout: Duration) -> Result<(), TransportError> {
        static NEXT_PING: AtomicU64 = AtomicU64::new(1);
        let id = NEXT_PING.fetch_add(1, Ordering::Relaxed).to_be_bytes();
        let (signal, received) = mpsc::sync_channel(1);
        let st = self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .ok_or_else(fc_closed)?;
        let fc = st.fc.as_ref().ok_or_else(fc_closed)?;
        {
            let mut state = fc.lock().unwrap_or_else(|e| e.into_inner());
            if !state.live() || state.receipt_pong.is_some() {
                return Err(fc_closed());
            }
            let sender = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            sender
                .as_ref()
                .ok_or_else(fc_closed)?
                .send_control(ControlCmd::Ping(id.to_vec()))?;
            state.receipt_pong = Some((id, signal));
        }
        let ack = received.recv_timeout(timeout);
        let mut state = fc.lock().unwrap_or_else(|e| e.into_inner());
        state.receipt_pong = None;
        if ack.is_err() || !state.live() {
            return Err(fc_closed());
        }
        Ok(())
    }

    fn try_send_omni_unit(&self, unit: OmniUnit) -> Result<(), TransportError> {
        static NEXT_INPUT: AtomicU64 = AtomicU64::new(0);
        let id = format!("xdive_{}", NEXT_INPUT.fetch_add(1, Ordering::Relaxed));
        self.try_send_named_omni_unit(&id, unit)
    }

    fn try_send_named_omni_unit(&self, id: &str, unit: OmniUnit) -> Result<(), TransportError> {
        if !valid_omni_input_id(id) {
            return Err(fc_input_error("invalid omni input ID"));
        }
        let lifetime = unit.lifetime();
        if !lifetime.is_current() {
            return Err(TransportError::cancelled());
        }
        let st = self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .ok_or_else(fc_closed)?;
        let fc = st
            .fc
            .as_ref()
            .ok_or_else(|| fc_input_error("route does not accept aligned omni units"))?;
        {
            let state = fc.lock().unwrap_or_else(|e| e.into_inner());
            if !state.live() {
                return Err(fc_closed());
            }
            if state.correlation.session_id.is_none() {
                return Err(TransportError::transient(
                    "E_OMNI_NOT_READY",
                    "omni setup has not been acknowledged",
                    "Wait for SessionReady",
                ));
            }
        }
        let payload = fc_append(id, &unit)?;
        let mut state = fc.lock().unwrap_or_else(|e| e.into_inner());
        if !state.live() || !lifetime.is_current() {
            return Err(TransportError::cancelled());
        }
        let next = FcPending {
            id: id.into(),
            lifetime,
            payload,
        };
        if state.correlation.in_flight.is_some() {
            state.correlation.latest_pending = Some(next);
            return Ok(());
        }
        let sender = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let writer = sender.as_ref().ok_or_else(fc_closed)?;
        fc_enqueue(fc, &mut state, writer, next)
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

    fn discard_revoked_input(&self) {
        if self.codec.uses_omni_units() {
            self.close(1000, "omni input revoked");
            return;
        }
        let state = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(st) = state.as_ref() {
            let sender = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(writer) = sender.as_ref() {
                writer.audio_ring.discard_revoked_input();
            }
        }
    }

    fn try_send_audio(&self, chunk: AudioChunk) -> Result<(), TransportError> {
        if self.codec.uses_omni_units() {
            return Err(fc_input_error("independent audio is unsupported"));
        }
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
        if self.codec.uses_omni_units() { return false; }
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(st) = g.as_ref() else { return false };
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let Some(s) = sg.as_ref() else { return false };
        s.offer_frame(frame)
    }

    fn send_text(&self, text: &str) -> Result<(), TransportError> {
        if self.codec.uses_omni_units() {
            return Err(fc_input_error("independent text is unsupported"));
        }
        let Some(payload) = self.codec.encode_text(&self.desc, text) else {
            return Ok(());
        };
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let st = g.as_ref().ok_or_else(|| {
            TransportError::transient("E_NOT_CONNECTED", "transport not connected", "Call connect()")
        })?;
        st.typed.store(true, Ordering::Release);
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
        if let Some(fc) = &st.fc {
            let mut state = fc.lock().unwrap_or_else(|e| e.into_inner());
            if !state.live() { return Err(fc_closed()); }
            let route = state.correlation.results.get(call_id)
                .filter(|route| route.name == name && route.lifetime.is_current())
                .ok_or_else(|| fc_input_error("no current committed omni tool call matches this result"))?;
            // Only a receipt crosses the wire. Handler data and error text can
            // contain private media, local paths, or unrelated content.
            let status = if is_error || result["ok"] == false { "error" } else { "ok" };
            let payload = json!({
                "type": "input.tool_result",
                "tool_call_id": route.wire_id,
                "content": { "status": status }
            }).to_string();
            let lifetime = route.lifetime.clone();
            let scope = Arc::clone(fc);
            let sender = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            sender.as_ref().ok_or_else(fc_closed)?.send_control(ControlCmd::ScopedText(payload, Box::new(move |write| {
                let state = scope.lock().unwrap_or_else(|e| e.into_inner());
                if !state.live() {
                    return None;
                }
                lifetime.while_current(&state.cancel, write)
            })))?;
            state.correlation.results.remove(call_id);
            return Ok(());
        }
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

    fn cancel_response(&self, _reason: &str) -> Result<(), TransportError> {
        self.metrics.cancelled_responses.fetch_add(1, Ordering::Relaxed);
        if self.codec.uses_omni_units() {
            self.close(1000, "omni interrupted");
            return Ok(());
        }
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(st) = g.as_ref() else { return Ok(()) };
        st.typed.store(false, Ordering::Release);
        *st.hush.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
        let sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
        let Some(s) = sg.as_ref() else { return Ok(()) };
        let last = st.last.lock().unwrap_or_else(|e| e.into_inner()).clone().filter(|name| !name.is_empty());
        if let Some(cancel_json) = self.codec.encode_cancel(&self.desc, last.as_deref()) {
            let _ = s.send_control(ControlCmd::Text(cancel_json));
        }
        Ok(())
    }

    fn close(&self, code: u16, reason: &str) {
        self.connected.store(false, Ordering::Release);
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(st) = g.take() {
            st.connected.store(false, Ordering::Release);
            st.close_fc();
            let mut sg = st.sender.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(s) = sg.take() {
                let _ = s.send_control(ControlCmd::Close(code, reason.to_string()));
                s.shutdown();
            }
        }
    }

    fn is_connected(&self) -> bool {
        if self.codec.uses_omni_units() {
            let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            return inner.as_ref().and_then(|st| st.fc.as_ref())
                .is_some_and(|fc| fc.lock().unwrap_or_else(|e| e.into_inner()).live());
        }
        self.connected.load(Ordering::Acquire)
    }

    fn metrics(&self) -> Value {
        self.metrics.snapshot_json()
    }
}

impl Drop for WsRealtimeTransport {
    fn drop(&mut self) {
        if self.codec.uses_omni_units() {
            self.close(1000, "omni transport dropped");
        }
    }
}

fn fc_closed() -> TransportError {
    TransportError::transient(
        "E_OMNI_CLOSED",
        "omni session is closed",
        "Open a new authorized session",
    )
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

    fn discard_revoked_input(&self) {
        self.audio_ring.discard_revoked_input();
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
            .map(|t| crate::shared_tools::format_live_tool_spec_for_dialect(t, desc))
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

    fn encode_cancel(&self, desc: &TransportAdapterDescriptor, answer: Option<&str>) -> Option<String> {
        OpenAiRealtimeDialect.encode_cancel(desc, answer)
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
        "llama_cpp_omni_fc",
        Arc::new(|desc, cb| Arc::new(WsRealtimeTransport::new(desc, Arc::new(LlamaCppOmniFcDialect), cb))),
    );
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
// Bounded Concurrent Tool Worker Pool (N=8, act_lock, denial_count, LRU(128))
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
/// strictly FIFO-serializing mutating tools (`act`, `draw`) under `MutatingFifo` + `denial_count`
/// + `LRU(128)` dedup and hierarchical `TurnCancelToken::child_token()`.
pub struct ToolWorkerPool {
    max_workers: usize,
    in_flight: Arc<std::sync::atomic::AtomicUsize>,
    mutating_fifo: Arc<MutatingFifo>,
    denial_count: Arc<AtomicU64>,
    dedup: Arc<ToolCallDedup>,
    active_tokens: Arc<Mutex<HashMap<String, TurnCancelToken>>>,
    mutating_tools: Arc<Mutex<Vec<String>>>,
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
            denial_count: Arc::new(AtomicU64::new(0)),
            dedup: Arc::new(ToolCallDedup::new(dedup_cap)),
            active_tokens: Arc::new(Mutex::new(HashMap::new())),
            mutating_tools: Arc::new(Mutex::new(mutating_tools)),
            root_cancel,
        }
    }

    pub fn set_mutating_tools(&self, mutating_tools: Vec<String>) {
        if let Ok(mut g) = self.mutating_tools.lock() {
            *g = mutating_tools;
        }
    }

    pub fn denial_count(&self) -> u64 {
        self.denial_count.load(Ordering::Acquire)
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

        let is_mutating = self
            .mutating_tools
            .lock()
            .map(|g| g.iter().any(|m| m == &name))
            .unwrap_or(false);
        let denials_at_submission = self.denial_count.load(Ordering::Acquire);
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
        let denial_bg = Arc::clone(&self.denial_count);
        let dedup_bg = Arc::clone(&self.dedup);
        let tokens_bg = Arc::clone(&self.active_tokens);
        let call_id_err = call_id.clone();

        let spawn_res = thread::Builder::new()
            .name(format!("xdive-tool-{}", name))
            .spawn(move || {
                let outcome = if let Some(ticket) = mutating_ticket {
                    // Wait strictly in FIFO submission order before checking cancellation/denial_count.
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
                    } else if denial_bg.load(Ordering::Acquire) != denials_at_submission {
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
    fn fc_append_holds_the_session_and_input_guards_through_the_socket_write() {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        for revoke in ["session", "root", "unit", "mic"] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let mut writer = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let (mut peer, _) = listener.accept().unwrap();
            peer.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let cancel = TurnCancelToken::new();
            let unit = TurnCancelToken::new();
            let mic = TurnCancelToken::new();
            let input = OmniUnit {
                audio: Some(OmniAudio::Captured(
                    AudioChunk::new(vec![], 16_000, 0).with_input_lifetime(mic.clone()),
                )),
                masked_jpegs: vec![],
                input_revoked: unit.clone(),
            };
            let (events, _) = OmniEventQueue::new(cancel.clone());
            let scope = Arc::new(Mutex::new(FcSession {
                socket: writer.try_clone().unwrap(),
                cancel: cancel.clone(),
                tools: vec![],
                correlation: FcCorrelation {
                    in_flight: Some(FcUnit {
                        id: "capture".into(),
                        index: 0,
                        lifetime: input.lifetime(),
                        sent: false,
                        started: false,
                        calls: vec![],
                    }),
                    ..FcCorrelation::default()
                },
                events,
                receipt_pong: None,
                closed: false,
            }));
            let command = || fc_unit_command(scope.clone(), "capture".into(), "capture".into());
            let ControlCmd::ScopedText(_, with_permission) = command() else {
                unreachable!()
            };
            let ControlCmd::ScopedText(_, queued) = command() else {
                unreachable!()
            };

            let (started_tx, started_rx) = mpsc::channel();
            let (revoking_tx, revoking_rx) = mpsc::channel();
            let (revoked_tx, revoked_rx) = mpsc::channel();
            thread::scope(|threads| {
                let scope_for_revoke = scope.clone();
                let revoke = match revoke {
                    "root" => Some(cancel),
                    "unit" => Some(unit),
                    "mic" => Some(mic),
                    _ => None,
                };
                threads.spawn(move || {
                    started_rx.recv().unwrap();
                    revoking_tx.send(()).unwrap();
                    if let Some(token) = revoke {
                        token.cancel("revoked");
                    } else {
                        scope_for_revoke.lock().unwrap().close();
                    }
                    revoked_tx.send(()).unwrap();
                });

                with_permission(&mut || {
                    assert!(matches!(
                        scope.try_lock(),
                        Err(std::sync::TryLockError::WouldBlock)
                    ));
                    started_tx.send(()).unwrap();
                    revoking_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                    assert_eq!(
                        revoked_rx.recv_timeout(Duration::from_millis(25)),
                        Err(mpsc::RecvTimeoutError::Timeout)
                    );
                    writer.write_all(b"first")
                })
                .expect("current write is allowed")
                .unwrap();
                revoked_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            });

            assert!(queued(&mut || panic!("revoked {revoke} reached the socket")).is_none());
            writer.shutdown(Shutdown::Write).ok();
            let mut received = Vec::new();
            peer.read_to_end(&mut received).unwrap();
            assert_eq!(received, b"first");
        }
    }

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
