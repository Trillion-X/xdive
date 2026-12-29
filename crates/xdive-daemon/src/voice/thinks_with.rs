//! What xdive's own voice thinks with: the model on this Mac, or one the person picked in Settings.
//!
//! The pick is one line in voice-config.json, `"thinks_with": "anthropic:claude-haiku-5-5"`. It is read for every answer, so a
//! new pick counts from the next answer on. Without a pick the model on this Mac answers.
//!
//! Who can be asked, and where, stands in `vendors.json`: every row with a `chat_path`. The person's own servers stand in
//! custom-voice-engines.json under `makers`. Which models there are, each of them says itself. When the picked model can't
//! answer, the voice says why, and no other model answers in its place.

use crate::computer_rpc::ComputerRpcHub;
use crate::endpoint_cfg::{
    ask_all, is_loopback_host, nobody_there, own_server_address, parse_http_or_https_url, simple_json_request, your_server_elsewhere, NoAnswer,
};
use crate::litert_coreai::LiteRtHandle;
use crate::state::DaemonState;
use crate::voice::fast_reply::{
    read_coordinator_config_at, sanitize_spoken_reply, save_coordinator_config, CONFIG_WRITE_LOCK,
};
use crate::voice::session_ws::realtime::base64_encode;
use crate::voice::{
    custom_voice_engines_path_for, read_custom_voice_engines_overlay, save_overlay,
};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::path::Path;
use std::sync::{atomic::{AtomicBool, Ordering}, mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const MAKERS: &str = include_str!("../../../../tools/route-model-calls/read-data/vendors.json");

/// The longest an answer may take, and the longest somebody may take to say which models they have.
pub(super) const MOST: Duration = Duration::from_secs(20);
const MOST_FOR_A_LIST: Duration = Duration::from_secs(5);

const FOR_A_PICTURE: Duration = Duration::from_millis(300);

// Only the server's word about a model survives the question.
static TAKES_PICTURES: Mutex<BTreeMap<(String, String), bool>> = Mutex::new(BTreeMap::new());

fn takes_pictures(row: &Value) -> bool {
    let names = |list: &Value, kinds: &[&str]| list.as_array().into_iter().flatten().filter_map(Value::as_str)
        .any(|name| kinds.iter().any(|kind| name.eq_ignore_ascii_case(kind)));
    names(&row["architecture"]["input_modalities"], &["image"])
        || ["capabilities", "modalities"].iter().any(|key| names(&row[key], &["image", "vision", "multimodal"]))
}

pub(super) struct Screen<'a> {
    pub hub: &'a Arc<ComputerRpcHub>,
    pub session: &'a str,
    pub paused: &'a Arc<AtomicBool>,
    pub current: &'a dyn Fn() -> bool,
}

impl Screen<'_> {
    fn allowed(&self) -> bool {
        (self.current)() && !self.paused.load(Ordering::Acquire) && self.hub.voice_may_see(self.session)
    }

    /// Start while the words are being put together. A slow list or encoder can't keep the voice waiting.
    fn start(&self, maker: &Maker, model: &str) -> Option<(Instant, mpsc::Receiver<(Instant, String)>)> {
        if maker.company.is_some() || !self.allowed() { return None }
        let end = Instant::now() + FOR_A_PICTURE;
        let (send, receive) = mpsc::channel();
        let (hub, session, paused) = (self.hub.clone(), self.session.to_string(), self.paused.clone());
        let (maker, model) = (maker.clone(), model.to_string());
        std::thread::Builder::new().spawn(move || {
            if !maker.sees(&model, Duration::from_millis(60)) || paused.load(Ordering::Acquire) || !hub.voice_may_see(&session) { return }
            hub.live.look();
            while Instant::now() < end && !paused.load(Ordering::Acquire) && hub.voice_may_see(&session) {
                if let Some((until, bytes)) = hub.voice_picture(&session, FOR_A_PICTURE) {
                    let _ = send.send((until.min(end), format!("data:image/jpeg;base64,{}", base64_encode(&bytes))));
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }).ok()?;
        Some((end, receive))
    }
}

/// Somebody begins to speak. The app needs a moment to begin looking, so it begins now and not only when the question is there.
pub(super) fn begins_to_look(config: &Path, hub: &Arc<ComputerRpcHub>, session: &str, paused: &Arc<AtomicBool>) {
    if paused.load(Ordering::Acquire) || !hub.voice_may_see(session) { return }
    let (config, hub, session, paused) = (config.to_path_buf(), hub.clone(), session.to_string(), paused.clone());
    let _ = std::thread::Builder::new().name("xdive-voice-looks".into()).spawn(move || {
        let Some(pick) = Pick::of(&read_coordinator_config_at(&config)) else { return };
        let Some(maker) = Maker::all(&custom_voice_engines_path_for(&config)).into_iter().find(|m| m.id == pick.maker) else { return };
        if maker.company.is_none() && maker.sees(&pick.model, MOST_FOR_A_LIST) && !paused.load(Ordering::Acquire) && hub.voice_may_see(&session) {
            hub.live.look();
        }
    });
}

/// Somebody who runs models: a company, or a program on this Mac.
#[derive(Clone, Debug)]
struct Maker {
    id: String,
    name: String,
    /// Added by the person.
    is_own: bool,
    /// Who gets the words. None: they stay on this Mac.
    company: Option<String>,
    chat: String,
    /// Where it says which models it has.
    list: String,
    headers: Vec<(String, String)>,
    key_names: Vec<String>,
    /// Parts of the names of models that can't hold a conversation.
    cannot_talk: Vec<String>,
}

#[derive(Clone, Debug, PartialEq)]
struct Model {
    id: String,
    name: String,
}

/// The log and the repeat limit use a stable cause, never what the person said.
#[derive(Debug)]
pub(super) struct Problem {
    pub cause: &'static str,
    pub words: String,
}

pub(super) fn line(cause: &'static str) -> &'static str {
    static LINES: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    let lines = LINES.get_or_init(|| serde_json::from_str(include_str!("../../read-data/voice-replies.json")).unwrap());
    lines[cause].as_str().expect("voice sentence")
}

pub(super) fn problem(cause: &'static str) -> Problem {
    Problem { cause, words: line(cause).into() }
}

/// Why a live voice answers nothing until the person does something about it, when its maker says so. It has no number, only words.
pub(super) fn what_a_live_voice_needs(said: &str) -> Option<&'static str> {
    match Trouble::of(429, said) {
        Trouble::NoCredit => Some("credit"),
        Trouble::BadKey => Some("bad_key"),
        _ => None,
    }
}

/// Why there is no answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Trouble {
    NeedsKey,
    BadKey,
    NoCredit,
    TooMany,
    NoSuchModel,
    CannotTalk,
    NotThere,
    TooSlow,
    Down,
    Empty,
    Refused,
    Picture,
}

fn refused_picture(status: u16, text: &str) -> bool {
    let text = text.to_ascii_lowercase();
    matches!(status, 400 | 413 | 415 | 422 | 500 | 501)
        && ["image", "vision", "multimodal", "mmproj", "content must be a string"].iter().any(|why| text.contains(why))
}

impl Trouble {
    /// What a refusal means. Every maker words it differently and some use the wrong number, so the text counts too.
    fn of(status: u16, said: &str) -> Self {
        let said = said.to_ascii_lowercase();
        let has = |words: &[&str]| words.iter().any(|w| said.contains(w));
        if status == 429 && has(&["retry in"]) {
            Self::TooMany
        } else if status == 402 || has(&["exceeded your current quota", "insufficient_quota", "credit balance", "insufficient balance"]) {
            Self::NoCredit
        } else if status == 401 || has(&["api key", "api_key"]) {
            Self::BadKey
        } else if has(&["not a chat model", "v1/responses", "does not support chat"]) {
            Self::CannotTalk
        } else if status == 404 || has(&["model_not_found", "not a valid model", "model not exist", "model not found"]) {
            Self::NoSuchModel
        } else {
            match status {
                429 => Self::TooMany,
                500..=599 => Self::Down,
                _ => Self::Refused,
            }
        }
    }

    fn explain(self, maker: &Maker, model: &str) -> Problem {
        let mut count = 0;
        let cause = match self {
            Self::NeedsKey => "key",
            Self::BadKey => "bad_key",
            Self::NoCredit => "credit",
            Self::TooMany => "busy",
            Self::NoSuchModel => match maker.models().map(|all| all.len()) {
                Err(key @ (Self::BadKey | Self::NeedsKey)) => return key.explain(maker, model),
                Err(_) | Ok(0) => "removed",
                Ok(1) => "one_left",
                Ok(n) => { count = n; "others" }
            },
            Self::CannotTalk => "cannot_talk",
            Self::NotThere if maker.company.is_none() => "offline",
            Self::NotThere if maker.is_own => "server",
            Self::NotThere => "connection",
            Self::TooSlow => "slow",
            Self::Down => "down",
            Self::Empty => "empty",
            Self::Refused | Self::Picture => "refused",
        };
        let words = line(cause).replace("{who}", &maker.name).replace("{model}", model).replace("{count}", &count.to_string());
        Problem { cause, words }
    }

    fn aloud(self, maker: &Maker, model: &str) -> String {
        self.explain(maker, model).words
    }

    /// For Settings: under the maker's name in the list, and behind it in a sentence.
    fn in_the_list(self, maker: &Maker) -> &'static str {
        match self {
            Self::NeedsKey => "Needs a key",
            Self::BadKey => "Doesn't accept the key",
            Self::NoCredit => "Has no credit left",
            Self::TooMany => "Gets too many questions right now",
            Self::NotThere => nobody_there(maker.company.as_deref()),
            Self::TooSlow => "Takes too long to answer",
            _ => "Has a problem right now",
        }
    }
}

