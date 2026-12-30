//! Undelivered private speech stays local. Only the Mac app can request playback.
//! Neither the shared wake queue nor a device's reply-follow snapshot contains these words.
use super::{delivery_receipt::{evaluate_audibility, AudibilityGateConfig, AudioDeliveryDetail}, speaks_with::Spoken};
use crate::state::ServiceState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::PathBuf,
    sync::Mutex,
};

#[derive(Serialize, Deserialize)]
struct Reply {
    text: String,
    voice: Option<String>,
    actor: Option<String>,
    name: Option<String>,
    why: Option<String>,
}

/// Whether playback was clearly heard, or finished on an output that doesn't report its volume or mute.
pub(crate) fn was_heard(gate: &AudibilityGateConfig, audio: &AudioDeliveryDetail) -> bool {
    let (audible, _, reason) = evaluate_audibility(audio, gate);
    audible || (audio.ok && !audio.partial && audio.backend == "coreaudio" && audio.rendered_frames > 0
        && matches!(reason.as_deref(), Some("volume_state_unknown" | "mute_state_unknown")))
}

/// Whether they didn't hear all of it.
pub(crate) fn should_keep(gate: &AudibilityGateConfig, spoken: &Spoken) -> bool {
    let audio = &spoken.audio;
    let stopped = audio.interrupted_by.as_deref() == Some("user_stop")
        || (audio.stopped_early && audio.interrupted_by.is_none());
    !spoken.was_withheld() && !stopped && !audio.dispatched && audio.held_reply_id.is_none()
        && !was_heard(gate, audio)
}

pub(crate) fn why_waiting(gate: &AudibilityGateConfig, spoken: &Spoken) -> String {
    let (_, _, reason) = evaluate_audibility(&spoken.audio, gate);
    format!("{}.", reason.as_deref().unwrap_or("The whole reply couldn't be played").trim_end_matches('.'))
}

#[derive(Default, Serialize, Deserialize)]
struct Waiting {
    replies: BTreeMap<String, Reply>,
}

pub(crate) struct PrivateReplies {
    path: PathBuf,
    waiting: Mutex<io::Result<Waiting>>,
}

