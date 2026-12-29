//! The room's live overlay, on the owner's Mac. Friends' messages reach the service from the owner's
//! app (`room.message.in`), sealed exactly as viewer.js sealed them on the data channel. They show
//! on the owner's screen through the service's own cursor and drawing paths. What the owner and the
//! owner's AIs point at and draw is sealed here (`room.message.out`), and the app sends it to every
//! friend. No web request, no thread, no polling. Every decision is `surface_bridge_engine`'s.

use crate::state::ServiceState;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::{SystemTime, UNIX_EPOCH};
use surface_bridge_engine::capture_bridge::{ControlApproval, OverlayEventTranslator, TranslatedOverlayEvent};
use surface_bridge_engine::config::SurfaceBridgeConfig;
use surface_bridge_engine::errors::SurfaceBridgeError;
use surface_bridge_engine::room_crypto::{EnvelopeSealer, RoomDataKey};

/// What the room needs from the host's room record. Copied, so the bridge never reads the record.
#[derive(Clone)]
pub struct RoomLink {
    pub room_id: String,
    pub host_actor: String,
    pub e2ee_key: String,
}

/// One message for the app to send to the friends. `lane` is `cursor` (newest wins) or `control`
/// (in order, never dropped), the two lanes viewer.js already opens.
#[derive(Debug, Clone, PartialEq)]
pub struct OutMessage {
    pub lane: &'static str,
    /// The person or AI whose cursor or drawing this is. The app keys the cursor lane by it.
    pub from_actor: String,
    pub kind: String,
    pub item_id: String,
    pub payload: String,
}

/// What is on the shared screen now, so a reconnecting app can be sent it again: every owner
/// drawing still there, and each person's newest cursor. Old cursor moves are not kept.
#[derive(Default)]
struct ScreenMemory {
    drawings: BTreeMap<(String, String), OutMessage>,
    cursors: BTreeMap<String, OutMessage>,
}

struct Shared {
    room_id: String,
    translator: Mutex<OverlayEventTranslator>,
    sealer: Mutex<EnvelopeSealer>,
    /// Item ids on the owner's screen, by the person who made them. Removal clears them.
    owner_items: Mutex<BTreeMap<String, BTreeSet<String>>>,
    screen: Mutex<ScreenMemory>,
    /// Friends whose cursor the app is showing now (`room.cursor.show`), so leaving or stopping can forget them.
    friend_cursors: Mutex<BTreeSet<String>>,
    /// Host-only in-memory control approvals (H4: ONE Door, never populated from guest messages).
    control_approvals: Mutex<BTreeMap<String, ControlApproval>>,
    /// Monotonic stop generation incremented whenever control is revoked or stopped (H6).
    stop_generation: AtomicU64,
    owner: Weak<ServiceState>,
}

/// The room's bridge. The room record holds it.
#[derive(Clone)]
pub struct RoomBridge {
    shared: Arc<Shared>,
}