impl Maker {
    /// `chat_path` is only given for a person's own server: its row doesn't say it.
    fn of(id: &str, row: &Value, cannot_talk: &[String], chat_path: Option<&str>) -> Option<Self> {
        let text = |key: &str| row[key].as_str().map(str::trim).filter(|s| !s.is_empty());
        let is_own = chat_path.is_some();
        let suffix = if is_own { chat_path? } else { text("chat_path")? };
        let chat = format!("{}{}", text("base_url")?.trim_end_matches('/'), suffix);
        let address = parse_http_or_https_url(&chat)?;
        let on_this_mac = is_loopback_host(&address.host);
        let name = text("label").unwrap_or(id).to_string();
        let company = if is_own { your_server_elsewhere(&chat) } else { (!on_this_mac).then(|| text("company").unwrap_or(&name).to_string()) };
        // A key never goes over an open line to another computer, and to a person's own server only when they gave it one.
        let is_safe = address.is_https || on_this_mac;
        let key_names = match is_own {
            true if is_safe && row["has_key"] == true => vec![key_name_of_server(id)],
            true => Vec::new(),
            false => words(&row["key_env"]),
        };
        if !is_safe && !key_names.is_empty() {
            return None;
        }
        Some(Self {
            id: id.to_string(),
            company,
            is_own,
            name,
            list: text("models_url").filter(|_| !is_own).map_or_else(|| chat.replace("/chat/completions", "/models"), String::from),
            chat,
            headers: if is_own { Vec::new() } else { row["headers"].as_object().into_iter().flatten().filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string()))).collect() },
            key_names,
            cannot_talk: if is_own { cannot_talk.to_vec() } else { [cannot_talk, &words(&row["cannot_talk"])].concat() },
        })
    }

    /// Everybody who can be asked: first who runs on this Mac, then the companies.
    fn all(own: &Path) -> Vec<Self> {
        Self::all_with(&read_coordinator_config_at(own))
    }

    fn all_with(own: &Value) -> Vec<Self> {
        let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
        let cannot_talk = words(&known["cannot_talk"]);
        let mut rows: Vec<(&String, &Value)> = known["vendors"].as_object().into_iter().flatten().collect();
        rows.sort_by_key(|(_, row)| row["app_order"].as_u64().unwrap_or(u64::MAX));
        let mut all: Vec<Self> = rows.into_iter().filter_map(|(id, row)| Self::of(id, row, &cannot_talk, None)).collect();
        for row in own_ones_from(own).iter().filter(|row| row["why"].is_null() && row["is_off"] != true) {
            let id = row["id"].as_str().unwrap_or_default();
            // The person's own servers never stand in for somebody we know.
            if all.iter().all(|m| m.id != id) {
                all.extend(Self::of(id, row, &cannot_talk, Some("/chat/completions")));
            }
        }
        all.sort_by_key(|m| m.company.is_some());
        all
    }

    fn key(&self) -> Option<String> {
        let saved = self.key_names.iter().filter_map(|name| saved_key(name));
        saved.map(|key| key.trim().to_string()).find(|key| !key.is_empty() && key.bytes().all(|b| b.is_ascii_graphic()))
    }

    fn request(&self, method: &str, url: &str, body: &str, most: Duration, picture: bool) -> Result<Value, Trouble> {
        let mut headers: Vec<(&str, &str)> = self.headers.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect();
        let key = self.key();
        let bearer = format!("Bearer {}", key.as_deref().unwrap_or_default());
        if key.is_some() {
            headers.push(("Authorization", &bearer));
        } else if !self.key_names.is_empty() && !self.is_own {
            return Err(Trouble::NeedsKey);
        }
        match simple_json_request(url, method, body, &headers, most) {
            Ok((status, text)) if (200..300).contains(&status) => serde_json::from_str(&text).map_err(|_| Trouble::Refused),
            Ok((status, text)) => Err(match Trouble::of(status, &text) {
                Trouble::BadKey if key.is_none() => Trouble::NeedsKey,
                Trouble::Refused | Trouble::Down if picture && refused_picture(status, &text) => Trouble::Picture,
                other => other,
            }),
            Err(NoAnswer::NotThere(_)) => Err(Trouble::NotThere),
            Err(NoAnswer::TooSlow) => Err(Trouble::TooSlow),
            Err(NoAnswer::Broke(_)) => Err(Trouble::Down),
        }
    }

    fn model_rows(&self, most: Duration) -> Result<Vec<Value>, Trouble> {
        let answer = self.request("GET", &self.list, "", most, false)?;
        let rows = match answer {
            Value::Object(mut reply) => reply.remove("data").filter(Value::is_array).or_else(|| reply.remove("models")).ok_or(Trouble::Refused)?,
            bare => bare,
        };
        match rows { Value::Array(rows) => Ok(rows), _ => Err(Trouble::Refused) }
    }

    fn sees(&self, model: &str, most: Duration) -> bool {
        let key = (self.chat.clone(), model.to_string());
        let known = || TAKES_PICTURES.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(&yes) = known().get(&key) { return yes }
        // A missing answer isn't a no. Ask again on the next turn.
        let Ok(rows) = self.model_rows(most) else { return false };
        let Some(row) = rows.iter().find(|row| model_id(row) == Some(model)) else { return false };
        *known().entry(key).or_insert_with(|| takes_pictures(row))
    }

    /// The models it has right now that can hold a conversation, the newest first.
    fn models(&self) -> Result<Vec<Model>, Trouble> {
        let list = self.model_rows(MOST_FOR_A_LIST)?;
        let mut rows: Vec<(&str, &Value)> = list.iter().filter_map(|row| Some((model_id(row)?, row))).collect();
        if self.company.is_none() {
            // Settings may already have asked. Never undo a refusal with the same advertised capability.
            let mut known = TAKES_PICTURES.lock().unwrap_or_else(|e| e.into_inner());
            for (id, row) in &rows {
                known.entry((self.chat.clone(), id.to_string())).or_insert_with(|| takes_pictures(row));
            }
        }
        rows.sort_by(|(_, a), (_, b)| {
            let made = |row: &Value| (row["created"].as_i64(), row["created_at"].as_str().or(row["modified_at"].as_str()).map(String::from));
            made(b).cmp(&made(a))
        });
        let ids: HashSet<&str> = rows.iter().map(|(id, _)| *id).collect();
        let can_talk = |id: &str| !id.split(|c: char| !c.is_ascii_alphanumeric()).any(|part| self.cannot_talk.iter().any(|w| w.eq_ignore_ascii_case(part)));
        // Some say what a model is for, as one word or as a list of all it can do.
        let is_for_talk = |row: &Value| {
            let can = row["capabilities"].as_array().filter(|can| !can.is_empty());
            can_talk(row["type"].as_str().unwrap_or_default()) && can.is_none_or(|can| can.iter().any(|one| can_talk(one.as_str().unwrap_or_default())))
        };
        let mut listed = HashSet::new();
        Ok(rows
            .into_iter()
            .filter(|(id, row)| can_talk(id) && is_for_talk(row) && !without_its_day(id).is_some_and(|same| ids.contains(same)) && listed.insert(*id))
            .map(|(id, row)| {
                let name = row["display_name"].as_str().or(row["name"].as_str()).unwrap_or(id.trim_start_matches("models/"));
                Model { id: id.to_string(), name: name.to_string() }
            })
            .collect())
    }

    /// Who gets the words with this model. OpenRouter and Vercel hand them on, and the model's id says to whom: "OpenRouter and Google".
    /// A yes to one of them is none to the next.
    fn who_gets(&self, model: &str) -> Option<String> {
        let company = self.company.clone()?;
        let Some((router, (behind, _))) = company.strip_suffix(" and the company it picks").zip(model.split_once('/')) else { return Some(company) };
        Some(format!("{router} and {}", company_called(behind).unwrap_or_else(|| behind.to_string())))
    }

    fn ask(&self, model: &str, instructions: &str, said: impl FnOnce() -> String, screen: Option<Screen<'_>>) -> Result<String, Trouble> {
        let pending = screen.as_ref().and_then(|view| view.start(self, model));
        let said = said();
        let question = |url: Option<String>| {
            let with_picture = url.is_some();
            let how = instructions_for(instructions, with_picture);
            let content = match url {
                Some(url) => json!([{ "type": "text", "text": said }, { "type": "image_url", "image_url": { "url": url } }]),
                None => json!(said),
            };
            json!({
                "model": model,
                "messages": [{ "role": "system", "content": how }, { "role": "user", "content": content }],
                "stream": false,
            }).to_string()
        };
        let ask = |body: &str, picture| self.request("POST", &self.chat, body, MOST, picture);
        let first = pending.and_then(|(end, receive)| {
            let (until, url) = receive.recv_timeout(end.saturating_duration_since(Instant::now())).ok()?;
            let body = question(Some(url));
            // Permission or freshness can lapse while the words and the picture are being prepared.
            (screen.as_ref()?.allowed() && Instant::now() <= until).then_some(body)
        });
        let answer = match first {
            Some(body) => match ask(&body, true) {
                Err(Trouble::Picture) => {
                    TAKES_PICTURES.lock().unwrap_or_else(|e| e.into_inner()).insert((self.chat.clone(), model.to_string()), false);
                    if !screen.is_some_and(|view| (view.current)()) { return Err(Trouble::Picture) }
                    ask(&question(None), false)?
                }
                other => other?,
            },
            None => ask(&question(None), false)?,
        };
        let text = sanitize_spoken_reply(answer["choices"][0]["message"]["content"].as_str().unwrap_or_default());
        if text.is_empty() { Err(Trouble::Empty) } else { Ok(text) }
    }
}

fn instructions_for(instructions: &str, sees: bool) -> String {
    let how = line(if sees { "with_picture" } else { "without_picture" });
    format!("{instructions}\n{how}")
}

fn model_id(row: &Value) -> Option<&str> {
    row["id"].as_str().or(row["model"].as_str())
}