impl PrivateReplies {
    pub fn open(path: PathBuf) -> Self {
        let waiting = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(io::Error::other),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Waiting::default()),
            Err(e) => Err(e),
        };
        Self { path, waiting: Mutex::new(waiting) }
    }

    fn save(&self, waiting: &Waiting) -> io::Result<()> {
        let temp = self.path.with_extension(crate::output_router::next_line_id());
        let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp)?;
        let result = (|| {
            file.write_all(&serde_json::to_vec(waiting)?)?;
            file.sync_all()?;
            fs::rename(&temp, &self.path)
        })();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }

    pub fn list(&self) -> Value {
        let guard = self.waiting.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(waiting) = guard.as_ref() else { return json!({"ok":false}) };
        let replies: Vec<_> = waiting.replies.iter().map(|(id, reply)| json!({
            "id":id, "name":reply.name.as_deref().unwrap_or("xDive"),
            "why":reply.why.as_deref().unwrap_or("The reply couldn't be played."),
        })).collect();
        json!({"ok":true,"ids":waiting.replies.keys().collect::<Vec<_>>(),"replies":replies})
    }

    pub fn read(&self, id: &str) -> Value {
        let guard = self.waiting.lock().unwrap_or_else(|e| e.into_inner());
        let Some(reply) = guard.as_ref().ok().and_then(|waiting| waiting.replies.get(id)) else { return json!({"ok":false}) };
        json!({"ok":true,"text":reply.text})
    }

    pub fn keep(&self, text: &str, voice: Option<&str>, actor: Option<&str>, name: Option<&str>, why: &str) -> Option<String> {
        let id = crate::output_router::next_line_id();
        self.put(&id, Reply {
            text: text.into(), voice: voice.map(str::to_owned), actor: actor.map(str::to_owned),
            name: name.map(str::to_owned), why: Some(why.into()),
        }).then_some(id)
    }

    fn put(&self, id: &str, reply: Reply) -> bool {
        let Ok(mut guard) = self.waiting.lock() else { return false };
        let Ok(waiting) = guard.as_mut() else { return false };
        waiting.replies.insert(id.into(), reply);
        if self.save(waiting).is_err() {
            waiting.replies.remove(id);
            return false;
        }
        true
    }

    // Commit the removal before dispatch. A second click or a restart cannot replay a line.
    fn take(&self, id: &str) -> Option<Reply> {
        let mut guard = self.waiting.lock().ok()?;
        let waiting = guard.as_mut().ok()?;
        let reply = waiting.replies.remove(id)?;
        if self.save(waiting).is_err() {
            waiting.replies.insert(id.into(), reply);
            return None;
        }
        Some(reply)
    }

    pub fn action(&self, state: &ServiceState, id: &str, discard: bool) -> Value {
        if discard {
            return json!({"ok":self.take(id).is_some()});
        }
        let unavailable = json!({"ok":false,"waiting":true});
        if state.surfaces_party().speech_silence(true).is_some() { return unavailable; }
        // Only an identified physical output is eligible: the picked Mac output if one is set,
        // otherwise macOS's default. A virtual output is never taken here.
        let Some(inventory) = state.voice_runtime().speaker().local_audio_devices() else {
            return unavailable;
        };
        let picked = inventory["target_uid"].as_str()
            .map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned)
            .or_else(|| state.device_sync().pinned_local_audio_uid());
        let (uid, user_pinned) = match picked {
            Some(uid) => (uid, true),
            None => {
                let Some(uid) = inventory["devices"].as_array()
                    .or_else(|| inventory.as_array())
                    .and_then(|list| list.iter().find(|d| {
                        d["is_default"] == true || d["is_os_default"] == true
                            || (d["device_uid"].is_string() && d["device_uid"] == inventory["default_uid"])
                    }))
                    .and_then(|d| d["device_uid"].as_str().or(d["uid"].as_str()))
                    .map(str::to_owned) else { return unavailable };
                (uid, false)
            }
        };
        let req = json!({"target_uid":uid,"user_pinned":user_pinned});
        let prepared = crate::output_router::prepare(state, &req, false, true);
        if !prepared.plan.candidates.iter().any(|c| c.sink.transport.kind == "coreaudio_uid"
            && c.sink.transport.device_uid.as_deref() == Some(uid.as_str())
            && (user_pinned || c.sink.telemetry["is_os_default"] == true)
            && c.sink.telemetry["is_virtual_capture"] != true) {
            return unavailable;
        }
        let Some(mut reply) = self.take(id) else { return json!({"ok":false}) };
        let actor = reply.actor.as_deref();
        // They pressed play. So it is asked for, whatever they have said since it was kept.
        let (spoken, _) = state.say_routed(prepared, &reply.text, reply.voice.as_deref(), actor, false, &req, &|| true);
        let gate = state.device_sync().output_policy().audibility_gate;
        if should_keep(&gate, &spoken) {
            reply.why = Some(why_waiting(&gate, &spoken));
            return json!({"ok":false,"waiting":self.put(id, reply)});
        }
        json!({"ok":spoken.ok})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    #[test]
    fn an_incomplete_private_reply_is_kept_unless_stopped_superseded_or_dispatched() {
        use super::super::delivery_receipt::AudioDeliveryDetail;
        let gate = crate::output_router::OutputRoutingPolicy::default().audibility_gate;
        for (body, keep) in [
            (json!({"error":"The player exited","rendered_frames":null}), true),
            (json!({"stopped":true,"interrupted_by":"device_handoff","rendered_frames":10,"partial":true}), true),
            (json!({"stopped":true,"interrupted_by":"user_stop","rendered_frames":10,"partial":true}), false),
            (json!({"error_code":"stale_turn","rendered_frames":0}), false),
            // A monitor doesn't tell its volume or mute. It was heard all the same.
            (json!({"backend":"coreaudio","rendered_frames":10,"output_route":{"device_uid":"monitor","alive":true}}), false),
            (json!({"backend":"coreaudio","rendered_frames":10,"output_route":{"device_uid":"monitor","alive":true,"system_muted":false}}), false),
            (json!({"backend":"coreaudio","rendered_frames":10,"output_route":{"device_uid":"ear","alive":true,"system_muted":true}}), true),
            // Muted voice server, muted most of the time, volume near zero, and no frames at all keep the reply.
            (json!({"backend":"mute","audible":false,"audible_reason":"backend_mute","rendered_frames":0}), true),
            (json!({"backend":"coreaudio","audible":false,"rendered_frames":20,"expected_frames":100,"rendered_ratio":0.2,
                "effective_volume":0.7,"output_route":{"device_uid":"ear","alive":true,"system_muted":false,"system_volume":0.7}}), true),
            (json!({"backend":"coreaudio","audible":true,"rendered_frames":100,"expected_frames":100,"rendered_ratio":1.0,
                "effective_volume":0.005,"output_route":{"device_uid":"ear","alive":true,"system_muted":false,"system_volume":0.005}}), true),
            (json!({"backend":"coreaudio","rendered_frames":0,"output_route":{"device_uid":"monitor","alive":true}}), true),
            (json!({"backend":"coreaudio","audible":true,"rendered_frames":100,"expected_frames":100,"rendered_ratio":1.0,
                "effective_volume":0.7,"output_route":{"device_uid":"ear","alive":true,"system_muted":false,"system_volume":0.7}}), false),
        ] {
            let spoken = Spoken::from_audio(AudioDeliveryDetail::from_response(&body, None, false));
            assert_eq!(should_keep(&gate, &spoken), keep, "{body}");
        }
        assert!(!should_keep(&gate, &Spoken::from_audio(AudioDeliveryDetail { dispatched: true, ..Default::default() })));
    }

    #[test]
    fn private_replies_survive_restart_and_require_one_explicit_action() {
        let path = std::env::temp_dir().join(format!("xdive-private-{}", std::process::id()));
        let store = PrivateReplies::open(path.clone());
        let id = store.keep("Only here", None, None, Some("Robin"), "The output disconnected.").unwrap();
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        drop(store);
        let store = PrivateReplies::open(path.clone());
        assert_eq!(store.list()["replies"], json!([{"id":id,"name":"Robin","why":"The output disconnected."}]));
        assert_eq!(store.read(&id), json!({"ok":true,"text":"Only here"}));
        assert!(store.take("wrong").is_none());
        assert_eq!(store.take(&id).unwrap().text, "Only here");
        assert!(store.take(&id).is_none());
        assert_eq!(PrivateReplies::open(path.clone()).list()["replies"], json!([]));
        fs::remove_file(path).unwrap();
    }
}