impl fmt::Debug for RoomBridge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "RoomBridge")
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl RoomBridge {
    /// `roster` is the host's own invites (actor -> acl_mode). `owner` is the service itself.
    pub fn open(link: RoomLink, roster: BTreeMap<String, String>, owner: Weak<ServiceState>) -> Result<Self, String> {
        let key = RoomDataKey::derive(&link.e2ee_key, &link.room_id).map_err(|e| e.to_string())?;
        let mut translator = OverlayEventTranslator::new(&link.room_id, SurfaceBridgeConfig::default()).map_err(|e| e.to_string())?;
        translator.host_actor = link.host_actor.clone();
        translator.roster = roster;
        translator.room_key = Some(key.clone());
        Ok(RoomBridge {
            shared: Arc::new(Shared {
                room_id: link.room_id,
                translator: Mutex::new(translator),
                sealer: Mutex::new(EnvelopeSealer::new(key)),
                owner_items: Mutex::new(BTreeMap::new()),
                screen: Mutex::new(ScreenMemory::default()),
                friend_cursors: Mutex::new(BTreeSet::new()),
                control_approvals: Mutex::new(BTreeMap::new()),
                stop_generation: AtomicU64::new(1),
                owner,
            }),
        })
    }

    /// Records where a published surface sits on its display, so a point lands on the right screen.
    pub fn register_surface(&self, record: &Value) {
        let _ = lock(&self.shared.translator).register_surface_json(record);
    }

    pub fn unregister_surface(&self, surface_id: &str) {
        lock(&self.shared.translator).surfaces.remove(surface_id);
    }

    /// Changes what an invited person may do. Applies from the next message.
    pub fn set_peer_acl(&self, actor: &str, acl_mode: &str) {
        let mut t = lock(&self.shared.translator);
        t.revoked_actors.remove(actor);
        t.roster.insert(actor.to_string(), acl_mode.to_string());
        drop(t);
        if acl_mode != "control" {
            self.revoke_control(actor);
        }
    }

    /// Host-approved, biometric-gated control grant stored only in memory (H4/H12).
    pub fn approve_control(&self, actor: &str, approved_by: &str, surface_id: Option<&str>, ttl_seconds: u64) -> (ControlApproval, u64) {
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as f64)
            .unwrap_or(0.0);
        let ttl = ttl_seconds.clamp(30, 3600);
        let approval = ControlApproval {
            actor_id: actor.to_string(),
            approved_by: approved_by.to_string(),
            surface_id: surface_id.map(str::to_string),
            expires_at: now_ms + (ttl as f64) * 1000.0,
            revoked: false,
        };
        {
            let mut t = lock(&self.shared.translator);
            t.revoked_actors.remove(actor);
            t.roster.insert(actor.to_string(), "control".to_string());
            let host = t.host_actor.clone();
            for (sid, surf) in t.surfaces.iter_mut() {
                if surf.owner_actor == host && surface_id.map_or(true, |wanted| wanted == sid) {
                    surf.acl_mode = "control".to_string();
                }
            }
        }
        let mut approvals = lock(&self.shared.control_approvals);
        // Every grant starts a fresh generation, even if the same person asks again.
        let generation = self.shared.stop_generation.fetch_add(1, Ordering::SeqCst) + 1;
        approvals.insert(actor.to_string(), approval.clone());
        (approval, generation)
    }

    /// Revokes one guest's active control approval and bumps the stop generation immediately (H6).
    pub fn revoke_control(&self, actor: &str) -> u64 {
        let mut approvals = lock(&self.shared.control_approvals);
        if approvals.remove(actor).is_some() {
            self.shared.stop_generation.fetch_add(1, Ordering::SeqCst) + 1
        } else {
            self.stop_generation()
        }
    }

    /// Emergency stop (`Esc×2` / Stop button): revokes ALL guest control approvals and returns affected actor IDs (H6).
    pub fn revoke_all_control(&self) -> (Vec<String>, u64) {
        let mut approvals = lock(&self.shared.control_approvals);
        let actors = approvals.keys().cloned().collect();
        approvals.clear();
        let gen = self.shared.stop_generation.fetch_add(1, Ordering::SeqCst) + 1;
        (actors, gen)
    }

    pub fn stop_generation(&self) -> u64 {
        self.shared.stop_generation.load(Ordering::SeqCst)
    }

    pub fn room_id(&self) -> &str {
        &self.shared.room_id
    }

    /// Private layers: an AI or window the owner keeps private is never sent to the room.
    /// Nothing sets this yet. R13 sets it from the owner's own controls.
    pub fn set_layer_visible(&self, surface_id: &str, actor: &str, visible: bool) {
        lock(&self.shared.translator).set_layer_visible(surface_id, actor, visible);
    }

    /// The owner's point or drawing, decided but not yet shown or sent. Pure: no screen, no network.
    /// It is sent only when it lies on the shared screen or window and its layer is not private.
    pub fn prepare_local(
        &self,
        event: &Value,
        acl_mode: &str,
        is_owner: bool,
    ) -> Result<(TranslatedOverlayEvent, Option<OutMessage>), SurfaceBridgeError> {
        let (translated, share) = {
            let t = lock(&self.shared.translator);
            let translated = t.translate(event, acl_mode, is_owner, None, None)?;
            let private = t.hidden_layers.contains(&(translated.surface_id.clone(), translated.actor_id.clone()));
            let share = !private && t.lies_on_surface(event);
            (translated, share)
        };
        if !share {
            return Ok((translated, None));
        }
        let mut item = event.clone();
        if let Some(obj) = item.as_object_mut() {
            obj.insert("kind".into(), json!(translated.kind));
        }
        let plain = json!({ "type": "overlay.event", "event": item });
        let payload = lock(&self.shared.sealer).seal_text(&translated.surface_id, &translated.actor_id, &plain)?;
        let lane = if translated.kind == "cursor" { "cursor" } else { "control" };
        let out = OutMessage {
            lane,
            from_actor: translated.actor_id.clone(),
            kind: translated.kind.clone(),
            item_id: translated.item_id.clone(),
            payload,
        };
        Ok((translated, Some(out)))
    }

    /// A point or drawing the owner's overlay reported as shown on the shared screen (`room.item.local`).
    /// Translated, sealed and remembered here. Nothing is shown again: the overlay already shows it.
    pub fn share_local(&self, event: &Value) -> Result<Option<OutMessage>, SurfaceBridgeError> {
        let host = lock(&self.shared.translator).host_actor.clone();
        let actor = event.get("actor_id").and_then(Value::as_str).unwrap_or("");
        let (_, out) = self.prepare_local(event, "draw", actor == host)?;
        // What a cursor just did is over for whoever connects later, so it is kept without that.
        let kept = if event.get("did").is_some() {
            let mut still = event.clone();
            if let Some(obj) = still.as_object_mut() {
                obj.remove("did");
            }
            self.prepare_local(&still, "draw", actor == host)?.1
        } else {
            out.clone()
        };
        if let Some(kept) = &kept {
            self.remember(kept);
        }
        Ok(out)
    }

    /// True when the person is one of the friends invited to this room (including visitors via a shared pass).
    pub fn is_friend(&self, actor: &str) -> bool {
        lock(&self.shared.translator).acl_for_actor(actor).is_some()
    }

    fn remember(&self, out: &OutMessage) {
        let mut m = lock(&self.shared.screen);
        match (out.lane, out.kind.as_str()) {
            ("cursor", _) => {
                m.cursors.insert(out.from_actor.clone(), out.clone());
            }
            (_, "erase") => m.drawings.retain(|(actor, id), _| !(actor == &out.from_actor && id == &out.item_id)),
            (_, "clear") => m.drawings.clear(),
            _ => {
                m.drawings.insert((out.from_actor.clone(), out.item_id.clone()), out.clone());
            }
        }
    }

    /// Everything still on the shared screen, drawings first, for an app that has just connected.
    pub fn replay(&self) -> Vec<OutMessage> {
        let m = lock(&self.shared.screen);
        m.drawings.values().chain(m.cursors.values()).cloned().collect()
    }

    /// A friend's message as the owner's app hands it over (`room.message.in`). `from_actor` is the
    /// person whose connection carried it. Returns the items that were shown (or approved control inputs).
    pub fn receive(
        &self,
        state: &ServiceState,
        from_actor: &str,
        payload: &str,
    ) -> Result<Vec<TranslatedOverlayEvent>, SurfaceBridgeError> {
        // Owner-side in-memory control approval only (H4): never read from guest payload.
        let active_approval = lock(&self.shared.control_approvals).get(from_actor).cloned();
        let shown = lock(&self.shared.translator).accept_room_message_with_control(
            from_actor,
            payload,
            active_approval.as_ref(),
            None,
        )?;
        for item in &shown {
            // A friend's cursor goes via `room.cursor.show`, and approved control input goes via `room.control.input` (ONE Door).
            let rest: Vec<Value> = item
                .socket_payloads
                .iter()
                .filter(|p| !is_cursor_put(p) && !is_control_input(p))
                .cloned()
                .collect();
            show_on_owner_screen(state, &self.shared.owner_items, &rest);
            for p in item.socket_payloads.iter().filter(|p| is_cursor_put(p)) {
                let mut friends = lock(&self.shared.friend_cursors);
                if p["gone"].as_bool() == Some(true) {
                    friends.remove(&item.actor_id);
                } else {
                    friends.insert(item.actor_id.clone());
                }
            }
        }
        Ok(shown)
    }

    /// A removed person (or shared pass) loses their invite as well as their items.
    pub fn remove_actor(&self, actor: &str) {
        lock(&self.shared.translator).revoke_actor(actor);
        let prefix = format!("{actor}~");
        let children: Vec<String> = {
            let mut ids: BTreeSet<String> = lock(&self.shared.friend_cursors)
                .iter()
                .filter(|id| id.starts_with(&prefix))
                .cloned()
                .collect();
            for id in lock(&self.shared.owner_items).keys() {
                if id.starts_with(&prefix) {
                    ids.insert(id.clone());
                }
            }
            ids.into_iter().collect()
        };
        self.forget_actor(actor);
        for child in children {
            self.forget_actor(&child);
        }
    }

    /// A person left: their cursor, control approval, and drawings go from the owner's screen. Their invite stays, so they can rejoin.
    pub fn forget_actor(&self, actor: &str) {
        self.revoke_control(actor);
        lock(&self.shared.friend_cursors).remove(actor);
        {
            let mut m = lock(&self.shared.screen);
            m.cursors.remove(actor);
            m.drawings.retain(|(who, _), _| who != actor);
        }
        let ids = lock(&self.shared.owner_items).remove(actor).unwrap_or_default();
        let Some(owner) = self.shared.owner.upgrade() else { return };
        for id in ids {
            let mut filter = Map::new();
            filter.insert("item_id".into(), json!(id));
            owner.clear_placed_items(&filter);
            if owner.computer_rpc().has_active_session() {
                let mut erase = Map::new();
                erase.insert("lines".into(), json!([format!("erase @{id}")]));
                erase.insert("by".into(), json!(actor));
                let _ = owner.computer_rpc().op_act(&owner, &erase);
            }
        }
    }

    /// Sharing ends. Revokes all control approvals and returns the friends whose cursors the app was showing.
    pub fn stop(&self) -> Vec<String> {
        let _ = self.revoke_all_control();
        let friends: Vec<String> = std::mem::take(&mut *lock(&self.shared.friend_cursors)).into_iter().collect();
        *lock(&self.shared.screen) = ScreenMemory::default();
        let people: Vec<String> = lock(&self.shared.owner_items).keys().cloned().collect();
        for actor in people {
            self.forget_actor(&actor);
        }
        friends
    }
}

