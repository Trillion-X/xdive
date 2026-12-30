//! Open sink descriptors. Only trusted discovery can bind a hardware UID.
//! Registration never grants a process launch or network dispatch authority.
use crate::voice::delivery_receipt::AudibilityGateConfig;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    time::{Duration, Instant},
};

#[derive(Debug, Clone, Deserialize)]
pub struct OutputRoutingPolicy {
    pub audibility_gate: AudibilityGateConfig,
    pub privacy_scope_rank: BTreeMap<String, i64>,
    pub lease_ttl_ms: u64,
    pub profiles: BTreeMap<String, Profile>,
    pub score_terms: Value,
    pub visual_fallback: VisualFallback,
}
#[derive(Debug, Clone, Deserialize)]
pub struct VisualFallback {
    pub event: String,
    pub receipt_event: String,
    pub elevated_dwell_ms: u64,
}
#[derive(Debug, Clone, Deserialize)]
pub struct SinkCatalog {
    sinks: Vec<OutputSink>,
    local_audio: LocalAudio,
}
#[derive(Debug, Clone, Deserialize)]
struct LocalAudio {
    surface_id: String,
    capabilities: Vec<Capability>,
    private_classes: Vec<String>,
}
#[derive(Debug, Clone, Deserialize, Serialize)]
struct Capability {
    modality: String,
}
impl Default for SinkCatalog {
    fn default() -> Self {
        serde_json::from_str(include_str!("../../../tools/say-which-device-has-attention/read-data/output-sinks-catalog.json")).unwrap()
    }
}
impl SinkCatalog {
    pub fn valid(&self) -> bool {
        !self.local_audio.surface_id.trim().is_empty()
            && !self.local_audio.capabilities.is_empty()
            && self.local_audio.capabilities.iter().all(|c| !c.modality.trim().is_empty())
    }

}
#[derive(Debug, Clone, Deserialize)]
pub struct Profile {
    accepted_modalities: Vec<String>,
    max_fallbacks: usize,
}
impl Default for OutputRoutingPolicy {
    fn default() -> Self {
        serde_json::from_str(include_str!(
            "../../../tools/say-which-device-has-attention/read-data/output-routing-policy.json"
        ))
        .unwrap()
    }
}
impl OutputRoutingPolicy {
    pub fn valid(&self) -> bool {
        !self.visual_fallback.event.trim().is_empty()
            && !self.visual_fallback.receipt_event.trim().is_empty()
            && self.profiles.get("speech_reply").is_some_and(|p| !p.accepted_modalities.is_empty())
    }