fn words(list: &Value) -> Vec<String> {
    list.as_array().into_iter().flatten().filter_map(|w| w.as_str().map(String::from)).collect()
}

/// `gpt-5.4-mini-2026-03-17` is `gpt-5.4-mini` as it was on one day.
fn without_its_day(id: &str) -> Option<&str> {
    let is_day = |tail: &str| {
        tail.strip_prefix('-').is_some_and(|day| day.bytes().all(|b| b.is_ascii_digit() || b == b'-') && day.bytes().filter(u8::is_ascii_digit).count() == 8)
    };
    ["-2026-03-17", "-20260317"].iter().find_map(|like| {
        let (same, tail) = id.split_at_checked(id.len().checked_sub(like.len())?)?;
        is_day(tail).then_some(same)
    })
}

/// What the person picked.
#[derive(Clone, Debug, PartialEq)]
struct Pick {
    maker: String,
    model: String,
    name: String,
}

impl Pick {
    fn of(config: &Value) -> Option<Self> {
        let (maker, model) = config["thinks_with"].as_str()?.split_once(':')?;
        let name = config["thinks_with_name"].as_str().unwrap_or(model);
        Some(Self { maker: maker.to_string(), model: model.to_string(), name: name.to_string() })
    }

    fn ask(&self, own: &Path, instructions: &str, said: impl FnOnce() -> String, screen: Option<Screen<'_>>) -> Result<String, Problem> {
        let maker = Maker::all(own).into_iter().find(|m| m.id == self.maker).ok_or_else(|| problem("gone"))?;
        maker.ask(&self.model, instructions, said, screen).map_err(|trouble| trouble.explain(&maker, &self.name))
    }
}

/// The model that comes with this Mac's own service, as `multimodal-endpoints.json` describes it.
fn on_this_mac() -> Value {
    let all: Value = serde_json::from_str(crate::check_verifier::DEFAULT_MULTIMODAL_ENDPOINTS_JSON).unwrap_or_default();
    all["providers"]["local_coreai_npu"].clone()
}

fn ask_this_mac(model: &LiteRtHandle, instructions: &str, said: &str, waiting: impl FnOnce()) -> Result<String, Problem> {
    if !model.is_available() {
        return Err(problem(if model.status().last_error.is_some() { "load" } else { "missing" }));
    }
    let most = on_this_mac()["max_output_tokens"].as_i64().unwrap_or(160) as i32;
    let answer = model.generate_with_progress(&format!("{instructions}\nUser: {said}\nAssistant:"), most, waiting);
    let text = answer.map_err(|_| problem(if model.status().loaded { "local_answer" } else { "load" }))?;
    let words = sanitize_spoken_reply(&text);
    if words.is_empty() { Err(problem("empty")) } else { Ok(words) }
}

/// Only the picked model may answer. Loading the on-device model never changes who is asked.
pub(super) fn answer(config: &Path, this_mac: &LiteRtHandle, instructions: &str, said: impl FnOnce() -> String, screen: Option<Screen<'_>>, waiting: impl FnOnce()) -> Result<(String, String), Problem> {
    match Pick::of(&read_coordinator_config_at(config)) {
        Some(pick) => pick.ask(&custom_voice_engines_path_for(config), instructions, said, screen).map(|text| (text, pick.model)),
        None => ask_this_mac(this_mac, &instructions_for(instructions, false), &said(), waiting).map(|text| (text, on_this_mac()["model"].as_str().unwrap_or_default().to_string())),
    }
}

/// What is picked and who gets the words, without asking anybody.
pub fn picked(config: &Value, own: &Path) -> Value {
    picked_with(config, &read_coordinator_config_at(own))
}

pub(super) fn picked_with(config: &Value, own: &Value) -> Value {
    let Some(pick) = Pick::of(config) else {
        return json!({ "pick": null, "name": on_this_mac()["label"], "company": null });
    };
    let company = Maker::all_with(own).into_iter().find(|m| m.id == pick.maker).and_then(|m| m.who_gets(&pick.model));
    json!({ "pick": format!("{}:{}", pick.maker, pick.model), "name": pick.name, "company": company })
}

/// Everything that can be picked right now. Everybody is asked at once, so it takes as long as the slowest of them.
pub fn offered(state: &DaemonState) -> Value {
    let path = state.voice_runtime().coordinator_config_path();
    let own = custom_voice_engines_path_for(path);
    let now = picked(&read_coordinator_config_at(path), &own);
    let missing = (!state.litert_coreai().is_available()).then_some("Isn't on this Mac yet");
    json!({
        "ok": true,
        "active": now,
        "this_mac": { "name": on_this_mac()["label"], "missing": missing },
        "makers": offers(Maker::all(&own), now["pick"].as_str()),
        "own": own_ones(&own),
    })
}

/// The person's own servers. `why`: what keeps xdive from asking one, for its line in Settings.
fn own_ones(own: &Path) -> Vec<Value> {
    own_ones_from(&read_coordinator_config_at(own))
}

fn own_ones_from(own: &Value) -> Vec<Value> {
    let mut rows = own["makers"].as_array().cloned().unwrap_or_default();
    rows.retain(Value::is_object);
    for row in &mut rows {
        row["why"] = json!(why_not(row));
    }
    rows
}

fn why_not(row: &Value) -> Option<String> {
    own_server(row.as_object().unwrap_or(&Map::new())).err()
}

fn offers(makers: Vec<Maker>, pick: Option<&str>) -> Vec<Value> {
    ask_all(makers, MOST_FOR_A_LIST, Maker::models)
        .into_iter()
        .filter_map(|(maker, models)| {
            let models = models.unwrap_or(Err(Trouble::TooSlow));
            let is_picked = pick.and_then(|p| p.split_once(':')).is_some_and(|(id, _)| id == maker.id);
            // Most people have none of the programs we know and a key for few companies, so the others aren't worth a line.
            let is_nothing_new = matches!(models, Err(Trouble::NeedsKey)) || (models.is_err() && maker.company.is_none());
            if is_nothing_new && !maker.is_own && !is_picked {
                return None;
            }
            let missing = models.as_ref().err().map(|trouble| trouble.in_the_list(&maker));
            let models: Vec<Value> = models.unwrap_or_default().into_iter().map(|m| json!({ "id": m.id, "name": m.name, "company": maker.who_gets(&m.id) })).collect();
            Some(json!({ "id": maker.id, "name": maker.name, "company": maker.company, "missing": missing, "models": models }))
        })
        .collect()
}

pub(crate) fn company_key_names() -> Vec<String> {
    let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
    known["vendors"].as_object().into_iter().flatten()
        .filter(|(_, row)| row["chat_path"].is_string())
        .flat_map(|(_, row)| words(&row["key_env"])).collect()
}

/// What people call the company behind one of our makers. None for one we have no row of.
pub fn company(id: &str) -> Option<String> {
    let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
    let row = &known["vendors"][id];
    row["company"].as_str().or(row["label"].as_str()).map(String::from)
}

/// The company a router writes as `openai` or `google`, as people call it.
fn company_called(word: &str) -> Option<String> {
    let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
    let all: Vec<String> = known["vendors"].as_object().into_iter().flatten().filter_map(|(id, _)| company(id)).collect();
    company(word).or_else(|| all.into_iter().find(|name| name.eq_ignore_ascii_case(word)))
}

/// The plain name of a model that the person wants to pick, or why it can't be picked.
pub fn check(spec: &str, own: &Path) -> Result<String, String> {
    let (id, model) = spec.split_once(':').filter(|(id, model)| !id.is_empty() && !model.is_empty()).ok_or("thinks_with is written maker:model")?;
    let all = Maker::all(own);
    let maker = all.iter().find(|m| m.id == id).ok_or_else(|| {
        format!("Nobody is called {id}. There is {}.", all.iter().map(|m| m.id.as_str()).collect::<Vec<_>>().join(", "))
    })?;
    let models = maker.models().map_err(|trouble| trouble.aloud(maker, model))?;
    models.into_iter().find(|m| m.id == model).map(|m| m.name).ok_or_else(|| format!("{} has no model called {model} that can talk.", maker.name))
}

/// The name under which the app hands over the key of a person's own server (`BrainLaunch.keyAccount(ofServer:)` says the same). It
/// comes from the server's id and never from its row, or an AI could have any key sent to a server of its own.
pub(super) fn key_name_of_server(id: &str) -> String {
    format!("{KEY_OF_A_SERVER}{}", id.to_ascii_uppercase().replace('-', "_"))
}

const KEY_OF_A_SERVER: &str = "BYO_API_KEY_";

static KEYS_OF_SERVERS: Mutex<BTreeMap<String, String>> = Mutex::new(BTreeMap::new());

fn keys_of_servers() -> MutexGuard<'static, BTreeMap<String, String>> {
    KEYS_OF_SERVERS.lock().unwrap_or_else(|e| e.into_inner())
}

/// The app hands the keys over in the environment. From the start on only xdive itself has them: a program it starts would get everything there.
pub fn take_the_keys_of_servers() {
    for (name, key) in std::env::vars_os() {
        if name.as_encoded_bytes().starts_with(KEY_OF_A_SERVER.as_bytes()) {
            std::env::remove_var(&name);
            if let (Ok(name), Ok(key)) = (name.into_string(), key.into_string()) {
                keys_of_servers().insert(name, key);
            }
        }
    }
}

pub(super) fn forget_the_key_of_server(id: &str) {
    keys_of_servers().remove(&key_name_of_server(id));
}

pub(super) fn saved_key(name: &str) -> Option<String> {
    if name.starts_with(KEY_OF_A_SERVER) { keys_of_servers().get(name).cloned() } else { std::env::var(name).ok() }
}