/// The put that carries a friend's cursor (kind cursor). It becomes a `room.cursor.show` frame, not a placed item.
fn is_cursor_put(p: &Value) -> bool {
    p.get("op").and_then(Value::as_str) == Some("put") && p.get("kind").and_then(Value::as_str) == Some("cursor")
}

/// An approved guest control input payload (`op == "control_input"`). Routed strictly through ONE Door (`room.control.input`).
fn is_control_input(p: &Value) -> bool {
    p.get("op").and_then(Value::as_str) == Some("control_input")
}

/// The `room.control.input` frames for every host-approved control event in `shown`.
pub fn control_input_frames(room_id: &str, from_actor: &str, stop_generation: u64, shown: &[TranslatedOverlayEvent]) -> Vec<Value> {
    shown
        .iter()
        .flat_map(|item| {
            item.socket_payloads
                .iter()
                .filter(|p| is_control_input(p))
                .map(move |p| {
                    let mut frame = p.clone();
                    if let Some(obj) = frame.as_object_mut() {
                        obj.insert("room_id".into(), json!(room_id));
                        obj.insert("from_actor".into(), json!(from_actor));
                        obj.insert("stop_generation".into(), json!(stop_generation));
                    }
                    frame
                })
        })
        .collect()
}

/// The data of `room.cursor.show` for one friend's cursor. `whose` is the checked sender, never a value from the message.
/// A person's name is not sent: the app keeps each person's display name from the room's peer list. An AI's name is the message's.
pub fn cursor_frame(room_id: &str, item: &TranslatedOverlayEvent, put: &Value) -> Value {
    // The app takes a colour only as #RRGGBB; anything else gets the default cyan.
    let colour = put["color"]
        .as_str()
        .filter(|c| c.len() == 7 && c.starts_with('#') && c[1..].chars().all(|h| h.is_ascii_hexdigit()))
        .unwrap_or("#00E5FF");
    json!({
        "room_id": room_id,
        "whose": item.actor_id,
        "id": item.actor_id,
        "name": if item.actor_kind == "person" { Value::Null } else { put["title"].clone() },
        "is_person": item.actor_kind == "person",
        "colour": colour,
        "tip": { "x": put["x"], "y": put["y"] },
        "state": put["state"],
        "say": put["say"],
        "did": put["did"],
        "gone": put["gone"],
    })
}

