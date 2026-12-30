//! What xdive's own voice thinks with: the model on this Mac, or one the person picked in Settings.
//!
//! The pick is one line in voice-config.json, `"thinks_with": "anthropic:claude-haiku-5-5"`. It is read for every answer, so a
//! new pick counts from the next answer on. Without one, xDive looks for a model it can use without a company.
//!
//! Who can be asked, and where, stands in `vendors.json`: every row with a `chat_path`. The person's own servers stand in
//! custom-voice-engines.json under `makers`. Which models there are, each of them says itself. When the picked model can't
//! answer, the voice says why, and no other model answers in its place.

use crate::computer_rpc::ComputerRpcHub;
use crate::endpoint_cfg::{
    ask_all, is_loopback_host, nobody_there, own_server_address, parse_http_or_https_url, simple_json_request, your_server_elsewhere, NoAnswer,
};
use crate::state::ServiceState;
use crate::voice::fast_reply::{
    read_coordinator_config_at, save_coordinator_config, CONFIG_WRITE_LOCK,
};
use crate::voice::session_ws::realtime::base64_encode;
use crate::voice::{
    custom_voice_engines_path_for, read_custom_voice_engines_overlay, save_overlay, VoiceRuntime,
};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::path::Path;
use std::sync::{atomic::{AtomicBool, Ordering}, mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const MAKERS: &str = include_str!("../../../../tools/route-model-calls/read-data/vendors.json");

/// The longest somebody may take to say which models they have.
const MOST_FOR_A_LIST: Duration = Duration::from_secs(5);
/// The same while the person waits for an answer. One that needs longer for its list is too slow to talk to.
const MOST_BEFORE_AN_ANSWER: Duration = Duration::from_millis(1500);

const FOR_A_PICTURE: Duration = Duration::from_millis(300);

// Only the server's word about a model survives the question.
static TAKES_PICTURES: Mutex<BTreeMap<(String, String), bool>> = Mutex::new(BTreeMap::new());

fn takes_pictures(row: &Value) -> bool {
    let names = |list: &Value, kinds: &[&str]| list.as_array().into_iter().flatten().filter_map(Value::as_str)
        .any(|name| kinds.iter().any(|kind| name.eq_ignore_ascii_case(kind)));
    names(&row["architecture"]["input_modalities"], &["image"])
        || ["capabilities", "modalities"].iter().any(|key| names(&row[key], &["image", "vision", "multimodal"]))
}

pub(crate) struct Screen<'a> {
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
pub(super) fn begins_to_look(voice: &Arc<VoiceRuntime>, hub: &Arc<ComputerRpcHub>, session: &str, paused: &Arc<AtomicBool>) {
    if paused.load(Ordering::Acquire) || !hub.voice_may_see(session) { return }
    let (voice, hub, session, paused) = (voice.clone(), hub.clone(), session.to_string(), paused.clone());
    let _ = std::thread::Builder::new().name("xdive-voice-looks".into()).spawn(move || {
        let Choice::Server(maker, pick, _) = chosen_now(&voice) else { return };
        if maker.company.is_none() && maker.sees(&pick.model, MOST_FOR_A_LIST) && !paused.load(Ordering::Acquire) && hub.voice_may_see(&session) {
            hub.live.look();
        }
    });
}

/// Somebody who runs models: a company, or a program on this Mac.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Maker {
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
#[derive(Clone, Debug)]
pub(crate) struct Problem {
    pub cause: &'static str,
    pub words: String,
}

fn lines() -> &'static Value {
    static LINES: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    LINES.get_or_init(|| serde_json::from_str(include_str!("../../read-data/voice-replies.json")).unwrap())
}

pub(crate) fn line(cause: &'static str) -> &'static str {
    lines()[cause].as_str().expect("voice sentence")
}

/// The page a sentence sends the person to. It gets a button that opens it.
pub(crate) fn page(cause: &str) -> Option<&'static str> {
    lines()["opens"].as_object()?.iter().find(|(_, causes)| causes.as_array().is_some_and(|all| all.iter().any(|one| one == cause))).map(|(page, _)| page.as_str())
}