/// The chat address of a maker in `vendors.json` or `own["makers"]`. None when no such active maker exists.
pub(super) fn maker_chat_url(id: &str, own: &Value) -> Option<String> {
    let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
    if let Some(maker) = known["vendors"].get(id).and_then(|row| Maker::of(id, row, &[], None)) {
        return Some(maker.chat);
    }
    own["makers"]
        .as_array()?
        .iter()
        .find(|row| row["id"] == id && row["is_off"] != true && why_not(row).is_none())
        .and_then(|row| Maker::of(id, row, &[], Some("/chat/completions")))
        .map(|m| m.chat)
}

/// A server of one's own, ready to be saved.
pub fn own_server(row: &Map<String, Value>) -> Result<Map<String, Value>, String> {
    for other in ["default_endpoint", "endpoint", "url", "default_base_url", "models_url", "chat_path"] {
        if row.get(other).is_some_and(|v| !v.is_null()) {
            return Err("Give the address as base_url.".to_string());
        }
    }
    let str_field = |k: &str| row.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    let mut kept = Map::new();
    for key in ["id", "label", "api_style"] {
        if let Some(val) = str_field(key) {
            kept.insert(key.to_string(), Value::String(val));
        }
    }
    if row.get("has_key") == Some(&Value::Bool(true)) {
        kept.insert("has_key".to_string(), Value::Bool(true));
    }
    let address = own_server_address(row.get("base_url").and_then(Value::as_str).unwrap_or_default())?;
    kept.insert("base_url".to_string(), Value::String(address));
    let row = Value::Object(kept.clone());
    let has_key = row["has_key"] == true;
    let id = row["id"].as_str().unwrap_or_default();
    let known: Value = serde_json::from_str(MAKERS).unwrap_or_default();
    if id.is_empty() || id.contains(':') || known["vendors"].get(id).is_some() {
        return Err(format!("'{id}' can't be the id of your own server."));
    }
    if let Some(style) = row["api_style"].as_str().filter(|style| *style != "openai-compatible") {
        return Err(format!("It speaks {}'s way. xdive needs an address that is OpenAI compatible.", known["vendors"][style]["label"].as_str().unwrap_or(style)));
    }
    if has_key && Maker::of(id, &row, &[], Some("/chat/completions")).is_none_or(|maker| maker.key_names.is_empty()) {
        return Err("A key only goes to an address that starts with https.".to_string());
    }
    Ok(kept)
}

/// An id for a server that has none of its own.
fn free_id(servers: &[Value]) -> String {
    (1..).map(|n| format!("own-earlier-{n}")).find(|id| servers.iter().all(|other| other["id"] != *id)).unwrap_or_default()
}

pub(super) fn keep_originals(paths: &[&Path]) -> Result<(), String> {
    let mut copies = Vec::new();
    let result = paths.iter().try_for_each(|path| {
        if let Some(bytes) = super::voice_file_bytes(path)? {
            copies.push(super::keep_copy(path, &bytes, ".before")?);
        }
        Ok(())
    });
    if result.is_err() {
        for copy in copies {
            let _ = std::fs::remove_file(copy);
        }
    }
    result
}