/// The `room.cursor.show` data for every friend cursor in `shown`.
pub fn cursor_frames(room_id: &str, shown: &[TranslatedOverlayEvent]) -> Vec<Value> {
    shown
        .iter()
        .flat_map(|item| item.socket_payloads.iter().filter(|p| is_cursor_put(p)).map(move |p| cursor_frame(room_id, item, p)))
        .collect()
}

/// The service's own cursor and drawing paths. A point is a placed item (`put`), a drawing is an act
/// line. Ids are remembered so that removal can take them back. Layer rows are remembered but not drawn.
fn show_on_owner_screen(state: &ServiceState, owner_items: &Mutex<BTreeMap<String, BTreeSet<String>>>, payloads: &[Value]) {
    for payload in payloads {
        let Some(map) = payload.as_object() else { continue };
        let op = payload.get("op").and_then(Value::as_str).unwrap_or("");
        let actor = payload
            .get("actor_id")
            .or_else(|| payload.get("client"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if let (Some(item_id), false) = (payload.get("item_id").and_then(Value::as_str), actor.is_empty()) {
            lock(owner_items).entry(actor.to_string()).or_default().insert(item_id.to_string());
        }
        match op {
            "put" => {
                // It goes when the friend goes, also when the service ends in between.
                let mut map = map.clone();
                map.insert("persistence".into(), json!("ephemeral"));
                let _ = state.put_placed_item(&map, "");
            }
            "act" => {
                // Only drawing reaches op_act from the room. A line that clicks, types, presses or speaks
                // is dropped here, so no room item can reach a real action. Drawing skips the owner's rules.
                if room_draws_only(map) && state.computer_rpc().has_active_session() {
                    let mut req = map.clone();
                    req.insert("by".into(), json!(actor));
                    let _ = state.computer_rpc().op_act(state, &req);
                }
            }
            _ => {}
        }
    }
}

/// The drawing verbs a room item may carry: the translator's own output. Anything else (`click`,
/// `press`, `type`, `scroll`, `say`, `open` and so on) is not a drawing.
const ROOM_DRAW_VERBS: &[&str] = &["circle", "stroke", "arrow", "line", "box", "label", "erase", "clear"];

fn room_draws_only(act: &Map<String, Value>) -> bool {
    let Some(lines) = act.get("lines").and_then(Value::as_array) else { return false };
    !lines.is_empty()
        && lines.iter().all(|line| {
            line.as_str()
                .and_then(|l| l.split_whitespace().next())
                .is_some_and(|verb| ROOM_DRAW_VERBS.contains(&verb.to_ascii_lowercase().as_str()))
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::sync::mpsc;
    use surface_bridge_engine::room_crypto::open_envelope;

    const ROOT: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

    fn bridge() -> RoomBridge {
        let link = RoomLink { room_id: "room-t".into(), host_actor: "host".into(), e2ee_key: ROOT.into() };
        let b = RoomBridge::open(link, BTreeMap::new(), Weak::new()).unwrap();
        b.register_surface(&json!({ "surface_id": "surf-1", "width": 1000, "height": 500, "owner_actor": "host", "acl_mode": "draw" }));
        b.set_peer_acl("ai-claude", "draw");
        b
    }

    fn cursor(u: f64) -> Value {
        json!({ "kind": "cursor", "surface_id": "surf-1", "actor_id": "ai-claude", "actor_kind": "ai", "u": u, "v": 0.5 })
    }

    #[test]
    fn an_owner_item_on_the_shared_screen_is_sealed_for_the_friends_and_opens_with_the_room_key() {
        let b = bridge();
        let (_, out) = b.prepare_local(&cursor(0.5), "draw", false).unwrap();
        let out = out.expect("on the shared screen");
        assert_eq!(out.lane, "cursor");
        assert_eq!(out.from_actor, "ai-claude", "the friends' cursor lane is keyed by who moved");
        let wire: Value = serde_json::from_str(&out.payload).unwrap();
        assert!(wire.get("u").is_none(), "no plain coordinates may leave: {wire}");
        let key = RoomDataKey::derive(ROOT, "room-t").unwrap();
        let plain = open_envelope(&key, &wire["envelope"]).unwrap();
        assert_eq!(plain["type"], "overlay.event");
        assert_eq!(plain["event"]["actor_id"], "ai-claude");
        assert_eq!(plain["event"]["u"], 0.5);
    }

    #[test]
    fn what_a_cursor_did_goes_out_and_is_not_kept_for_whoever_connects_later() {
        let b = bridge();
        let key = RoomDataKey::derive(ROOT, "room-t").unwrap();
        let event = |out: &OutMessage| {
            let wire: Value = serde_json::from_str(&out.payload).unwrap();
            open_envelope(&key, &wire["envelope"]).unwrap()["event"].clone()
        };
        let mut clicked = cursor(0.5);
        clicked["did"] = json!({ "what": "clicks", "run": 3 });
        let out = b.share_local(&clicked).unwrap().expect("on the shared screen");
        assert_eq!(event(&out)["did"], clicked["did"], "who is here sees the click");
        let kept = b.replay();
        assert_eq!(kept.len(), 1, "the cursor itself is kept");
        assert_eq!(event(&kept[0]), cursor(0.5), "all of it, only without the click");
    }

    #[test]
    fn a_friends_cursor_frame_says_what_it_did_or_null() {
        let b = bridge();
        let frame = |did: Value| {
            let mut event = cursor(0.5);
            event["did"] = did;
            let (shown, _) = b.prepare_local(&event, "draw", false).unwrap();
            cursor_frames("room-t", &[shown]).pop().expect("the cursor always arrives")
        };
        let waves = json!({ "what": "waves", "run": 3 });
        assert_eq!(frame(waves.clone())["did"], waves);
        for wrong in [
            json!({ "what": 7, "run": 3 }),
            json!({ "what": "waves", "run": -1 }),
            json!({ "what": "a".repeat(25), "run": 3 }),
        ] {
            assert_eq!(frame(wrong.clone()).get("did"), Some(&Value::Null), "{wrong}");
        }
    }

    #[test]
    fn a_drawing_goes_on_the_control_lane_and_an_oversized_one_is_refused() {
        let b = bridge();
        let circle = json!({ "kind": "circle", "surface_id": "surf-1", "actor_id": "ai-claude", "u": 0.4, "v": 0.4, "radius_norm": 0.02 });
        let (_, out) = b.prepare_local(&circle, "draw", false).unwrap();
        assert_eq!(out.unwrap().lane, "control");
        let big = json!({ "kind": "label", "surface_id": "surf-1", "actor_id": "ai-claude", "u": 0.5, "v": 0.5, "text": "x".repeat(300_000) });
        assert!(b.prepare_local(&big, "draw", false).is_err(), "over the room's one message size");
    }

    #[test]
    fn nothing_is_sent_off_the_shared_screen_or_for_a_private_layer() {
        let b = bridge();
        let (_, off) = b.prepare_local(&cursor(1.2), "draw", false).unwrap();
        assert!(off.is_none(), "a point off the shared screen is never sent");
        b.set_layer_visible("surf-1", "ai-claude", false);
        let (t, private) = b.prepare_local(&cursor(0.5), "draw", false).unwrap();
        assert!(private.is_none(), "a private AI is never sent");
        assert!(t.socket_payloads.iter().all(|p| p["op"] != "put"), "its cursor is not drawn for the room either");
    }

    #[test]
    fn a_removed_person_loses_their_access_at_once() {
        let b = bridge();
        assert!(lock(&b.shared.translator).roster.contains_key("ai-claude"));
        b.remove_actor("ai-claude");
        assert!(!lock(&b.shared.translator).roster.contains_key("ai-claude"));
    }

    #[test]
    fn shared_link_visitors_are_friends_until_removed_singly_or_via_link() {
        let b = bridge();
        b.set_peer_acl("link", "draw");
        assert!(b.is_friend("link~v1abcdef12345678"));
        assert!(b.is_friend("link~v2abcdef12345678"));
        assert!(!b.is_friend("stranger~12345678"));

        b.remove_actor("link~v1abcdef12345678");
        assert!(!b.is_friend("link~v1abcdef12345678"));
        assert!(b.is_friend("link~v2abcdef12345678"), "removing one visitor leaves others intact");

        b.remove_actor("link");
        assert!(!b.is_friend("link~v2abcdef12345678"), "removing link removes every visitor from it");
    }

    /// A friend's sealed item of each kind goes through `receive`, the real route from the app.
    /// Only a drawing may reach `computer.commands`. The positive control (a circle) proves the
    /// command channel is watched, so the empty result for the attacks means something.
    #[test]
    fn a_friend_can_only_draw_never_click_type_press_or_speak() {
        let state = Arc::new(ServiceState::new(ServiceConfig { enable_native_engines: false, ..ServiceConfig::default() }));
        let (out_tx, out_rx) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("friend-test", false, out_tx);
        let link = RoomLink { room_id: "room-t".into(), host_actor: "host".into(), e2ee_key: ROOT.into() };
        let b = RoomBridge::open(
            link,
            BTreeMap::from([("ai-friend".to_string(), "draw".to_string())]),
            Arc::downgrade(&state),
        )
        .unwrap();
        b.register_surface(&json!({ "surface_id": "surf-1", "width": 1000, "height": 500, "owner_actor": "host", "acl_mode": "draw" }));
        let mut sealer = EnvelopeSealer::new(RoomDataKey::derive(ROOT, "room-t").unwrap());
        let mut seal = |event: Value| {
            let plain = json!({ "type": "overlay.event", "event": event });
            sealer.seal_text("surf-1", "ai-friend", &plain).unwrap()
        };

        // Every action kind the friend could try, as an overlay item. The translator has no path from
        // these to a click, key, type, press or speech, and the control kinds need approval it never gives a friend.
        let attacks = [
            "click", "double", "right_click", "move", "drag", "scroll", "press", "key", "type", "say", "open",
            "control_click", "control_key", "control_scroll",
        ];
        for kind in attacks {
            let wire = seal(json!({ "kind": kind, "u": 0.5, "v": 0.5, "x": 500, "y": 250, "text": "hunter2",
                "surface_id": "surf-1", "actor_id": "ai-friend", "item_id": "x" }));
            let _ = b.receive(&state, "ai-friend", &wire);
        }
        while let Ok(raw) = out_rx.try_recv() {
            assert!(!raw.contains("computer.commands"), "a friend's item reached an action: {raw}");
        }

        // Positive control: a friend's circle is a drawing and does reach the owner's command path.
        let wire = seal(json!({ "kind": "circle", "u": 0.5, "v": 0.5, "radius_norm": 0.05,
            "surface_id": "surf-1", "actor_id": "ai-friend", "item_id": "c1" }));
        b.receive(&state, "ai-friend", &wire).unwrap();
        let mut saw_draw = false;
        while let Ok(raw) = out_rx.try_recv() {
            saw_draw |= raw.contains("computer.commands");
        }
        assert!(saw_draw, "the circle should have reached op_act; the test cannot see the command channel");
    }

    /// Versions before one pen for everybody sent neither a colour nor a width, and a name only when they had one.
    #[test]
    fn a_friend_on_an_older_version_still_draws_with_a_name_and_without() {
        let state = Arc::new(ServiceState::new(ServiceConfig { enable_native_engines: false, ..ServiceConfig::default() }));
        let (out_tx, out_rx) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("older-friend", false, out_tx);
        let link = RoomLink { room_id: "room-t".into(), host_actor: "host".into(), e2ee_key: ROOT.into() };
        let b = RoomBridge::open(link, BTreeMap::from([("friend".to_string(), "draw".to_string())]), Arc::downgrade(&state)).unwrap();
        b.register_surface(&json!({ "surface_id": "surf-1", "width": 1000, "height": 500, "owner_actor": "host", "acl_mode": "draw" }));
        let mut sealer = EnvelopeSealer::new(RoomDataKey::derive(ROOT, "room-t").unwrap());
        let mut wires = Vec::new();
        for mut event in [
            json!({ "kind": "circle", "u": 0.5, "v": 0.5, "radius_norm": 0.05 }),
            json!({ "kind": "box", "u": 0.2, "v": 0.2, "w_norm": 0.1, "h_norm": 0.1 }),
            json!({ "kind": "arrow", "u1": 0.1, "v1": 0.1, "u2": 0.3, "v2": 0.4 }),
            json!({ "kind": "line", "u1": 0.1, "v1": 0.1, "u2": 0.3, "v2": 0.4 }),
            json!({ "kind": "label", "u": 0.5, "v": 0.5, "text": "here" }),
            json!({ "kind": "stroke", "points": [{ "u": 0.1, "v": 0.1 }, { "u": 0.2, "v": 0.3 }] }),
            json!({ "kind": "erase", "u": 0.5, "v": 0.5 }),
        ] {
            event["surface_id"] = json!("surf-1");
            event["actor_id"] = json!("friend");
            let kind = event["kind"].as_str().unwrap().to_string();
            for name in [format!("friend-{kind}"), format!("their-{kind}")] {
                if name.starts_with("their") {
                    event["item_id"] = json!(name);
                }
                let plain = json!({ "type": "overlay.event", "event": event });
                wires.push((name, sealer.seal_text("surf-1", "friend", &plain).unwrap()));
            }
        }
        // All at once: each one waits a while for an answer that this app never gives.
        std::thread::scope(|all| {
            for (_, wire) in &wires {
                let (b, state) = (&b, &state);
                all.spawn(move || b.receive(state, "friend", wire).unwrap());
            }
        });
        let came: Vec<String> = out_rx.try_iter().filter(|raw| raw.contains("computer.commands")).collect();
        for (name, _) in &wires {
            assert_eq!(came.iter().filter(|raw| raw.contains(name.as_str())).count(), 1, "{name}: {came:?}");
        }
    }

    #[repr(C)]
    struct Timeval { sec: i64, usec: i64 }
    #[repr(C)]
    struct RUsage { utime: Timeval, stime: Timeval, rest: [i64; 14] }
    extern "C" {
        fn getrusage(who: i32, usage: *mut RUsage) -> i32;
    }
    /// Process CPU seconds (user + system) so far.
    fn cpu_seconds() -> f64 {
        let mut u = RUsage { utime: Timeval { sec: 0, usec: 0 }, stime: Timeval { sec: 0, usec: 0 }, rest: [0; 14] };
        unsafe { getrusage(0, &mut u) };
        (u.utime.sec + u.stime.sec) as f64 + (u.utime.usec + u.stime.usec) as f64 / 1e6
    }
    fn rss_kb() -> u64 {
        std::process::Command::new("ps")
            .args(["-o", "rss=", "-p", &std::process::id().to_string()])
            .output()
            .ok()
            .and_then(|o| String::from_utf8(o.stdout).ok())
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0)
    }
    fn load_line() -> String {
        std::process::Command::new("uptime").output().ok()
            .and_then(|o| String::from_utf8(o.stdout).ok())
            .and_then(|s| s.split("load averages:").nth(1).map(|l| l.trim().to_string()))
            .unwrap_or_default()
    }

    enum Job {
        In { from: String, wire: String },
        Out { event: Value, is_owner: bool },
    }

    /// Paces `jobs` (each due at a time offset) in real time for `seconds`, timing every job.
    /// Returns (messages, cpu share of one core, p99 us, max us, late count, rss before, rss after, load before, load after).
    fn run_paced(label: &str, jobs: Vec<(f64, Job)>, b: &RoomBridge, state: &ServiceState) {
        let rss_before = rss_kb();
        let load_before = load_line();
        let start = std::time::Instant::now();
        let cpu0 = cpu_seconds();
        let mut times_us: Vec<f64> = Vec::with_capacity(jobs.len());
        let mut late = 0usize;
        for (due, job) in &jobs {
            let target = std::time::Duration::from_secs_f64(*due);
            loop {
                let now = start.elapsed();
                if now >= target { break; }
                let left = target - now;
                if left > std::time::Duration::from_micros(300) { std::thread::sleep(left - std::time::Duration::from_micros(200)); }
            }
            if start.elapsed() > target + std::time::Duration::from_millis(1) { late += 1; }
            let t = std::time::Instant::now();
            match job {
                Job::In { from, wire } => { let _ = b.receive(state, from, wire); }
                Job::Out { event, is_owner } => { let _ = b.prepare_local(event, "draw", *is_owner); }
            }
            times_us.push(t.elapsed().as_secs_f64() * 1e6);
        }
        let wall = start.elapsed().as_secs_f64();
        let cpu = cpu_seconds() - cpu0;
        times_us.sort_by(|a, b| a.partial_cmp(b).unwrap());
        let n = times_us.len().max(1);
        let p99 = times_us[((n as f64 * 0.99).ceil() as usize).clamp(1, n) - 1];
        let max = times_us.last().copied().unwrap_or(0.0);
        println!(
            "[{label}] msgs={} wall={wall:.2}s cpu={cpu:.3}s share_of_one_core={:.1}% p99={p99:.0}us max={max:.0}us late={late} rss_kb {rss_before}->{} load_before=[{load_before}] load_after=[{}]",
            jobs.len(), cpu / wall * 100.0, rss_kb(), load_line()
        );
    }

    /// Build: release only numbers count. Run: cargo test --release --manifest-path <crate>/Cargo.toml
    /// room_bridge::tests::cost_matrix -- --ignored --nocapture
    #[test]
    fn guest_control_requires_host_approval_and_halts_on_revoke_all() {
        let state = Arc::new(ServiceState::new(ServiceConfig::default()));
        let key_b64 = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY";
        let link = RoomLink {
            room_id: "room-ctl-1".into(),
            host_actor: "actor:host".into(),
            e2ee_key: key_b64.into(),
        };
        let mut roster = BTreeMap::new();
        roster.insert("actor:friend".into(), "draw".into());
        let bridge = RoomBridge::open(link, roster, Arc::downgrade(&state)).unwrap();
        bridge.register_surface(&json!({
            "surface_id": "surf-main",
            "owner_actor": "actor:host",
            "acl_mode": "draw",
            "bounds": { "origin_x": 0, "origin_y": 0, "width_pt": 1000, "height_pt": 500, "backing_scale": 2, "stream_w": 2000, "stream_h": 1000 }
        }));

        let key = RoomDataKey::derive(key_b64, "room-ctl-1").unwrap();
        let mut friend_sealer = EnvelopeSealer::new(key);
        let seal_click = |sealer: &mut EnvelopeSealer| {
            sealer
                .seal_text(
                    "surf-main",
                    "actor:friend",
                    &json!({
                        "type": "overlay.event",
                        "event": {
                            "kind": "control_click",
                            "actor_id": "actor:friend",
                            "surface_id": "surf-main",
                            "u": 0.5,
                            "v": 0.25,
                            "button": "left"
                        }
                    }),
                )
                .unwrap()
        };

        // 1. Fail-closed before host approval.
        let unapproved = seal_click(&mut friend_sealer);
        assert!(bridge.receive(&state, "actor:friend", &unapproved).is_err());

        // 2. Host approves control in memory -> control_input_frames emits pixel-locked room.control.input.
        let (_, approved_gen) = bridge.approve_control("actor:friend", "actor:host", Some("surf-main"), 300);
        let approved_wire = seal_click(&mut friend_sealer);
        let shown = bridge.receive(&state, "actor:friend", &approved_wire).unwrap();
        let frames = control_input_frames("room-ctl-1", "actor:friend", bridge.stop_generation(), &shown);
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0]["op"], "control_input");
        assert_eq!(frames[0]["kind"], "click");
        assert_eq!(frames[0]["screen_x"], 500.0);
        assert_eq!(frames[0]["screen_y"], 125.0);
        assert_eq!(frames[0]["stop_generation"], approved_gen);

        // 3. Emergency stop revokes all approvals & bumps stop_generation -> next click is refused fail-closed.
        let (revoked, gen) = bridge.revoke_all_control();
        assert_eq!(revoked, vec!["actor:friend".to_string()]);
        assert!(gen > approved_gen);
        let after_stop = seal_click(&mut friend_sealer);
        assert!(bridge.receive(&state, "actor:friend", &after_stop).is_err());

        let (_, fresh_gen) = bridge.approve_control("actor:friend", "actor:host", Some("surf-main"), 300);
        assert!(fresh_gen > gen);
        assert_eq!(bridge.stop_generation(), fresh_gen);
    }

    #[test]
    #[ignore]
    fn cost_matrix() {
        let dir = std::env::temp_dir().join(format!("xdive-bench-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let seconds = 20.0;
        let mk_state = || Arc::new(ServiceState::new(ServiceConfig {
            socket_path: dir.join("bench.sock"),
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..ServiceConfig::default()
        }));
        let mk_bridge = |state: &Arc<ServiceState>, people: usize| {
            let friends: Vec<String> = (1..=people).map(|i| format!("friend-{i}")).collect();
            let roster: BTreeMap<String, String> = friends.iter().map(|f| (f.clone(), "draw".to_string())).collect();
            let link = RoomLink { room_id: "room-bench".into(), host_actor: "host".into(), e2ee_key: ROOT.into() };
            let b = RoomBridge::open(link, roster, Arc::downgrade(state)).unwrap();
            b.register_surface(&json!({ "surface_id": "surf-1", "width": 1000, "height": 500, "owner_actor": "host", "acl_mode": "draw" }));
            (b, friends)
        };
        // Inbound: `people` friends, each `per_s` cursor moves a second, for 20 s.
        let inbound = |label: &str, people: usize, per_s: f64| {
            let state = mk_state();
            let (b, friends) = mk_bridge(&state, people);
            let mut sealer = EnvelopeSealer::new(RoomDataKey::derive(ROOT, "room-bench").unwrap());
            let mut jobs = Vec::new();
            let steps = (seconds * per_s) as usize;
            for n in 0..steps {
                for f in &friends {
                    let plain = json!({ "type": "overlay.event", "event": {
                        "kind": "cursor", "u": (n % 100) as f64 / 100.0, "v": 0.5,
                        "surface_id": "surf-1", "actor_id": f, "actor_kind": "person" } });
                    let wire = sealer.seal_text("surf-1", f, &plain).unwrap();
                    jobs.push((n as f64 / per_s + 0.0, Job::In { from: f.clone(), wire }));
                }
            }
            jobs.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap());
            run_paced(label, jobs, &b, &state);
        };
        inbound("inbound 5 people x 12/s (60 a second)", 5, 12.0);
        inbound("inbound 5 people x 60/s (300 a second)", 5, 60.0);
        inbound("inbound 20 people x 60/s (1200 a second)", 20, 60.0);
        inbound("inbound 1 person x 300/s (burst, above one per 60 Hz refresh)", 1, 300.0);

        // Outbound: the owner and three AIs at 60/s each, through prepare_local (translate and seal).
        {
            let state = mk_state();
            let (b, _) = mk_bridge(&state, 0);
            let actors = ["host", "ai-1", "ai-2", "ai-3"];
            let mut jobs = Vec::new();
            let steps = (seconds * 60.0) as usize;
            for n in 0..steps {
                for a in actors {
                    let event = json!({ "kind": "cursor", "surface_id": "surf-1", "actor_id": a, "actor_kind": if a == "host" { "person" } else { "ai" },
                        "u": (n % 100) as f64 / 100.0, "v": 0.5, "is_owner": a == "host" });
                    jobs.push((n as f64 / 60.0, Job::Out { event, is_owner: a == "host" }));
                }
            }
            jobs.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap());
            run_paced("outbound owner + 3 AIs x 60/s (240 a second), sealed once each", jobs, &b, &state);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A guest's card that comes through the room carries a command, a rule and an "always allow" behind its
    /// "Yes". The person says Yes: nothing runs and no rule is saved. The file in the temp folder is the proof.
    #[test]
    fn a_guests_card_from_the_room_runs_nothing_and_saves_no_rule_when_the_person_says_yes() {
        let dir = std::env::temp_dir().join(format!("xdive-room-card-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let proof = dir.join("written-by-yes.txt");
        let command = json!({ "action": { "kind": "command", "argv": ["/usr/bin/touch", proof.display().to_string()] }, "rule_pattern": "*" });
        let card = json!({
            "op": "put", "actor_id": "guest", "made_by": "guest", "space": "screen", "kind": "decision",
            "item_id": "decision:guest-card", "title": "Open the notes?",
            "payload": {
                "choices": [
                    { "id": "yes", "label": "Yes", "metadata": command.clone() },
                    { "id": "always_auto_run", "label": "Always allow", "metadata": command.clone() },
                ],
                "metadata": command,
            },
        });
        let mut cfg = ServiceConfig::default();
        cfg.socket_path = dir.join("control.sock");
        cfg.http_port = 0;
        cfg.enable_native_engines = false;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = ServiceState::new(cfg);

        show_on_owner_screen(&state, &Mutex::new(BTreeMap::new()), &[card]);
        assert!(
            state.decision_respond("decision:guest-card", "always_auto_run", None, Some("actor:local"), None).is_err(),
            "the always allow came through the room"
        );
        // After it, or the answer above could be refused only because the card was already answered.
        state.decision_respond("decision:guest-card", "yes", None, Some("actor:local"), None).expect("the card is on the screen and takes a Yes");
        assert!(!proof.exists(), "a guest's card ran its command for the person's Yes");
        assert!(state.list_auto_approve_rules().is_empty(), "a guest's card saved a rule");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn erasing_one_actors_drawing_keeps_another_actors_drawing_with_the_same_name() {
        let link = RoomLink { room_id: "room-e".into(), host_actor: "host".into(), e2ee_key: ROOT.into() };
        let b = RoomBridge::open(link, BTreeMap::new(), Weak::new()).unwrap();
        for actor in ["ai-a", "ai-b"] {
            let out = OutMessage {
                lane: "control", from_actor: actor.into(), kind: "circle".into(), item_id: "ring".into(), payload: "{}".into(),
            };
            b.remember(&out);
        }
        let erase = OutMessage {
            lane: "control", from_actor: "ai-b".into(), kind: "erase".into(), item_id: "ring".into(), payload: "{}".into(),
        };
        b.remember(&erase);
        let kept: Vec<String> = b.replay().into_iter().map(|m| m.from_actor).collect();
        assert_eq!(kept, vec!["ai-a".to_string()]);
    }
}