    pub(crate) fn private_speech(&self, req: &Value) -> bool {
        req["profile"].as_str().unwrap_or("speech_reply") == "speech_reply"
            && req["min_privacy_scope"].as_str().is_some_and(|scope| {
                self.privacy_scope_rank.get(scope).is_none_or(|rank| {
                    *rank > self.privacy_scope_rank.get("shared_room").copied().unwrap_or(0)
                })
            })
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutputSink {
    #[serde(alias = "id")]
    pub sink_id: String,
    #[serde(default)]
    pub surface_id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub privacy_scope: String,
    pub capabilities: Vec<Value>,
    pub transport: SinkTransport,
    #[serde(default)]
    pub telemetry: Value,
    #[serde(default)]
    pub user_policy: Value,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SinkTransport {
    pub kind: String,
    #[serde(default)]
    pub device_uid: Option<String>,
    #[serde(default)]
    pub endpoint: Option<String>,
    #[serde(flatten)]
    pub options: serde_json::Map<String, Value>,
}
impl OutputSink {
    // A new lease with the same id cannot redirect an existing pin.
    fn destination(&self) -> Value {
        // Compare the fields that determine delivery directly. Do not persist unrelated
        // transport metadata supplied by a runtime registration.
        json!([self.surface_id, self.transport.kind, self.transport.endpoint,
            self.transport.device_uid, self.transport.options.get("path")])
    }

    fn is_speech_surface_sink(&self) -> bool {
        self.transport.kind == "xdive_ws_surface"
            && !self.surface_id.is_empty()
            && self
                .capabilities
                .iter()
                .any(|c| c.as_str().or(c["modality"].as_str()) == Some("speech.text"))
    }
}
#[derive(Debug, Clone)]
struct Lease {
    sink: OutputSink,
    expires: Option<Instant>,
    local: bool,
}
#[derive(Debug, Clone)]
pub struct OutputRouter {
    rows: BTreeMap<String, Lease>,
    catalog: SinkCatalog,
    server_pin: Option<String>,
    default_reported: bool,
}
#[derive(Debug, Serialize, Clone)]
pub struct SinkScoreTrace {
    pub sink: OutputSink,
    pub attention_holder_match: bool,
    pub score: i64,
    pub latency_ms: f64,
}
#[derive(Debug, Clone, Default)]
pub(crate) enum DeskAudience {
    #[default]
    Everyone,
    Surface(String),
    Suppressed,
}

#[derive(Debug, Serialize)]
pub struct RoutingPlan {
    #[serde(skip)]
    pub(crate) desk_audience: DeskAudience,
    pub attention_seq: u64,
    pub attention_holder: Option<String>,
    pub candidates: Vec<SinkScoreTrace>,
    pub available_physical_sinks: Vec<Value>,
    pub rejected: BTreeMap<String, String>,
    pub pinned: bool,
    #[serde(skip)]
    pub(crate) mac_default_only: bool,
    pub no_headset: bool,
    /// The device the replies play on, when it isn't this Mac.
    pub elsewhere: Option<String>,
    /// Why that device can't play them, when it is known but not usable.
    pub elsewhere_trouble: Option<String>,
}
/// Why a private line isn't said while the Mac's sound goes into a recorder or an equalizer.
pub(crate) const PRIVATE_VIRTUAL: &str = "Your Mac's sound goes into another app right now";
const OTHERS_HEAR_IT: &str = "Other people could hear it on this output";

/// The error code of a line whose device can't play it. This Mac never stands in.
pub(crate) const DEVICE_AWAY: &str = "selected_device_unavailable";

/// The app names a device by its kind; any other id says nothing to a person.
pub(crate) fn device_words(device: &str) -> String {
    if device.chars().all(char::is_alphabetic) { format!("your {device}") } else { "another device".into() }
}
fn merge(target: &mut Value, patch: &Value) {
    if let Some(fields) = patch.as_object() {
        for (k, v) in fields {
            target[k] = v.clone()
        }
    }
}
impl OutputRouter {
    pub fn new(catalog: SinkCatalog) -> Self {
        let mut rows = BTreeMap::new();
        for sink in catalog.sinks.iter().cloned() {
                rows.insert(
                    sink.sink_id.clone(),
                    Lease {
                        sink,
                        expires: None,
                        local: true,
                    },
                );
        }
        Self {
            rows,
            catalog,
            server_pin: None,
            default_reported: false,
        }
    }
    /// Dispatch currently sends text parts. A room subscription, screen or haptic
    /// capability alone must not take speech away from a working Mac.
    pub(crate) fn speech_surface(&self, id: &str) -> Option<&str> {
        let sink = &self.rows.get(id)?.sink;
        sink.is_speech_surface_sink().then_some(sink.surface_id.as_str())
    }

    /// Whether `surface_id` currently holds at least one unexpired, reachable speech sink lease.
    pub(crate) fn has_live_speech_sink_at(&self, surface_id: &str, now: Instant) -> bool {
        self.rows.values().any(|lease| {
            lease.expires.is_none_or(|t| t > now)
                && lease.sink.is_speech_surface_sink()
                && lease.sink.surface_id == surface_id
                && lease.sink.telemetry["alive"] != false
                && lease.sink.telemetry["reachable"] != false
        })
    }

    /// Latest expiry among live speech sink leases for `surface_id` (when the last lease would lapse).
    pub(crate) fn next_speech_lease_expiry(&self, surface_id: &str) -> Option<Instant> {
        let now = Instant::now();
        self.rows
            .values()
            .filter(|lease| {
                lease.expires.is_some_and(|t| t > now)
                    && lease.sink.is_speech_surface_sink()
                    && lease.sink.surface_id == surface_id
                    && lease.sink.telemetry["alive"] != false
                    && lease.sink.telemetry["reachable"] != false
            })
            .filter_map(|lease| lease.expires)
            .max()
    }

    /// Expire elapsed leases and report `(surface_id, expired_at)` for any speech surface leases removed.
    pub(crate) fn expire_and_report_speech_surfaces(&mut self, now: Instant) -> Vec<(String, Instant)> {
        let mut expired = Vec::new();
        self.rows.retain(|_, lease| {
            if let Some(deadline) = lease.expires {
                if deadline <= now {
                    if lease.sink.is_speech_surface_sink() {
                        expired.push((lease.sink.surface_id.clone(), deadline));
                    }
                    return false;
                }
            }
            true
        });
        expired
    }

    /// Whether the user pinned a non-local sink; pinned remote outputs never spill on ordinary loss fallback.
    pub(crate) fn has_remote_pin(&self, preferences: &BTreeMap<String, Value>) -> bool {
        preferences.iter().any(|(id, policy)| {
            policy["pinned_by_user"] == true
                && !id.starts_with("ca:")
                && !self.rows.get(id).is_some_and(|lease| lease.local)
        })
    }

    fn expire(&mut self) {
        let _ = self.expire_and_report_speech_surfaces(Instant::now());
    }
    fn deadline(t: &Value, p: &OutputRoutingPolicy) -> Instant {
        Instant::now()
            + Duration::from_millis(
                t["lease_ttl_ms"]
                    .as_u64()
                    .unwrap_or(p.lease_ttl_ms)
                    .min(86400000),
            )
    }
    pub fn operation(
        &mut self,
        op: &str,
        req: &Value,
        p: &OutputRoutingPolicy,
        preferences: &mut BTreeMap<String, Value>,
    ) -> (u16, Value) {
        self.expire();
        let row = req.get("sink").unwrap_or(req);
        let id = row["sink_id"].as_str().or(row["id"].as_str()).unwrap_or("");
        let error = |code, reason: &str| {
            (
                code,
                json!({"ok":false,"status":code,"error":reason,"error_code":reason}),
            )
        };
        if op == "sink_list" {
            return (
                200,
                json!({"ok":true,"sinks":self.rows.values().map(|r|&r.sink).collect::<Vec<_>>()}),
            );
        }
        if op == "sink_register" {
            if row["transport"]["kind"] == "exec_pipe" || row["transport"] == "exec_pipe" {
                return error(403, "EXEC_PIPE_LOCAL_ONLY");
            }
            let Ok(mut sink) = serde_json::from_value::<OutputSink>(row.clone()) else {
                return error(400, "INVALID_SINK");
            };
            if id.trim().is_empty()
                || id.starts_with("ca:")
                || sink.transport.kind == "coreaudio_uid"
                || self.rows.get(id).is_some_and(|l| l.local)
            {
                return error(400, "RESERVED_SINK");
            }
            if sink.privacy_scope.is_empty() {
                sink.privacy_scope = "external_network".into()
            }
            if !sink.telemetry.is_null() && !sink.telemetry.is_object()
                || !sink.user_policy.is_null() && !sink.user_policy.is_object()
            {
                return error(400, "INVALID_SINK");
            }
            // Runtime descriptors cannot grant themselves a persistent pin.
            sink.user_policy = preferences.get(id).cloned().unwrap_or_default();
            if sink.user_policy["pinned_by_user"] == true
                && sink.user_policy["pinned_destination"] != sink.destination()
            {
                return error(403, "PINNED_TRANSPORT_CHANGED");
            }
            let expires = Some(Self::deadline(&sink.telemetry, p));
            self.rows.insert(
                id.into(),
                Lease {
                    sink,
                    expires,
                    local: false,
                },
            );
        } else if op == "sink_set_policy" {
            let patch = req.get("user_policy").or(req.get("policy")).unwrap_or(req);
            if !patch.is_object() || patch.get("pinned_destination").is_some() || patch.get("pinned_by_user").is_some_and(|v| !v.is_boolean()) {
                return error(400, "INVALID_POLICY");
            }
            // The user can release a pin even while the device is disconnected.
            if !self.rows.contains_key(id) && !preferences.contains_key(id) {
                return error(404, "SINK_NOT_FOUND");
            }
            if patch["pinned_by_user"] == true {
                for (other, policy) in preferences.iter_mut() {
                    if other != id && policy["pinned_by_user"] == true {
                        policy["pinned_by_user"] = json!(false);
                        if let Some(old) = self.rows.get_mut(other) {
                            old.sink.user_policy = policy.clone();
                        }
                    }
                }
            }
            let pref = preferences.entry(id.to_owned()).or_default();
            merge(pref, patch);
            if let Some(lease) = self.rows.get_mut(id) {
                if !lease.local && pref["pinned_by_user"] == true {
                    pref["pinned_destination"] = lease.sink.destination();
                }
                lease.sink.user_policy = pref.clone();
            }
        } else {
            let Some(lease) = self.rows.get_mut(id) else {
                return error(404, "SINK_NOT_FOUND");
            };
            match op {
                "sink_heartbeat" if !lease.local => {
                    merge(&mut lease.sink.telemetry, &req["telemetry"]);
                    lease.expires = Some(Self::deadline(&lease.sink.telemetry, p));
                }
                "sink_unregister" if !lease.local => {
                    self.rows.remove(id);
                }
                _ => return error(400, "INVALID_SINK_OPERATION"),
            }
        }
        (200, json!({"ok":true,"sink_id":id}))
    }
    pub fn sync_local_audio_sinks(
        &mut self,
        devices: &Value,
        p: &OutputRoutingPolicy,
        preferences: &BTreeMap<String, Value>,
    ) {
        // It didn't answer just now: what it told last still counts, until that is too old.
        if devices.is_null() { return; }
        self.rows.retain(|_, r| !(r.local && r.expires.is_some()));
        // A voice that can't list the outputs has no pin, and plays wherever macOS plays everything else.
        let rows = devices["devices"].as_array().or_else(|| devices.as_array());
        self.server_pin = devices["target_uid"].as_str().map(str::to_owned);
        self.default_reported = rows.is_some_and(|rows| devices.get("default_uid").is_some()
            || rows.iter().any(|row| row.get("is_default").is_some() || row.get("is_os_default").is_some()));
        let local = &self.catalog.local_audio;
        for d in rows.into_iter().flatten() {
            let Some(uid) = d["device_uid"]
                .as_str()
                .or(d["uid"].as_str())
                .filter(|s| !s.trim().is_empty())
            else {
                continue;
            };
            let id = format!("ca:{uid}");
            let label = d["device_name"]
                .as_str()
                .or(d["name"].as_str())
                .unwrap_or(uid);
            // A Bluetooth transport (including CoreAudio blue/blea) identifies
            // the link, not whether anybody else can hear the device.
            let bluetooth = ["transport", "route_kind"].iter().any(|key| {
                d[*key].as_str().is_some_and(|v| {
                    let v = v.to_ascii_lowercase();
                    v.starts_with("bluetooth") || matches!(v.as_str(), "blue" | "blea")
                })
            });
            let personal = local.private_classes.iter().any(|c| d["sink_class"] == *c);
            let private = if bluetooth {
                matches!(
                    d["sink_class"].as_str(),
                    Some(
                        "headphones"
                            | "headset"
                            | "earbuds"
                            | "personal_headset"
                            | "personal_earbuds"
                    )
                ) || (d["sink_class"] == "physical_personal"
                    && matches!(
                        d["data_source"].as_str(),
                        Some("headphones" | "headset" | "earbuds")
                    ))
            } else {
                personal || d["privacy_scope"] == "private_ear"
            };
            let mut telemetry = d.clone();
            telemetry["latency_ms"] = d
                .get("latency_ms")
                .unwrap_or(&d["output_latency_ms"])
                .clone();
            telemetry["muted"] = json!(d["system_muted"] == true || d["muted"] == true);
            telemetry["effective_volume"] = d
                .get("effective_volume")
                .filter(|v| !v.is_null())
                .unwrap_or(&d["system_volume"])
                .clone();
            telemetry["is_virtual_capture"] = json!(
                d["is_virtual_capture"] == true
                    || d["is_virtual"] == true
                    || d["sink_class"] == "virtual_capture"
                    || d["route_kind"] == "virtual"
                    || matches!(d["transport"].as_str(), Some("virt" | "virtual"))
            );
            if bluetooth && !private && telemetry["is_virtual_capture"] != true {
                telemetry["sink_class"] = json!("physical_shared");
                telemetry["privacy_scope"] = json!("shared_room");
            }
            telemetry["is_os_default"] = json!(match devices.get("default_uid") {
                Some(default) => default.as_str() == Some(uid),
                None => d["is_default"] == true || d["is_os_default"] == true,
            });
            let sink = OutputSink {
                sink_id: id.clone(),
                surface_id: local.surface_id.clone(),
                label: label.into(),
                tags: vec![],
                privacy_scope: if private {
                    "private_ear"
                } else {
                    "shared_room"
                }
                .into(),
                capabilities: local.capabilities.iter().map(|c| json!(c)).collect(),
                transport: SinkTransport {
                    kind: "coreaudio_uid".into(),
                    device_uid: Some(uid.into()),
                    endpoint: None,
                    options: Default::default(),
                },
                telemetry,
                user_policy: preferences.get(&id).cloned().unwrap_or_default(),
            };
            let expires = Some(Self::deadline(&sink.telemetry, p));
            self.rows.insert(
                id,
                Lease {
                    sink,
                    expires,
                    local: true,
                },
            );
        }
    }
    pub fn this_mac(&self) -> &str {
        &self.catalog.local_audio.surface_id
    }
    fn effective_holder<'a>(&'a self, attention: &'a Value) -> &'a str {
        attention["holder"].as_str().filter(|h| !h.is_empty()).unwrap_or_else(|| self.this_mac())
    }

    /// The device that holds attention, when replies must not sound on this Mac.
    /// A microphone only suggests a device, so an output pinned here outranks it. A device the person chose outranks the pin.
    pub fn elsewhere(&self, attention: &Value, preferences: &BTreeMap<String, Value>) -> Option<String> {
        let holder = attention["holder"].as_str().filter(|h| !h.is_empty() && *h != self.this_mac())?;
        if attention["has_player"] != true {
            return None;
        }
        if attention["ordinary_fallback_to_mac"] == true && !self.has_remote_pin(preferences) {
            return None;
        }
        let pinned_here = || self.server_pin.is_some()
            || preferences.iter().any(|(id, policy)| id.starts_with("ca:") && policy["pinned_by_user"] == true);
        (attention["chosen"] == true || !pinned_here()).then(|| holder.to_owned())
    }
    pub fn plan(
        &mut self,
        p: &OutputRoutingPolicy,
        req: &Value,
        attention: &Value,
        preferences: &BTreeMap<String, Value>,
    ) -> RoutingPlan {
        self.expire();
        // Whoever names an output for this one line gets it. Everything else follows the person.
        let is_named = req["user_pinned"] == true
            || ["target_uid", "sink_id", "target_sink_id"].iter().any(|k| !req[*k].is_null());
        let elsewhere = if is_named { None } else { self.elsewhere(attention, preferences) };
        let server_pin = self.server_pin.as_deref().filter(|_| elsewhere.is_none());
        let uid = server_pin.or(req["target_uid"].as_str());
        let id = req["sink_id"].as_str().or(req["target_sink_id"].as_str());
        let pin = preferences
            .iter()
            .find(|(_, v)| v["pinned_by_user"] == true)
            .map(|(k, _)| k.as_str())
            .or_else(|| {
                self.rows
                    .values()
                    .find(|l| l.local && l.sink.user_policy["pinned_by_user"] == true)
                    .map(|l| l.sink.sink_id.as_str())
            })
            .filter(|key| elsewhere.is_none() || !key.starts_with("ca:"));
        let pinned = server_pin.is_some() || pin.is_some() || is_named;
        let profile = req["profile"].as_str().unwrap_or("speech_reply");
        let mac_default_only = self.default_reported && self.rows.values().any(|r| r.local && r.expires.is_some())
            && elsewhere.is_none() && !pinned
            && ordinary_speech(req);
        let min = req["min_privacy_scope"]
            .as_str()
            .map(|s| p.privacy_scope_rank.get(s).copied().unwrap_or(i64::MAX))
            .unwrap_or(0);
        // Freeze the audience before publishing anything, including when a private
        // destination disappeared and its previous scope can no longer be established.
        let shared = p.privacy_scope_rank.get("shared_room").copied().unwrap_or(0);
        let private_destination = |key: &str| {
            self.rows.get(key).is_none_or(|row| {
                let sink = &row.sink;
                let policy = preferences.get(key).unwrap_or(&sink.user_policy);
                let scope = policy["privacy_scope"].as_str().unwrap_or(&sink.privacy_scope);
                sink.transport.kind == "xdive_ws_surface"
                    || p.privacy_scope_rank.get(scope).is_none_or(|rank| *rank > shared)
                    || p.privacy_scope_rank.get(&sink.privacy_scope).is_some_and(|rank| *rank > shared)
            })
        };
        // A preference for an unpaired device may use the Mac for ordinary
        // replies only. A private request must wait for an eligible destination.
        let waiting_for_private = min > shared && !is_named && elsewhere.is_none()
            && attention["holder"].as_str().is_some_and(|h| !h.is_empty() && h != self.this_mac());
        let restricted = elsewhere.is_some()
            || min > shared
            || [id, pin].into_iter().flatten().any(private_destination)
            || uid.is_some_and(|uid| private_destination(&format!("ca:{uid}")));
        let mut out = RoutingPlan {
            desk_audience: if restricted {
                DeskAudience::Suppressed
            } else {
                DeskAudience::Everyone
            },
            attention_holder: Some(self.effective_holder(attention).to_owned()),
            attention_seq: attention["seq"].as_u64().unwrap_or(0),
            candidates: vec![],
            available_physical_sinks: vec![],
            rejected: BTreeMap::new(),
            pinned,
            mac_default_only,
            no_headset: true,
            elsewhere,
            elsewhere_trouble: None,
        };
        if waiting_for_private {
            out.rejected.insert("privacy".into(), "Your selected device has no private audio connection".into());
            return out;
        }
        let Some(profile) = p.profiles.get(profile) else {
            return out;
        };
        for (key, row) in &self.rows {
            let s = &row.sink;
            let t = &s.telemetry;
            let u = preferences.get(key).unwrap_or(&s.user_policy);
            let scope =
                if s.transport.kind == "coreaudio_uid" && u["privacy_scope"] == "private_ear" {
                    "private_ear"
                } else {
                    &s.privacy_scope
                };
            let rank = p.privacy_scope_rank.get(scope).copied().unwrap_or(0);
            let matched = self.effective_holder(attention) == s.surface_id && !s.surface_id.is_empty();
            if s.transport.kind == "coreaudio_uid" && scope == "private_ear" && t["alive"] == true {
                out.no_headset = false
            }
            if s.transport.kind == "coreaudio_uid"
                && t["alive"] == true
                && t["is_virtual_capture"] != true
                && u["excluded_by_user"] != true
            {
                out.available_physical_sinks
                    .push(json!({"uid":s.transport.device_uid,"name":s.label}));
            }
            let selected = req
                .get("target_uid")
                .is_none_or(|v| v.is_null() || v.as_str().is_some_and(|x| Some(x) == uid))
                && uid.is_none_or(|v| {
                    s.transport.kind == "coreaudio_uid"
                        && s.transport.device_uid.as_deref() == Some(v)
                })
                && id.is_none_or(|v| key == v)
                && pin.is_none_or(|v| key == v);
            let virtual_output = t["is_virtual_capture"] == true || t["is_virtual"] == true;
            // Picked for everything isn't picked for private lines: somebody may be recording it.
            let explicit_virtual = if min > shared {
                req["user_pinned"] == true || (pinned && u["privacy_scope"] == "private_ear")
            } else { pinned && req["user_pinned"] != false };
            let default_virtual = p.audibility_gate.allow_unpinned_default_virtual
                && ordinary_speech(req) && !pinned && s.transport.kind == "coreaudio_uid" && t["is_os_default"] == true;
            let compatible = s.capabilities.iter().any(|c| {
                c.as_str().or(c["modality"].as_str()).is_some_and(|m| {
                    req["modality"].as_str().is_none_or(|v| v == m)
                        && profile
                            .accepted_modalities
                            .iter()
                            .any(|v| v == "*" || v == m)
                })
            });
            let reason = if s.transport.kind == "xdive_ws_surface" && profile.accepted_modalities.iter().any(|m| m == "speech.text")
                && self.speech_surface(key).is_none() {
                Some("This device cannot play spoken replies")
            } else if !selected || (pinned && uid.is_none() && id.is_none() && pin.is_none())
            {
                Some("Different pinned output")
            } else if mac_default_only && (s.transport.kind != "coreaudio_uid" || t["is_os_default"] != true) {
                Some("macOS selected a different output")
            } else if out.elsewhere.is_some() && row.local && !matched {
                Some("Replies play on another device")
            } else if s.transport.kind == "xdive_ws_surface" && !matched {
                Some("This surface does not hold attention")
            } else if s.transport.kind == "xdive_ws_surface"
                && matched
                && attention["ordinary_fallback_to_mac"] == true
                && id.is_none()
                && pin.is_none()
            {
                Some("The output is disconnected")
            } else if virtual_output && !explicit_virtual && !default_virtual {
                Some(if min > shared { PRIVATE_VIRTUAL } else { "Virtual capture skipped" })
            } else if u["excluded_by_user"] == true || !compatible {
                Some("Output excluded by policy")
            } else if rank < min && !(virtual_output && explicit_virtual) {
                Some(OTHERS_HEAR_IT)
            } else if (s.transport.kind == "coreaudio_uid" && t["alive"] != true)
                || t["alive"] == false
                || t["reachable"] == false
            {
                Some("The output is disconnected")
            } else if t["muted"] == true || t["system_muted"] == true {
                Some("The output is muted")
            } else if t["effective_volume"]
                .as_f64()
                .is_some_and(|v| v <= 0. || v < p.audibility_gate.min_effective_volume)
                || t["system_volume"].as_f64() == Some(0.)
            {
                Some("The volume is too low")
            } else if !row.local
                && id.is_none()
                && pin.is_none()
                && req["profile"] != "custom_signal"
                && !(matched && s.transport.kind == "xdive_ws_surface")
            {
                Some("Select this output explicitly")
            } else {
                None
            };
            if let Some(reason) = reason {
                if matched && out.elsewhere.is_some() {
                    out.elsewhere_trouble = Some(reason.into());
                }
                out.rejected.insert(key.clone(), reason.into());
                continue;
            }
            let weight = |k: &str| p.score_terms[k].as_i64().unwrap_or(0).clamp(-10000, 10000);
            let mut score = rank
                .saturating_mul(weight("privacy_multiplier"))
                .clamp(-100000, 100000)
                + u["priority_bias"].as_i64().unwrap_or(0).clamp(-1000, 1000);
            for k in ["in_use_or_worn", "route_active", "is_os_default"] {
                if t[k] == true {
                    score += weight(k)
                }
            }
            if t["companion_input_id"].is_string()
                && t["companion_input_id"] == attention["companion_input_id"]
            {
                score += weight("companion_input_match")
            }
            out.candidates.push(SinkScoreTrace {
                sink: OutputSink {
                    privacy_scope: scope.into(),
                    ..s.clone()
                },
                attention_holder_match: matched,
                score,
                latency_ms: t["latency_ms"].as_f64().unwrap_or(1e9),
            });
        }
        out.candidates.sort_by(|a, b| {
            b.attention_holder_match
                .cmp(&a.attention_holder_match)
                .then(b.score.cmp(&a.score))
                .then(a.latency_ms.total_cmp(&b.latency_ms))
                .then(a.sink.sink_id.cmp(&b.sink.sink_id))
        });
        if let Some(first) = out.candidates.first() {
            if first.sink.transport.kind == "xdive_ws_surface" {
                out.desk_audience = DeskAudience::Surface(first.sink.surface_id.clone());
            }
            let floor = p
                .privacy_scope_rank
                .get(&first.sink.privacy_scope)
                .copied()
                .unwrap_or(0);
            out.candidates.retain(|c| {
                p.privacy_scope_rank
                    .get(&c.sink.privacy_scope)
                    .copied()
                    .unwrap_or(0)
                    >= floor
            });
        }
        // A fallback may never move a public transcript onto a private surface.
        if matches!(out.desk_audience, DeskAudience::Everyone) {
            out.candidates.retain(|c| c.sink.transport.kind != "xdive_ws_surface");
        }
        out.candidates
            .truncate(profile.max_fallbacks.saturating_add(1));
        out
    }
}

/// Send OSC strings in network format, including OSC's four-byte padding.
fn send_osc(endpoint: &str, path: &str, text: &str) -> bool {
    let endpoint = endpoint
        .trim_start_matches("osc://")
        .trim_start_matches("udp://");
    let (address, path) = endpoint
        .find('/')
        .map(|i| endpoint.split_at(i))
        .unwrap_or((endpoint, path));
    let Ok(addr) = address.parse::<std::net::SocketAddr>() else {
        return false;
    };
    if !addr.ip().is_loopback()
        || !path.starts_with('/')
        || path.contains('\0')
        || text.contains('\0')
    {
        return false;
    }
    let mut packet = Vec::new();
    for s in [path, ",s", text] {
        packet.extend_from_slice(s.as_bytes());
        packet.resize((packet.len() + 4) & !3, 0);
    }
    std::net::UdpSocket::bind(if addr.is_ipv4() {
        "127.0.0.1:0"
    } else {
        "[::1]:0"
    })
    .is_ok_and(|sock| sock.send_to(&packet, addr).is_ok())
}

#[derive(Clone, Copy, PartialEq)]
enum Sent {
    Yes,
    No,
    /// Nobody was connected. The device can still fetch the part.
    Kept(usize),
    Unwanted,
}

fn dispatch_signal(
    state: &crate::state::ServiceState,
    sink: &OutputSink,
    text: &str,
    part: Option<&crate::device_sync::KeyedReplyPart>,
    reply_id: &str,
    seq: u64,
    is_wanted: &dyn Fn() -> bool,
) -> Sent {
    let sent = |ok| if ok { Sent::Yes } else { Sent::No };
    let transport = &sink.transport;
    let endpoint = transport.endpoint.as_deref().unwrap_or_default();
    let message = json!({"type":"output:dispatch","sink_id":sink.sink_id,"surface_id":sink.surface_id,"text":text});
    match transport.kind.as_str() {
        "http_post" => {
            // A runtime registration cannot grant permission to forward speech outside this Mac.
            use crate::endpoint_cfg::{is_loopback_host, own_server_address, parse_http_or_https_url};
            let Ok(url) = own_server_address(endpoint) else {
                return Sent::No;
            };
            if !parse_http_or_https_url(&url).is_some_and(|address| is_loopback_host(&address.host)) {
                return Sent::No;
            };
            sent(matches!(
                crate::endpoint_cfg::request(
                    &url,
                    "POST",
                    Some(("application/json", message.to_string().as_bytes())),
                    &[],
                    Duration::from_secs(2)
                ),
                Ok((200..=299, _))
            ))
        }
        "osc_udp" => sent(send_osc(
            endpoint,
            transport
                .options
                .get("path")
                .and_then(Value::as_str)
                .unwrap_or("/xdive/output"),
            text,
        )),
        "xdive_ws_surface" if !sink.surface_id.is_empty() => {
            // Only the holder can play or acknowledge a part. A dispatch never advances the cursor.
            let Some(part) = part.and_then(|part| state.device_sync().queue_output_part(
                reply_id, part.clone(), &sink.surface_id, seq, true,
            )) else { return Sent::No; };
            if !is_wanted() {
                state.device_sync().cancel_unsent_part(reply_id, part.key);
                return Sent::Unwanted;
            }
            let sent = state.send_speech_to_surface(&sink.surface_id, &json!({
                "type": "output:dispatch", "sink_id": sink.sink_id, "surface_id": sink.surface_id,
                "reply_id":reply_id, "attention_seq":seq, "part":part
            }));
            if sent {
                state.tts_echo().mark_remote_tts(&part.voice, &part.text);
                Sent::Yes
            } else {
                Sent::Kept(part.key)
            }
        }
        _ => Sent::No,
    }
}

pub(crate) fn next_line_id() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!(
        "say:{}:{}",
        crate::state::now_unix_ms(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    )
}

fn ordinary_speech(req: &Value) -> bool {
    req["min_privacy_scope"].is_null() && (req["modality"].is_null() || req["modality"] == "speech.text")
        && req["profile"].as_str().unwrap_or("speech_reply") == "speech_reply"
}

/// Freeze the audience and stop generation before publishing the transcript.
/// The playback turn can then block without delaying the public desk.
pub(crate) struct Prepared {
    pub(crate) speaker: crate::voice::speaks_with::Speaker,
    stops: u64,
    devices: Option<Value>,
    began: Instant,
    newest_words: u64,
    pub(crate) voice_requested: bool,
    pub plan: RoutingPlan,
}

pub(crate) fn prepare(state: &crate::state::ServiceState, req: &Value, synth: bool, voice_requested: bool) -> Prepared {
    let (began, newest_words) = (Instant::now(), state.newest_words());
    let speaker = state.voice_runtime().speaker();
    let stops = speaker.stop_count();
    let devices = (!synth && state.surfaces_party().speech_silence(voice_requested).is_none()).then(|| speaker.local_audio_devices()).flatten();
    let store = state.device_sync();
    let nothing = if speaker.can_list_outputs() { Value::Null } else { json!([]) };
    let plan = if synth { store.output_plan(req) } else {
        store.plan_with_inventory(req, devices.as_ref().unwrap_or(&nothing))
    };
    Prepared { speaker, stops, devices, began, newest_words, voice_requested, plan }
}

/// Never replay a partially rendered or interrupted line. A transport failure
/// with unknown progress is not evidence that the line can safely be repeated.
pub(crate) fn deliver(
    mut prepared: Prepared,
    state: &crate::state::ServiceState,
    req: &Value,
    text: &str,
    voice: Option<&str>,
    actor: Option<&str>,
    volume: f64,
    synth: bool,
    is_wanted: &dyn Fn() -> bool,
) -> (crate::voice::speaks_with::Spoken, Vec<Value>) {
    for attempt in 0..3 {
        let was_public_local = prepared.plan.elsewhere.is_none()
            && !prepared.plan.pinned
            && matches!(prepared.plan.desk_audience, DeskAudience::Everyone);
        let (spoken, available) = deliver_once(&prepared, state, req, text, voice, actor, volume, synth, is_wanted);
        if attempt == 2
            || synth
            || !was_public_local
            || !ordinary_speech(req)
            || spoken.audio.error_code.as_deref() != Some("route_changed")
            || spoken.audio.stopped_early
            || spoken.audio.partial
            || spoken.audio.rendered_frames > 0
            || prepared.speaker.stop_count() != prepared.stops
        {
            return (spoken, available);
        }
        let current = state.device_sync().output_plan(req);
        if current.pinned || (current.elsewhere.is_none() && current.attention_holder != prepared.plan.attention_holder) {
            return (spoken, available);
        }
        let (devices, plan) = if current.elsewhere.is_some() {
            (prepared.devices, current)
        } else {
            let devices = prepared.speaker.local_audio_devices();
            let nothing = if prepared.speaker.can_list_outputs() { Value::Null } else { json!([]) };
            let plan = state.device_sync().plan_with_inventory(req, devices.as_ref().unwrap_or(&nothing));
            if plan.pinned || (plan.elsewhere.is_none() && plan.attention_holder != prepared.plan.attention_holder) {
                return (spoken, available);
            }
            (devices, plan)
        };
        prepared = Prepared { devices, plan, ..prepared };
    }
    unreachable!()
}

fn deliver_once(
    prepared: &Prepared,
    state: &crate::state::ServiceState,
    req: &Value,
    text: &str,
    voice: Option<&str>,
    actor: Option<&str>,
    volume: f64,
    synth: bool,
    is_wanted: &dyn Fn() -> bool,
) -> (crate::voice::speaks_with::Spoken, Vec<Value>) {
    use crate::voice::{
        delivery_receipt::{AudioDeliveryDetail, RecoveryAttempt},
        speaks_with::{OutputTarget, Spoken},
    };
    let Prepared { speaker, stops, devices, began, newest_words, voice_requested, plan } = prepared;
    let (stops, voice_requested) = (*stops, *voice_requested);
    let store = state.device_sync();
    let policy = store.output_policy();
    let turn_number = req.as_object().and_then(crate::state::requested_turn_number);
    // Never wait for the microphone while holding the surface playback lock.
    // The audio thread also needs that lock to stop the old reply.
    let hears_and_checks = || {
        if turn_number.is_some() && !synth { state.hears_them_out(*began, *newest_words); }
        is_wanted()
    };
    let part_for = || state.surface_speech_part(speaker, text, voice, actor, turn_number, voice_requested);
    let unwanted = || {
        let mut spoken = Spoken::unwanted();
        spoken.desk_audience = plan.desk_audience.clone();
        (spoken, plan.available_physical_sinks.clone())
    };
    let failed = |reason: &str| Spoken::from_audio(AudioDeliveryDetail::failed(reason));
    let refusal = if text.trim().is_empty() {
        Some(("empty_text", "No words to speak"))
    } else if let Some(silence) = (!synth).then(|| state.surfaces_party().speech_silence(voice_requested)).flatten() {
        Some(silence)
    } else if !synth && volume <= 0. {
        Some(("zero_volume", "The volume is zero"))
    } else { None };
    if let Some((code, reason)) = refusal {
        if !is_wanted() { return unwanted(); }
        let mut spoken = failed(reason);
        spoken.audio.error_code = Some(code.into());
        spoken.desk_audience = plan.desk_audience.clone();
        return (spoken, vec![]);
    }
    if synth {
        return (state.say_on_output(speaker, text, voice, actor, volume, true, None, stops, &|_| true, is_wanted), vec![]);
    }
    let quiet = || state.surfaces_party().speech_silence(voice_requested);
    let ordinary = !plan.pinned && ordinary_speech(req);
    let speak = |target: Option<OutputTarget<'_>>| {
        // Check again once the line has the playback turn. No stale pin or
        // OS default can authorize a different device.
        let same_route = |current: &RoutingPlan| {
            current.attention_holder == plan.attention_holder
                && current.pinned == plan.pinned
                && current.elsewhere == plan.elsewhere
        };
        let matches = |current: &RoutingPlan| {
            same_route(current)
                && match target {
                    Some(target) => current.candidates.iter().any(|c| {
                        c.sink.transport.kind == "coreaudio_uid"
                            && c.sink.transport.device_uid.as_deref() == Some(target.uid)
                            && (!target.allow_default_fallback || c.sink.telemetry["is_os_default"] == true)
                    }),
                    None => !current.pinned && !current.mac_default_only && current.candidates.is_empty(),
                }
        };
        let can_refresh = plan.mac_default_only || devices.is_some();
        let valid = |refresh: bool| {
            if quiet().is_some() || speaker.stop_count() != stops { return false; }
            let current = store.output_plan(req);
            if !same_route(&current) { return false; }
            let matched = matches(&current);
            if (refresh || !matched) && can_refresh {
                // Without an answer the plan stands while holder, pin and device haven't changed.
                let Some(fresh) = speaker.local_audio_devices() else { return true };
                store.sync_local_audio_sinks(&fresh);
                return matches(&store.output_plan(req));
            }
            matched
        };
        let mut result = state.say_on_output(speaker, text, voice, actor, volume, false, target, stops, &valid, &hears_and_checks);
        if result.audio.error_code.as_deref() == Some("route_changed") {
            if let Some((code, reason)) = quiet() {
                result = failed(reason);
                result.audio.error_code = Some(code.into());
            }
        }
        result
    };
    let mut desk_audience = plan.desk_audience.clone();
    let available = plan.available_physical_sinks.clone();
    let mut attempts = plan
        .rejected
        .iter()
        .map(|(id, reason)| RecoveryAttempt {
            sink_id: id.clone(),
            reason: reason.clone(),
        })
        .collect::<Vec<_>>();
    let mut spoken = if plan.pinned {
        failed("The selected output is unavailable")
    } else {
        failed("No suitable output is available")
    };
    if let Some(device) = plan.elsewhere.as_deref().filter(|_| plan.candidates.is_empty()) {
        let trouble = plan.elsewhere_trouble.as_deref().unwrap_or("The device isn't connected");
        let mut reason = format!("Replies are set to play on {}. {trouble}", device_words(device));
        // An absent lease must not make a private reply public or lose it. Use the same
        // keyed parts as a broken surface connection. A muted or excluded sink stays silent.
        if !hears_and_checks() { return unwanted(); }
        let _turn = store.surface_playback.lock().unwrap_or_else(|e| e.into_inner());
        let mut held = None;
        if plan.elsewhere_trouble.is_none() && ordinary && speaker.stop_count() == stops
            && quiet().is_none()
        {
            let id = req["reply_id"].as_str().map(str::to_owned).unwrap_or_else(next_line_id);
            let part = part_for();
            if state.speech_part_is_stale(&part) || !is_wanted() { return unwanted(); }
            if speaker.stop_count() == stops && quiet().is_none() {
                if let Some(part) = store.queue_output_part(&id, part, device, plan.attention_seq, false) {
                    if state.speech_part_is_stale(&part) {
                        store.cancel_unsent_part(&id, part.key);
                        return unwanted();
                    }
                    store.mark_unsent_speech(&id, part.key, plan.attention_seq, actor, true);
                    reason.push_str(". The line is kept for it");
                    held = Some(id);
                }
            }
        }
        spoken = failed(&reason);
        spoken.audio.held_reply_id = held;
        spoken.audio.error_code = Some(DEVICE_AWAY.into());
    } else if plan.candidates.is_empty()
        && devices
            .as_ref()
            .is_none_or(|v| v["devices"].is_null() && !v.is_array())
        && !plan.mac_default_only
        && ordinary
    {
        // Older engines have no device inventory. A 2xx alone still cannot prove playback.
        spoken = speak(None);
    } else if policy.private_speech(req) && plan.rejected.values().any(|reason| reason == PRIVATE_VIRTUAL) {
        spoken = failed(PRIVATE_VIRTUAL);
    } else if let Some(reason) = plan
        .rejected
        .values()
        .find(|s| !matches!(s.as_str(), "Different pinned output" | "macOS selected a different output"))
    {
        spoken = failed(reason)
    }
    if plan.mac_default_only && plan.candidates.is_empty() {
        spoken.audio.error_code = Some("macos_output_unavailable".into());
    }
    if plan.pinned && plan.elsewhere.is_none() && plan.candidates.is_empty() && spoken.audio.error_code.is_none() {
        spoken.audio.error_code = Some("selected_output_unavailable".into());
    }
    for candidate in &plan.candidates {
        let sink = &candidate.sink;
        if sink.transport.kind == "xdive_ws_surface" {
            desk_audience = DeskAudience::Suppressed;
        }
        let remote = sink.transport.kind != "coreaudio_uid";
        if remote && !hears_and_checks() { return unwanted(); }
        let part = (sink.transport.kind == "xdive_ws_surface").then(part_for);
        let _surface_turn = part.as_ref().map(|_| store.surface_playback.lock().unwrap_or_else(|e| e.into_inner()));
        if speaker.stop_count() != stops {
            spoken = Spoken::from_audio(AudioDeliveryDetail {
                stopped_early: true,
                audible: Some(false),
                interrupted_by: Some("user_stop".into()),
                ..Default::default()
            });
            break;
        }
        let current = store.device_attention_get();
        let mac = store.this_mac();
        if current["holder"].as_str().filter(|h| !h.is_empty()).unwrap_or(&mac) != plan.attention_holder.as_deref().unwrap_or(&mac) {
            spoken = failed("Attention moved to another device");
            spoken.audio.error_code = Some("route_changed".into());
            break;
        }
        if let Some((code, reason)) = quiet() {
            spoken = failed(reason);
            spoken.audio.error_code = Some(code.into());
            break;
        }
        if sink.transport.kind != "coreaudio_uid" {
            let reply_id = req["reply_id"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(next_line_id);
            // A private line is for this connection only. Never put it in the
            // reply-follow snapshot, where a later holder could fetch it.
            let private_surface = part.is_some() && (policy.private_speech(req) || plan.pinned);
            if part.is_some() {
                let current = store.output_plan(req);
                let eligible = current.attention_seq == plan.attention_seq && current.pinned == plan.pinned
                    && current.candidates.iter().any(|c| c.sink.sink_id == sink.sink_id
                        && c.sink.surface_id == sink.surface_id && c.sink.transport.kind == sink.transport.kind);
                if !eligible {
                    let why = current.rejected.get(&sink.sink_id).map(String::as_str)
                        .unwrap_or("The selected output changed before playback");
                    spoken = failed(why);
                    spoken.audio.error_code = Some(if private_surface { "private_surface_unavailable" } else { "route_changed" }.into());
                    break;
                }
            }
            if part.as_ref().is_some_and(|part| state.speech_part_is_stale(part)) || !is_wanted() {
                return unwanted();
            }
            let sent = if let Some(part) = part.as_ref().filter(|_| private_surface) {
                let id = next_line_id();
                if state.send_speech_to_surface(&sink.surface_id, &json!({
                    "type":"output:dispatch", "sink_id":sink.sink_id, "surface_id":sink.surface_id,
                    "reply_id":id, "attention_seq":plan.attention_seq, "ephemeral":true, "part":part
                })) {
                    store.remember_ephemeral_playback(&id, part, &sink.surface_id, plan.attention_seq);
                    state.tts_echo().mark_remote_tts(&part.voice, &part.text);
                    Sent::Yes
                } else {
                    store.note_surface_disconnected(&sink.surface_id);
                    Sent::No
                }
            } else {
                dispatch_signal(state, sink, text, part.as_ref(), &reply_id, plan.attention_seq,
                    &|| is_wanted() && part.as_ref().is_none_or(|part| !state.speech_part_is_stale(part)))
            };
            if sent == Sent::Unwanted { return unwanted(); }
            if sink.transport.kind == "xdive_ws_surface" {
                match sent {
                    Sent::Yes => {
                        store.note_surface_dispatched_ok(&sink.surface_id);
                        desk_audience = DeskAudience::Surface(sink.surface_id.clone());
                    }
                    Sent::Kept(key) => {
                        if part.as_ref().is_some_and(|part| state.speech_part_is_stale(part)) {
                            store.cancel_unsent_part(&reply_id, key);
                            return unwanted();
                        }
                        store.mark_unsent_speech(&reply_id, key, plan.attention_seq, actor, ordinary);
                        store.note_surface_disconnected(&sink.surface_id);
                    }
                    Sent::No | Sent::Unwanted => {}
                }
            }
            spoken = Spoken::from_audio(AudioDeliveryDetail {
                ok: sent == Sent::Yes,
                dispatched: sent == Sent::Yes,
                held_reply_id: (matches!(sent, Sent::Kept(_))).then_some(reply_id),
                backend: sink.transport.kind.clone(),
                error: match sent {
                    Sent::Yes => None,
                    Sent::No | Sent::Unwanted => Some("Output dispatch failed".into()),
                    Sent::Kept(_) => Some("The selected device isn't connected. The line is kept for it".into()),
                },
                error_code: if private_surface && sent == Sent::No {
                    Some("private_surface_unavailable".into())
                } else {
                    (matches!(sent, Sent::Kept(_)) && plan.elsewhere.is_some()).then(|| DEVICE_AWAY.into())
                },
                ..Default::default()
            });
            // No acknowledgement of playback is not permission to replay elsewhere.
            break;
        }
        let Some(uid) = sink.transport.device_uid.as_deref() else {
            continue;
        };
        spoken = speak(Some(OutputTarget {
            uid,
            // An OS default can be chosen by a recording app. Only a user pin opts into capture.
            user_pinned: plan.pinned && req["user_pinned"] != false,
            private_output: policy.private_speech(req),
            // The system player can't name an output. So it never says a private line, nor one for an output they picked.
            allow_default_fallback: ordinary && !plan.pinned && sink.telemetry["is_os_default"] == true,
        }));
        if spoken.was_withheld() { return unwanted(); }
        let audio = &mut spoken.audio;
        audio.no_headset = plan.no_headset;
        if let Some(route) = &mut audio.output_route {
            if route.device_uid.as_deref() == Some(uid) {
                route.privacy_scope = Some(sink.privacy_scope.clone());
            }
            route.is_virtual_capture |= sink.telemetry["is_virtual_capture"] == true;
        }
        let disconnected = audio.interrupted_by.as_deref() == Some("device_disconnect");
        if !audio.confirmed_zero_frames
            || audio.stopped_early
            || (audio.interrupted_by.is_some() && !disconnected)
            || audio.audible != Some(false)
            || audio.backend != "coreaudio"
            || audio.status_code == Some(504)
        {
            break;
        }
        attempts.push(RecoveryAttempt {
            sink_id: sink.sink_id.clone(),
            reason: audio
                .audible_reason
                .clone()
                .or(audio.error_code.clone())
                .unwrap_or_else(|| "No frames rendered".into()),
        });
    }
    spoken.desk_audience = desk_audience;
    spoken.audio.recovery_attempts = attempts;
    (spoken, available)
}