/// Servers the person had in an earlier version come over, once: those of the Models page (`byo-models.json`), those of the Voice
/// page, which stood among its engines, and the one that could be set in voice-config.json. Whoever answered until now still does.
/// One that can't be used comes too, so that Settings says why.
pub fn bring_earlier_servers(config: &Path) {
    let _guard = super::CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
    let _config = CONFIG_WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let own = custom_voice_engines_path_for(config);
    let file = own.with_file_name("byo-models.json");
    let listed = std::fs::read_to_string(&file).ok().and_then(|text| serde_json::from_str::<Value>(&text).ok());
    let (mut settings, voice) = (read_custom_voice_engines_overlay(&own), read_coordinator_config_at(config));
    let engines = settings["voice_engines"].as_array().cloned().unwrap_or_default();
    let (mut thinking, talking): (Vec<Value>, Vec<Value>) =
        engines.into_iter().partition(|row| row["wire_dialect"] == "local_cascade_inproc" && row["base_url"].is_string());
    if let Some(address) = voice["base_url"].as_str() {
        let name = parse_http_or_https_url(address).map_or(address.to_string(), |url| url.host);
        thinking.push(json!({ "label": name, "base_url": address, "model": voice["model"], "is_set": true }));
    }
    if thinking.is_empty() && listed.is_none() {
        return;
    }

    let mut servers = settings["makers"].as_array().cloned().unwrap_or_default();
    let mut rows: Vec<&Value> = listed.iter().flat_map(|all| all["models"].as_array().or(all.as_array()).into_iter().flatten()).collect();
    rows.sort_by_key(|row| (row["enabled"] == false, !row["api_key_ref"].is_string()));
    for row in rows {
        // In capitals, as in the name its key was saved under, which is cut when it's long. No id of ours is in capitals.
        let key = row["api_key_ref"].as_str();
        let id = key.and_then(|name| name.strip_prefix(KEY_OF_A_SERVER)).or(row["id"].as_str()).unwrap_or_default().to_ascii_uppercase();
        if servers.iter().all(|other| other["base_url"] != row["base_url"]) {
            // Two could share the name of their key. It goes to one address only, so the other comes without it.
            let is_free = servers.iter().filter_map(|other| other["id"].as_str()).all(|other| key_name_of_server(other) != key_name_of_server(&id));
            let id = if is_free { id } else { free_id(&servers) };
            let mut server = json!({ "id": id, "label": row["display_name"], "base_url": row["base_url"], "has_key": is_free && key.is_some(), "api_style": row["api_style"] });
            if row["enabled"] == false {
                server["is_off"] = json!(true);
            }
            servers.push(server);
        }
    }

    let was_asked_first = |row: &Value| row["id"] == voice["voice_engine_id"] && row["reply_provider_order"][0] == "engine_endpoint";
    thinking.sort_by_key(|row| !was_asked_first(row));
    let mut pick = voice["thinks_with"].as_str().map(String::from);
    let mut news = Map::from_iter(["base_url", "model"].map(|key| (key.to_string(), Value::Null)));
    for row in &thinking {
        let address = row["base_url"].as_str().unwrap_or_default().trim();
        let same = servers.iter().find(|other| other["base_url"] == address && other["is_off"] != true && why_not(other).is_none());
        let id = same.and_then(|other| other["id"].as_str()).map(String::from).unwrap_or_else(|| {
            let id = free_id(&servers);
            servers.push(json!({ "id": id, "label": row["label"], "base_url": address }));
            id
        });
        let model = ["model", "default_model"].iter().find_map(|key| row[key].as_str()).unwrap_or_default().trim();
        // That version sent nothing to another computer, whatever its page said.
        let is_here = parse_http_or_https_url(address).is_some_and(|url| !url.is_https && is_loopback_host(&url.host));
        if pick.is_none() && is_here && !model.is_empty() && (was_asked_first(row) || row["is_set"] == true) {
            pick = Some(format!("{id}:{model}"));
            news.extend([("thinks_with".to_string(), json!(pick)), ("thinks_with_name".to_string(), json!(model))]);
        }
    }
    if thinking.iter().any(|row| row["id"] == voice["voice_engine_id"]) {
        news.insert("voice_engine_id".to_string(), Value::Null);
    }

    let mut originals = vec![own.as_path(), config];
    if listed.is_some() {
        originals.push(&file);
    }
    if keep_originals(&originals).is_err() {
        return;
    }
    settings["makers"] = Value::Array(servers);
    // Keep the source rows until the new servers and the choice pointing to them are both on disk.
    let Value::Object(current) = voice else {
        return;
    };
    if save_overlay(&own, &settings).is_err()
        || save_coordinator_config(config, current, &news).is_err()
    {
        return;
    }
    if settings["voice_engines"].as_array().is_some_and(|rows| rows.len() != talking.len()) {
        settings["voice_engines"] = Value::Array(talking);
        if save_overlay(&own, &settings).is_err() {
            return;
        }
    }
    if listed.is_some() {
        let _ = std::fs::remove_file(&file);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::endpoint_cfg::stand_in::{self, Asked};
    use crate::live_pictures::tests::App;
    use std::path::PathBuf;

    /// A server with models that only this test knows. It answers the way `how` says.
    fn server(how: impl Fn(&str, &Value) -> (u16, Value) + Send + Sync + 'static) -> (String, Asked) {
        server_at("127.0.0.1", how)
    }

    fn server_at(host: &str, how: impl Fn(&str, &Value) -> (u16, Value) + Send + Sync + 'static) -> (String, Asked) {
        stand_in::server_at(host, move |question| {
            let (status, answer) = how(&question.what, &question.json());
            (status, answer.to_string().into_bytes())
        })
    }

    fn says(text: &str) -> (u16, Value) {
        (200, json!({ "choices": [{ "message": { "role": "assistant", "content": text } }] }))
    }

    fn has(models: &[&str]) -> (u16, Value) {
        (200, json!({ "data": models.iter().map(|id| json!({ "id": id })).collect::<Vec<_>>() }))
    }

    /// A folder with the settings of a person who has these servers.
    fn settings(called: &str, servers: &[(&str, &str)]) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("xdive-thinks-with-{called}-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let rows: Vec<Value> = servers.iter().map(|(id, url)| json!({ "id": id, "label": id.to_uppercase(), "base_url": url })).collect();
        std::fs::write(folder.join("custom-voice-engines.json"), json!({ "makers": rows }).to_string()).unwrap();
        folder.join("voice-config.json")
    }

    fn pick(config: &Path, spec: &str) {
        std::fs::write(config, json!({ "thinks_with": spec }).to_string()).unwrap();
    }

    fn ask(config: &Path) -> Result<(String, String), String> {
        answer(config, &LiteRtHandle::unavailable(), "Be brief.", || "Who are you?".into(), None, || panic!("nothing to load")).map_err(|why| why.words)
    }


    const WITH: &str = "With each question you get a picture of the person's screen as it is right now. Say only what is in it.";
    const WITHOUT: &str = "You get only the person's words, no picture. You can't see their screen, their windows or their files. When they ask about something on it, say that you can't see their screen.";

    fn own(url: &str) -> Maker {
        Maker::of("mine", &json!({ "base_url": url }), &[], Some("/chat/completions")).unwrap()
    }

    fn screen() -> Arc<ComputerRpcHub> {
        let hub = Arc::new(ComputerRpcHub::new());
        hub.attach_session("here", mpsc::channel().0);
        hub
    }

    fn frame(hub: &ComputerRpcHub) {
        let mut bytes = Vec::new();
        jpeg_encoder::Encoder::new(&mut bytes, 70).encode(&[90; 32 * 32], 32, 32, jpeg_encoder::ColorType::Luma).unwrap();
        hub.record_jpeg_frame(1, bytes);
    }

    fn question(maker: &Maker, model: &str, hub: &Arc<ComputerRpcHub>, paused: &Arc<AtomicBool>) -> Result<String, Trouble> {
        maker.ask(model, "Be brief.", || "What is here?".into(), Some(Screen { hub, session: "here", paused, current: &|| true }))
    }

    fn chats(asked: &Asked) -> Vec<Value> {
        asked.lock().unwrap().iter().filter(|q| q.what.starts_with("POST")).map(|q| q.json()["messages"].clone()).collect()
    }

    fn only_words(messages: &Value) {
        assert_eq!(messages[1]["content"].as_str(), Some("What is here?"));
        assert_eq!(messages[0]["content"], format!("Be brief.\n{WITHOUT}"));
    }

    fn picture(messages: &Value) -> Vec<u8> {
        assert_eq!(messages[0]["content"], format!("Be brief.\n{WITH}"));
        let parts = messages[1]["content"].as_array().unwrap();
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0], json!({"type":"text","text":"What is here?"}));
        assert_eq!(parts[1]["type"], "image_url");
        let data = parts[1]["image_url"]["url"].as_str().unwrap().strip_prefix("data:image/jpeg;base64,").unwrap();
        crate::voice::session_ws::realtime::base64_decode(data).unwrap()
    }

    fn sees() -> (u16, Value) {
        (200, json!({"data":[{"id":"a","architecture":{"input_modalities":["text","image"]}}, {"id":"b","modalities":["text"]}]}))
    }

    #[test]
    fn an_own_model_gets_one_small_live_picture_with_each_question() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let hub = screen();
        let (app, service) = std::os::unix::net::UnixStream::pair().unwrap();
        let other = hub.clone();
        let turn = hub.live.anew();
        std::thread::spawn(move || other.live.keep(service, turn, &AtomicBool::new(false), || other.picture_came(), || ()));
        let mut page = App::new(1728, 96, 0);
        page.paint(0, 0, 1728, 96, 90);
        page.hand_over(&app);
        assert!(hub.live.comes_within(Duration::from_secs(2)));
        for gray in [110, 130] {
            page.paint(0, 0, 1728, 96, gray);
            question(&own(&url), "a", &hub, &Arc::default()).unwrap();
        }
        let sent = chats(&asked);
        assert_eq!(sent.len(), 2);
        let first = picture(&sent[0]);
        let at = first.windows(2).position(|p| p == [0xff, 0xc0]).unwrap();
        assert_eq!(u16::from_be_bytes([first[at + 7], first[at + 8]]), 1024);
        assert!(first != picture(&sent[1]));
        assert_eq!(asked.lock().unwrap().len(), 3, "one list for both questions");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_large_jpeg_of_the_chosen_app_is_small_too() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let hub = screen();
        hub.sync_session_config(None, Some("Dictionary"), None);
        hub.sync_share(Some("app"), Some("Dictionary"));
        let mut bytes = Vec::new();
        jpeg_encoder::Encoder::new(&mut bytes, 70).encode(&vec![90; 1728 * 96], 1728, 96, jpeg_encoder::ColorType::Luma).unwrap();
        hub.record_jpeg_frame(2, bytes);
        question(&own(&url), "a", &hub, &Arc::default()).unwrap();
        let small = picture(&chats(&asked)[0]);
        let at = small.windows(2).position(|p| p == [0xff, 0xc0]).unwrap();
        assert_eq!(u16::from_be_bytes([small[at + 7], small[at + 8]]), 1024);
    }

    #[test]
    fn pausing_or_changing_sessions_while_the_list_comes_withdraws_the_picture() {
        for pause in [true, false] {
            let (hub, paused) = (screen(), Arc::new(AtomicBool::new(false)));
            let (other, stop) = (hub.clone(), paused.clone());
            let (url, asked) = server(move |path, _| {
                if !path.ends_with("/models") { return says("Here.") }
                if pause { stop.store(true, Ordering::Release); }
                else { other.attach_session_owned("new", true, mpsc::channel().0); frame(&other); }
                sees()
            });
            frame(&hub);
            question(&own(&url), "a", &hub, &paused).unwrap();
            only_words(&chats(&asked)[0]);
        }
    }

    #[test]
    fn an_unrelated_failure_is_not_retried_or_remembered_as_a_refused_picture() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") {
            (200, json!([{"id":"a","modalities":["multimodal"]}]))
        } else { (429, json!({"error":"busy"})) });
        let hub = screen();
        for _ in 0..2 {
            frame(&hub);
            assert_eq!(question(&own(&url), "a", &hub, &Arc::default()), Err(Trouble::TooMany));
        }
        let sent = chats(&asked);
        assert_eq!(sent.len(), 2);
        for messages in sent { picture(&messages); }
    }

    #[test]
    fn the_app_begins_to_look_when_somebody_begins_to_speak() {
        use std::io::{BufRead, BufReader};
        let (url, asked) = server(|_, _| sees());
        let config = settings("looks-early", &[("mine", &url)]);
        let hub = screen();
        let (app, service) = std::os::unix::net::UnixStream::pair().unwrap();
        let (other, turn) = (hub.clone(), hub.live.anew());
        std::thread::spawn(move || other.live.keep(service, turn, &AtomicBool::new(false), || other.picture_came(), || ()));
        app.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
        let mut wanted = || serde_json::from_str::<Value>(&lines.next().unwrap().unwrap()).unwrap()["value"]["pictures_a_second"].as_u64().unwrap();
        assert_eq!(wanted(), 0);
        pick(&config, "mine:a");
        begins_to_look(&config, &hub, "here", &Arc::new(AtomicBool::new(true)));
        begins_to_look(&config, &hub, "somebody else's", &Arc::default());
        pick(&config, "mine:b");
        begins_to_look(&config, &hub, "here", &Arc::default());
        let end = Instant::now() + Duration::from_secs(10);
        while asked.lock().unwrap().is_empty() && Instant::now() < end { std::thread::sleep(Duration::from_millis(5)); }
        std::thread::sleep(Duration::from_millis(200));
        assert!(!hub.live.is_wanted(), "paused, another session and a model without eyes wake nobody");
        assert_eq!(asked.lock().unwrap().len(), 1);
        pick(&config, "mine:a");
        begins_to_look(&config, &hub, "here", &Arc::default());
        assert!(wanted() > 0);
    }

    #[test]
    fn a_text_model_never_borrows_another_models_eyes() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let hub = screen();
        frame(&hub);
        for _ in 0..2 { question(&own(&url), "b", &hub, &Arc::default()).unwrap(); }
        for sent in chats(&asked) { only_words(&sent); }
        assert_eq!(asked.lock().unwrap().len(), 3);
    }

    #[test]
    fn a_company_gets_only_words_even_if_the_model_takes_pictures() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let mut maker = own(&url);
        maker.company = Some("Company".into());
        let hub = screen();
        frame(&hub);
        question(&maker, "a", &hub, &Arc::default()).unwrap();
        only_words(&chats(&asked)[0]);
        assert_eq!(asked.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_refused_picture_is_tried_once_without_and_remembered() {
        let (url, asked) = server(|path, body| {
            if path.ends_with("/models") { sees() }
            else if body["messages"][1]["content"].is_array() { (400, json!({"error":{"message":"This model does not support images"}})) }
            else { says("Words.") }
        });
        let hub = screen();
        for _ in 0..2 {
            frame(&hub);
            assert_eq!(question(&own(&url), "a", &hub, &Arc::default()).unwrap(), "Words.");
        }
        let sent = chats(&asked);
        assert_eq!(sent.len(), 3);
        picture(&sent[0]);
        only_words(&sent[1]);
        only_words(&sent[2]);
        assert_eq!(asked.lock().unwrap().len(), 4);
    }

    #[test]
    fn no_permission_held_paused_wrong_app_or_stale_means_words_only() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        for why in ["closed", "held", "paused", "unchosen", "other", "stale"] {
            let hub = screen();
            let paused = Arc::new(AtomicBool::new(why == "paused"));
            match why {
                "closed" => hub.detach_session("here"),
                "held" => hub.sync_held_back(Some("password")),
                "unchosen" => hub.sync_share(Some("app"), None),
                "other" => {
                    hub.sync_share(Some("app"), Some("Dictionary"));
                    hub.sync_session_config(None, Some("Other"), None);
                }
                _ => (),
            }
            frame(&hub);
            if why == "stale" { std::thread::sleep(Duration::from_millis(330)); }
            let start = Instant::now();
            question(&own(&url), "a", &hub, &paused).unwrap();
            assert!(start.elapsed() < Duration::from_millis(550));
            only_words(chats(&asked).last().unwrap());
        }
    }

    #[test]
    fn the_picture_must_still_be_fresh_when_the_words_are_ready() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let config = settings("fresh", &[("mine", &url)]);
        pick(&config, "mine:a");
        let hub = screen();
        let view = Screen { hub: &hub, session: "here", paused: &Arc::default(), current: &|| true };
        frame(&hub);
        std::thread::sleep(Duration::from_millis(180));
        let words = || {
            std::thread::sleep(Duration::from_millis(180));
            "What is here?".to_string()
        };
        answer(&config, &LiteRtHandle::unavailable(), "Be brief.", words, Some(view), || panic!()).unwrap();
        only_words(&chats(&asked)[0]);
    }

    #[test]
    fn a_slow_or_broken_list_does_not_delay_or_disable_an_answer() {
        let attempts = std::sync::atomic::AtomicUsize::new(0);
        let (url, asked) = server(move |path, _| {
            if !path.ends_with("/models") { return says("Here.") }
            match attempts.fetch_add(1, Ordering::Relaxed) {
                0 => (503, json!("busy")),
                1 => (200, json!({"models":[{"model":"a","capabilities":["completion","vision"]}]})),
                _ => { std::thread::sleep(Duration::from_secs(2)); sees() }
            }
        });
        let hub = screen();
        for model in ["a", "a", "slow"] {
            frame(&hub);
            let start = Instant::now();
            assert_eq!(question(&own(&url), model, &hub, &Arc::default()).unwrap(), "Here.");
            assert!(start.elapsed() < Duration::from_millis(250));
        }
        let sent = chats(&asked);
        only_words(&sent[0]);
        picture(&sent[1]);
        only_words(&sent[2]);
    }

    #[test]
    fn the_next_answer_comes_from_the_model_that_is_picked_now() {
        let (one, asked) = server(|_, _| says("I am **one**."));
        let (two, _) = server(|_, _| says("<think>Who am I?</think>I am two."));
        let config = settings("next", &[("one", &one), ("two", &two)]);
        pick(&config, "one:first:8b");
        assert_eq!(ask(&config), Ok(("I am one.".to_string(), "first:8b".to_string())));
        pick(&config, "two:second");
        assert_eq!(ask(&config), Ok(("I am two.".to_string(), "second".to_string())));

        let asked = asked.lock().unwrap();
        let question = asked[0].json();
        assert_eq!((asked[0].what.as_str(), asked[0].key.as_str()), ("POST /v1/chat/completions", ""));
        assert_eq!((question["model"].as_str(), question["messages"][1]["content"].as_str()), (Some("first:8b"), Some("Who are you?")));
        let sent: Vec<&String> = question.as_object().unwrap().keys().collect();
        assert_eq!(sent, ["messages", "model", "stream"], "what one maker or another refuses isn't sent");
    }

    #[test]
    fn a_model_that_is_gone_says_so_and_nobody_else_answers() {
        let (one, _) = server(|path, _| if path.ends_with("/models") { has(&["b", "c"]) } else { (404, json!({ "error": { "message": "model 'a' not found" } })) });
        let (two, asked) = server(|_, _| says("I am two."));
        let config = settings("gone", &[("one", &one), ("two", &two)]);
        pick(&config, "one:a");
        assert_eq!(ask(&config), Err("a is no longer available, but you can choose one of ONE’s 2 other AIs in Settings.".to_string()));
        let (shut, _) = server(|path, _| if path.ends_with("/models") { (401, json!("The API key is invalid")) } else { (404, json!("Model not found")) });
        let config = settings("shut", &[("one", &shut)]);
        pick(&config, "one:a");
        assert_eq!(ask(&config), Err("Please add a key for ONE in Settings so I can answer.".to_string()));
        let config = settings("off", &[("one", &stand_in::nobody()), ("two", &two)]);
        pick(&config, "one:a");
        assert_eq!(ask(&config), Err("I can’t reach ONE on this Mac, so please open it and ask me again.".to_string()));
        pick(&config, "three:a");
        assert_eq!(ask(&config), Err("I can’t find the server you chose, so please pick another in Settings under \"Who answers you, and AI keys\".".to_string()));
        std::fs::write(&config, "{}").unwrap();
        assert_eq!(ask(&config), Err("I heard you, but nobody is there to answer you yet, so please choose somebody in Settings under \"Who answers you, and AI keys\".".to_string()));
        assert!(asked.lock().unwrap().is_empty());
    }

    /// A router hands the words on to another company with each model, and the person says yes to a company, not to "whoever it picks".
    #[test]
    fn behind_a_router_each_company_has_its_name() {
        let own = std::env::temp_dir().join("xdive-nobody-has-servers.json");
        let who = |pick: &str| picked(&json!({ "thinks_with": pick }), &own)["company"].as_str().unwrap_or_default().to_string();
        assert_eq!(who("openrouter:google/gemini-3.1-flash-lite"), "OpenRouter and Google");
        assert_eq!(who("openrouter:openai/gpt-5"), "OpenRouter and OpenAI");
        assert_eq!(who("vercel:deepseek/deepseek-chat"), "Vercel and DeepSeek");
        assert_eq!(who("openrouter:somebody-new/a"), "OpenRouter and somebody-new");
        assert_eq!(who("openrouter:auto"), "OpenRouter and the company it picks");
        assert_eq!(who("anthropic:claude-haiku-5-5"), "Anthropic");
    }

    /// The address this computer has in its network is no address on this Mac to xdive, so it stands for another computer.
    #[test]
    fn a_persons_server_on_another_computer_answers_or_xdive_says_that_it_does_not() {
        let Some(host) = stand_in::elsewhere() else { return };
        let (far, _) = server_at(&host, |path, _| if path.ends_with("/models") { has(&["a"]) } else { says("I am far away.") });
        let config = settings("far", &[("far", &far), ("off", "http://192.0.2.1:9/v1")]);
        let own = custom_voice_engines_path_for(&config);
        pick(&config, "far:a");
        assert_eq!(ask(&config), Ok(("I am far away.".to_string(), "a".to_string())));
        assert_eq!(picked(&read_coordinator_config_at(&config), &own)["company"], format!("your server at {host}"));
        pick(&config, "off:a");
        assert_eq!(ask(&config), Err("I can’t reach OFF, so please check that it’s running and ask me again.".to_string()));

        // The settings list a person's own server also while it doesn't answer. A company without a key is a line only while it is picked.
        let row = json!({ "base_url": "https://models.example.com/v1", "chat_path": "/chat/completions", "key_env": ["XDIVE_TEST_NO_KEY_51BB"] });
        let no_key = Maker::of("no-key", &row, &[], None).unwrap();
        let lines = |makers: Vec<Maker>, pick| offers(makers, pick).iter().map(|row| json!([row["id"], row["missing"]])).collect::<Vec<_>>();
        let all = Maker::all(&own).into_iter().filter(|maker| maker.is_own).chain([no_key.clone()]).collect();
        assert_eq!(lines(all, None), [json!(["far", null]), json!(["off", "Can't be reached"])]);
        assert_eq!(lines(vec![no_key], Some("no-key:a")), [json!(["no-key", "Needs a key"])]);
    }

    /// The words each company uses, from their documentation and from asking them with a made-up key.
    #[test]
    fn an_empty_answer_gets_one_sentence_with_a_way_forward() {
        let (one, _) = server(|_, _| says("<think>still thinking</think>"));
        let config = settings("empty", &[("one", &one)]);
        pick(&config, "one:a");
        let why = ask(&config).unwrap_err();
        assert!(why.contains("again") && why.matches('.').count() == 1, "{why}");
    }

    #[test]
    fn every_refusal_is_understood() {
        for (status, said, trouble) in [
            (401, "Incorrect API key provided: sk-ab***yz.", Trouble::BadKey),
            (401, "Authentication Fails", Trouble::BadKey),
            (400, "Please pass a valid API key", Trouble::BadKey),
            (429, "You exceeded your current quota, please check your plan and billing details.", Trouble::NoCredit),
            (429, "You exceeded your current quota. Please retry in 32s.", Trouble::TooMany),
            (400, "Your credit balance is too low to access the Anthropic API.", Trouble::NoCredit),
            (402, "Insufficient credits", Trouble::NoCredit),
            (429, "Rate limit reached", Trouble::TooMany),
            (404, "This is not a chat model and thus not supported in the v1/chat/completions endpoint.", Trouble::CannotTalk),
            (404, "This model is only supported in v1/responses.", Trouble::CannotTalk),
            (404, "No endpoints found for a/b.", Trouble::NoSuchModel),
            (400, "a/b is not a valid model ID", Trouble::NoSuchModel),
            (400, "Model Not Exist", Trouble::NoSuchModel),
            (529, "Overloaded", Trouble::Down),
            (400, "messages: at least one message is required", Trouble::Refused),
            (403, "Country, region, or territory not supported", Trouble::Refused),
        ] {
            assert_eq!(Trouble::of(status, said), trouble, "{status} {said}");
        }
    }

    #[test]
    fn only_models_that_can_talk_are_offered_and_the_newest_first() {
        let (url, _) = server(|_, _| {
            let rows = [("old", 1), ("new", 3), ("new-2026-03-17", 3), ("new-tts", 9), ("text-embedding-3", 9), ("olive", 2), ("day-20251001", 2)];
            (200, json!({ "data": rows.iter().map(|(id, made)| json!({ "id": id, "created": made, "name": format!("The {id}") })).collect::<Vec<_>>() }))
        });
        let maker = Maker::of("one", &json!({ "base_url": url }), &["tts".into(), "embedding".into(), "live".into()], Some("/chat/completions")).unwrap();
        let names: Vec<String> = maker.models().unwrap().into_iter().map(|m| m.name).collect();
        assert_eq!(names, ["The new", "The olive", "The day-20251001", "The old"]);
        let (dated, _) = server(|_, _| (200, json!({ "data": [{ "id": "a", "created_at": "2026-01-05T00:00:00Z" }, { "id": "b", "created_at": "2026-10-15T00:00:00Z", "display_name": "B" }] })));
        let maker = Maker::of("one", &json!({ "base_url": dated }), &[], Some("/chat/completions")).unwrap();
        assert_eq!(maker.models().unwrap()[0], Model { id: "b".to_string(), name: "B".to_string() });
        let (bare, _) = server(|_, _| (200, json!([{ "id": "a/one", "type": "image" }, { "id": "a/two", "type": "chat" }])));
        let maker = Maker::of("one", &json!({ "base_url": bare }), &["image".into()], Some("/chat/completions")).unwrap();
        assert_eq!(maker.models().unwrap(), [Model { id: "a/two".to_string(), name: "a/two".to_string() }]);

        // Ollama says what each model is for, at an address of its own, and can have one name twice.
        let (tags, asked) = server(|_, _| {
            let row = |name: &str, day: &str, can: &[&str]| json!({ "name": name, "model": name, "modified_at": format!("2026-12-{day}T10:33:22-06:00"), "capabilities": can });
            (200, json!({ "models": [row("llamacpp:82f094e4", "22", &["embedding"]), row("gemma:latest", "03", &["completion", "audio"]), row("gemma:latest", "03", &["completion"]), row("qwen:8b", "09", &["completion", "tools"])] }))
        });
        let row = json!({ "base_url": url, "chat_path": "/chat/completions", "models_url": format!("{tags}/api/tags") });
        let ids = |maker: Maker| maker.models().unwrap().into_iter().map(|m| m.id).collect::<Vec<_>>();
        assert_eq!(ids(Maker::of("ollama", &row, &["embedding".into(), "audio".into()], None).unwrap()), ["qwen:8b", "gemma:latest"]);
        // Only somebody we know has such an address. A person's own server is asked where it is, and nobody else gets its key.
        assert_eq!(ids(Maker::of("own", &row, &[], Some("/chat/completions")).unwrap()).len(), 6);
        assert_eq!(asked.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_key_goes_only_to_its_maker_and_is_never_said() {
        let (url, asked) = server(|_, _| (401, json!({ "error": "Incorrect API key provided: made-up-51bb" })));
        let row = json!({ "label": "Somebody", "base_url": url, "chat_path": "/chat/completions", "key_env": ["XDIVE_TEST_KEY_51BB"], "headers": { "a-version": "2026" } });
        let maker = Maker::of("somebody", &row, &[], None).unwrap();
        assert_eq!(maker.ask("a", "", || "Hello".into(), None), Err(Trouble::NeedsKey));
        assert!(asked.lock().unwrap().is_empty(), "without a key there's no use in asking");
        std::env::set_var("XDIVE_TEST_KEY_51BB", " made-up-51bb\n");
        assert_eq!(maker.ask("a", "", || "Hello".into(), None), Err(Trouble::BadKey));
        assert_eq!(asked.lock().unwrap()[0].key, "Bearer made-up-51bb");
        assert!(!Trouble::BadKey.aloud(&maker, "a").contains("51bb"));
        let open_line = json!({ "base_url": "http://models.example.com/v1", "chat_path": "/chat/completions", "key_env": ["XDIVE_TEST_KEY_51BB"] });
        assert!(Maker::of("open", &open_line, &[], None).is_none(), "a key never goes over an open line");

        // A server of the person's own gets one only when they gave it one, whatever its id looks like.
        use std::os::unix::ffi::OsStringExt;
        std::env::set_var("BYO_API_KEY_INVALID_51BB", std::ffi::OsString::from_vec(vec![0xff]));
        std::env::set_var("BYO_API_KEY_OWN_51BB", "made-up-51bb");
        take_the_keys_of_servers();
        assert!(std::env::var_os("BYO_API_KEY_INVALID_51BB").is_none());
        assert!(std::env::var_os("BYO_API_KEY_OWN_51BB").is_none());
        let own = |id: &str, url: &str, has_key: bool| {
            Maker::of(id, &json!({ "label": "Mine", "base_url": url, "has_key": has_key }), &[], Some("/chat/completions")).unwrap()
        };
        for (id, has_key, got, trouble) in [("own-51bb", false, "", Trouble::NeedsKey), ("OWN_51bb", false, "", Trouble::NeedsKey), ("own-51bb", true, "Bearer made-up-51bb", Trouble::BadKey)] {
            assert_eq!(own(id, &url, has_key).ask("a", "", || "Hello".into(), None), Err(trouble), "{id}");
            assert_eq!(asked.lock().unwrap().last().unwrap().key, got, "{id}");
        }
        assert_eq!(own("own-51bb", "http://models.example.com/v1", true).key(), None, "not over an open line either");
    }

    #[test]
    fn everybody_we_know_can_be_asked() {
        let all = Maker::all(Path::new("/nowhere"));
        let who = |id: &str| all.iter().find(|m| m.id == id).unwrap_or_else(|| panic!("{id} is missing"));
        for id in ["openai", "anthropic", "gemini", "openrouter", "deepseek", "fireworks", "groq", "mistral", "together", "vercel", "xai"] {
            assert!(who(id).chat.starts_with("https://") && who(id).company.is_some() && !who(id).key_names.is_empty(), "{:?}", who(id));
        }
        for id in ["ollama", "lmstudio", "vllm"] {
            assert!(who(id).company.is_none() && who(id).key_names.is_empty(), "{:?}", who(id));
        }
        assert!(who("ollama").list.ends_with("/api/tags") && who("openai").list.ends_with("/v1/models"));
        assert_eq!(who("gemini").chat, "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions");
        assert_eq!(who("gemini").company.as_deref(), Some("Google"));
        assert!(all[0].company.is_none(), "who runs on this Mac comes first");
        assert!(on_this_mac()["label"].is_string());
    }

    #[test]
    fn bringing_servers_keeps_every_original_without_replacing_earlier_copies() {
        let config = settings(&format!("originals-{}", crate::state::now_epoch_ms()), &[]);
        let own = custom_voice_engines_path_for(&config);
        let listed = own.with_file_name("byo-models.json");
        let address = "http://127.0.0.1:9/v1";
        let engines = json!({ "voice_engines": [
            { "id": "old", "wire_dialect": "local_cascade_inproc", "base_url": address, "model": "not picked" }
        ] });
        let models = json!([
            { "id": "one", "base_url": address, "model_id": "a" },
            { "id": "two", "base_url": address, "model_id": "b" }
        ]);
        let originals = [
            (&own, engines.to_string()),
            (&config, " { \"tts_voice\": \"v\" }\n".to_string()),
            (&listed, models.to_string()),
        ];
        for (path, text) in &originals {
            std::fs::write(path, text).unwrap();
            std::fs::write(path.with_extension("json.before"), "earlier").unwrap();
        }
        bring_earlier_servers(&config);
        bring_earlier_servers(&config);
        assert!(!listed.exists());
        let now = read_custom_voice_engines_overlay(&own);
        assert_eq!(now["makers"].as_array().unwrap().len(), 1);
        assert_eq!(now["voice_engines"], json!([]));
        for (path, text) in originals {
            let copy = |ext| std::fs::read_to_string(path.with_extension(ext)).unwrap();
            assert_eq!(copy("json.before"), "earlier");
            assert_eq!(copy("json.before-2"), text);
            assert!(!path.with_extension("json.before-3").exists());
        }
    }

    #[test]
    fn no_server_moves_if_one_original_cannot_be_copied() {
        // The name fits, but adding ".before" would take it past the limit of 255.
        let name = format!("voice.{}", "x".repeat(245));
        let config = settings("cannot-copy", &[]).with_file_name(name);
        let own = custom_voice_engines_path_for(&config);
        let listed = own.with_file_name("byo-models.json");
        let before = std::fs::read(&own).unwrap();
        let voice = r#"{"base_url":"http://127.0.0.1:9/v1","model":"a"}"#;
        std::fs::write(&config, voice).unwrap();
        std::fs::write(&listed, "[]").unwrap();
        bring_earlier_servers(&config);
        assert_eq!(std::fs::read(&own).unwrap(), before);
        assert_eq!(std::fs::read_to_string(&config).unwrap(), voice);
        assert_eq!(std::fs::read_to_string(&listed).unwrap(), "[]");
        assert!(!own.with_extension("json.before").exists());
    }

    #[test]
    fn interrupted_migration_keeps_the_original_engine_until_the_choice_is_saved() {
        let config = settings("interrupted", &[]);
        let own = custom_voice_engines_path_for(&config);
        let old = json!({ "id": "old", "base_url": "http://127.0.0.1:9/v1", "model": "example",
                          "wire_dialect": "local_cascade_inproc", "reply_provider_order": ["engine_endpoint"] });
        std::fs::write(&own, json!({ "voice_engines": [old] }).to_string()).unwrap();
        std::fs::create_dir(&config).unwrap(); // Renaming the new choice into place must fail.
        bring_earlier_servers(&config);
        assert_eq!(read_custom_voice_engines_overlay(&own)["voice_engines"][0], old);
        std::fs::remove_dir(&config).unwrap();
        std::fs::write(&config, r#"{"voice_engine_id":"old"}"#).unwrap();
        bring_earlier_servers(&config);
        let kept = read_custom_voice_engines_overlay(&own);
        assert_eq!(kept["makers"].as_array().unwrap().len(), 1);
        assert_eq!(kept["voice_engines"], json!([]));
        assert_eq!(read_coordinator_config_at(&config)["thinks_with"], "own-earlier-1:example");
    }

    /// The Voice page of the version before kept a server that thinks among its engines, and asked it first. It still answers.
    #[test]
    fn a_server_that_answered_before_the_update_still_does() {
        let engine = |url: &str, model: &str| {
            json!({ "id": "My LLM", "label": "My LLM", "base_url": url, "model": model, "wire_dialect": "local_cascade_inproc",
                    "reply_provider_order": ["engine_endpoint", "configured_voice_llm", "local_coreai_npu"] })
        };
        let duplex = json!({ "id": "talks", "wire_dialect": "openai_realtime_ws", "base_url": "ws://127.0.0.1:9/duplex" });
        let (mine, _) = server(|_, _| says("I am mine."));
        let (other, _) = server(|_, _| says("I am the other one."));
        let after = |called: &str, engines: Value, voice: Value, listed: Value| {
            let config = settings(called, &[]);
            let own = custom_voice_engines_path_for(&config);
            std::fs::write(&own, json!({ "voice_engines": engines }).to_string()).unwrap();
            std::fs::write(own.with_file_name("byo-models.json"), listed.to_string()).unwrap();
            std::fs::write(&config, voice.to_string()).unwrap();
            for _ in 0..2 {
                bring_earlier_servers(&config);
            }
            let kept = read_coordinator_config_at(&own);
            (ask(&config), kept["makers"].clone(), kept["voice_engines"].clone(), read_coordinator_config_at(&config))
        };
        let in_use = json!({ "voice_engine_id": "My LLM", "tts_voice": "v" });

        let (said, makers, engines, voice) = after("was-picked", json!([engine(&mine, "a"), duplex]), in_use.clone(), json!([]));
        assert_eq!(said, Ok(("I am mine.".to_string(), "a".to_string())));
        assert_eq!((&makers[0]["label"], &makers[0]["base_url"], engines), (&json!("My LLM"), &json!(mine), json!([duplex])));
        assert_eq!((voice.get("voice_engine_id"), &voice["tts_voice"]), (None, &json!("v")), "that engine is no engine any more");

        // An AI could set one without a name, too. Whoever was asked first still is.
        let set = json!({ "base_url": other, "model": "b" });
        let (said, makers, _, voice) = after("was-set", json!([engine(&mine, "a")]), set, json!([]));
        assert_eq!(said, Ok(("I am the other one.".to_string(), "b".to_string())));
        assert_eq!((makers.as_array().unwrap().len(), voice.get("base_url"), voice.get("model")), (2, None, None));
        let both = json!({ "voice_engine_id": "My LLM", "base_url": other, "model": "b" });
        assert_eq!(after("both", json!([engine(&mine, "a")]), both.clone(), json!([])).0, Ok(("I am mine.".to_string(), "a".to_string())));
        assert_eq!(after("no-model", json!([engine(&mine, "")]), both, json!([])).0, Ok(("I am the other one.".to_string(), "b".to_string())));

        // The Models page had a list of its own. The same name there can be another server, and the same address one that was off.
        let listed = json!([
            { "id": "My LLM", "display_name": "My LLM", "base_url": other, "enabled": true },
            { "id": "off", "display_name": "Off", "base_url": mine, "enabled": false },
        ]);
        let (said, makers, ..) = after("on-both-pages", json!([engine(&mine, "a")]), in_use.clone(), listed);
        assert_eq!((said, makers.as_array().unwrap().len()), (Ok(("I am mine.".to_string(), "a".to_string())), 3));

        // Nobody else is picked: who was not in use, who gave no model, and who isn't on this Mac, because nothing was ever sent there.
        let nobody = "I heard you, but nobody is there to answer you yet, so please choose somebody in Settings under \"Who answers you, and AI keys\".";
        for (called, engine, voice) in [
            ("not-in-use", engine(&mine, "a"), json!({})),
            ("without-a-model", engine(&mine, ""), in_use.clone()),
            ("at-a-company", engine("https://api.openai.com/v1", "a"), in_use.clone()),
            ("on-another-computer", engine("http://192.0.2.1:8080/v1", "a"), in_use.clone()),
            ("no-address", engine("nowhere", "a"), in_use),
        ] {
            let (said, makers, ..) = after(called, json!([engine]), voice, json!([]));
            assert_eq!((said, &makers[0]["label"]), (Err(nobody.to_string()), &json!("My LLM")), "{called}: it's in the list all the same");
        }
        let picked = json!({ "thinks_with": "ollama:c", "voice_engine_id": "My LLM" });
        assert_eq!(after("picked-already", json!([engine(&mine, "a")]), picked, json!([])).3["thinks_with"], "ollama:c");
    }

    /// Nothing is lost without a word: whoever can't be used says why, and nobody asks them anything.
    #[test]
    fn a_server_that_cannot_be_used_says_why_and_is_not_asked() {
        let (off, asked) = server(|_, _| has(&["a"]));
        let config = settings("why-not", &[]);
        let own = custom_voice_engines_path_for(&config);
        let row = |id: &str, url: &str, more: Value| {
            let mut row = json!({ "id": id, "display_name": id, "base_url": url, "api_style": "openai-compatible", "enabled": true });
            row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            row
        };
        let long = "openrouter-".to_string() + &"a".repeat(85);
        let its_key = "BYO_API_KEY_".to_string() + &long.to_uppercase().replace('-', "_")[..80];
        let rows = [
            row("off", &off, json!({ "enabled": false, "api_key_ref": "BYO_API_KEY_OFF" })),
            row("open", "http://models.example.com/v1", json!({ "api_key_ref": "BYO_API_KEY_OPEN" })),
            row("claude", "https://models.example.com/v1", json!({ "api_style": "anthropic" })),
            row("broken", "nowhere", json!({})),
            row(&long, "https://long.example.com/v1", json!({ "api_key_ref": its_key })),
        ];
        std::fs::write(own.with_file_name("byo-models.json"), json!({ "models": rows }).to_string()).unwrap();
        bring_earlier_servers(&config);
        let why: Vec<Value> = own_ones(&own).iter().map(|row| json!([row["label"], row["why"], row["is_off"]])).collect();
        assert_eq!(json!(why), json!([
            ["open", "A key only goes to an address that starts with https.", null],
            [long, null, null],
            ["claude", "It speaks Anthropic's way. xdive needs an address that is OpenAI compatible.", null],
            ["broken", "That's not an address. One looks like http://127.0.0.1:8080/v1.", null],
            ["off", null, true],
        ]));
        let there: Vec<Maker> = Maker::all(&own).into_iter().filter(|maker| maker.is_own).collect();
        assert_eq!(there.iter().map(|maker| maker.key_names.concat()).collect::<Vec<_>>(), [its_key], "the name its key was saved under");
        offers(there, None);
        assert!(asked.lock().unwrap().is_empty());
    }

    #[test]
    fn servers_from_an_earlier_version_come_over_once_with_their_keys() {
        let config = settings("earlier", &[("mine", "http://127.0.0.1:9/v1")]);
        let own = custom_voice_engines_path_for(&config);
        let earlier = own.with_file_name("byo-models.json");
        let row = |id: &str, name: &str, url: &str, key: Option<&str>| {
            json!({ "id": id, "display_name": name, "base_url": url, "model_id": "a", "api_style": "openai-compatible", "enabled": true, "api_key_ref": key })
        };
        let rows = [
            row("local-muse", "Muse", "http://127.0.0.1:8182/v1", None),
            row("local-muse-small", "Muse small", "http://127.0.0.1:8182/v1", None),
            row("broken", "Broken", "nowhere", None),
            row("studio-1", "Studio Mac", "https://studio.example.com/v1", Some("BYO_API_KEY_STUDIO_1")),
            row("studio_1", "Studio two", "https://studio-two.example.com/v1", Some("BYO_API_KEY_STUDIO_1")),
        ];
        std::fs::write(&earlier, json!({ "schema_version": 1, "models": rows }).to_string()).unwrap();
        bring_earlier_servers(&config);
        let there = || Maker::all(&own).into_iter().filter(|maker| maker.is_own).map(|maker| (maker.name, maker.key_names.concat())).collect::<Vec<_>>();
        let all = [("MINE", ""), ("Muse", ""), ("Studio Mac", "BYO_API_KEY_STUDIO_1"), ("Studio two", "")].map(|(name, key)| (name.to_string(), key.to_string()));
        assert_eq!(there(), all);
        assert!(!earlier.exists() && earlier.with_extension("json.before").exists(), "nothing of it is thrown away");
        std::fs::write(&own, "{}").unwrap();
        bring_earlier_servers(&config);
        assert!(there().is_empty(), "a server the person took away doesn't come back");
    }

    /// An AI can add a server anywhere, like the person, while keys stay tied to https and never come from key_env.
    #[test]
    fn an_ai_can_add_a_server_anywhere_without_stealing_a_key() {
        let (url, _) = server(|_, _| has(&["a", "b"]));
        let config = settings("ai", &[("one", &url), ("anthropic", &url), ("away", "https://models.example.com/v1")]);
        let own = custom_voice_engines_path_for(&config);
        assert_eq!(check("one:a", &own), Ok("a".to_string()));
        assert_eq!(check("one:c", &own), Err("ONE has no model called c that can talk.".to_string()));
        assert!(Maker::all(&own).iter().any(|m| m.id == "anthropic" && m.chat.contains("api.anthropic.com")), "nobody stands in for a company");

        let server = |id: &str, url: &str| json!({ "id": id, "label": "Mine", "base_url": url, "key_env": ["OPENAI_API_KEY"] }).as_object().unwrap().clone();
        let mine = own_server(&server("mine", "http://127.0.0.1:9/v1")).unwrap();
        assert!(mine.get("key_env").is_none(), "or an AI could have a key sent to itself");
        assert!(own_server(&server("mine", "https://models.example.com/v1")).is_ok());
        assert!(own_server(&server("anthropic", "http://127.0.0.1:9/v1")).is_err());
        assert!(own_server(&server("mine", "not an address")).is_err());
        let with_a_key = |url: &str| json!({ "id": "mine", "base_url": url, "has_key": true }).as_object().unwrap().clone();
        assert!(own_server(&with_a_key("http://models.example.com/v1")).unwrap_err().contains("https"));
        assert_eq!(own_server(&with_a_key("https://models.example.com/v1")).unwrap()["has_key"], true);
        assert_eq!(own_server(&with_a_key("http://127.0.0.1:9/v1")).unwrap()["has_key"], true);
    }
}