#[test]
fn a_sentence_that_sends_them_to_settings_opens_the_page() {
    let screens = include_str!("../../../../screens-in-this-project.json");
    for (cause, words) in lines().as_object().unwrap().iter().filter_map(|(cause, words)| Some((cause, words.as_str()?))) {
        assert_eq!(words.contains("Settings"), page(cause).is_some(), "{cause}: {words}");
        assert!(page(cause).is_none_or(|page| screens.contains(&format!("\"address\": \"{page}\""))), "{cause}");
    }
}

pub(crate) fn problem(cause: &'static str) -> Problem {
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
            Self::Refused => "refused",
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
        let company = if is_own { your_server_elsewhere(&chat) } else { text("company").map(String::from).or_else(|| (!on_this_mac).then(|| name.clone())) };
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

    fn list_models(&self, most: Duration) -> Result<Value, Trouble> {
        let mut headers: Vec<(&str, &str)> = self.headers.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect();
        let key = self.key();
        let bearer = format!("Bearer {}", key.as_deref().unwrap_or_default());
        if key.is_some() {
            headers.push(("Authorization", &bearer));
        } else if !self.key_names.is_empty() {
            return Err(Trouble::NeedsKey);
        }
        match simple_json_request(&self.list, "GET", "", &headers, most) {
            Ok((status, text)) if (200..300).contains(&status) => serde_json::from_str(&text).map_err(|_| Trouble::Refused),
            Ok((status, text)) => Err(match Trouble::of(status, &text) {
                Trouble::BadKey if key.is_none() => Trouble::NeedsKey,
                other => other,
            }),
            Err(NoAnswer::NotThere(_)) => Err(Trouble::NotThere),
            Err(NoAnswer::TooSlow) => Err(Trouble::TooSlow),
            Err(NoAnswer::Broke(_)) => Err(Trouble::Down),
        }
    }

    fn model_rows(&self, most: Duration) -> Result<Vec<Value>, Trouble> {
        let answer = self.list_models(most)?;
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
pub(crate) struct Pick {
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
}

pub(crate) fn on_this_mac() -> &'static Value {
    static MODEL: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    MODEL.get_or_init(|| {
        let all: Value = serde_json::from_str(crate::check_verifier::DEFAULT_MULTIMODAL_ENDPOINTS_JSON).unwrap_or_default();
        all["providers"]["local_coreai_npu"].clone()
    })
}

pub(crate) const LOCAL_CHAT_PATH: &str = "/v1/chat/completions";

pub(crate) enum Choice {
    ThisMac,
    Server(Maker, Pick, Option<String>),
    Unavailable(Option<Pick>, Option<String>, Problem),
}

pub(crate) struct ResolvedThinksWith {
    pub chat_url: String,
    pub model: String,
    pub api_key: Option<String>,
    pub headers: Vec<(String, String)>,
}

impl Choice {
    pub(crate) fn why_nobody(&self) -> Option<&Problem> {
        match self {
            Self::Unavailable(_, _, why) => Some(why),
            _ => None,
        }
    }

    pub(crate) fn resolve_active_endpoint(&self, local_url: &str) -> Option<ResolvedThinksWith> {
        match self {
            Self::ThisMac => Some(ResolvedThinksWith {
                chat_url: format!("{local_url}{LOCAL_CHAT_PATH}"),
                model: on_this_mac()["model"].as_str().unwrap_or_default().into(),
                api_key: None,
                headers: Vec::new(),
            }),
            Self::Server(maker, pick, key) => Some(ResolvedThinksWith {
                chat_url: maker.chat.clone(), model: pick.model.clone(), api_key: key.clone(), headers: maker.headers.clone(),
            }),
            Self::Unavailable(..) => None,
        }
    }

    fn picked(&self) -> Value {
        let (pick, company) = match self {
            Self::Server(maker, pick, _) => (Some(pick), maker.who_gets(&pick.model)),
            Self::Unavailable(pick, company, _) => (pick.as_ref(), company.clone()),
            Self::ThisMac => (None, None),
        };
        match pick {
            Some(pick) => json!({ "pick": format!("{}:{}", pick.maker, pick.model), "name": pick.name, "company": company }),
            None => json!({ "pick": null, "name": on_this_mac()["label"], "company": null }),
        }
    }
}

pub(crate) fn chosen_now(voice: &VoiceRuntime) -> Choice {
    let path = voice.coordinator_config_path();
    chosen(
        voice,
        &read_coordinator_config_at(path),
        voice.model_lists.makers(&read_coordinator_config_at(&custom_voice_engines_path_for(path))),
    )
}

/// A pick stays in force until the person changes it, even when it can't answer.
fn chosen(voice: &VoiceRuntime, config: &Value, mut makers: Vec<Maker>) -> Choice {
    if let Some(pick) = Pick::of(config) {
        let Some(maker) = makers.into_iter().find(|maker| maker.id == pick.maker) else {
            return Choice::Unavailable(Some(pick), None, problem("gone"));
        };
        let key = maker.key();
        if !maker.key_names.is_empty() && key.is_none() {
            let why = Trouble::NeedsKey.explain(&maker, &pick.name);
            let company = maker.who_gets(&pick.model);
            return Choice::Unavailable(Some(pick), company, why);
        }
        return Choice::Server(maker, pick, key);
    }
    if voice.this_mac.is_available() {
        return Choice::ThisMac;
    }
    // Nobody picked it, so the words stay at home: on this Mac, or on a server the person added in their own network.
    makers.retain(|maker| {
        let there = crate::surfaces_party::classify_origin_reach_scope(&maker.chat).reach_scope;
        if maker.is_own { matches!(there.as_str(), "loopback" | "lan") } else { there == "loopback" && maker.company.is_none() && maker.key_names.is_empty() }
    });
    makers.sort_by_key(|maker| !maker.is_own);
    for (maker, models) in voice.model_lists.get(makers, MOST_BEFORE_AN_ANSWER) {
        if let Some(model) = models.ok().and_then(|models| models.into_iter().next()) {
            let pick = Pick { maker: maker.id.clone(), model: model.id, name: model.name };
            let key = maker.key();
            return Choice::Server(maker, pick, key);
        }
    }
    Choice::Unavailable(None, None, problem("missing"))
}

type Models = Result<Vec<Model>, Trouble>;

struct Listed {
    maker: Maker,
    key: Option<String>,
    models: Models,
    until: Instant,
}

/// Settings and the voice can use the same recent answers, including an absent server.
#[derive(Default)]
pub(super) struct ModelLists {
    known: Mutex<Vec<Listed>>,
    #[cfg(test)]
    stand_ins: Mutex<Vec<Maker>>,
}

impl ModelLists {
    fn makers(&self, own: &Value) -> Vec<Maker> {
        let all = Maker::all_with(own);
        #[cfg(test)]
        let all = {
            let mut all = all;
            all.extend(self.stand_ins.lock().unwrap().iter().cloned());
            all
        };
        all
    }

    #[cfg(test)]
    pub(super) fn stand_in(&self, id: &str, row: &Value) {
        self.stand_ins.lock().unwrap().push(Maker::of(id, row, &[], None).unwrap());
    }

    fn get(&self, makers: Vec<Maker>, most: Duration) -> Vec<(Maker, Models)> {
        let mut cache = self.known.lock().unwrap_or_else(|e| e.into_inner());
        cache.retain(|one| one.until > Instant::now());
        let missing = makers.iter().filter(|maker| {
            let key = maker.key();
            !cache.iter().any(|one| one.maker == **maker && one.key == key)
        }).cloned().collect();
        for (maker, models) in ask_all(missing, most, Maker::listed_models) {
            cache.push(models.unwrap_or_else(|| maker.listed(Err(Trouble::TooSlow), maker.key())));
        }
        makers.into_iter().map(|maker| {
            let models = cache.iter().rev().find(|one| one.maker == maker).map(|one| one.models.clone()).unwrap_or(Err(Trouble::TooSlow));
            (maker, models)
        }).collect()
    }
}

impl Maker {
    fn listed_models(&self) -> Listed {
        let key = self.key();
        let models = self.models();
        self.listed(models, key)
    }

    fn listed(&self, models: Models, key: Option<String>) -> Listed {
        Listed { maker: self.clone(), models, key, until: Instant::now() + Duration::from_secs(10) }
    }
}

/// How xDive itself talks when the person has no other AI there.
pub(crate) const HOW_IT_TALKS: &str = "You are xdive, a voice assistant running on the user's Mac. Every word you output is automatically spoken aloud to the user right now through their speakers, so you CAN speak out loud — never say you are a text-only model or cannot speak out loud. Reply in 1 to 2 short natural spoken sentences with no markdown.";

/// What xDive's own session (`xdive-local-session`) gets with the words: how to talk, and a picture of the screen where the picked model sees and the
/// person allows it. It only goes through the program's input, so a picture never stands in a file, an argument or the environment.
pub(crate) fn asks_its_own_session(choice: Option<&Choice>, instructions: &str, words: &str, screen: Option<Screen<'_>>) -> String {
    let picture = screen.and_then(|view| {
        let Choice::Server(maker, pick, _) = choice? else { return None };
        let (end, receive) = view.start(maker, &pick.model)?;
        let (until, url) = receive.recv_timeout(end.saturating_duration_since(Instant::now())).ok()?;
        // Permission or freshness can lapse while the picture is being prepared.
        (view.allowed() && Instant::now() <= until).then(|| json!({ "url": url, "how": instructions_for(instructions, true) }))
    });
    json!({ "words": words, "how": instructions_for(instructions, false), "picture": picture }).to_string()
}

/// What its answer shows about the picked model: that it takes no pictures after all, and why there was no answer, in the words a person gets.
pub(crate) fn learns_from_its_own_session(choice: &Choice, said: &Value) -> Option<Problem> {
    if let Choice::Unavailable(_, _, why) = choice {
        return Some(why.clone());
    }
    let why = said["why"].as_str();
    if matches!(choice, Choice::ThisMac) {
        return match why {
            Some("missing") => Some(problem("missing")),
            Some("load") => Some(problem("load")),
            Some("empty") => Some(problem("empty")),
            Some(_) => Some(problem("local_answer")),
            None => None,
        };
    }
    let Choice::Server(maker, pick, key) = choice else { return None };
    if said["refused_picture"] == true && said["model"] == pick.model {
        TAKES_PICTURES.lock().unwrap_or_else(|e| e.into_inner()).insert((maker.chat.clone(), pick.model.clone()), false);
    }
    let trouble = match why? {
        "refused" => match Trouble::of(said["status"].as_u64()? as u16, said["message"].as_str().unwrap_or_default()) {
            Trouble::BadKey if key.is_none() => Trouble::NeedsKey,
            other => other,
        },
        "not_there" => Trouble::NotThere,
        "too_slow" => Trouble::TooSlow,
        "empty" => Trouble::Empty,
        _ => Trouble::Down,
    };
    Some(trouble.explain(maker, &pick.name))
}

/// Does this answer refuse the picture that came along, and nothing else?
pub fn refuses_the_picture(status: u16, text: &str) -> bool {
    matches!(Trouble::of(status, text), Trouble::Refused | Trouble::Down) && refused_picture(status, text)
}

pub(super) fn picked_with(voice: &VoiceRuntime, config: &Value, own: &Value) -> Value {
    chosen(voice, config, voice.model_lists.makers(own)).picked()
}

/// Everything that can be picked right now.
pub fn offered(state: &ServiceState) -> Value {
    let voice = state.voice_runtime();
    let path = voice.coordinator_config_path();
    let own = read_coordinator_config_at(&custom_voice_engines_path_for(path));
    let makers = voice.model_lists.makers(&own);
    let cfg = read_coordinator_config_at(path);
    let listed = voice.model_lists.get(makers.clone(), MOST_FOR_A_LIST);
    let now = chosen(voice, &cfg, makers).picked();
    let missing = (!voice.this_mac.is_available()).then_some("Isn't on this Mac yet");
    json!({
        "ok": true,
        "active": now,
        "this_mac": { "name": on_this_mac()["label"], "missing": missing },
        "makers": offers(listed, now["pick"].as_str()),
        "own": own_ones_from(&own),
    })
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

fn offers(listed: Vec<(Maker, Models)>, pick: Option<&str>) -> Vec<Value> {
    listed
        .into_iter()
        .filter_map(|(maker, models)| {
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

    fn voice(config: &Path) -> Arc<VoiceRuntime> {
        let echo = Arc::new(crate::voice::own_voice_echo::TtsEchoTracker::from_roots(&[]));
        let mut voice = VoiceRuntime::new_with_config_path(Vec::new(), echo, config.to_owned());
        voice.this_mac = Arc::new(crate::litert_coreai::LiteRtHandle::unavailable());
        Arc::new(voice)
    }

    fn endpoint(config: &Path) -> Result<(String, String), &'static str> {
        let choice = chosen_now(&voice(config));
        if let Some(why) = choice.why_nobody() { return Err(why.cause); }
        let endpoint = choice.resolve_active_endpoint("http://localhost").unwrap();
        Ok((endpoint.chat_url, endpoint.model))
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

    fn question(maker: &Maker, model: &str, hub: &Arc<ComputerRpcHub>, paused: &Arc<AtomicBool>) -> Value {
        let choice = Choice::Server(maker.clone(), Pick { maker: maker.id.clone(), model: model.into(), name: model.into() }, maker.key());
        let view = Screen { hub, session: "here", paused, current: &|| true };
        serde_json::from_str(&asks_its_own_session(Some(&choice), "Be brief.", "What is here?", Some(view))).unwrap()
    }

    fn only_words(asked: &Value) {
        assert_eq!(asked["words"], "What is here?");
        assert_eq!(asked["how"], format!("Be brief.\n{WITHOUT}"));
        assert!(asked["picture"].is_null());
    }

    fn picture(asked: &Value) -> Vec<u8> {
        assert_eq!(asked["words"], "What is here?");
        assert_eq!(asked["picture"]["how"], format!("Be brief.\n{WITH}"));
        let data = asked["picture"]["url"].as_str().unwrap().strip_prefix("data:image/jpeg;base64,").unwrap();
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
        let [first, second] = [110, 130].map(|gray| {
            page.paint(0, 0, 1728, 96, gray);
            picture(&question(&own(&url), "a", &hub, &Arc::default()))
        });
        let at = first.windows(2).position(|p| p == [0xff, 0xc0]).unwrap();
        assert_eq!(u16::from_be_bytes([first[at + 7], first[at + 8]]), 1024);
        assert_ne!(first, second);
        assert_eq!(asked.lock().unwrap().len(), 1, "one list for both questions");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_large_jpeg_of_the_chosen_app_is_small_too() {
        let (url, _) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let hub = screen();
        hub.sync_session_config(None, Some("Dictionary"), None);
        hub.sync_share(Some("app"), Some("Dictionary"));
        let mut bytes = Vec::new();
        jpeg_encoder::Encoder::new(&mut bytes, 70).encode(&vec![90; 1728 * 96], 1728, 96, jpeg_encoder::ColorType::Luma).unwrap();
        hub.record_jpeg_frame(2, bytes);
        let small = picture(&question(&own(&url), "a", &hub, &Arc::default()));
        let at = small.windows(2).position(|p| p == [0xff, 0xc0]).unwrap();
        assert_eq!(u16::from_be_bytes([small[at + 7], small[at + 8]]), 1024);
    }

    #[test]
    fn pausing_or_changing_sessions_while_the_list_comes_withdraws_the_picture() {
        for pause in [true, false] {
            let (hub, paused) = (screen(), Arc::new(AtomicBool::new(false)));
            let (other, stop) = (hub.clone(), paused.clone());
            let (url, _) = server(move |path, _| {
                if !path.ends_with("/models") { return says("Here.") }
                if pause { stop.store(true, Ordering::Release); }
                else { other.attach_session_owned("new", true, mpsc::channel().0); frame(&other); }
                sees()
            });
            frame(&hub);
            only_words(&question(&own(&url), "a", &hub, &paused));
        }
    }

    #[test]
    fn its_own_session_gets_the_same_picture_and_says_in_plain_words_why_there_is_no_answer() {
        let (url, _) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let config = settings("own-session", &[("mine", &url)]);
        let voice = voice(&config);
        let (hub, paused) = (screen(), Arc::<AtomicBool>::default());
        let asks = |session: &str, is_current: bool| -> Value {
            frame(&hub);
            let screen = Screen { hub: &hub, session, paused: &paused, current: &|| is_current };
            serde_json::from_str(&asks_its_own_session(Some(&chosen_now(&voice)), "Be brief.", "What is here?", Some(screen))).unwrap()
        };
        pick(&config, "mine:a");
        let asked = asks("here", true);
        assert_eq!((&asked["words"], &asked["how"], &asked["picture"]["how"]), (&json!("What is here?"), &json!(format!("Be brief.\n{WITHOUT}")), &json!(format!("Be brief.\n{WITH}"))));
        assert!(asked["picture"]["url"].as_str().unwrap().starts_with("data:image/jpeg;base64,"));
        assert!(asks("here", false)["picture"].is_null(), "something newer was said");
        assert!(asks("somebody else's", true)["picture"].is_null());
        paused.store(true, Ordering::Release);
        assert!(asks("here", true)["picture"].is_null());
        paused.store(false, Ordering::Release);
        pick(&config, "mine:b");
        assert!(asks("here", true)["picture"].is_null(), "this one has no eyes");
        pick(&config, "mine:a");

        let learns = |said: Value| learns_from_its_own_session(&chosen_now(&voice), &said).map(|problem| problem.words);
        assert_eq!(learns(json!({ "ok": true, "response": "Here.", "refused_picture": false })), None);
        assert_eq!(learns(json!({ "why": "not_there" })), Some(line("offline").replace("{who}", "MINE")));
        assert_eq!(learns(json!({ "why": "refused", "status": 429, "message": "busy" })), Some(line("busy").replace("{who}", "MINE")));
        assert_eq!(learns(json!({ "why": "too_slow" })).as_deref(), Some(line("slow")));
        assert!(asks("here", true)["picture"].is_object());
        let refuses = |model: &str| learns(json!({ "ok": true, "response": "Here.", "model": model, "refused_picture": true }));
        assert_eq!(refuses("b"), None);
        assert!(asks("here", true)["picture"].is_object(), "they had picked another one when it was asked");
        assert_eq!(refuses("a"), None);
        assert!(asks("here", true)["picture"].is_null(), "it refused one, so it gets no more");

        let why = |config: &Path| endpoint(config).err();
        assert_eq!(why(&config), None, "their own server needs no key");
        assert_eq!(why(&config.with_file_name("nothing.json")), None, "an unpicked own server can answer");
        assert_eq!(why(&settings("no-servers", &[])), Some("missing"));
        pick(&config, "openai:gpt-5.5-mini");
        assert_eq!(why(&config), Some("key"));
        pick(&config, "sold:a");
        assert_eq!(why(&config), Some("gone"));
        assert_eq!(learns(json!({ "why": "nobody" })).as_deref(), Some(line("gone")));
    }

    #[test]
    fn the_app_begins_to_look_when_somebody_begins_to_speak() {
        use std::io::{BufRead, BufReader};
        let (url, asked) = server(|_, _| sees());
        let config = settings("looks-early", &[("mine", &url)]);
        let voice = voice(&config);
        let hub = screen();
        let (app, service) = std::os::unix::net::UnixStream::pair().unwrap();
        let (other, turn) = (hub.clone(), hub.live.anew());
        std::thread::spawn(move || other.live.keep(service, turn, &AtomicBool::new(false), || other.picture_came(), || ()));
        app.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
        let mut wanted = || serde_json::from_str::<Value>(&lines.next().unwrap().unwrap()).unwrap()["value"]["pictures_a_second"].as_u64().unwrap();
        assert_eq!(wanted(), 0);
        pick(&config, "mine:a");
        begins_to_look(&voice, &hub, "here", &Arc::new(AtomicBool::new(true)));
        begins_to_look(&voice, &hub, "somebody else's", &Arc::default());
        pick(&config, "mine:b");
        begins_to_look(&voice, &hub, "here", &Arc::default());
        let end = Instant::now() + Duration::from_secs(10);
        while asked.lock().unwrap().is_empty() && Instant::now() < end { std::thread::sleep(Duration::from_millis(5)); }
        std::thread::sleep(Duration::from_millis(200));
        assert!(!hub.live.is_wanted(), "paused, another session and a model without eyes wake nobody");
        assert_eq!(asked.lock().unwrap().len(), 1);
        pick(&config, "mine:a");
        begins_to_look(&voice, &hub, "here", &Arc::default());
        assert!(wanted() > 0);
    }

    #[test]
    fn a_text_model_never_borrows_another_models_eyes() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let hub = screen();
        frame(&hub);
        for _ in 0..2 { only_words(&question(&own(&url), "b", &hub, &Arc::default())); }
        assert_eq!(asked.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_company_gets_only_words_even_if_the_model_takes_pictures() {
        let (url, asked) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
        let mut maker = own(&url);
        maker.company = Some("Company".into());
        let hub = screen();
        frame(&hub);
        only_words(&question(&maker, "a", &hub, &Arc::default()));
        assert!(asked.lock().unwrap().is_empty());
    }

    #[test]
    fn no_permission_held_paused_wrong_app_or_stale_means_words_only() {
        let (url, _) = server(|path, _| if path.ends_with("/models") { sees() } else { says("Here.") });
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
            only_words(&question(&own(&url), "a", &hub, &paused));
            assert!(start.elapsed() < Duration::from_millis(550));
        }
    }

    #[test]
    fn a_slow_or_broken_list_does_not_delay_the_words() {
        let attempts = std::sync::atomic::AtomicUsize::new(0);
        let (url, _) = server(move |_, _| {
            match attempts.fetch_add(1, Ordering::Relaxed) {
                0 => (503, json!("busy")),
                1 => (200, json!({"models":[{"model":"a","capabilities":["completion","vision"]}]})),
                _ => { std::thread::sleep(Duration::from_secs(2)); sees() }
            }
        });
        let hub = screen();
        for (model, sees) in [("a", false), ("a", true), ("slow", false)] {
            frame(&hub);
            let start = Instant::now();
            let asked = question(&own(&url), model, &hub, &Arc::default());
            assert!(start.elapsed() < Duration::from_millis(250));
            assert_eq!(asked["picture"].is_object(), sees);
        }
    }

    #[test]
    fn a_removed_model_says_how_many_are_left_without_asking_any_other_maker() {
        let (one, _) = server(|_, _| has(&["b", "c"]));
        let (two, asked) = server(|_, _| says("I am two."));
        let config = settings("removed", &[("one", &one), ("two", &two)]);
        pick(&config, "one:a");
        let why = learns_from_its_own_session(
            &chosen_now(&voice(&config)),
            &json!({ "why": "refused", "status": 404, "message": "model 'a' not found" }),
        ).unwrap();
        assert_eq!(why.words, "a is no longer available, but you can choose one of ONE’s 2 other AIs in Settings.");
        assert!(asked.lock().unwrap().is_empty());
    }

    /// A router hands the words on to another company with each model, and the person says yes to a company, not to "whoever it picks".
    #[test]
    fn behind_a_router_each_company_has_its_name() {
        let voice = voice(&settings("router-label", &[]));
        let who = |pick: &str| picked_with(&voice, &json!({ "thinks_with": pick }), &Value::Null)["company"].as_str().unwrap_or_default().to_string();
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
        assert_eq!(endpoint(&config), Ok((format!("{far}/chat/completions"), "a".to_string())));
        let voice = voice(&config);
        assert_eq!(chosen_now(&voice).picked()["company"], format!("your server at {host}"));
        pick(&config, "off:a");
        let why = learns_from_its_own_session(&chosen_now(&voice), &json!({ "why": "not_there" })).unwrap();
        assert_eq!(why.words, "I can’t reach OFF, so please check that it’s running and ask me again.");

        // The settings list a person's own server also while it doesn't answer. A company without a key is a line only while it is picked.
        let row = json!({ "base_url": "https://models.example.com/v1", "chat_path": "/chat/completions", "key_env": ["XDIVE_TEST_NO_KEY_51BB"] });
        let no_key = Maker::of("no-key", &row, &[], None).unwrap();
        let lines = |makers: Vec<Maker>, pick| offers(voice.model_lists.get(makers, MOST_FOR_A_LIST), pick).iter().map(|row| json!([row["id"], row["missing"]])).collect::<Vec<_>>();
        let all = Maker::all(&own).into_iter().filter(|maker| maker.is_own).chain([no_key.clone()]).collect();
        assert_eq!(lines(all, None), [json!(["far", null]), json!(["off", "Can't be reached"])]);
        assert_eq!(lines(vec![no_key], Some("no-key:a")), [json!(["no-key", "Needs a key"])]);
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
        assert_eq!(maker.models(), Err(Trouble::NeedsKey));
        assert!(asked.lock().unwrap().is_empty(), "without a key there's no use in asking");
        std::env::set_var("XDIVE_TEST_KEY_51BB", " made-up-51bb\n");
        assert_eq!(maker.models(), Err(Trouble::BadKey));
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
            assert_eq!(own(id, &url, has_key).models(), Err(trouble), "{id}");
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
        let config = settings(&format!("originals-{}", crate::state::now_unix_ms()), &[]);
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
        let (mine, _) = server(|_, _| has(&["a"]));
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
            (endpoint(&config), kept["makers"].clone(), kept["voice_engines"].clone(), read_coordinator_config_at(&config))
        };
        let in_use = json!({ "voice_engine_id": "My LLM", "tts_voice": "v" });

        let (said, makers, engines, voice) = after("was-picked", json!([engine(&mine, "a"), duplex]), in_use.clone(), json!([]));
        assert_eq!(said, Ok((format!("{mine}/chat/completions"), "a".to_string())));
        assert_eq!((&makers[0]["label"], &makers[0]["base_url"], engines), (&json!("My LLM"), &json!(mine), json!([duplex])));
        assert_eq!((voice.get("voice_engine_id"), &voice["tts_voice"]), (None, &json!("v")), "that engine is no engine any more");

        // An AI could set one without a name, too. Whoever was asked first still is.
        let set = json!({ "base_url": other, "model": "b" });
        let (said, makers, _, voice) = after("was-set", json!([engine(&mine, "a")]), set, json!([]));
        assert_eq!(said, Ok((format!("{other}/chat/completions"), "b".to_string())));
        assert_eq!((makers.as_array().unwrap().len(), voice.get("base_url"), voice.get("model")), (2, None, None));
        let both = json!({ "voice_engine_id": "My LLM", "base_url": other, "model": "b" });
        assert_eq!(after("both", json!([engine(&mine, "a")]), both.clone(), json!([])).0, Ok((format!("{mine}/chat/completions"), "a".to_string())));
        assert_eq!(after("no-model", json!([engine(&mine, "")]), both, json!([])).0, Ok((format!("{other}/chat/completions"), "b".to_string())));

        // The Models page had a list of its own. The same name there can be another server, and the same address one that was off.
        let listed = json!([
            { "id": "My LLM", "display_name": "My LLM", "base_url": other, "enabled": true },
            { "id": "off", "display_name": "Off", "base_url": mine, "enabled": false },
        ]);
        let (said, makers, ..) = after("on-both-pages", json!([engine(&mine, "a")]), in_use.clone(), listed);
        assert_eq!((said, makers.as_array().unwrap().len()), (Ok((format!("{mine}/chat/completions"), "a".to_string())), 3));

        // Neither migration nor automatic discovery writes a new pick for a server that wasn't in use.
        for (called, engine, voice) in [
            ("not-in-use", engine(&mine, "a"), json!({})),
            ("without-a-model", engine(&mine, ""), in_use.clone()),
            ("at-a-company", engine("https://api.openai.com/v1", "a"), in_use.clone()),
            ("on-another-computer", engine("http://192.0.2.1:8080/v1", "a"), in_use.clone()),
            ("no-address", engine("nowhere", "a"), in_use),
        ] {
            let (_, makers, _, voice) = after(called, json!([engine]), voice, json!([]));
            assert!(voice["thinks_with"].is_null(), "{called}");
            assert_eq!(makers[0]["label"], "My LLM", "{called}: it's in the list all the same");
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
        let why: Vec<Value> = own_ones_from(&read_coordinator_config_at(&own)).iter().map(|row| json!([row["label"], row["why"], row["is_off"]])).collect();
        assert_eq!(json!(why), json!([
            ["open", "A key only goes to an address that starts with https.", null],
            [long, null, null],
            ["claude", "It speaks Anthropic's way. xdive needs an address that is OpenAI compatible.", null],
            ["broken", "That's not an address. One looks like http://127.0.0.1:8080/v1.", null],
            ["off", null, true],
        ]));
        let there: Vec<Maker> = Maker::all(&own).into_iter().filter(|maker| maker.is_own).collect();
        assert_eq!(there.iter().map(|maker| maker.key_names.concat()).collect::<Vec<_>>(), [its_key], "the name its key was saved under");
        offers(ModelLists::default().get(there, MOST_FOR_A_LIST), None);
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
