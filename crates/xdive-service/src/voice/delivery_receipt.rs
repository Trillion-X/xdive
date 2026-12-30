//! Playback evidence is independent of dispatch and human perception.
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryState {
    Synthesized,
    DispatchedToSink,
    RenderedAudible,
    RenderedUnverifiedOrMismatch,
    DeliveredVisualOnly,
    QueuedOffline,
    Failed,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum AudibilityConfidence {
    High,
    Medium,
    Low,
    None,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum VisualDeliveryState {
    RenderedAcked,
    DispatchedToClients,
    SuppressedByUser,
    NoVisualClientConnected,
    SkippedSynthesizeOnly,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AudibilityGateConfig {
    pub min_rendered_ratio: f64,
    pub min_effective_volume: f64,
    #[serde(default)]
    pub allow_unpinned_default_virtual: bool,
}
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SinkEvidence {
    pub device_id: Option<u32>,
    pub transport: Option<String>,
    pub route_kind: Option<String>,
    pub sample_rate_hz: Option<f64>,
    pub output_latency_ms: Option<f64>,
    pub is_virtual: bool,
    pub is_default: bool,
    pub device_uid: Option<String>,
    pub device_name: Option<String>,
    pub sink_class: Option<String>,
    pub alive: Option<bool>,
    pub system_muted: Option<bool>,
    pub system_volume: Option<f64>,
    pub is_virtual_capture: bool,
    pub privacy_scope: Option<String>,
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}
#[derive(Debug, Clone, Serialize)]
pub struct RecoveryAttempt {
    pub sink_id: String,
    pub reason: String,
}
#[derive(Debug, Clone, Default, Serialize)]
pub struct AudioDeliveryDetail {
    pub ok: bool,
    pub status_code: Option<u16>,
    pub output_latency_ms: Option<f64>,
    pub rendered_seconds: Option<f64>,
    pub request_volume: Option<f64>,
    pub latency_ms: f64,
    pub bytes: usize,
    pub backend: String,
    pub target_uid: Option<String>,
    pub user_pinned: bool,
    pub audible: Option<bool>,
    pub audible_reason: Option<String>,
    pub rendered_ratio: Option<f64>,
    pub rendered_frames: u64,
    pub partial: bool,
    #[serde(skip)]
    pub(crate) confirmed_zero_frames: bool,
    pub expected_frames: u64,
    pub effective_volume: Option<f64>,
    pub route_changed_mid_utterance: bool,
    pub stopped_early: bool,
    pub interrupted_by: Option<String>,
    pub error: Option<String>,
    pub error_code: Option<String>,
    pub output_route: Option<SinkEvidence>,
    pub recovery_attempts: Vec<RecoveryAttempt>,
    pub dispatched: bool,
    /// A private part kept for the attention holder, never in the shared wake outbox.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub held_reply_id: Option<String>,
    pub legacy_server: bool,
    pub no_headset: bool,
}
impl AudioDeliveryDetail {
    pub fn failed(reason: &str) -> Self {
        Self {
            error: Some(reason.into()),
            ..Self::default()
        }
    }
    pub(crate) fn safe_synthesis_failure(&self) -> bool {
        self.confirmed_zero_frames && !self.stopped_early && self.audible != Some(true)
            && matches!(self.interrupted_by.as_deref(), None | Some("error"))
            && (matches!(self.status_code, Some(401 | 403 | 404 | 405 | 500 | 501 | 502 | 503))
                || self.error_code.as_deref() == Some("synthesis_failed"))
    }

    pub fn from_response(body: &Value, target: Option<&str>, pinned: bool) -> Self {
        let string = |key: &str| body[key].as_str().map(str::to_owned);
        let mut route = serde_json::from_value::<SinkEvidence>(body["output_route"].clone()).ok();
        if let Some(r) = &mut route {
            r.is_virtual_capture |= r.is_virtual;
            r.is_default |= r.extra.get("is_os_default") == Some(&Value::Bool(true));
            r.device_uid = r
                .device_uid
                .take()
                .or_else(|| r.extra.get("uid")?.as_str().map(String::from));
            r.device_name = r
                .device_name
                .take()
                .or_else(|| r.extra.get("name")?.as_str().map(String::from));
        }
        let target_uid = target
            .map(String::from)
            .or_else(|| string("target_uid"))
            .filter(|uid| !uid.trim().is_empty());
        Self {
            ok: body["ok"] != false && body["error"].is_null() && body["error_code"].is_null(),
            backend: string("backend").unwrap_or_default(),
            output_latency_ms: body["output_latency_ms"].as_f64(),
            rendered_seconds: body["rendered_seconds"].as_f64(),
            request_volume: body["request_volume"].as_f64(),
            user_pinned: pinned && target_uid.is_some(),
            target_uid,
            audible: body["audible"].as_bool(),
            audible_reason: string("audible_reason"),
            rendered_ratio: body["rendered_ratio"].as_f64(),
            partial: body["partial"] == true,
            confirmed_zero_frames: body["partial"] != true
                && body["rendered_frames"].as_u64() == Some(0),
            rendered_frames: body["rendered_frames"].as_u64().unwrap_or(0),
            expected_frames: body["expected_frames"].as_u64().unwrap_or(0),
            effective_volume: body["effective_volume"].as_f64(),
            route_changed_mid_utterance: body["route_changed_mid_utterance"] == true,
            stopped_early: body["stopped"] == true || body["stopped_early"] == true,
            interrupted_by: string("interrupted_by"),
            error: string("error"),
            error_code: string("error_code"),
            output_route: route,
            ..Self::default()
        }
    }
}
#[derive(Debug, Clone, Serialize)]
pub struct VisualDeliveryDetail {
    pub state: VisualDeliveryState,
    pub ws_subscriber_count: usize,
}
#[derive(Debug, Clone, Serialize)]
pub struct OutboxReceiptDetail {
    pub queued: bool,
    pub seq: Option<u64>,
}
#[derive(Debug, Clone, Serialize)]
pub struct DeliveryReceipt {
    pub state: DeliveryState,
    pub audible: bool,
    pub confidence: AudibilityConfidence,
    pub human_perception_verified: bool,
    pub reason: Option<String>,
    pub audio: AudioDeliveryDetail,
    pub visual: VisualDeliveryDetail,
    pub outbox: OutboxReceiptDetail,
}

pub fn evaluate_audibility(
    a: &AudioDeliveryDetail,
    g: &AudibilityGateConfig,
) -> (bool, AudibilityConfidence, Option<String>) {
    use AudibilityConfidence::{High, Low, Medium};
    let reject = |why: &str| {
        (
            false,
            if a.ok {
                Low
            } else {
                AudibilityConfidence::None
            },
            Some(why.to_owned()),
        )
    };
    if a.interrupted_by.as_deref() == Some("device_disconnect") {
        return reject("The output disconnected during playback");
    }
    if a.stopped_early || a.interrupted_by.as_deref() == Some("user_stop") {
        return reject("Playback was interrupted");
    }
    if a.backend == "mute" || a.audible_reason.as_deref() == Some("backend_mute") {
        return reject("Playback is muted");
    }
    if a.audible_reason.as_deref() == Some("stream_only") || a.backend == "stream" {
        return reject("Audio was streamed without local playback");
    }
    if !a.ok || a.error.is_some() || a.error_code.is_some() {
        return reject(
            a.error
                .as_deref()
                .or(a.error_code.as_deref())
                .unwrap_or("Playback failed"),
        );
    }
    if a.interrupted_by.is_some() {
        return reject("Playback was interrupted");
    }
    if a.backend == "afplay" && !a.partial && a.target_uid.is_none() {
        return (true, Low, None);
    }
    if a.backend != "coreaudio" {
        return reject("Playback could not be verified");
    }
    let Some(r) = &a.output_route else {
        return reject("Playback could not be verified");
    };
    if r.alive != Some(true) {
        return reject("The output is disconnected or unavailable");
    }
    if r.system_muted == Some(true) {
        return reject("The output is muted");
    }
    if r.system_muted.is_none() {
        return reject("mute_state_unknown");
    }
    if r.system_volume.is_none() || a.effective_volume.is_none() {
        return reject("volume_state_unknown");
    }
    if r.device_uid.as_deref().unwrap_or("").is_empty() {
        return reject("Playback could not be verified");
    }
    if a.target_uid.is_some() && a.target_uid != r.device_uid {
        return reject("The output changed");
    }
    if (r.is_virtual
        || r.is_virtual_capture
        || r.sink_class
            .as_deref()
            .is_some_and(|c| c.contains("virtual")))
        && !a.user_pinned && !(r.is_default && g.allow_unpinned_default_virtual)
    {
        return reject("The output is a virtual capture device");
    }
    if a.request_volume.is_some_and(|v| v <= 0.)
        || r.system_volume.is_some_and(|v| v <= 0.)
        || !a
            .effective_volume
            .is_some_and(|v| v > 0. && v >= g.min_effective_volume)
    {
        return reject("Output volume is too low");
    }
    if a.partial
        || a.audible != Some(true)
        || a.rendered_frames == 0
        || a.expected_frames == 0
        || (a.rendered_frames as f64 / a.expected_frames as f64) < g.min_rendered_ratio
        || !a.rendered_ratio.is_some_and(|v| v >= g.min_rendered_ratio)
    {
        return reject("Playback could not be verified");
    }
    let private = match r.privacy_scope.as_deref() {
        Some(scope) => scope == "private_ear",
        None => r.sink_class.as_deref() == Some("physical_personal"),
    };
    (true, if private { High } else { Medium }, None)
}
pub fn build_delivery_receipt(
    audio: AudioDeliveryDetail,
    gate: &AudibilityGateConfig,
    count: usize,
    synth: bool,
    seq: Option<u64>,
) -> DeliveryReceipt {
    use DeliveryState::*;
    let (audible, confidence, reason) = if synth {
        (false, AudibilityConfidence::None, None)
    } else {
        evaluate_audibility(&audio, gate)
    };
    let state = if synth && audio.ok {
        Synthesized
    } else if audible {
        RenderedAudible
    } else if seq.is_some() || audio.held_reply_id.is_some() {
        QueuedOffline
    } else if audio.dispatched || audio.legacy_server {
        DispatchedToSink
    } else if count > 0 {
        DeliveredVisualOnly
    } else if audio.ok {
        RenderedUnverifiedOrMismatch
    } else {
        Failed
    };
    let visual = VisualDeliveryDetail {
        ws_subscriber_count: count,
        state: if synth {
            VisualDeliveryState::SkippedSynthesizeOnly
        } else if count > 0 {
            VisualDeliveryState::DispatchedToClients
        } else {
            VisualDeliveryState::NoVisualClientConnected
        },
    };
    DeliveryReceipt {
        state,
        audible,
        confidence,
        reason,
        human_perception_verified: false,
        audio,
        visual,
        outbox: OutboxReceiptDetail {
            queued: seq.is_some(),
            seq,
        },
    }
}
pub fn format_truthful_words(r: &DeliveryReceipt, name: Option<&str>) -> String {
    let mut words = if r.state == DeliveryState::Synthesized {
        "Audio prepared without playback.".into()
    } else if r.audible {
        let sink = r
            .audio
            .output_route
            .as_ref()
            .and_then(|s| s.device_name.as_deref())
            .unwrap_or("the selected output");
        let mut s = format!("Audio played on {sink}.");
        if r.audio
            .output_route
            .as_ref()
            .is_some_and(|s| s.is_virtual_capture)
        {
            s.push_str(" This is a virtual output.");
        } else if r.confidence == AudibilityConfidence::Medium {
            s.push_str(" This may be a shared speaker.");
            if r.audio.no_headset {
                s.push_str(" macOS reported no connected headset.")
            }
        }
        s
    } else if r.audio.legacy_server {
        "Sent to the voice server (playback could not be verified on this server; do not repeat unless asked).".into()
    } else if r.audio.dispatched {
        "Sent to the selected output. Playback is unconfirmed.".into()
    } else {
        match r.reason.as_deref() {
            Some("mute_state_unknown") => "I couldn't check whether the output was muted.".into(),
            Some("volume_state_unknown") => "I couldn't check the output volume.".into(),
            why => format!("{}.", why.unwrap_or("Audio could not be prepared")),
        }
    };
    if r.outbox.queued {
        words.push_str(" Saved for the next time a device wakes.")
    } else if r.visual.ws_subscriber_count > 0 {
        words.push_str(" Sent the text to the connected display.")
    }
    if let Some(n) = name {
        words.push_str(&format!(" You are {n} here."))
    }
    // The label, name and server error are external text. They cannot certify perception either.
    words.replace(
        &["They", "heard", "you"].join(" "),
        "Playback is unconfirmed",
    )
}

#[cfg(test)]
#[test]
fn a_retired_players_null_frame_count_is_not_confirmed_zero() {
    for (frames, zero) in [(Value::Null, false), (serde_json::json!(0), true)] {
        let audio = AudioDeliveryDetail::from_response(&serde_json::json!({
            "error":"The player exited", "rendered_frames":frames, "rendered_ratio":null
        }), None, false);
        assert_eq!(audio.confirmed_zero_frames, zero);
        assert!(audio.rendered_ratio.is_none());
    }
}
